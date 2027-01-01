import 'dart:async';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../utils/qty.dart';
import '../utils/streams.dart';
import 'baskets.dart';
import 'data_store.dart';
import 'models.dart';
import '../receipts/receipt_builder.dart';
import '../receipts/receipt_number.dart';
import '../utils/dates.dart';

typedef _Adjustment = ({
  String id,
  String productId,
  double delta,
  String reason,
  DateTime at,
});

/// In-memory [DataStore] used on the web (where SQLite isn't bundled) and
/// as a fixture-friendly double in widget tests. Behavior matches
/// [DriftStore]; persistence and the sync outbox are Drift-only concerns.
class MemoryStore implements DataStore {
  MemoryStore({
    List<Product>? products,
    List<Sale>? sales,
    List<Expense>? expenses,
    List<Credit>? credits,
  }) : _products = List.of(products ?? const []),
       _sales = List.of(sales ?? const []),
       _expenses = List.of(expenses ?? const []),
       _credits = List.of(credits ?? const []);

  final List<Product> _products;
  final List<Sale> _sales;
  final List<Expense> _expenses;
  final List<Credit> _credits;

  /// Soft-deleted product ids: hidden from [watchProducts] but kept in
  /// [_products] so historical sales still resolve their names — matching
  /// DriftStore's soft-delete behavior.
  final _deletedIds = <String>{};

  final _changes = StreamController<void>.broadcast();

  String? _traderId;

  @override
  Future<void> bindToTrader(String traderId) async {
    if (_traderId == traderId) return;
    if (_traderId != null) {
      _products.clear();
      _sales.clear();
      _expenses.clear();
      _credits.clear();
      _payments.clear();
      _deletedIds.clear();
      _profile = null;
      _adjustments.clear();
      _money.clear();
      _saleChanges.clear();
      _deletedSales.clear();
      _deletedCredits.clear();
      _managerPinHash = null;
      _pinAttempts = PinAttempts.none;
    }
    _traderId = traderId;
    _notify();
  }

  /// There is no server to be behind.
  @override
  Future<List<UnsentRecords>> unsentOnPhone() async => const [];

  final _uuid = const Uuid();

  void _notify() => _changes.add(null);

  /// Sales resolve product names at read time (like DriftStore), so a
  /// product rename relabels history identically on device and web.
  Sale _withCurrentName(Sale sale) {
    final product = _products.where((p) => p.id == sale.productId).firstOrNull;
    if (product == null || product.name == sale.productName) return sale;
    return Sale(
      id: sale.id,
      productId: sale.productId,
      productName: product.name,
      qty: sale.qty,
      unitPrice: sale.unitPrice,
      unitCost: sale.unitCost,
      listPrice: sale.listPrice,
      total: sale.total,
      method: sale.method,
      fulfilment: sale.fulfilment,
      customerName: sale.customerName,
      location: sale.location,
      soldAt: sale.soldAt,
      receiptId: sale.receiptId,
      paidNow: sale.paidNow,
      paidNowMethod: sale.paidNowMethod,
      secondMethod: sale.secondMethod,
      secondAmount: sale.secondAmount,
    );
  }

  /// The sales as they are shown and added up.
  List<Sale> get _salesWithCurrentNames => keepPaidNow([
    for (final sale in _sales) _withCurrentName(sale),
  ], _deletedCreditSales);

  List<Sale> get _deletedCreditSales => [
    for (final sale in _deletedSales)
      if (sale.method == PaymentMethod.credit) sale,
  ];

  /// What customers owe, a basket being one debt. The rules are DriftStore's.
  List<Credit> _debts() => joinBaskets(
    _liveCredits(),
    sales: {for (final s in keepPaidNow(_sales, _deletedCreditSales)) s.id: s},
    deleted: [
      for (final sale in _deletedCreditSales)
        (
          sale: sale,
          payments:
              _deletedCredits[sale.id]
                  ?.copyWith(
                    amount: sale.total - sale.paidNow,
                    recorded: _paymentsOn(sale.id),
                  )
                  .payments ??
              _paymentsOn(sale.id),
        ),
    ],
  );

