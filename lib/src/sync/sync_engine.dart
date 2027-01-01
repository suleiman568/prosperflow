import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import '../data/db/app_database.dart';
import '../utils/qty.dart';
import '../utils/streams.dart';
import '../data/drift_store.dart';
import '../data/models.dart' show CreditStatus, ManagerPinChanged;
import '../telemetry/error_reporter.dart';
import '../utils/dates.dart' show wireTime;
import 'sync_backend.dart';
import 'sync_errors.dart';
import 'pull_ingest.dart';
import 'time_limit_client.dart';

/// What the sync UI needs to render the design's offline states (§6):
/// the offline pill, the "waiting to sync" row, and the backup toasts.
class SyncState {
  const SyncState({
    required this.online,
    required this.pendingSales,
    required this.pendingTotal,
    this.lastSyncAt,
    this.restoring = false,
    this.restoredRows = 0,
    this.stuckSales = 0,
    this.stuckTotal = 0,
    this.behind = false,
    this.signInEnded = false,
    int? unsentSales,
  }) : unsentSales = unsentSales ?? pendingSales + stuckSales;

  final bool online;

  /// Sales waiting to sync — the number the trader sees ("🕓 3 sales…").
  final int pendingSales;

  /// All queued mutations (sales, stock updates, expenses, credits) still
  /// waiting their turn. Excludes what has been set aside as stuck.
  final int pendingTotal;

  /// Sales the server refused, or that wait on something it refused. They are
  /// safe on this phone but will not sync until the trader retries them.
  final int stuckSales;

  /// Sales waiting or refused, each counted once: a refused sale with a later
  /// correction still waiting is in both of the counts above.
  final int unsentSales;

  /// True until this phone has heard from the server again: after being
  /// offline, a failed sync, or a while out of use. What other phones recorded
  /// may be missing here.
  final bool behind;

  /// [behind], and only signing in again will change that.
  final bool signInEnded;

  /// Every set-aside mutation: stuck rows and the rows blocked behind them.
  final int stuckTotal;

  final DateTime? lastSyncAt;

  /// True while this device still owes the signed-in trader the first full
  /// pull of their ledger.
  ///
  /// It is what separates the two reasons a screen can be empty. A trader on a
  /// new phone has everything on the server and nothing here yet; a trader
  /// who has genuinely not added anything looks identical. Telling the first
  /// one "No products yet" invites them to type their products in again,
  /// minting new ids for stock they already own and doubling the ledger the
  /// restore is about to deliver.
  final bool restoring;

  /// Rows brought down so far in the restore currently running.
  ///
  /// Deliberately a count of what has arrived rather than a percentage: the
  /// server never says how many rows are coming, so a proportion would have to
  /// be invented. A number that climbs is honest and still shows progress.
  final int restoredRows;

  bool get hasPending => pendingTotal > 0;

  bool get hasStuck => stuckTotal > 0;
}

/// A set-aside change, as the review sheet lists it: one stuck row, with the
/// rows blocked behind it folded into [blockedCount].
class StuckItem {
  const StuckItem({
    required this.seq,
    required this.entity,
    required this.title,
    required this.at,
    required this.errorCode,
    this.amount,
    this.blocked = const [],
  });

  /// The stuck row's outbox seq; pass it to [SyncEngine.retryStuck].
  final int seq;

  /// `sale`, `credit`, `credit_payment`, `expense`, `product`,
  /// `stock_adjustment`, `receipt`, `business_profile`, `manager_settings` or
  /// `activity`.
  final String entity;

  /// What the trader will recognise: the product sold, the expense, etc.
  final String title;

  /// In naira, where the change has an amount.
  final int? amount;

  /// When it happened (the sale time for a sale), else when it was queued.
  final DateTime at;

  /// The code recorded with the refusal; see `stuckReason` for its wording.
  final String errorCode;

  /// Changes waiting on this one, oldest first. They go out when it does.
  final List<StuckItem> blocked;

  int get blockedCount => blocked.length;
}

class SyncResult {
  const SyncResult({
    required this.pushedSales,
    this.pulledRows = 0,
    this.failed = false,
    this.setAside = 0,
    this.signedOut = false,
  });

  final int pushedSales;

  /// Rows brought down from the server — non-zero on a fresh install or a
  /// device that has been away, zero on a routine sync.
  final int pulledRows;

  /// Something is left to retry: the push stopped early, or the pull failed.
  /// Rows set aside as stuck do not count — retrying on a timer cannot help
  /// them, and everything else went through.
  final bool failed;

  /// Rows this run set aside (stuck, or blocked behind a stuck row).
  final int setAside;

  /// Nothing was sent because the sign-in has ended. Only signing in again
  /// helps, so this is not [failed].
  final bool signedOut;
}

/// The app's sync surface. [DriftSyncEngine] is production; [NoopSyncEngine]
/// serves the web preview and tests that don't exercise sync.
abstract class SyncEngine {
  SyncState get state;

  Stream<SyncState> watchState();

  /// Manual sync (the ↻ icon / sync row). Safe to call anytime.
  Future<SyncResult> syncNow();

  /// Fetches what other phones recorded, if it is worth trying: not while
  /// offline, signed out or already syncing, nor twice within moments.
  Future<void> catchUp();

  /// Re-reads whether this device still owes the signed-in trader a restore,
  /// and publishes it before anything renders.
  ///
  /// Awaited on every path into the signed-in app, rather than left to resolve
  /// on its own, because the answer decides which of two opposite messages an
  /// empty screen shows. Resolving it a frame late would put "No products yet"
  /// in front of a trader whose products are still on their way.
  ///
  /// Pass [nothingToRestore] when the account was just created, which is the
  /// one case where an empty ledger is known to be the whole truth.
  Future<void> refreshRestoreState({bool nothingToRestore = false});

  /// Puts set-aside rows back in the queue and syncs. With [seq], only that
  /// stuck row and the rows blocked behind it; without, every set-aside row.
  Future<SyncResult> retryStuck({int? seq});

  /// The stuck rows, oldest first, for the review sheet.
  Stream<List<StuckItem>> watchStuck();

  /// Brings the manager PIN on this phone up to date with the server, before
  /// anything is done to it. Throws when the server can't be reached.
  Future<void> checkManagerPin();

