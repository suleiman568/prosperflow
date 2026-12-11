import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/startup.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/widgets/sync_widgets.dart';

import 'helpers.dart';

/// The web preview has no backend, so nothing it records is ever backed up.
/// Its status row used to say "Backed up just now" all the same, which made
/// the preview useless for checking sync wording and told whoever was looking
/// something untrue.
void main() {
  Future<SyncEngine> previewEngine() async {
    final startup = await connectBackend(
      db: null,
      store: MemoryStore(),
      reporter: const NoopErrorReporter(),
    );
    return (startup as StartupReady).sync;
  }

  test('the web preview engine marks its state as a preview', () async {
    final sync = await previewEngine();

    expect(sync.state.preview, isTrue);
    expect(sync.state.lastSyncAt, isNull);
    expect((await sync.watchState().first).preview, isTrue);
  });

  testWidgets('the web preview says it is not backed up', (tester) async {
    usePhoneSurface(tester);
    final sync = await previewEngine();

    await pumpWithStore(
      tester,
      Scaffold(body: SyncStatusRow(state: sync.state)),
      sync: sync,
    );
    await tester.pumpAndSettle();

    expect(find.text('Preview — not backed up'), findsOneWidget);
    expect(find.textContaining('Backed up'), findsNothing);
  });

  testWidgets('tapping sync in the preview does not claim a backup', (
    tester,
  ) async {
    usePhoneSurface(tester);
    final sync = await previewEngine();

    await pumpWithStore(
      tester,
      Scaffold(body: SyncStatusRow(state: sync.state)),
      sync: sync,
    );
    await tester.tap(find.byType(SyncStatusRow));
    await tester.pump();

    expect(find.text('Preview — nothing is backed up'), findsOneWidget);
    expect(find.textContaining('Everything is backed up'), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('a non-preview engine still shows its last backup', (
    tester,
  ) async {
    usePhoneSurface(tester);
    final sync = NoopSyncEngine(lastSyncAt: DateTime.now());

    await pumpWithStore(
      tester,
      Scaffold(body: SyncStatusRow(state: sync.state)),
      sync: sync,
    );
    await tester.pumpAndSettle();

    expect(sync.state.preview, isFalse);
    expect(find.textContaining('Backed up'), findsOneWidget);
    expect(find.textContaining('Preview'), findsNothing);
  });
}