  /// Nothing ever arrives here from another phone.
  @override
  Stream<int> watchArriving() => _watch(() => 0);

  /// Emits the current value immediately, then again on every change.
  /// Multi-listen safe: each listener runs its own generator, so re-listening
  /// never throws "Stream has already been listened to".
  Stream<T> _watch<T>(T Function() compute) {
    Stream<T> snapshotThenUpdates() async* {
      yield compute();
      yield* _changes.stream.map((_) => compute());
    }

    return MultiListenStream(snapshotThenUpdates);
  }

  @override
  Stream<List<Product>> watchProducts() => _watch(
    () => [
      for (final p in _products)
        if (!_deletedIds.contains(p.id)) p,
    ],
  );

  @override
  Future<void> addProduct({
    required String name,
    required String unit,
    required int stock,
    required int buyPrice,
    required int sellPrice,
  }) async {
    final id = _uuid.v4();
    _adjustments.add((
      id: _uuid.v4(),
      productId: id,
      delta: stock.toDouble(),
      reason: 'opening',
      at: DateTime.now(),
    ));
    _products.add(
      Product(
        id: id,
        name: name,
        unit: unit,
        stock: stock.toDouble(),
        buyPrice: buyPrice,
        sellPrice: sellPrice,
        lowStockThreshold: Product.defaultLowStockAlert,
      ),
    );
    _notify();
  }

  @override
  Future<void> updateProduct({
    required String id,
    required String name,
    required String unit,
    required int? buyPrice,
    required int? sellPrice,
    required int lowStockThreshold,
  }) async {
    final index = _products.indexWhere((p) => p.id == id);
    if (index == -1) return; // unknown id: no-op, like DriftStore's UPDATE
    final current = _products[index];
    _products[index] = Product(
      id: id,
      name: name,
      unit: unit,
      stock: current.stock,
      buyPrice: buyPrice ?? current.buyPrice,
      sellPrice: sellPrice ?? current.sellPrice,
      lowStockThreshold: lowStockThreshold,
    );
    _notify();
  }

  @override
  Future<void> deleteProduct(String id) async {
    _deletedIds.add(id);
    _notify();
  }

  @override
  Future<double> addStock(String productId, int quantity) async {
    if (quantity < 1) {
      throw ArgumentError.value(quantity, 'quantity', 'must be 1 or more');
    }
    final index = _products.indexWhere((p) => p.id == productId);
    if (index == -1 || _deletedIds.contains(productId)) {
      throw StateError('No product $productId to add stock to');
    }
    final p = _products[index];
    _adjustments.add((
      id: _uuid.v4(),
      productId: productId,
      delta: quantity.toDouble(),
      reason: 'restock',
      at: DateTime.now(),
    ));
    _products[index] = Product(
      id: p.id,
      name: p.name,
      unit: p.unit,
      stock: p.stock + quantity,
      buyPrice: p.buyPrice,
      sellPrice: p.sellPrice,
      lowStockThreshold: p.lowStockThreshold,
    );
    _notify();
    return _products[index].stock;
  }

  SalesStats _statsSince(DateTime since) {
    final sales = _sales.where((s) => !s.soldAt.isBefore(since));
    return SalesStats(
      total: sales.fold(0, (sum, s) => sum + s.total),
      count: countOfSales(sales),
    );
  }

  @override
  Stream<SalesStats> watchTodayStats() =>
      _watch(() => _statsSince(startOfToday(DateTime.now())));

  @override
  Stream<SalesStats> watchWeekStats() => _watch(
    () => _statsSince(DateTime.now().subtract(const Duration(days: 7))),
  );

  /// Receipt id → number. The memory store has one phone, so
  /// its device code is fixed.
  final _receipts = <String, String>{};
  int _receiptSeq = 0;