  /// Puts the PIN hash [to] on the server in place of [from]; null is no PIN.
  ///
  /// Only returns once the server has it. Throws [ManagerPinChanged] if the
  /// server's PIN is not [from], and any other error if the answer never came,
  /// when either PIN may be the one in force.
  Future<void> replaceManagerPin({required String? from, required String? to});

  void dispose();
}

/// Flushes the Drift outbox to a [SyncBackend] in seq order, in batches,
/// whenever connectivity allows: on start, on reconnect, after each local
/// write (debounced), on manual sync, and with exponential backoff after
/// failures.
class DriftSyncEngine implements SyncEngine {
  DriftSyncEngine(
    this._db,
    this._backend, {
    required Stream<bool> connectivity,
    bool initiallyOnline = true,
    Duration writeDebounce = const Duration(seconds: 2),
    Duration catchUpGap = const Duration(seconds: 30),
    PullIngest? ingest,
    // Required, with no default. A `const NoopErrorReporter()` default here is
    // what let the app ship with every sync failure discarded: the wiring in
    // `connectBackend` simply never passed one, and nothing anywhere said so.
    // Silence has to be asked for by name.
    required ErrorReporter reporter,
  }) : _online = initiallyOnline,
       _catchUpGap = catchUpGap,
       _reporter = reporter,
       _ingest = ingest ?? PullIngest(_db, DriftStore(_db)) {
    _connectivitySub = connectivity.listen(_onConnectivity);
    _outboxSub = _db
        .customSelect('SELECT 1', readsFrom: {_db.outbox})
        .watch()
        .listen((_) => unawaited(_onOutboxChanged(writeDebounce)));
  }

  static const _batchSize = 100;

  /// Two missed fetches: totals older than this are not called up to date.
  static const _staleAfter = Duration(minutes: 11);
  static const _maxBackoff = Duration(minutes: 10);

  /// The same permanent or unknown failure on this many rows of one entity in
  /// a row (no row of that entity getting through in between) is not about
  /// the rows: it is treated as server-wide.
  static const _serverWideRun = 3;

  /// A row failing with an error nobody could classify is set aside only after
  /// this many counted attempts…
  static const _unknownAttemptLimit = 5;

  /// …where attempts closer together than this count once. Five counted
  /// attempts therefore span at least a day, so a bad hour does not bury a
  /// sale.
  static const _unknownAttemptSpacing = Duration(hours: 6);
  static const _pullPageSize = 200;

  /// The last resort for a request that never ends, which would otherwise hold
  /// up every backup until the app is restarted. [TimeLimitClient] ends them
  /// well before this, and ends them properly.
  static const _answerLimit = Duration(minutes: 4);

  /// Shorter, because the manager is standing there waiting.
  static const _pinLimit = Duration(seconds: 30);

  /// Entities are pulled in this order so a row never lands before what it
  /// refers to: products before the sales and adjustments that point at them,
  /// sales before the credits opened against them.
  static const _pullOrder = [
    'product',
    'stock_adjustment',
    // Before sales, so a pulled sale's receipt is already here to print.
    'receipt',
    'sale',
    'expense',
    // Before credits, so a credit never shows more owed than there is.
    'credit_payment',
    'credit',
    'business_profile',
    'manager_settings',
    'activity',
  ];

  /// How far each pull rewinds before resuming.
  ///
  /// A watermark is stamped when a transaction starts, not when it commits, so
  /// a slow write can land behind a cursor that has already passed it. Without
  /// re-covering a window those rows would never be seen. Ingest upserts on
  /// client-generated keys, so the repeated rows cost a write and change
  /// nothing.
  static const _pullOverlap = Duration(minutes: 2);

  final AppDatabase _db;
  final SyncBackend _backend;
  final PullIngest _ingest;
  final ErrorReporter _reporter;

  /// Going to WhatsApp and back a few times shouldn't cost a sync each.
  final Duration _catchUpGap;

  bool _online;
  DateTime? _lastSyncAt;
  DateTime? _lastTryAt;
  DateTime? _lastPullAt;
  bool _behind = false;
  int _pendingSales = 0;
  int _pendingTotal = 0;
  int _stuckSales = 0;
  int _unsentSales = 0;
  int _stuckTotal = 0;

  /// Highest outbox seq seen by the watcher. Only a new row — something the
  /// trader did — starts a sync. The engine's own bookkeeping writes (deleting
  /// pushed rows, recording a failure) must not, or a failing row would be
  /// retried every debounce instead of on the backoff.
  int? _highestSeqSeen;
  bool _flushing = false;
  bool _restoring = false;
  int _restoredRows = 0;
  int _failedRestoreAttempts = 0;
  bool _stuckRestoreReported = false;

  /// Whose restore [_restoring] and [_restoredRows] are describing.
  ///
  /// The engine is built once at startup and outlives any session, so a pull
  /// still unwinding for the trader who just handed the phone over must not
  /// write its result into the state the incoming trader's screens are reading
  /// — "finished" said about the wrong ledger is exactly the empty state this
  /// change exists to suppress. Every durable write here is already guarded by
  /// [_assertStillOwnedBy] inside its transaction; this is the same discipline
  /// for the copy held in memory, which had none.
  String? _restoreOwner;

  /// A sync asked for while one was already running. Held rather than
  /// dropped, and run once the current one lets go. Whoever asked gets that
  /// run's result: an empty one would read as "nothing left to back up".
  Completer<SyncResult>? _nextSync;
  Duration _backoff = const Duration(seconds: 30);
  Timer? _retryTimer;
  Timer? _debounceTimer;
  late final StreamSubscription<bool> _connectivitySub;
  late final StreamSubscription<void> _outboxSub;
  final _states = StreamController<SyncState>.broadcast();

  @override
  SyncState get state => SyncState(
    online: _online,
    pendingSales: _pendingSales,
    pendingTotal: _pendingTotal,
    lastSyncAt: _lastSyncAt,
    restoring: _restoring,
    restoredRows: _restoredRows,
    stuckSales: _stuckSales,
    unsentSales: _unsentSales,
    stuckTotal: _stuckTotal,
    behind: _behind,
    signInEnded: _behind && !_backend.canPush,
  );

  @override
  Stream<SyncState> watchState() {
    Stream<SyncState> currentThenUpdates() async* {
      yield state;
      yield* _states.stream;
    }

    // Multi-listen safe (several widgets watch sync state at once).
    return MultiListenStream(currentThenUpdates);
  }

