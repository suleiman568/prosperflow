/// The unit to print after [count]: the unit as the trader typed it, made
/// singular when the count is exactly 1 — "1 bottle", "12 bottles".
///
/// Only plain English plurals are touched (bottles, bags, boxes, batteries).
/// Anything else is left exactly as typed: local units such as "jarka",
/// short ones such as "kg", words that merely end in s ("glass", "bus"),
/// and anything with spaces, digits or brackets.
String unitFor(int count, String unit) {
  if (count != 1) return unit;
  if (!RegExp(r'^[A-Za-z]{4,}$').hasMatch(unit)) return unit;
  final lower = unit.toLowerCase();
  if (!lower.endsWith('s') ||
      lower.endsWith('ss') ||
      lower.endsWith('us') ||
      lower.endsWith('is')) {
    return unit;
  }
  if (lower.endsWith('ies')) {
    final y = unit[unit.length - 3] == 'I' ? 'Y' : 'y';
    return '${unit.substring(0, unit.length - 3)}$y';
  }
  for (final ending in const ['xes', 'ches', 'shes', 'sses']) {
    if (lower.endsWith(ending)) return unit.substring(0, unit.length - 2);
  }
  return unit.substring(0, unit.length - 1);
}