  @override
  Future<String> recordSale({
    required String productId,
    required double qty,
    required PaymentMethod method,
    required Fulfilment fulfilment,
    int? unitPrice,
    int paidNow = 0,
    PaymentMethod paidNowMethod = PaymentMethod.cash,
    String? customerName,
    String? customerPhone,
    String? location,
  }) async {
    final index = _products.indexWhere((p) => p.id == productId);
    final product = _products[index];
    if (qty > product.stock) throw NotEnoughStock(product.stock);
    final now = DateTime.now();
    final price = unitPrice ?? product.sellPrice;
    final listPrice = price == product.sellPrice ? null : product.sellPrice;
    final total = (qty * price).round();
    final onCredit = method == PaymentMethod.credit;
    final owed = onCredit ? creditAmount(total: total, paidNow: paidNow) : 0;
    if (onCredit && paidNow > 0) checkPaidBy(paidNowMethod);
    final saleId = _uuid.v4();
    final receiptId = _uuid.v4();
    _receipts[receiptId] = formatReceiptNumber('MEM0', ++_receiptSeq);

    _sales.add(
      Sale(
        id: saleId,
        productId: productId,
        productName: product.name,
        qty: qty,
        unitPrice: price,
        unitCost: product.buyPrice,
        listPrice: listPrice,
        total: total,
        method: method,
        fulfilment: fulfilment,
        customerName: customerName,
        location: location,
        soldAt: now,
        receiptId: receiptId,
        paidNow: onCredit ? paidNow : 0,
        paidNowMethod: paidNowMethod,
      ),
    );
    _moveStock(productId, -qty);
    if (onCredit) {
      _credits.add(
        Credit(
          saleId: saleId,
          customerName: customerName ?? '',
          customerPhone: customerPhone,
          amount: owed,
          product: '${product.name} × ${formatQty(qty)}',
          status: CreditStatus.owed,
          soldAt: now,
        ),
      );
    }
    _notify();
    return receiptId;
  }

  /// Stock changes made here that are not sales, like DriftStore's events.
  final _adjustments = <_Adjustment>[];

  /// Sale id → when it was last edited or deleted.
  final _saleChanges = <String, DateTime>{};

  /// Deleted sales, out of [_sales] so no total counts them, kept for stock
  /// history.
  final _deletedSales = <Sale>[];

  /// Their credits by sale id: an old "Mark as Paid" is only on those.
  final _deletedCredits = <String, Credit>{};

  void _moveStock(String productId, double delta) {
    final index = _products.indexWhere((p) => p.id == productId);
    if (index == -1) return;
    final product = _products[index];
    _products[index] = Product(
      id: product.id,
      name: product.name,
      unit: product.unit,
      stock: roundQty(product.stock + delta).clamp(0, double.infinity),
      buyPrice: product.buyPrice,
      sellPrice: product.sellPrice,
      lowStockThreshold: product.lowStockThreshold,
    );
  }

  double _stockOf(String productId) =>
      _products.where((p) => p.id == productId).firstOrNull?.stock ?? 0;

  @override
  Future<void> reduceStock({
    required String productId,
    required double quantity,
    required StockReduction reason,
  }) async {
    if (quantity <= 0) {
      throw ArgumentError.value(quantity, 'quantity', 'must be above 0');
    }
    final stock = _stockOf(productId);
    if (quantity > stock) throw NotEnoughStock(stock);
    _adjustments.add((
      id: _uuid.v4(),
      productId: productId,
      delta: -quantity,
      reason: reason.name,
      at: DateTime.now(),
    ));
    _moveStock(productId, -quantity);
    _notify();
  }

  @override
  Future<Sale?> sale(String saleId) async =>
      _sales.where((s) => s.id == saleId).map(_withCurrentName).firstOrNull;