  void _emit() {
    if (!_states.isClosed) _states.add(state);
  }

  Future<void> _refreshPending() async {
    final rows = await _db.select(_db.outbox).get();
    final waiting = rows.where((r) => r.status == OutboxStatus.pending);
    final setAside = rows.where((r) => r.status != OutboxStatus.pending);
    _pendingTotal = waiting.length;
    _pendingSales = DriftStore.countSales(waiting);
    _stuckTotal = setAside.length;
    _stuckSales = DriftStore.countSales(setAside);
    _unsentSales = DriftStore.countSales(rows);
    _emit();
  }

  Future<int> _maxSeq() async {
    final max = _db.outbox.seq.max();
    final row = await (_db.selectOnly(
      _db.outbox,
    )..addColumns([max])).getSingle();
    return row.read(max) ?? 0;
  }

  void _onConnectivity(bool online) {
    if (online == _online) return;
    _online = online;
    // Coming back is not catching up yet: a slow first answer takes minutes.
    _behind = true;
    _resetBackoff();
    _emit();
    if (online) unawaited(syncNow());
  }

  Future<void> _onOutboxChanged(Duration debounce) async {
    unawaited(_refreshPending());
    final highest = await _maxSeq();
    final seen = _highestSeqSeen;
    _highestSeqSeen = seen == null || highest > seen ? highest : seen;
    // The first event (on start) always counts; after that, only a new row.
    if (seen != null && highest <= seen) return;
    if (!_online) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () => unawaited(syncNow()));
  }

  void _resetBackoff() {
    _backoff = const Duration(seconds: 30);
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(_backoff, () => unawaited(syncNow()));
    final doubled = _backoff * 2;
    _backoff = doubled > _maxBackoff ? _maxBackoff : doubled;
  }

  @override
  Future<void> catchUp() async {
    final pulled = _lastPullAt;
    if (!_backend.canPush ||
        pulled == null ||
        DateTime.now().difference(pulled).abs() > _staleAfter) {
      _behind = true;
      _emit();
    }
    if (!_online || _flushing || !_backend.canPush) return;
    final last = _lastTryAt;
    // Either way round, or a clock set back would stop this until it caught up.
    if (last != null && DateTime.now().difference(last).abs() < _catchUpGap) {
      return;
    }
    await syncNow();
  }

  @override
  Future<SyncResult> syncNow() async {
    // Claimed synchronously, before the first await. Checking it after one
    // would let two calls arriving in the same turn both get past the guard
    // and run at once.
    if (_flushing) {
      // Remember the request instead of dropping it. A sign-in kicks a sync
      // for the trader taking the phone over, and that kick arrives while the
      // previous trader's sync is still unwinding — dropped, the new trader
      // would sit on an empty ledger until some unrelated trigger fired,
      // which is the very failure the pull exists to fix.
      return (_nextSync ??= Completer()).future;
    }
    _flushing = true;

    var pushedSales = 0;
    try {
      await _refreshPending();
      if (!_online || !_backend.canPush) {
        _behind = true;
        return SyncResult(pushedSales: 0, signedOut: !_backend.canPush);
      }
      _lastTryAt = DateTime.now();

      // Everything below is done on behalf of one trader and stops the moment
      // the database belongs to somebody else. The engine outlives any single
      // session — it is built once at startup — so a sign-in can land in the
      // middle of a sync that is still writing.
      final trader = await DriftStore.ownerOf(_db);
      if (trader == null) {
        return const SyncResult(pushedSales: 0, failed: false);
      }

      final push = await _push(trader);
      pushedSales = push.pushedSales.length;
      _reportPush(push);

      // A dropped connection stops the push, and the pull would only fail the
      // same way and report it a second time. Leave both to the retry.
      if (push.stop != null) {
        _behind = true;
        _scheduleRetry();
        return SyncResult(pushedSales: pushedSales, failed: true);
      }

      // Pull after pushing, never before: local work is the trader's most
      // recent intent, and pushing it first means the rows coming back already
      // reflect it instead of contradicting it. Pulled whatever else the push
      // did: a refused row is no reason for this phone to stop hearing from
      // the others, and rows still unsynced here are never overwritten by a
      // pull.
      final pulledRows = await _pull(trader);
      _behind = false;
      _lastPullAt = DateTime.now();

      if (push.leftToRetry) {
        _scheduleRetry();
      } else {
        _lastSyncAt = DateTime.now();
        _resetBackoff();
      }
      return SyncResult(
        pushedSales: pushedSales,
        pulledRows: pulledRows,
        failed: push.leftToRetry,
        setAside: push.setAside,
      );
    } on TraderChanged {
      // Abandoned, not failed. There is nothing here to retry — this work
      // belonged to a ledger the device no longer holds — and no backoff to
      // schedule, because the sign-in that took it over kicks its own sync.
      return SyncResult(pushedSales: pushedSales, failed: false);
    } catch (error, stackTrace) {
      // Kept, not discarded. `catch (_)` threw away the type, the message and
      // the stack of every sync failure the app has ever had, and the backoff
      // then hid the symptom — which is how a device can fail to sync for
      // days with nobody able to say why.
      unawaited(
        _reporter.reportIssue(
          'sync_failed',
          error: error,
          stackTrace: stackTrace,
          tags: {'restoring': '$_restoring'},
        ),
      );
      if (_restoring) _noteFailedRestoreAttempt();
      _behind = true;
      _scheduleRetry();
      return SyncResult(pushedSales: pushedSales, failed: true);
    } finally {
      _flushing = false;
      await _refreshPending();
      final next = _nextSync;
      _nextSync = null;
      if (next != null) next.complete(syncNow());
    }
  }

  /// Pushes every pending outbox row, oldest first, without letting one bad
  /// row hold up the rest.
  ///
  /// A row the server refuses for a reason of its own is set aside as stuck,
  /// with the rows that depend on it set aside as blocked, and the loop goes
  /// on. A temporary failure (the network) or a server-wide one (the schema
  /// does not match) stops the push: nothing is wrong with the rows, so none
  /// is set aside. What this run decided about rows is written once, at the
  /// end, so a run that turns out to be server-wide can drop it all.
  Future<_PushRun> _push(String trader) async {
    final run = _PushRun();

    await _releaseOrphans();

    // What earlier runs set aside still blocks the rows that depend on it.
    // Key → seq of the stuck row at the root of the chain.
    final blockedBy = <String, int>{};
    final setAside = await (_db.select(
      _db.outbox,
    )..where((o) => o.status.isNotValue(OutboxStatus.pending))).get();
    for (final row in setAside) {
      for (final key in _heldKeys(row)) {
        blockedBy[key] = row.blockedBySeq ?? row.seq;
      }
    }
    // Keys of rows deferred this run with an unknown error. Their dependents
    // wait for them, but only for this run: nothing is recorded for them.
    final deferred = <String, int>{};

    // Per entity: the code its rows last failed with, and how many of its
    // rows in a row have failed with it. Kept per entity because rows of
    // different entities interleave — each sale follows its receipt — so a
    // receipt going through must not hide a failure hitting every sale.
    final runs = <String, ({String code, int count})>{};
    var after = 0;

    pages:
    while (true) {
      final rows =
          await (_db.select(_db.outbox)
                ..where(
                  (o) =>
                      o.status.equals(OutboxStatus.pending) &
                      o.seq.isBiggerThanValue(after),
                )
                ..orderBy([(o) => OrderingTerm.asc(o.seq)])
                ..limit(_batchSize))
              .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        after = row.seq;
        final keys = _keysOf(row);

        final root = keys.map((k) => blockedBy[k]).nonNulls.firstOrNull;
        if (root != null) {
          for (final key in _heldKeys(row)) {
            blockedBy[key] = root;
          }
          run.decisions[row.seq] = _Decision.blocked(root);
          continue;
        }
        final waitingOn = keys.map((k) => deferred[k]).nonNulls.firstOrNull;
        if (waitingOn != null) {
          for (final key in _heldKeys(row)) {
            deferred[key] = waitingOn;
          }
          continue;
        }

        // Pushing now would send the previous trader's queued work under the
        // new session, where row-level security stamps it with the wrong
        // owner on insert and refuses it on update. The backend re-checks
        // against its own session before sending, which is what closes the
        // gap between this check and the row going out.
        await _assertStillOwnedBy(trader);
        run.attempted++;
        try {
          if (row.entity == 'manager_settings') {
            await _settleQueuedPin(trader, limit: _answerLimit);
          } else {
            await _backend
                .apply(
                  row.entity,
                  row.op,
                  jsonDecode(row.payloadJson) as Map<String, dynamic>,
                  trader: trader,
                )
                .timeout(_answerLimit);
          }
        } on TraderChanged {
          rethrow;
        } catch (error, stackTrace) {
          final sorted = classifySyncError(error);
          final failure = _Failure(row, error, stackTrace, sorted);
          switch (sorted.kind) {
            case SyncErrorKind.temporary:
              run.stop = failure;
              break pages;
            case SyncErrorKind.serverWide:
              run.serverWide = failure;
              break pages;
            case SyncErrorKind.permanent:
            case SyncErrorKind.unknown:
              // Checked before anything is set aside, for unknown errors as
              // much as for permanent ones: the same failure on row after row
              // says the server is the problem, not the rows.
              final previous = runs[row.entity];
              final count = previous?.code == sorted.code
                  ? previous!.count + 1
                  : 1;
              runs[row.entity] = (code: sorted.code, count: count);
              run.failures.add(failure);
              if (count >= _serverWideRun) {
                run.serverWide = failure;
                break pages;
              }
              if (sorted.kind == SyncErrorKind.permanent ||
                  _unknownLimitReached(row)) {
                for (final key in _heldKeys(row)) {
                  blockedBy[key] = row.seq;
                }
                run.decisions[row.seq] = _Decision.stuck(failure);
              } else {
                for (final key in _heldKeys(row)) {
                  deferred[key] = row.seq;
                }
                run.decisions[row.seq] = _Decision.deferred(failure);
              }
          }
          continue;
        }

        run.succeeded++;
        runs.remove(row.entity);
        // Once each: a sale and its correction are one sale to the trader.
        if (row.entity == 'sale') run.pushedSales.add(row.entityId);
        await _db.transaction(() async {
          await _assertStillOwnedBy(trader);
          await (_db.delete(
            _db.outbox,
          )..where((o) => o.seq.equals(row.seq))).go();
          await _markSynced(row.entity, row.entityId);
        });
      }
    }

    // Every row tried, and every one refused: not the rows either.
    if (run.serverWide == null &&
        run.attempted >= _serverWideRun &&
        run.succeeded == 0 &&
        run.failures.length == run.attempted) {
      run.serverWide = run.failures.last;
    }
    if (run.serverWide != null) {
      // Undo: nothing decided this run is kept, so no row is set aside and no
      // unknown attempt is counted for a failure that was never the row's.
      run.decisions.clear();
      return run;
    }

    await _recordDecisions(trader, run.decisions);
    return run;
  }

  /// Puts back to pending every blocked row whose root is no longer stuck.
  ///
  /// A push decides blocking from what was stuck when it started. If the
  /// trader retries the root while that push is still running, the push can
  /// still mark a later row blocked by it; once the root goes out, nothing
  /// else would ever release that row.
  Future<void> _releaseOrphans() => _db.customUpdate(
    'UPDATE outbox SET status = ?, blocked_by_seq = NULL '
    'WHERE status = ? AND (blocked_by_seq IS NULL OR blocked_by_seq NOT IN '
    '(SELECT seq FROM outbox WHERE status = ?))',
    variables: [
      Variable.withString(OutboxStatus.pending),
      Variable.withString(OutboxStatus.blocked),
      Variable.withString(OutboxStatus.stuck),
    ],
    updates: {_db.outbox},
    updateKind: UpdateKind.update,
  );

  bool _unknownLimitReached(OutboxRow row) =>
      _countsAsAttempt(row) && row.attempts + 1 >= _unknownAttemptLimit;

  bool _countsAsAttempt(OutboxRow row) {
    final last = row.lastAttemptAt;
    return last == null ||
        DateTime.now().difference(last) >= _unknownAttemptSpacing;
  }

  Future<void> _recordDecisions(
    String trader,
    Map<int, _Decision> decisions,
  ) async {
    if (decisions.isEmpty) return;
    final rows = {
      for (final row in await (_db.select(
        _db.outbox,
      )..where((o) => o.seq.isIn(decisions.keys))).get())
        row.seq: row,
    };
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      final now = DateTime.now();
      for (final MapEntry(key: seq, value: decision) in decisions.entries) {
        final row = rows[seq];
        if (row == null) continue;
        final failure = decision.failure;
        final OutboxCompanion update;
        if (decision.blockedBySeq != null) {
          update = OutboxCompanion(
            status: const Value(OutboxStatus.blocked),
            blockedBySeq: Value(decision.blockedBySeq),
          );
        } else if (decision.stuck) {
          update = OutboxCompanion(
            status: const Value(OutboxStatus.stuck),
            attempts: Value(row.attempts + 1),
            lastErrorCode: Value(failure!.sorted.code),
            lastError: Value(failure.sorted.message),
            lastAttemptAt: Value(now),
          );
        } else {
          final counts = _countsAsAttempt(row);
          update = OutboxCompanion(
            attempts: Value(counts ? row.attempts + 1 : row.attempts),
            lastErrorCode: Value(failure!.sorted.code),
            lastError: Value(failure.sorted.message),
            lastAttemptAt: counts ? Value(now) : const Value.absent(),
          );
        }
        await (_db.update(
          _db.outbox,
        )..where((o) => o.seq.equals(seq))).write(update);
      }
    });
  }

  void _reportPush(_PushRun run) {
    final serverWide = run.serverWide;
    if (serverWide != null) {
      unawaited(
        _reporter.reportIssue(
          'sync_server_wide',
          error: serverWide.error,
          stackTrace: serverWide.stackTrace,
          tags: {'code': serverWide.sorted.code, 'table': _tableOf(serverWide)},
        ),
      );
      return;
    }
    // Each stuck row once, when it is set aside — not on every sync after.
    for (final decision in run.decisions.values) {
      final failure = decision.failure;
      if (!decision.stuck || failure == null) continue;
      unawaited(
        _reporter.reportIssue(
          failure.error is WriteRefused ? 'write_refused' : 'write_rejected',
          error: failure.error,
          stackTrace: failure.stackTrace,
          tags: {'table': _tableOf(failure), 'code': failure.sorted.code},
        ),
      );
    }
    // A failure nobody could classify, or a dropped connection: the noise
    // `sync_failed` has always carried. Once per run.
    final retrying =
        run.stop ??
        run.decisions.values
            .where((d) => !d.stuck && d.blockedBySeq == null)
            .map((d) => d.failure)
            .nonNulls
            .firstOrNull;
    if (retrying != null) {
      unawaited(
        _reporter.reportIssue(
          'sync_failed',
          error: retrying.error,
          stackTrace: retrying.stackTrace,
          tags: {'restoring': '$_restoring'},
        ),
      );
    }
  }

  String _tableOf(_Failure failure) {
    final error = failure.error;
    return error is WriteRefused ? error.table : failure.row.entity;
  }

  /// The key a row is known by, which rows depending on it refer to.
  static String _ownKey(OutboxRow row) => '${row.entity}:${row.entityId}';

  /// The keys other rows wait on when [row] is held back: its own, and for a
  /// payment also the one its credit waits on before saying it is paid.
  static List<String> _heldKeys(OutboxRow row) => [
    _ownKey(row),
    if (row.entity == 'credit_payment')
      'payments:${(jsonDecode(row.payloadJson) as Map)['sale_id']}',
  ];

  /// The row's own key and the keys of what it depends on. A row must not
  /// reach the server ahead of anything here that has been set aside.
  ///
  /// The server has no foreign keys between these tables; the dependencies
  /// are about meaning. A credit for a sale that never arrived, or a sale of a
  /// product the server never heard of, would still be wrong.
  static List<String> _keysOf(OutboxRow row) {
    final keys = [_ownKey(row)];
    switch (row.entity) {
      case 'sale':
      case 'stock_adjustment':
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        final product = payload['product_id'];
        if (product != null) keys.add('product:$product');
        // A sale printed on a receipt that was set aside waits for it, so the
        // server never holds a sale naming a receipt it doesn't have.
        final receipt = payload['receipt_id'];
        if (receipt != null) keys.add('receipt:$receipt');
      case 'credit':
        // A credit is keyed by its sale's id.
        keys.add('sale:${row.entityId}');
        // "Paid" waits for the payments behind it, or older builds would show
        // a debt as collected that every other phone still shows as owed.
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        if (payload['status'] == CreditStatus.paid.name) {
          keys.add('payments:${row.entityId}');
        }
      case 'credit_payment':
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        final sale = payload['sale_id'];
        keys
          ..add('credit:$sale')
          ..add('sale:$sale');
      case 'activity':
        // A history entry waits for the payment or expense it describes, so
        // no other phone reads "Credit payment" beside a credit still owed.
        // An id is only ever one of these, and which one depends on the entry.
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        final ref = payload['ref_id'];
        keys
          ..add('credit_payment:$ref')
          ..add('credit:$ref')
          ..add('expense:$ref');
    }
    return keys;
  }

  @override
  Stream<List<StuckItem>> watchStuck() => _db
      .customSelect('SELECT 1', readsFrom: {_db.outbox, _db.products})
      .watch()
      .asyncMap((_) => _stuckItems());

  Future<List<StuckItem>> _stuckItems() async {
    final setAside =
        await (_db.select(_db.outbox)
              ..where((o) => o.status.isNotValue(OutboxStatus.pending))
              ..orderBy([(o) => OrderingTerm.asc(o.seq)]))
            .get();
    final names = {
      for (final p in await _db.select(_db.products).get()) p.id: p.name,
    };
    final customers = {
      for (final c in await _db.select(_db.credits).get())
        c.saleId: c.customerName,
    };
    final stuckSeqs = {
      for (final row in setAside)
        if (row.status == OutboxStatus.stuck) row.seq,
    };
    final items = <StuckItem>[];
    for (final row in setAside) {
      final root = row.blockedBySeq;
      // A blocked row is listed under its root. One whose root is no longer
      // stuck is listed on its own, so it is never hidden; the next sync
      // releases it.
      if (row.status != OutboxStatus.stuck && stuckSeqs.contains(root)) {
        continue;
      }
      items.add(
        _describe(
          row,
          names,
          customers,
          blocked: [
            for (final dependent in setAside)
              if (row.status == OutboxStatus.stuck &&
                  dependent.blockedBySeq == row.seq)
                _describe(dependent, names, customers),
          ],
        ),
      );
    }
    return items;
  }

  /// What the trader will recognise a queued change by.
  StuckItem _describe(
    OutboxRow row,
    Map<String, String> names,
    Map<String, String> customers, {
    List<StuckItem> blocked = const [],
  }) {
    final p = jsonDecode(row.payloadJson) as Map<String, dynamic>;
    final product = names[p['product_id']] ?? 'Unknown product';
    final (String title, int? amount, String? at) = switch (row.entity) {
      'sale' => (
        '$product × ${p['qty'] is num ? formatQty(p['qty'] as num) : p['qty']}',
        p['total'] as int?,
        p['sold_at'] as String?,
      ),
      'credit' => (
        'Credit: ${p['customer_name'] ?? p['product'] ?? 'customer'}',
        p['amount'] as int?,
        p['sold_at'] as String?,
      ),
      'credit_payment' => (
        p['deleted'] == true
            ? 'Payment deleted: ${customers[p['sale_id']] ?? 'customer'}'
            : 'Payment: ${customers[p['sale_id']] ?? 'customer'}',
        p['amount'] as int?,
        p['paid_at'] as String?,
      ),
      'expense' => (
        '${p['description'] ?? 'Expense'}',
        p['amount'] as int?,
        p['spent_on'] as String?,
      ),
      'product' => (
        '${p['name'] ?? names[row.entityId] ?? 'Product'}',
        null,
        null,
      ),
      'stock_adjustment' => ('Stock change: $product', null, null),
      'receipt' => (
        'Receipt ${p['receipt_no'] ?? ''}'.trim(),
        null,
        p['sold_at'] as String?,
      ),
      'business_profile' => ('Business details', null, null),
      'manager_settings' => ('Manager PIN', null, null),
      'activity' => (
        'History: ${p['title']}',
        p['amount'] as int?,
        p['created_at'] as String?,
      ),
      _ => (row.entity, null, null),
    };
    return StuckItem(
      seq: row.seq,
      entity: row.entity,
      title: title,
      amount: amount,
      at:
          (at == null ? null : DateTime.tryParse(at)?.toLocal()) ??
          row.createdAt,
      errorCode: row.lastErrorCode ?? '',
      blocked: blocked,
    );
  }

  @override
  Future<SyncResult> retryStuck({int? seq}) async {
    final release = _db.update(_db.outbox)
      ..where(
        (o) =>
            o.status.isNotValue(OutboxStatus.pending) &
            (seq == null
                ? const Constant(true)
                : o.seq.equals(seq) | o.blockedBySeq.equals(seq)),
      );
    await release.write(
      const OutboxCompanion(
        status: Value(OutboxStatus.pending),
        blockedBySeq: Value(null),
        attempts: Value(0),
        lastAttemptAt: Value(null),
      ),
    );
    _resetBackoff();
    await _refreshPending();
    return syncNow();
  }

  @override
  Future<void> refreshRestoreState({bool nothingToRestore = false}) async {
    // Unknown until the first answer, unless there is nothing to hear about.
    _behind = !nothingToRestore;
    _lastPullAt = null;
    final trader = await DriftStore.ownerOf(_db);
    if (trader == null) {
      // Signed out: there is no ledger to be waiting for.
      _restoreOwner = null;
      _restoring = false;
      _restoredRows = 0;
      _emit();
      return;
    }
    if (nothingToRestore) {
      await _markRestored(trader);
      await _markManagerChecked(trader);
    }
    _restoreOwner = trader;
    _restoring = !await _hasRestored(trader);
    _restoredRows = 0;
    _emit();
  }

  static String _restoreKey(String trader) =>
      '${DriftStore.restoreKeyPrefix}$trader';

  Future<bool> _hasRestored(String trader) async {
    final row = await (_db.select(
      _db.meta,
    )..where((m) => m.key.equals(_restoreKey(trader)))).getSingleOrNull();
    return row != null;
  }

  Future<void> _markRestored(String trader) async {
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      await _db
          .into(_db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(key: _restoreKey(trader), value: 'yes'),
          );
    });
  }

  Expression<bool> _isQueuedPin($OutboxTable o) =>
      o.entity.equals('manager_settings');

  /// The server's PIN row, or null when it has none.
  Future<Map<String, dynamic>?> _fetchServerPin(
    String trader, {
    Duration limit = _pinLimit,
  }) async {
    final page = await _backend
        .fetchSince('manager_settings', null, trader: trader)
        .timeout(limit);
    return page.rows.lastOrNull;
  }

  /// Makes the server's PIN [row] this phone's.
  Future<void> _keepServerPin(String trader, Map<String, dynamic>? row) async {
    if (row == null) return;
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      await DriftStore(_db).saveManagerPinHash(row['pin_hash'] as String?);
    });
  }

  /// Settles PIN changes queued by a version that made them offline.
  ///
  /// They were made without knowing what the server had, so they must not
  /// replace a PIN that is there: one could be staff undoing the manager's.
  /// With none there, the last one queued goes up: dropping it would leave the
  /// shop open while the manager thinks it is locked.
  Future<void> _settleQueuedPin(
    String trader, {
    Duration limit = _pinLimit,
  }) async {
    final last =
        await (_db.select(_db.outbox)
              ..where(_isQueuedPin)
              ..orderBy([(o) => OrderingTerm.desc(o.seq)])
              ..limit(1))
            .getSingleOrNull();
    final payload = last == null
        ? const <String, dynamic>{}
        : jsonDecode(last.payloadJson) as Map<String, dynamic>;
    var row = await _fetchServerPin(trader, limit: limit);
    if (row?['pin_hash'] == null && payload['pin_hash'] != null) {
      // The queued PIN stays in force here until the server has one. Taking
      // "none" first would leave the phone open if the line dropped now.
      try {
        await _writeServerPin(
          trader,
          over: row,
          payload: payload,
          limit: limit,
        );
        row = await _fetchServerPin(trader, limit: limit);
      } on WriteRefused {
        // Another phone may have set one in between, and then that one wins.
        row = await _fetchServerPin(trader, limit: limit);
        if (row?['pin_hash'] == null) rethrow;
      }
    }
    await _keepServerPin(trader, row);
  }

  /// Sends a PIN row in place of the server's row [over], or its first one.
  Future<void> _writeServerPin(
    String trader, {
    required Map<String, dynamic>? over,
    required Map<String, dynamic> payload,
    Duration limit = _pinLimit,
  }) => _backend
      .apply('manager_settings', over == null ? 'create' : 'replace', {
        ...payload,
        if (over != null) 'replaces': over[SupabaseSyncBackend.watermarkColumn],
      }, trader: trader)
      .timeout(limit);

  Future<String> _requireTrader() async =>
      await DriftStore.ownerOf(_db) ??
      (throw StateError('No trader bound to this device'));

  @override
  Future<void> checkManagerPin() async {
    final trader = await _requireTrader();
    await _settleQueuedPin(trader);
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      await (_db.delete(_db.outbox)..where(_isQueuedPin)).go();
    });
    await _markManagerChecked(trader);
  }

  @override
  Future<void> replaceManagerPin({
    required String? from,
    required String? to,
  }) async {
    final trader = await _requireTrader();
    final now = await _fetchServerPin(trader);
    await _keepServerPin(trader, now);
    if (now != null && now['pin_hash'] != from) throw ManagerPinChanged();
    try {
      await _writeServerPin(
        trader,
        over: now,
        payload: {
          'id': trader,
          'pin_hash': to,
          'updated_at': wireTime(DateTime.now()),
        },
      );
    } on WriteRefused {
      // Somebody else got there first; what they left is read just below.
    }
    final after = await _fetchServerPin(trader);
    await _keepServerPin(trader, after);
    if (after?['pin_hash'] != to) throw ManagerPinChanged();
  }

  /// Lets [DriftStore.managerPinKnown] believe an absent PIN from here on.
  Future<void> _markManagerChecked(String trader) async {
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      await _db
          .into(_db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(
              key: DriftStore.managerCheckedKey(trader),
              value: 'yes',
            ),
          );
    });
  }

  /// A restore that keeps failing is the pull gap showing itself: the trader
  /// sits on "Restoring your data" and the backoff keeps the reason quiet.
  ///
  /// Reported after a few attempts rather than the first, because one failure
  /// is usually a signal that came and went at the market, and once per
  /// episode rather than per retry, because a phone that cannot reach the
  /// server would otherwise report forever.
  static const _stuckRestoreAfter = 3;

  void _noteFailedRestoreAttempt() {
    _failedRestoreAttempts++;
    if (_failedRestoreAttempts < _stuckRestoreAfter || _stuckRestoreReported) {
      return;
    }
    _stuckRestoreReported = true;
    unawaited(
      _reporter.reportIssue(
        'restore_stuck',
        tags: {
          'attempts': '$_failedRestoreAttempts',
          'rows_so_far': '$_restoredRows',
        },
      ),
    );
  }

  /// Guards a write against the phone having changed hands. Call it inside
  /// the transaction that does the writing, so the check and the write commit
  /// together — checking outside leaves the gap the race needs.
  Future<void> _assertStillOwnedBy(String trader) async {
    if (await DriftStore.ownerOf(_db) != trader) throw TraderChanged();
  }

  /// Brings down everything changed since this device last looked.
  ///
  /// A fresh install has no cursor, so it starts at the beginning and pages
  /// through the trader's whole history — the case where signing in on a new
  /// phone showed an empty ledger even though the data was on the server.
  Future<int> _pull(String trader) async {
    var total = 0;

    try {
      for (final entity in _pullOrder) {
        var cursor = PullCursor.decode(
          await _readCursor(entity, trader),
        )?.rewound(_pullOverlap);

        while (true) {
          final page = await _backend
              .fetchSince(entity, cursor, trader: trader, limit: _pullPageSize)
              .timeout(_answerLimit);
          if (page.isEmpty) break;

          await _ingest.apply(entity, page.rows, trader: trader);
          total += page.rows.length;
          if (_restoring && _restoreOwner == trader) {
            // Published per page rather than at the end, so a trader watching
            // a year of history come down sees the count climb instead of a
            // still screen they cannot tell from a stuck one.
            _restoredRows = total;
            _emit();
          }

          // Record where the page ended before fetching the next one, so an
          // interrupted first sync resumes instead of starting over.
          final reached = _watermarkOf(entity, page.rows.last);
          if (reached != null) await _writeCursor(entity, reached, trader);

          if (page.cursor == null) break;
          cursor = page.cursor;
        }
        // Asked and answered, even if the answer was that there is no PIN.
        if (entity == 'manager_settings') await _markManagerChecked(trader);
      }
      if (total > 0) {
        await _db.transaction(() async {
          await _assertStillOwnedBy(trader);
          await DriftStore(_db).settleCredits();
        });
      }
      // Only once every entity is through. A pull that dies half way has
      // brought down products but not the sales against them, and calling that
      // restored would swap "your data is coming" for "you have no sales" on a
      // ledger that has them — so the marker waits, and the retry finishes the
      // job.
      await _markRestored(trader);
      _failedRestoreAttempts = 0;
      _stuckRestoreReported = false;
      // Only if the screens are still showing this trader's restore. The
      // durable marker is keyed by trader and so is safe to write regardless;
      // the published flag is a single field, and clearing it for a ledger
      // nobody is looking at any more would hand the incoming trader the
      // ordinary empty state over data that has not arrived.
      if (_restoreOwner == trader) _restoring = false;
    } finally {
      // Settled even when the pull died part-way, and settled from the events
      // rather than from a list of what this run happened to touch. Cursors
      // advance durably per page, so a pull that fails after ingesting a
      // product has already recorded that it holds it — and the two-minute
      // rewind will not reach back far enough to fetch it again. Anything
      // left reading the placeholder zero would stay there.
      await _ingest.settleStock();
    }
    return total;
  }

  PullCursor? _watermarkOf(String entity, Map<String, dynamic> row) {
    final at = row[SupabaseSyncBackend.watermarkColumn];
    if (at is! String) return null;
    final pk = entity == 'credit' ? 'sale_id' : 'id';
    final id = row[pk];
    if (id is! String) return null;
    return PullCursor(DateTime.parse(at), id);
  }

  /// Cursors are keyed by trader as well as entity.
  ///
  /// A cursor is a claim about one ledger — "this device holds everything up
  /// to here" — so it is meaningless applied to another. Naming the trader in
  /// the key means a straggling write from the outgoing trader's pull lands
  /// somewhere the incoming trader will never read, instead of quietly
  /// becoming their starting position and skipping their history.
  static String _cursorKey(String entity, String trader) =>
      '${DriftStore.cursorKeyPrefix}$trader:$entity';

  Future<String?> _readCursor(String entity, String trader) async {
    final row =
        await (_db.select(_db.meta)
              ..where((m) => m.key.equals(_cursorKey(entity, trader))))
            .getSingleOrNull();
    return row?.value;
  }

  Future<void> _writeCursor(
    String entity,
    PullCursor cursor,
    String trader,
  ) async {
    await _db.transaction(() async {
      await _assertStillOwnedBy(trader);
      await _db
          .into(_db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(
              key: _cursorKey(entity, trader),
              value: cursor.encode(),
            ),
          );
    });
  }

  /// Marks the business row synced, unless more of its changes are still in
  /// the outbox — pending, stuck or blocked.
  ///
  /// The flag is what the pull checks before overwriting a row. Set while a
  /// newer edit is still queued (say, set aside after the server refused it),
  /// it would let the pull replace that edit with the server's older copy.
  Future<void> _markSynced(String entity, String entityId) async {
    final stillQueued =
        await (_db.select(_db.outbox)
              ..where(
                (o) => o.entity.equals(entity) & o.entityId.equals(entityId),
              )
              ..limit(1))
            .getSingleOrNull();
    if (stillQueued != null) return;
    switch (entity) {
      case 'product':
        await (_db.update(_db.products)..where((p) => p.id.equals(entityId)))
            .write(const ProductsCompanion(synced: Value(true)));
      case 'sale':
        await (_db.update(_db.sales)..where((s) => s.id.equals(entityId)))
            .write(const SalesCompanion(synced: Value(true)));
      case 'expense':
        await (_db.update(_db.expenses)..where((e) => e.id.equals(entityId)))
            .write(const ExpensesCompanion(synced: Value(true)));
      case 'credit':
        await (_db.update(_db.credits)..where((c) => c.saleId.equals(entityId)))
            .write(const CreditsCompanion(synced: Value(true)));
      case 'credit_payment':
        await (_db.update(_db.creditPayments)
              ..where((p) => p.id.equals(entityId)))
            .write(const CreditPaymentsCompanion(synced: Value(true)));
      case 'stock_adjustment':
        await (_db.update(_db.stockAdjustments)
              ..where((a) => a.id.equals(entityId)))
            .write(const StockAdjustmentsCompanion(synced: Value(true)));
      case 'receipt':
        await (_db.update(_db.receipts)..where((r) => r.id.equals(entityId)))
            .write(const ReceiptsCompanion(synced: Value(true)));
      case 'business_profile':
        await (_db.update(_db.businessProfiles)
              ..where((b) => b.id.equals(entityId)))
            .write(const BusinessProfilesCompanion(synced: Value(true)));
      case 'manager_settings':
        await (_db.update(_db.managerSettings)
              ..where((s) => s.id.equals(entityId)))
            .write(const ManagerSettingsCompanion(synced: Value(true)));
      case 'activity':
        await (_db.update(_db.activityLog)..where((a) => a.id.equals(entityId)))
            .write(const ActivityLogCompanion(synced: Value(true)));
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _debounceTimer?.cancel();
    _connectivitySub.cancel();
    _outboxSub.cancel();
    _states.close();
  }
}

