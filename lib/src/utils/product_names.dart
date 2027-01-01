/// How a product's size and unit are told apart.
///
/// The size or type is saved as part of the name ("SOSA 35cl"), so every
/// screen, receipt and report shows it, on older builds too.
library;

/// The units offered as a choice, as they are saved.
const unitChoices = ['cartons', 'bottles', 'packs'];

/// Words people count goods in, singular. Not a full list, and a unit that
/// isn't here is still allowed; it only decides what is worth asking about.
const _countingWords = {
  'carton', 'ctn', 'bottle', 'btl', 'pack', 'packet', 'pkt', 'piece', 'pc', //
  'unit', 'item', 'bag', 'sack', 'crate', 'can', 'tin', 'cup', 'sachet',
  'satchet', 'roll', 'box', 'dozen', 'pair', 'set', 'tuber', 'bunch',
  'bundle', 'basket', 'bucket', 'rubber', 'paint', 'keg', 'gallon', 'drum',
  'jerrycan', 'jerry', 'jar', 'jug', 'tray', 'plate', 'loaf', 'loave', 'wrap',
  'card', 'strip', 'tablet', 'sheet', 'slab', 'tube', 'head', 'ream', 'bar',
  'case', 'container', 'glass', 'pouch', 'nylon', 'shot', 'log', 'measure',
  'congo', 'derica', 'pk', 'cartoon',
  // Hausa.
  'jarka', 'jarkoki', 'galan', 'kwano', 'kwanoni', 'tiya', 'mudu', 'buhu',
  'buhunhuna', 'kwali', 'kwalaye', 'leda', 'guda', 'dami', 'kwalba', 'kwalabe',
  'mangala',
};

/// Counted in only when no number comes with them: "kg" is a unit, "50kg" is
/// a size.
const _measures = {
  'kg', 'kilo', 'kilogram', 'g', 'gram', 'l', 'ltr', 'litre', 'liter', 'cl', //
  'ml', 'yard', 'metre', 'meter', 'foot', 'feet',
};

final _digit = RegExp(r'\d');

/// "35cl" and "35 cl": the space makes no difference.
final _numberGap = RegExp(r'(\d)\s+(?=[a-z])');

final _measuredSize = RegExp(
  r'\d\s*(kg|g|l|cl|ml|ltrs?|lit(re|er)s?)\b',
  caseSensitive: false,
);

/// Whether [text] has a size like "35cl" in it.
bool hasMeasuredSize(String text) => _measuredSize.hasMatch(text);

List<String> _words(String text) => text
    .toLowerCase()
    .split(RegExp(r'[\s()\[\],/+-]+'))
    .where((word) => word.isNotEmpty)
    .toList();

/// Whether any word of [unit], less a plural ending, is one goods are counted
/// in.
bool isCountingUnit(String unit) {
  final hasNumber = _digit.hasMatch(unit);
  return _words(unit).any((word) {
    final forms = {
      word,
      if (word.endsWith('s')) word.substring(0, word.length - 1),
      if (word.endsWith('es')) word.substring(0, word.length - 2),
    };
    return forms.any(
      (w) =>
          _countingWords.contains(w) || (!hasNumber && _measures.contains(w)),
    );
  });
}

/// Whether [unit] is really the size, or the product's [name] again: "50CL",
/// or "FANTA 50CL" on FANTA.
bool looksLikeSize(String unit, {required String name}) {
  if (unit.trim().isEmpty || isCountingUnit(unit)) return false;
  return _digit.hasMatch(unit) || _words(unit).any(_words(name).contains);
}

/// The size or type in [unit], without the words of [name] it repeats. Empty
/// when nothing else is left.
String sizeInUnit(String unit, {required String name}) {
  final inName = _words(name).toSet();
  return unit
      .trim()
      .split(RegExp(r'\s+'))
      .where((part) => !_words(part).every(inName.contains))
      .join(' ');
}

/// [name] and [size] as the one name that is saved. A size the name already
/// has is not repeated.
String joinNameAndSize(String name, String size) {
  final base = name.trim();
  final extra = size.trim();
  if (extra.isEmpty) return base;
  String plain(String text) => ' ${_words(text).join(' ')} '.replaceAllMapped(
    _numberGap,
    (match) => match[1]!,
  );
  return plain(base).contains(plain(extra)) ? base : '$base $extra'.trim();
}

/// The same for two names a person would read as one: "Sosa 35 CL" and
/// "SOSA 35cl".
String productNameKey(String name) => _words(name).join();
