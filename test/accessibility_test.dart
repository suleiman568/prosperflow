import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/dashboard/dashboard_screen.dart';
import 'package:prosperflow/src/screens/expenses/expenses_screen.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';

import 'helpers.dart';

void main() {
  group('Semantic labels on custom controls (item 1)', () {
    testWidgets('Products FAB is a labelled button', (tester) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        const ProductsScreen(),
        store: fixtureStore(),
      );
      await tester.pump();

      expect(find.bySemanticsLabel('Add product'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('Expenses FAB is a labelled button', (tester) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        const ExpensesScreen(),
        store: fixtureStore(),
      );
      await tester.pump();

      expect(find.bySemanticsLabel('Add expense'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('Record Sale quantities and pickers are labelled', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        const RecordSaleScreen(),
        store: fixtureStore(),
      );
      await tester.pump();

      for (final amount in ['0.5', '1', '2', '3']) {
        expect(
          find.bySemanticsLabel('Set quantity to $amount'),
          findsOneWidget,
        );
      }
      expect(find.bySemanticsLabel('Adjust price'), findsOneWidget);
      expect(find.bySemanticsLabel('Quantity'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Change product')), findsOneWidget);
      handle.dispose();
    });

    testWidgets('dashboard quick actions expose their labels as buttons', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester, height: 1600);
      await pumpWithStore(
        tester,
        const DashboardScreen(),
        store: fixtureStore(),
      );
      await tester.pump();

      for (final label in ['Record Sale', 'Products', 'Expenses', 'Reports']) {
        expect(find.bySemanticsLabel(label), findsWidgets, reason: label);
      }
      handle.dispose();
    });

    testWidgets('Record payment is a labelled button', (tester) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester);
      await pumpWithStore(tester, const CreditsScreen(), store: fixtureStore());
      await tester.pump();

      expect(
        find.bySemanticsLabel('Record payment from Chioma Ojo'),
        findsWidgets,
      );
      handle.dispose();
    });

    testWidgets('quick quantities carry button, selected and enabled state', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        const RecordSaleScreen(),
        store: MemoryStore(
          products: const [
            Product(
              id: 'p1',
              name: 'Mangyada 75cl',
              unit: 'bottles',
              stock: 1.5,
              buyPrice: 1500,
              sellPrice: 1600,
            ),
          ],
        ),
      );
      await tester.pump();

      Semantics labelled(String label) => tester
          .widgetList<Semantics>(find.byType(Semantics))
          .firstWhere((s) => s.properties.label == label);
      final half = labelled('Set quantity to 0.5');
      expect(half.properties.button, isTrue);
      expect(half.properties.enabled, isTrue);
      // 1.5 left, so 2 can't be sold.
      expect(labelled('Set quantity to 2').properties.enabled, isFalse);

      bool selected(String amount) => tester
          .widget<Semantics>(
            find
                .ancestor(
                  of: find.text(amount),
                  matching: find.byWidgetPredicate(
                    (w) => w is Semantics && w.properties.selected != null,
                  ),
                )
                .first,
          )
          .properties
          .selected!;
      expect(selected('½'), isFalse);
      await tester.tap(find.text('½'));
      await tester.pump();
      expect(selected('½'), isTrue);
      handle.dispose();
    });
  });

  group('Screen-title header semantics (item 3)', () {
    // A heading is either text inside a header node, or — where the title is
    // drawn rather than set, as the dashboard's brand lockup is — a header
    // node carrying the title as its own label. Both reach a screen reader
    // the same way.
    bool titleIsHeader(WidgetTester tester, String title) => tester
        .widgetList<Semantics>(find.byType(Semantics))
        .where((s) => s.properties.header == true)
        .any(
          (s) =>
              s.properties.label == title ||
              find
                  .descendant(of: find.byWidget(s), matching: find.text(title))
                  .evaluate()
                  .isNotEmpty,
        );

    // One test per screen so a regression on any single screen's heading
    // fails on its own rather than hiding behind the others.
    final titles = <String, ({Widget screen, String title})>{
      'Dashboard': (screen: const DashboardScreen(), title: 'ProsperFlow'),
      'Products': (screen: const ProductsScreen(), title: 'Products'),
      'Expenses': (screen: const ExpensesScreen(), title: 'Expenses'),
      'Record Sale': (screen: const RecordSaleScreen(), title: 'Record Sale'),
      'Reports': (screen: const ReportsScreen(), title: 'Reports'),
      'Credits': (screen: const CreditsScreen(), title: 'Credits'),
    };

    titles.forEach((name, spec) {
      testWidgets('$name exposes its title as a heading', (tester) async {
        final handle = tester.ensureSemantics();
        usePhoneSurface(tester, height: 1600);

        await pumpWithStore(tester, spec.screen, store: fixtureStore());
        await tester.pump();

        expect(titleIsHeader(tester, spec.title), isTrue, reason: spec.title);
        handle.dispose();
      });
    });
  });
}