/// Always-online, nothing-pending engine for the web preview and for
/// widget tests that don't exercise sync.
class NoopSyncEngine implements SyncEngine {
  NoopSyncEngine({DateTime? lastSyncAt}) : _lastSyncAt = lastSyncAt;

  final DateTime? _lastSyncAt;

  @override
  SyncState get state => SyncState(
    online: true,
    pendingSales: 0,
    pendingTotal: 0,
    lastSyncAt: _lastSyncAt,
  );

  @override
  Stream<SyncState> watchState() =>
      MultiListenStream(() => Stream.value(state));

  @override
  Future<SyncResult> syncNow() async => const SyncResult(pushedSales: 0);

  @override
  Future<void> catchUp() async {}

  @override
  Future<void> refreshRestoreState({bool nothingToRestore = false}) async {}

  @override
  Future<SyncResult> retryStuck({int? seq}) async =>
      const SyncResult(pushedSales: 0);

  @override
  Stream<List<StuckItem>> watchStuck() => Stream.value(const []);

  @override
  Future<void> checkManagerPin() async {}

  @override
  Future<void> replaceManagerPin({
    required String? from,
    required String? to,
  }) async {}

  @override
  void dispose() {}
}

/// One failed push, kept with what is needed to record and report it.
class _Failure {
  _Failure(this.row, this.error, this.stackTrace, this.sorted);

