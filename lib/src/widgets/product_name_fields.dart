import 'package:flutter/material.dart';

import '../data/app_scope.dart';
import '../data/models.dart';
import '../theme/tokens.dart';
import '../utils/product_names.dart';
import '../utils/qty.dart';
import 'choice_pill.dart';
import 'confirm_dialog.dart';
import 'filled_input.dart';

/// What the trader has entered for a product's name, size and unit.
class ProductNameForm {
  ProductNameForm() : _savedName = '', _savedUnit = '';

  /// For [product]. When its unit holds the size instead ("FANTA 50CL"), the
  /// size is suggested and the unit is left for the trader to choose: only
  /// they know whether they count cartons or bottles.
  ProductNameForm.of(Product product)
    : _savedName = product.name,
      _savedUnit = product.unit.trim() {
    name.text = product.name;
    _choice = _choiceOf(_savedUnit);
    if (_choice != null) return;
    if (isCountingUnit(_savedUnit)) {
      _choice = _other;
      otherUnit.text = _savedUnit;
    } else {
      _movedFromUnit = true;
      size.text = sizeInUnit(_savedUnit, name: product.name);
      _suggestedSize = size.text;
    }
  }

  static const _other = 'other';

  final String _savedName;
  final String _savedUnit;

  final name = TextEditingController();
  final size = TextEditingController();

  /// Used when none of [unitChoices] fits.
  final otherUnit = TextEditingController();

  /// One of [unitChoices], [_other], or null before one is chosen.
  String? _choice;

  /// The saved unit was not a unit; see [ProductNameForm.of].
  bool _movedFromUnit = false;
  String _suggestedSize = '';

  /// Which of [unitChoices] a saved [unit] is, however it was typed.
  static String? _choiceOf(String unit) {
    final typed = unit.toLowerCase();
    return unitChoices.where((u) => typed == u || '${typed}s' == u).firstOrNull;
  }

  /// The name to save, size included.
  String get fullName => joinNameAndSize(name.text, size.text);

  /// The unit to save; empty until there is one. A saved "Bottles" stays as
  /// it was typed.
  String get unit => switch (_choice) {
    null => '',
    _other => otherUnit.text.trim(),
    final choice when choice == _choiceOf(_savedUnit) => _savedUnit,
    final choice => choice,
  };

  /// A unit that looked like a size, which the trader said is right.
  String? _confirmedUnit;

  /// The size was typed as the unit.
  bool get unitIsSize =>
      _choice == _other &&
      otherUnit.text.trim() != _confirmedUnit &&
      looksLikeSize(otherUnit.text, name: name.text);

  /// The name has a size already, and another one is being added to it.
  bool get addsSecondSize =>
      hasMeasuredSize(name.text) &&
      hasMeasuredSize(size.text) &&
      fullName != name.text.trim();

  /// What still has to be put right before saving, or null.
  String? get problem {
    if (name.text.trim().isEmpty) return 'Scroll up and type the name';
    if (unit.isEmpty || unitIsSize) {
      return 'Scroll up and choose how you count it';
    }
    return null;
  }

  bool get isDirty =>
      name.text.trim() != _savedName ||
      size.text.trim() !=
          (_movedFromUnit && _choice == _other ? '' : _suggestedSize) ||
      (_choice != null && unit != _savedUnit) ||
      otherUnit.text.trim() != (_choice == _other ? _savedUnit : '');

  void _choose(String choice) {
    if (choice == _choice) return;
    // A size left in the Other box would be lost once that box is hidden.
    if (_choice == _other) {
      if (_movedFromUnit &&
          size.text.trim().isEmpty &&
          otherUnit.text.trim() == _savedUnit) {
        size.text = _suggestedSize;
        otherUnit.clear();
      } else if (unitIsSize) {
        _moveToSize();
      }
    }
    _choice = choice;
    // They say it is a unit after all, so it goes back where it was.
    if (choice == _other && _movedFromUnit && size.text == _suggestedSize) {
      otherUnit.text = _savedUnit;
      size.clear();
    }
  }

  void _moveToSize() {
    size.text = joinNameAndSize(
      size.text,
      sizeInUnit(otherUnit.text, name: name.text),
    );
    otherUnit.clear();
    _choice = null;
  }

  void dispose() {
    name.dispose();
    size.dispose();
    otherUnit.dispose();
  }
}

/// Name, size or type, and unit, for the Add and Edit Product sheets.
class ProductNameFields extends StatefulWidget {
  const ProductNameFields({
    super.key,
    required this.form,
    required this.onChanged,
    this.showMissing = false,
  });

  final ProductNameForm form;

  /// Anything here changed: the sheet says by its save button what is missing.
  final VoidCallback onChanged;

  /// Says which of these fields still has to be filled in.
  final bool showMissing;

  @override
  State<ProductNameFields> createState() => _ProductNameFieldsState();
}

