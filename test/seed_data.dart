import 'package:drift/drift.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/models.dart';

/// Deterministic, valid UUID-format id for seed rows — the server's uuid
/// columns reject arbitrary strings, so seed ids must parse as UUIDs.
String _seedUuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

/// Test fixture: the demo dataset the app used to seed on first launch.
/// Production no longer seeds anything — fresh installs start empty — but
/// the Drift and sync tests still build their scenarios on this data.
/// Deterministic apart from being anchored to the current date.
class SeedData {
  SeedData._({
    required this.products,
    required this.sales,
    required this.credits,
    required this.expenses,
  });

  final List<Product> products;
  final List<Sale> sales;
  final List<Credit> credits;
  final List<Expense> expenses;

  factory SeedData.build(DateTime now) {
    const palm = Product(
      id: '00000000-0000-4000-8000-000000000001',
      name: 'Palm Oil (25L)',
      unit: 'bottles',
      stock: 42,
      buyPrice: 6800,
      sellPrice: 9200,
    );
    const veg = Product(
      id: '00000000-0000-4000-8000-000000000002',
      name: 'Vegetable Oil (20L)',
      unit: 'bottles',
      stock: 3,
      buyPrice: 5200,
      sellPrice: 7000,
    );
    const yam = Product(
      id: '00000000-0000-4000-8000-000000000003',
      name: 'Yam (per tuber)',
      unit: 'tubers',
      stock: 28,
      buyPrice: 1200,
      sellPrice: 2500,
    );
    const water = Product(
      id: '00000000-0000-4000-8000-000000000004',
      name: 'Bottled Water (500ml)',
      unit: 'packs',
      stock: 8,
      buyPrice: 800,
      sellPrice: 1200,
    );
    final products = [palm, veg, yam, water];

    // ~10 sales/day over the past week, rotating products and methods.
    const perDay = [12, 9, 11, 8, 10, 9, 8];
    const rotation = [palm, yam, water, palm, veg, yam, palm, water];
    const methods = [
      PaymentMethod.cash,
      PaymentMethod.transfer,
      PaymentMethod.cash,
      PaymentMethod.pos,
      PaymentMethod.cash,
      PaymentMethod.transfer,
    ];

    final sales = <Sale>[];
    var n = 0;
    for (var day = 0; day < perDay.length; day++) {
      for (var i = 0; i < perDay[day]; i++) {
        final product = rotation[n % rotation.length];
        final qty = n % 3 + 1;
        final soldAt = DateTime(now.year, now.month, now.day)
            .subtract(Duration(days: day))
            .add(Duration(hours: 8 + (n * 37) % 10, minutes: (n * 17) % 60));
        sales.add(
          Sale(
            id: _seedUuid(1000 + n),
            productId: product.id,
            productName: product.name,
            qty: qty.toDouble(),
            unitPrice: product.sellPrice,
            unitCost: product.buyPrice,
            total: qty * product.sellPrice,
            method: methods[n % methods.length],
            fulfilment: n % 5 == 0 ? Fulfilment.delivery : Fulfilment.walkIn,
            location: n % 5 == 0 ? 'Lekki Phase 1' : null,
            soldAt: soldAt,
          ),
        );
        n++;
      }
    }

    // Three open credit sales (the design's demo customers).
    Sale creditSale(
      String id,
      Product product,
      int qty,
      String customer,
      int daysAgo,
      int hour,
    ) {
      final soldAt = DateTime(
        now.year,
        now.month,
        now.day,
      ).subtract(Duration(days: daysAgo)).add(Duration(hours: hour));
      return Sale(
        id: id,
        productId: product.id,
        productName: product.name,
        qty: qty.toDouble(),
        unitPrice: product.sellPrice,
        unitCost: product.buyPrice,
        total: qty * product.sellPrice,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        customerName: customer,
        soldAt: soldAt,
      );
    }

    final creditSales = [
      creditSale(_seedUuid(2001), palm, 2, 'Chioma Ojo', 3, 11), // ₦18,400
      creditSale(_seedUuid(2002), yam, 12, 'Abike Adeyemi', 5, 14), // ₦30,000
      creditSale(_seedUuid(2003), veg, 3, 'Okoro Emeka', 6, 10), // ₦21,000
    ];
    sales.addAll(creditSales);

    final credits = [
      for (final sale in creditSales)
        Credit(
          saleId: sale.id,
          customerName: sale.customerName!,
          amount: sale.total,
          product: '${sale.productName} × ${sale.qty}',
          status: CreditStatus.owed,
          soldAt: sale.soldAt,
        ),
    ];

    Expense expense(
      String id,
      String description,
      int amount,
      ExpenseCategory category,
      int daysAgo,
    ) => Expense(
      id: id,
      description: description,
      amount: amount,
      category: category,
      spentOn: DateTime(
        now.year,
        now.month,
        now.day,
      ).subtract(Duration(days: daysAgo)),
    );

    final expenses = [
      expense(
        _seedUuid(3001),
        'Delivery Cost',
        8500,
        ExpenseCategory.delivery,
        2,
      ),
      expense(
        _seedUuid(3002),
        'Stock Purchase',
        18000,
        ExpenseCategory.stock,
        3,
      ),
      expense(_seedUuid(3003), 'Stall Rent', 10000, ExpenseCategory.rent, 4),
      expense(
        _seedUuid(3004),
        'Fuel/Transport',
        5800,
        ExpenseCategory.transport,
        5,
      ),
      // Older history so Month/All reports differ from Week.
      expense(
        _seedUuid(3005),
        'Stock Purchase',
        22000,
        ExpenseCategory.stock,
        15,
      ),
      expense(_seedUuid(3006), 'Stall Rent', 10000, ExpenseCategory.rent, 25),
      expense(
        _seedUuid(3007),
        'Delivery Cost',
        6400,
        ExpenseCategory.delivery,
        40,
      ),
    ];

    return SeedData._(
      products: products,
      sales: sales,
      credits: credits,
      expenses: expenses,
    );
  }
}