  final OutboxRow row;
  final Object error;
  final StackTrace stackTrace;
  final SyncErrorClass sorted;
}

/// What a push run decided about one row.
class _Decision {
  _Decision.stuck(_Failure this.failure) : stuck = true, blockedBySeq = null;

  _Decision.blocked(int this.blockedBySeq) : stuck = false, failure = null;

  /// An unknown failure below the attempt limit: counted, left pending.
  _Decision.deferred(_Failure this.failure)
    : stuck = false,
      blockedBySeq = null;

  final bool stuck;
  final int? blockedBySeq;
  final _Failure? failure;
}

class _PushRun {
  final pushedSales = <String>{};
  int attempted = 0;
  int succeeded = 0;

  /// Permanent and unknown failures, in order.
  final failures = <_Failure>[];

  /// Seq → decision. Written to the outbox at the end of the run.
  final decisions = <int, _Decision>{};

  /// The temporary failure that stopped the push.
  _Failure? stop;

  /// The failure that showed the problem is the server's, not the rows'.
  _Failure? serverWide;

  int get setAside => decisions.values.where((d) => !d.isDeferred).length;

  /// Something will need another attempt: the push stopped early, or a row
  /// is pending with an unknown failure.
  bool get leftToRetry =>
      stop != null ||
      serverWide != null ||
      decisions.values.any((d) => d.isDeferred);
}

extension on _Decision {
  bool get isDeferred => !stuck && blockedBySeq == null;
}