class _ProductNameFieldsState extends State<ProductNameFields> {
  void _update(VoidCallback change) {
    setState(change);
    widget.onChanged();
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(text, style: AppText.fieldLabel),
  );

  Widget _note(String text, Color color) => Padding(
    padding: const EdgeInsets.only(top: AppShape.gapSm),
    child: Text(text, style: AppText.style(FontWeight.w700, 12, color)),
  );

  @override
  Widget build(BuildContext context) {
    final form = widget.form;
    final size = form.size.text.trim();
    final moved = form._movedFromUnit && form._choice != ProductNameForm._other;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label('PRODUCT NAME'),
        FilledInput(
          key: const Key('product-name'),
          hint: 'Palm Oil',
          controller: form.name,
          textInputAction: TextInputAction.next,
          onChanged: (_) => _update(() {}),
        ),
        if (widget.showMissing && form.name.text.trim().isEmpty)
          _note('⚠ Type the name', AppColors.negative),
        const SizedBox(height: AppShape.cardGap),
        _label('SIZE OR TYPE, IF ANY'),
        FilledInput(
          key: const Key('product-size'),
          hint: '25L, 35cl, Berries',
          controller: form.size,
          textInputAction: TextInputAction.done,
          onChanged: (_) => _update(() {}),
        ),
        if (moved && size.isNotEmpty && size == form._suggestedSize)
          _note(
            '⚠ "$size" was typed as the unit. Is it the size or type? If it is '
            'how you count it, tap Other.',
            AppColors.credit,
          ),
        if (form.addsSecondSize)
          _note(
            '⚠ The name already has a size. To change it, edit the name.',
            AppColors.credit,
          ),
        // A long name is cut off in its own box, and the size comes last.
        if (form.name.text.trim().isNotEmpty &&
            (size.isNotEmpty || form.fullName.length > 20))
          _note('Will show as: ${form.fullName}', AppColors.positive),
        const SizedBox(height: AppShape.cardGap),
        _label('HOW DO YOU COUNT IT?'),
        Wrap(
          spacing: AppShape.gapSm,
          runSpacing: AppShape.gapSm,
          children: [
            for (final (label, choice) in const [
              ('Cartons', 'cartons'),
              ('Bottles', 'bottles'),
              ('Packs', 'packs'),
              ('Other', ProductNameForm._other),
            ])
              ChoicePill(
                label: label,
                selected: form._choice == choice,
                onTap: () => _update(() => form._choose(choice)),
              ),
          ],
        ),
        if (form._choice == ProductNameForm._other) ...[
          const SizedBox(height: AppShape.gapSm),
          FilledInput(
            key: const Key('product-unit'),
            hint: 'bags, crates, jarka',
            controller: form.otherUnit,
            textInputAction: TextInputAction.next,
            onChanged: (_) => _update(() {}),
          ),
        ],
        if (form.unitIsSize) ...[
          _note(
            '⚠ "${form.otherUnit.text.trim()}" looks like the size or the '
            'name, not how you count it.',
            AppColors.negative,
          ),
          const SizedBox(height: AppShape.gapSm),
          Wrap(
            spacing: AppShape.gapSm,
            runSpacing: AppShape.gapSm,
            children: [
              ChoicePill(
                label: 'Move it to Size or type',
                selected: false,
                onTap: () => _update(form._moveToSize),
              ),
              ChoicePill(
                label: 'No, I count it this way',
                selected: false,
                onTap: () => _update(
                  () => form._confirmedUnit = form.otherUnit.text.trim(),
                ),
              ),
            ],
          ),
        ] else if (form.unit.isEmpty && (widget.showMissing || moved))
          _note(
            form._choice == ProductNameForm._other
                ? '⚠ Type how you count it, like bags'
                : '⚠ Choose how you count it',
            AppColors.negative,
          ),
      ],
    );
  }
}

/// Asks before a second product gets a name another one already has: staff
/// couldn't tell the two apart when selling. True when it may be saved.
/// [except] is the product being edited.
Future<bool> confirmSameName(
  BuildContext context,
  String name, {
  Product? except,
}) async {
  final List<Product> products;
  try {
    products = await AppScope.of(context).watchProducts().first;
  } catch (_) {
    return true; // only a warning: saving must not depend on it
  }
  final key = productNameKey(name);
  final same = products
      .where((p) => p.id != except?.id && productNameKey(p.name) == key)
      .firstOrNull;
  if (same == null) return true;
  if (!context.mounted) return false;
  return confirmDialog(
    context,
    title: 'You already have ${same.name}',
    message:
        'It has ${formatQty(same.stock)} ${same.unit} in stock. If you bought '
        'more of it, go back and use Add stock. If this one is another size '
        'or type, go back and type it in Size or type.',
    confirmLabel: 'Save anyway',
    cancelLabel: 'Go back',
  );
}