/// Inserts [SeedData] straight into [db] the way the old first-launch seed
/// did: rows marked synced, nothing written to the outbox.
Future<void> seedDatabase(AppDatabase db) async {
  final seed = SeedData.build(DateTime.now());
  final now = DateTime.now();
  await db.batch((batch) {
    batch.insertAll(db.products, [
      for (final p in seed.products)
        ProductsCompanion.insert(
          id: p.id,
          name: p.name,
          unit: p.unit,
          stock: p.stock,
          buyPrice: p.buyPrice,
          sellPrice: p.sellPrice,
          lowStockThreshold: Value(p.lowStockThreshold),
          updatedAt: now,
          synced: const Value(true),
        ),
    ]);
    // Stock is derived, so a seeded product needs the opening event its total
    // implies: the seed's stock already has its sales subtracted, so the
    // opening level is stock + everything sold. Same reconstruction the v6
    // migration does for real installs.
    batch.insertAll(db.stockAdjustments, [
      for (final p in seed.products)
        StockAdjustmentsCompanion.insert(
          id: openingAdjustmentId(p.id),
          productId: p.id,
          delta:
              (p.stock +
                      seed.sales
                          .where((s) => s.productId == p.id)
                          .fold(0.0, (sum, s) => sum + s.qty))
                  .roundToDouble(),
          reason: 'opening',
          createdAt: now,
          synced: const Value(true),
        ),
    ]);
    batch.insertAll(db.sales, [
      for (final s in seed.sales)
        SalesCompanion.insert(
          id: s.id,
          productId: s.productId,
          qty: s.qty,
          unitPrice: s.unitPrice,
          unitCost: Value(s.unitCost),
          listPrice: Value(s.listPrice),
          total: s.total,
          method: s.method,
          fulfilment: s.fulfilment,
          customerName: Value(s.customerName),
          location: Value(s.location),
          soldAt: s.soldAt,
          synced: const Value(true),
        ),
    ]);
    batch.insertAll(db.credits, [
      for (final c in seed.credits)
        CreditsCompanion.insert(
          saleId: c.saleId,
          customerName: c.customerName,
          amount: c.amount,
          product: c.product,
          status: c.status,
          soldAt: c.soldAt,
          updatedAt: now,
          synced: const Value(true),
        ),
    ]);
    batch.insertAll(db.expenses, [
      for (final e in seed.expenses)
        ExpensesCompanion.insert(
          id: e.id,
          description: e.description,
          amount: e.amount,
          category: e.category,
          spentOn: e.spentOn,
          updatedAt: now,
          synced: const Value(true),
        ),
    ]);
  });
}