  @override
  Future<void> updateSale({
    required String saleId,
    required double qty,
    required int unitPrice,
    required PaymentMethod method,
    int? paidNow,
    PaymentMethod? paidNowMethod,
    String? customerName,
    String? customerPhone,
  }) async {
    final before = await sale(saleId);
    if (before == null) throw StateError('No sale $saleId to edit');
    final available = roundQty(_stockOf(before.productId) + before.qty);
    if (qty > before.qty && qty > available) throw NotEnoughStock(available);

    final total = (qty * unitPrice).round();
    final customer = customerName ?? before.customerName;
    final onCredit = method == PaymentMethod.credit;
    final upFront = onCredit ? paidNow ?? before.paidNow : 0;
    final upFrontBy = paidNowMethod ?? before.paidNowMethod;
    checkPaidBy(upFrontBy);
    if (onCredit) {
      final amount = creditAmount(total: total, paidNow: upFront);
      final stored = _credits.where((c) => c.saleId == saleId).firstOrNull;
      if (stored != null) {
        final credit = stored.copyWith(
          amount: before.method == PaymentMethod.credit
              ? before.total - before.paidNow
              : null,
          recorded: _paymentsOn(saleId),
        );
        checkCreditCut(
          before,
          amount: amount,
          paidNow: upFront,
          paid: credit.paid,
        );
        if (amount != credit.amount) _writeDownMark(credit);
      }
    }
    _sales[_sales.indexWhere((s) => s.id == saleId)] = Sale(
      id: before.id,
      productId: before.productId,
      productName: before.productName,
      qty: qty,
      unitPrice: unitPrice,
      unitCost: before.unitCost,
      listPrice: unitPrice == before.normalPrice ? null : before.normalPrice,
      total: total,
      method: method,
      fulfilment: before.fulfilment,
      customerName: customer,
      location: before.location,
      soldAt: before.soldAt,
      receiptId: before.receiptId,
      paidNow: upFront,
      paidNowMethod: upFront > 0 ? upFrontBy : PaymentMethod.cash,
      secondMethod: before.secondMethod,
      secondAmount: before.secondAmount,
    );
    _saleChanges[saleId] = DateTime.now();
    _moveStock(before.productId, before.qty - qty);

    if (onCredit) {
      final old = _credits.where((c) => c.saleId == saleId).firstOrNull;
      final phone = customerPhone ?? old?.customerPhone;
      _credits
        ..removeWhere((c) => c.saleId == saleId)
        ..add(
          Credit(
            saleId: saleId,
            customerName: customer ?? '',
            customerPhone: phone == null || phone.isEmpty ? null : phone,
            amount: total - upFront,
            product: '${before.productName} × ${formatQty(qty)}',
            status: old?.status ?? CreditStatus.owed,
            soldAt: before.soldAt,
            paidAt: old?.paidAt,
          ),
        );
    }
    _notify();
  }

  @override
  Future<void> deleteSale(String saleId) async {
    final index = _sales.indexWhere((s) => s.id == saleId);
    if (index == -1) return;
    final sale = _sales.removeAt(index);
    _deletedSales.add(sale);
    _saleChanges[saleId] = DateTime.now();
    final credit = _credits.where((c) => c.saleId == saleId).firstOrNull;
    if (credit != null) _deletedCredits[saleId] = credit;
    _credits.remove(credit);
    _moveStock(sale.productId, sale.qty);
    _notify();
  }

  @override
  Stream<List<StockEvent>> watchStockHistory({
    String? productId,
    required int limit,
  }) => _watch(() => latestEvents(_stockEvents(productId), limit));

  List<StockEvent> _stockEvents(String? productId) {
    final products = {for (final p in _products) p.id: p};
    bool wanted(String id) => productId == null || id == productId;
    List<StockEvent> eventsOf(Sale sale, {required bool deleted}) =>
        stockEventsOfSale(
          _withCurrentName(sale),
          unit: products[sale.productId]?.unit ?? '',
          changedAt: _saleChanges[sale.id],
          deleted: deleted,
        );
    return [
      for (final a in _adjustments)
        if (wanted(a.productId)) _adjustmentEvent(a),
      for (final sale in _sales)
        if (wanted(sale.productId)) ...eventsOf(sale, deleted: false),
      for (final sale in _deletedSales)
        if (wanted(sale.productId)) ...eventsOf(sale, deleted: true),
    ];
  }

