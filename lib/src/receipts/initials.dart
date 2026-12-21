/// Up to two initials for a business that has no logo: "Mama Ngozi Drinks"
/// → "MN", "Chuks" → "CH", "2Sure Ventures" → "2V".
///
/// Letters and digits only, so "Ade & Sons" gives "AS" rather than "A&".
/// Empty when the name has nothing usable.
String businessInitials(String name) {
  final words = name
      .split(RegExp(r'\s+'))
      .map((w) => w.replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), ''))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return '';
  if (words.length == 1) {
    final w = words.single;
    return (w.length < 2 ? w : w.substring(0, 2)).toUpperCase();
  }
  return '${words[0][0]}${words[1][0]}'.toUpperCase();
}
