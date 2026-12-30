import 'dart:convert';
import 'dart:io';

/// The words on each page of a PDF built by the `pdf` package, in the order
/// they were drawn, with a space between them.
///
/// Only understands that package's own output: each word is drawn as a run of
/// `<0001...>` codes, and each font lists which character a code stands for.
List<String> pdfPages(List<int> bytes) {
  final raw = latin1.decode(bytes);
  final objects = <int, String>{
    for (final m in RegExp(
      r'(\d+) 0 obj\s(.*?)endobj',
      dotAll: true,
    ).allMatches(raw))
      int.parse(m[1]!): m[2]!,
  };
  String stream(int id) {
    final object = objects[id]!;
    final start = RegExp(r'stream\r?\n').firstMatch(object)!;
    final length = int.parse(
      RegExp(r'/Length (\d+)').firstMatch(object)!.group(1)!,
    );
    final data = latin1.encode(object.substring(start.end, start.end + length));
    return latin1.decode(
      object.contains('/FlateDecode') ? zlib.decode(data) : data,
    );
  }

  final fonts = <String, Map<String, String>>{};
  for (final MapEntry(key: id, value: object) in objects.entries) {
    final map = RegExp(r'/ToUnicode (\d+) 0 R').firstMatch(object);
    if (map == null) continue;
    fonts['/F$id'] = {
      for (final m in RegExp(
        r'^<(\w{4})> <(\w+)>$',
        multiLine: true,
      ).allMatches(stream(int.parse(map[1]!))))
        m[1]!.toLowerCase(): String.fromCharCode(int.parse(m[2]!, radix: 16)),
    };
  }

  String text(String content) {
    final words = <String>[];
    var font = const <String, String>{};
    for (final m in RegExp(
      r'(/F\d+) [\d.]+ Tf|<([0-9a-f]+)>',
    ).allMatches(content)) {
      if (m[1] != null) {
        font = fonts[m[1]]!;
        continue;
      }
      words.add(
        RegExp(
          r'\w{4}',
        ).allMatches(m[2]!).map((code) => font[code[0]] ?? '?').join(),
      );
    }
    return words.join(' ');
  }

  return [
    for (final object in objects.values)
      if (RegExp(r'/Type\s*/Page\b').hasMatch(object))
        [
          for (final m in RegExp(r'(\d+) 0 R').allMatches(
            RegExp(
              r'/Contents\s*(\[[^\]]*\]|\d+ 0 R)',
            ).firstMatch(object)!.group(1)!,
          ))
            text(stream(int.parse(m[1]!))),
        ].join(' '),
  ];
}