  StockEvent _adjustmentEvent(_Adjustment a) {
    final product = _products.where((p) => p.id == a.productId).firstOrNull;
    return stockEventOfAdjustment(
      id: a.id,
      productId: a.productId,
      productName: product?.name ?? 'Unknown product',
      unit: product?.unit ?? '',
      delta: a.delta,
      reason: a.reason,
      at: a.at,
    );
  }

  final _money = <MoneyEvent>[];
  String _phoneName = 'Phone MEM0';

  void _logMoney(MoneyEventKind kind, int amount, String title, DateTime at) =>
      _money.add(
        MoneyEvent(
          id: _uuid.v4(),
          kind: kind,
          amount: amount,
          title: title,
          phone: _phoneName,
          at: at,
        ),
      );

  @override
  Stream<List<MoneyEvent>> watchMoneyHistory({required int limit}) =>
      _watch(() => latestEvents(_money, limit));

  @override
  Stream<List<HistoryEvent>> watchHistory({required int limit}) => _watch(
    () => latestEvents<HistoryEvent>([..._stockEvents(null), ..._money], limit),
  );

  @override
  Future<String> phoneName() async => _phoneName;

  @override
  Future<void> savePhoneName(String name) async => _phoneName = name;

  String? _managerPinHash;
  PinAttempts _pinAttempts = PinAttempts.none;

  @override
  Stream<String?> watchManagerPinHash() => _watch(() => _managerPinHash);

  @override
  Future<void> saveManagerPinHash(String? hash) async {
    _managerPinHash = hash;
    _notify();
  }

  /// Nothing to ask: this store has no server behind it.
  @override
  Future<bool> managerPinKnown() async => true;

  @override
  Future<PinAttempts> pinAttempts() async => _pinAttempts;

  @override
  Future<void> savePinAttempts(PinAttempts attempts) async =>
      _pinAttempts = attempts;

  @override
  Future<Receipt?> receipt(String receiptId) async {
    final number = _receipts[receiptId];
    final sales = [
      for (final sale in _salesWithCurrentNames)
        if (sale.receiptId == receiptId) sale,
    ];
    if (number == null || sales.isEmpty) return null;
    return receiptFromSales(
      id: receiptId,
      number: number,
      sales: sales,
      paidLater: _debts()
          .where((c) => sales.any((s) => s.id == c.saleId))
          .fold(0, (sum, c) => sum + c.paid),
    );
  }

  @override
  Future<Receipt?> receiptForSale(String saleId) async {
    final sale = _salesWithCurrentNames
        .where((s) => s.id == saleId)
        .firstOrNull;
    if (sale == null) return null;
    final receiptId = sale.receiptId;
    if (receiptId != null) return receipt(receiptId);
    return legacyReceipt(sale, paidLater: _paidLater(saleId));
  }

  int _paidLater(String saleId) => _liveCredit(saleId)?.paid ?? 0;

  BusinessProfile? _profile;

  @override
  Stream<BusinessProfile?> watchBusinessProfile() => _watch(() => _profile);

  @override
  Future<void> saveBusinessProfile({
    required String name,
    String? phone,
    Uint8List? logo,
  }) async {
    _profile = BusinessProfile(name: name, phone: phone, logo: logo);
    _notify();
  }

  @override
  Stream<List<Expense>> watchExpenses() => _watch(() {
    final sorted = List.of(_expenses)
      ..sort((a, b) => b.spentOn.compareTo(a.spentOn));
    return sorted;
  });

