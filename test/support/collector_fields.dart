// The fields that the Oodle collector stores, for the Dart tests. A port
// of tool/collector-fields.mjs. Both read tool/collector-fields.json, a
// copy of the React Native SDK's list: the two SDKs send to one
// collector, so the lists change together, and only after a matching
// change in the collector.
//
// The collector drops a field that its schema does not name, so the SDK
// must send no other field. A test that sees an upload body gives it to
// [unknownFieldsOfBody] and expects an empty result.
import 'dart:convert';
import 'dart:io';

/// The default place of the list, from the package root. `flutter test`
/// runs with the package root as the current directory.
const String collectorFieldsPath = 'tool/collector-fields.json';

/// The part names of the list that are not section types.
const Set<String> _notSections = {r'$comment', 'header', 'section'};

/// The field names of each part of an upload: `header` (the first line),
/// `section` (the line before each section), and one list for each
/// section type (`events`, `replay`, `sdk_telemetry`).
Map<String, List<String>> loadCollectorFields([
  String path = collectorFieldsPath,
]) {
  final decoded = jsonDecode(File(path).readAsStringSync());
  if (decoded is! Map<String, Object?>) {
    throw FormatException('$path is not a JSON object');
  }
  final out = <String, List<String>>{};
  decoded.forEach((part, names) {
    if (names is List<Object?>) out[part] = names.whereType<String>().toList();
  });
  return out;
}

Map<String, List<String>>? _cached;

/// The list from [collectorFieldsPath], read once.
Map<String, List<String>> get collectorFields =>
    _cached ??= loadCollectorFields();

/// One section of an upload: its type, its items, and its section line
/// (`{type, count}`), when there is one.
class UploadSection {
  const UploadSection(this.type, this.items, {this.head});

  final String type;
  final List<Object?> items;
  final Map<String, Object?>? head;
}

/// The keys of [objects] that [allowed] does not name, with how often
/// each one occurs. An item that is not a JSON object has no keys.
Map<String, int> unknownFields(
  Iterable<Object?> objects,
  Iterable<String> allowed,
) {
  final known = allowed.toSet();
  final found = <String, int>{};
  for (final o in objects) {
    if (o is! Map) continue;
    for (final key in o.keys) {
      if (key is String && !known.contains(key)) {
        found[key] = (found[key] ?? 0) + 1;
      }
    }
  }
  return found;
}

/// The fields of one Oodle upload that the collector does not store, by
/// part: `{header: {field: count}, events: {...}, ...}`. Parts with no
/// such field are left out, so an empty map means a good upload.
Map<String, Map<String, int>> unknownUploadFields(
  Map<String, Object?> header,
  List<UploadSection> sections, {
  Map<String, List<String>>? fields,
}) {
  final list = fields ?? collectorFields;
  final found = <String, Map<String, int>>{};
  void add(String part, Map<String, int> names) {
    if (names.isEmpty) return;
    (found[part] ??= <String, int>{}).addAll(names);
  }

  add('header', unknownFields([header], list['header'] ?? const []));
  for (final s in sections) {
    final head = s.head;
    if (head != null) {
      add('section', unknownFields([head], list['section'] ?? const []));
    }
    final allowed = list[s.type];
    // A section type that the list does not name is dropped as a whole.
    if (allowed != null && !_notSections.contains(s.type)) {
      add(s.type, unknownFields(s.items, allowed));
    } else {
      add('section', {'type ${s.type}': 1});
    }
  }
  return found;
}

/// The header and sections of an Oodle NDJSON envelope (the uncompressed
/// body of `/v1/rum/ingest`), as tool/intake.mjs reads it. Throws a
/// [FormatException] when the body does not have that form.
({Map<String, Object?> header, List<UploadSection> sections}) parseEnvelope(
  String body,
) {
  final lines = body.split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (lines.isEmpty) throw const FormatException('empty body');
  final header = jsonDecode(lines.first);
  if (header is! Map<String, Object?>) {
    throw const FormatException('the header is not a JSON object');
  }
  final sections = <UploadSection>[];
  for (var i = 1; i < lines.length; i += 2) {
    final head = jsonDecode(lines[i]);
    if (head is! Map<String, Object?> || i + 1 >= lines.length) {
      throw FormatException('section line ${i + 1} has no items line');
    }
    final items = jsonDecode(lines[i + 1]);
    final type = head['type'];
    if (type is! String || items is! List<Object?>) {
      throw FormatException('section line ${i + 1} is not {type, count}');
    }
    if (items.length != head['count']) {
      throw FormatException(
        'section $type: count ${head['count']} but ${items.length} items',
      );
    }
    sections.add(UploadSection(type, items, head: head));
  }
  return (header: header, sections: sections);
}

/// The fields of one envelope body that the collector does not store.
Map<String, Map<String, int>> unknownFieldsOfBody(
  String body, {
  Map<String, List<String>>? fields,
}) {
  final e = parseEnvelope(body);
  return unknownUploadFields(e.header, e.sections, fields: fields);
}

/// One line for a report: `events.foo (3), header.bar (1)`.
String describeUnknown(Map<String, Map<String, int>> found) => [
  for (final part in found.entries)
    for (final f in part.value.entries) '${part.key}.${f.key} (${f.value})',
].join(', ');
