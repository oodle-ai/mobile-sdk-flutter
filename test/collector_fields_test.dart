// test/support/collector_fields.dart: the check that the SDK sends only
// the fields that the collector stores. The pipeline tests rely on it, so
// it must find a field that is not in the list.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'support/collector_fields.dart';

String envelope(
  Map<String, Object?> header,
  List<(Map<String, Object?>, List<Object?>)> sections,
) => [
  jsonEncode(header),
  for (final (head, items) in sections) ...[
    jsonEncode(head),
    jsonEncode(items),
  ],
].join('\n');

void main() {
  test('reads the list of the collector', () {
    final fields = collectorFields;
    expect(fields['header'], containsAll(['session_id', 'sdk_name']));
    expect(fields['section'], ['type', 'count']);
    expect(fields['events'], containsAll(['log_record_uid', 'event_type']));
    expect(fields['replay'], ['session_id', 'segment_index', 'events']);
    expect(fields['sdk_telemetry'], contains('sdk_internal_errors'));
  });

  test('counts the keys that the list does not name', () {
    expect(
      unknownFields(
        [
          {'a': 1, 'b': 2},
          {'b': 3, 'c': 4},
          null,
          'not an object',
        ],
        ['a'],
      ),
      {'b': 2, 'c': 1},
    );
  });

  test('gives an empty result for a good upload', () {
    final body = envelope(
      {'session_id': 's1', 'sdk_name': 'flutter', 'sdk_version': '0.1.0'},
      [
        (
          {'type': 'events', 'count': 1},
          [
            {'log_record_uid': 'u1', 'event_type': 'view', 'session_id': 's1'},
          ],
        ),
        (
          {'type': 'replay', 'count': 1},
          [
            {'session_id': 's1', 'segment_index': 0, 'events': <Object?>[]},
          ],
        ),
      ],
    );
    expect(unknownFieldsOfBody(body), isEmpty);
    expect(describeUnknown(unknownFieldsOfBody(body)), '');
  });

  test('finds a field the collector drops, in each part', () {
    final body = envelope(
      {'session_id': 's1', 'sdk_name': 'flutter', 'platform': 'flutter'},
      [
        (
          {'type': 'events', 'count': 2, 'extra': true},
          [
            {'event_type': 'action', 'view_url': 'x'},
            {'event_type': 'error', 'view_url': 'y', 'error_type': 'E'},
          ],
        ),
      ],
    );
    final found = unknownFieldsOfBody(body);
    expect(found, {
      'header': {'platform': 1},
      'section': {'extra': 1},
      'events': {'view_url': 2, 'error_type': 1},
    });
    expect(
      describeUnknown(found),
      'header.platform (1), section.extra (1), events.view_url (2), '
      'events.error_type (1)',
    );
  });

  test('drops a section type that the list does not name', () {
    final found = unknownUploadFields(
      {'session_id': 's1'},
      [
        const UploadSection('logs', [<String, Object?>{}]),
        // `header` is a part of the list, not a section type.
        const UploadSection('header', [<String, Object?>{}]),
      ],
    );
    expect(found, {
      'section': {'type logs': 1, 'type header': 1},
    });
  });

  test('rejects a body whose count does not match its items', () {
    final body = envelope(
      {'session_id': 's1'},
      [
        ({'type': 'events', 'count': 2}, [<String, Object?>{}]),
      ],
    );
    expect(() => parseEnvelope(body), throwsFormatException);
    expect(() => parseEnvelope(''), throwsFormatException);
  });
}