  @override
  Future<void> addExpense({
    required String description,
    required int amount,
    required ExpenseCategory category,
    required DateTime spentOn,
  }) async {
    final expense = Expense(
      id: _uuid.v4(),
      description: description,
      amount: amount,
      category: category,
      spentOn: spentOn,
    );
    _expenses.add(expense);
    final now = DateTime.now();
    _logMoney(
      MoneyEventKind.expenseAdded,
      amount,
      expenseLogTitle(expense, now),
      now,
    );
    _notify();
  }

  @override
  Future<void> deleteExpense(String id) async {
    final index = _expenses.indexWhere((e) => e.id == id);
    if (index == -1) return;
    final expense = _expenses.removeAt(index);
    final now = DateTime.now();
    _logMoney(
      MoneyEventKind.expenseDeleted,
      expense.amount,
      expenseLogTitle(expense, now),
      now,
    );
    _notify();
  }

  final _payments = <CreditPayment>[];

  List<CreditPayment> _paymentsOn(String saleId) =>
      _payments.where((p) => p.saleId == saleId).toList()
        ..sort(comparePayments);

  /// Every live credit, newest sale first. The rules are DriftStore's.
  List<Credit> _liveCredits() {
    final sales = {for (final s in _sales) s.id: s};
    return [
      for (final credit in _credits)
        if (sales[credit.saleId]?.method case null || PaymentMethod.credit)
          credit.copyWith(
            amount: switch (sales[credit.saleId]) {
              null => null,
              final sale => sale.total - sale.paidNow,
            },
            paidNow: sales[credit.saleId]?.paidNow,
            paidNowMethod: sales[credit.saleId]?.paidNowMethod,
            recorded: _paymentsOn(credit.saleId),
          ),
    ]..sort((a, b) => b.soldAt.compareTo(a.soldAt));
  }

  Credit? _liveCredit(String saleId) =>
      _liveCredits().where((c) => c.saleId == saleId).firstOrNull;

  Credit _creditOf(String saleId) =>
      _liveCredit(saleId) ?? (throw StateError('No credit $saleId'));

  @override
  Stream<List<Credit>> watchCredits() => _watch(_debts);

  @override
  Stream<List<Credit>> watchOwedCredits() =>
      _watch(() => _debts().where((c) => !c.isPaid).toList());

  @override
  Future<void> recordPayment(
    List<String> saleIds,
    int amount, {
    PaymentMethod method = PaymentMethod.cash,
  }) async {
    checkPaidBy(method);
    final debts = debtsOn(_debts(), saleIds.toSet());
    checkPayment(amount, debts.fold(0, (sum, c) => sum + c.balance));
    final now = DateTime.now();
    for (final (debt, lines) in spreadOverProducts(
      debts,
      _liveCredits(),
      amount,
    )) {
      var received = 0;
      for (final (credit, share) in lines) {
        _payments.add(
          CreditPayment(
            id: _uuid.v4(),
            saleId: credit.saleId,
            amount: share,
            method: method,
            phone: _phoneName,
            paidAt: now,
          ),
        );
        received += share;
      }
      _logMoney(MoneyEventKind.creditPaid, received, debt.customerName, now);
    }
    _notify();
  }

  /// Turns a "Mark as Paid" that came with the starting data into a payment of
  /// its own. The rule is DriftStore's.
  void _writeDownMark(Credit credit) {
    if (!credit.markedPaid) return;
    final mark = credit.payments.where((p) => p.markedPaid).firstOrNull;
    if (mark != null) {
      _payments.add(
        CreditPayment(
          id: mark.id,
          saleId: mark.saleId,
          amount: mark.amount,
          method: mark.method,
          phone: mark.phone,
          paidAt: mark.paidAt,
        ),
      );
    }
    _credits[_credits.indexWhere((c) => c.saleId == credit.saleId)] = Credit(
      saleId: credit.saleId,
      customerName: credit.customerName,
      customerPhone: credit.customerPhone,
      amount: credit.amount,
      product: credit.product,
      status: CreditStatus.owed,
      soldAt: credit.soldAt,
    );
  }

  @override
  Future<void> editPayment(
    CreditPayment payment,
    int amount, {
    PaymentMethod? method,
  }) async {
    final credit = _creditOf(payment.saleId);
    final current = credit.payments
        .where((p) => p.id == payment.id)
        .firstOrNull;
    if (current == null) throw StateError('No payment ${payment.id}');
    // What was left as it was shown keeps any correction that came since.
    final to = amount == payment.amount ? current.amount : amount;
    final by = method == null || method == payment.method
        ? current.method
        : method;
    // A method can be corrected on a credit two phones overpaid, too.
    if (to != current.amount) {
      checkPayment(to, mostForPayment(credit, current));
    }
    checkPaidBy(by);
    if (to == current.amount && by == current.method) return;
    _writeDownMark(credit);
    _payments[_payments.indexWhere((p) => p.id == current.id)] = CreditPayment(
      id: current.id,
      saleId: current.saleId,
      amount: to,
      method: by,
      phone: current.phone,
      paidAt: current.paidAt,
    );
    _logMoney(
      MoneyEventKind.paymentEdited,
      to,
      paymentEditTitle(credit, current, by),
      DateTime.now(),
    );
    _notify();
  }

  @override
  Future<void> deletePayment(CreditPayment payment) async {
    final credit = _liveCredit(payment.saleId);
    final current = credit?.payments
        .where((p) => p.id == payment.id)
        .firstOrNull;
    if (credit == null || current == null) return;
    _writeDownMark(credit);
    _payments.removeWhere((p) => p.id == current.id);
    _logMoney(
      MoneyEventKind.paymentDeleted,
      current.amount,
      credit.customerName,
      DateTime.now(),
    );
    _notify();
  }

  @override
  Stream<TodayHistory> watchTodayHistory() => _watch(
    () => buildTodayHistory(
      sales: _salesWithCurrentNames,
      credits: _debts(),
      now: DateTime.now(),
    ),
  );

  @override
  Stream<DayHistory> watchDay(DateTime day) => _watch(
    () => buildDayHistory(
      day: day,
      sales: _salesWithCurrentNames,
      expenses: _expenses,
      credits: _debts(),
    ),
  );

  @override
  Future<DayReport> dayReport(DateTime day) async => buildDayReport(
    day: day,
    now: DateTime.now(),
    business: _profile,
    backedUp: true,
    sales: _salesWithCurrentNames,
    expenses: _expenses,
    credits: _debts(),
    stockChanges: [for (final a in _adjustments) _adjustmentEvent(a)],
    deletedSales: [
      for (final sale in _deletedSales)
        (sale: _withCurrentName(sale), deletedAt: _saleChanges[sale.id]),
    ],
  );

  @override
  Stream<Map<DateTime, DayTotals>> watchDayTotals() => _watch(
    () => buildDayTotals(
      sales: _sales.map(
        (s) => (
          key: saleKey(saleId: s.id, receiptId: s.receiptId),
          soldAt: s.soldAt,
          total: s.total,
          profit: s.profit,
        ),
      ),
      credits: _debts(),
    ),
  );

  @override
  Future<ExportBundle> exportBundle(ReportPeriod period) async =>
      buildExportBundle(
        period: period,
        sales: _salesWithCurrentNames,
        expenses: List.of(_expenses),
        credits: _debts(),
        now: DateTime.now(),
      );

  @override
  Stream<ReportData> watchReport(ReportPeriod period) => _watch(() {
    final since = periodStart(period, DateTime.now());
    final all = _salesWithCurrentNames;
    final sales = since == null
        ? all
        : all.where((s) => s.soldAt.isAfter(since)).toList();
    final expenses = since == null
        ? _expenses
        : _expenses.where((e) => e.spentOn.isAfter(since)).toList();
    return buildReport(
      sales: sales,
      expenses: expenses,
      credits: _debts(),
      since: since,
    );
  });
}
