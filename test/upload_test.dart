// bin/upload.dart: the form that the source map API of the backend reads.
// The fields and headers are the ones of the React Native SDK's upload
// tool, so one backend handler serves both.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../bin/upload.dart';

class _Upload {
  _Upload(this.headers, this.path, this.fields, this.fileName, this.file);
  final HttpHeaders headers;
  final String path;
  final Map<String, String> fields;
  final String? fileName;
  final String file;
}

/// The parts of a multipart/form-data body: field name to value, and the
/// file part.
_Upload _parse(HttpRequest req, List<int> raw) {
  final type = req.headers.contentType!;
  final boundary = type.parameters['boundary']!;
  final text = latin1.decode(raw);
  final fields = <String, String>{};
  String? fileName;
  var file = '';
  for (final part in text.split('--$boundary')) {
    if (part.startsWith('--') || part.trim().isEmpty) continue;
    final body = part.substring(2, part.length - 2);
    final split = body.indexOf('\r\n\r\n');
    final head = body.substring(0, split);
    final value = body.substring(split + 4);
    final name = RegExp(r'name="([^"]*)"').firstMatch(head)!.group(1)!;
    if (name == 'file') {
      fileName = RegExp(r'filename="([^"]*)"').firstMatch(head)?.group(1);
      file = value;
    } else {
      fields[name] = value;
    }
  }
  return _Upload(req.headers, req.uri.path, fields, fileName, file);
}

void main() {
  late HttpServer server;
  late List<_Upload> uploads;
  var status = 202;
  late Directory dir;

  setUp(() async {
    uploads = [];
    status = 202;
    dir = Directory.systemTemp.createTempSync('oodle-upload-test');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final raw = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      uploads.add(_parse(req, raw));
      req.response.statusCode = status;
      req.response.write(status < 300 ? '{}' : 'refused: bad key');
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    dir.deleteSync(recursive: true);
  });

  Future<(int, String, String)> run(List<String> args) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runUpload(
      args,
      environment: {
        'OODLE_API_URL': 'http://127.0.0.1:${server.port}/',
        'OODLE_INSTANCE': 'inst-1',
        'OODLE_API_KEY': 'write-key',
      },
      out: out,
      err: err,
    );
    return (code, out.toString(), err.toString());
  }

  test('uploads the R8 mapping and each Dart symbol file', () async {
    final mapping = File('${dir.path}/mapping.txt')
      ..writeAsStringSync('a.b -> c:\n');
    final symbols = Directory('${dir.path}/symbols')..createSync();
    File('${symbols.path}/app.android-arm64.symbols').writeAsStringSync('A64');
    File('${symbols.path}/app.android-x64.symbols').writeAsStringSync('X64');
    File('${symbols.path}/notes.txt').writeAsStringSync('not a symbol file');

    final (code, out, err) = await run([
      '--service',
      'fieldwork',
      '--version=1.2.3',
      '--build',
      '45',
      '--r8-mapping',
      mapping.path,
      '--dart-symbols',
      symbols.path,
    ]);
    expect(err, isEmpty);
    expect(code, 0);
    expect(uploads, hasLength(3));
    for (final u in uploads) {
      expect(u.path, '/v1/api/instance/inst-1/rum/source-maps');
      expect(u.headers.value('X-API-KEY'), 'write-key');
      expect(u.headers.value('X-OODLE-INSTANCE'), 'inst-1');
      expect(u.fields.keys.toList(), [
        'service',
        'version',
        'build',
        'kind',
        'minified_url',
      ]);
      expect(u.fields['service'], 'fieldwork');
      expect(u.fields['version'], '1.2.3');
      expect(u.fields['build'], '45');
    }
    expect(uploads[0].fields['kind'], 'r8-mapping');
    expect(uploads[0].fields['minified_url'], 'mapping.txt');
    expect(uploads[0].fileName, 'mapping.txt');
    expect(uploads[0].file, 'a.b -> c:\n');
    expect(uploads.skip(1).map((u) => (u.fields['kind'], u.fileName, u.file)), [
      ('dart-symbols', 'app.android-arm64.symbols', 'A64'),
      ('dart-symbols', 'app.android-x64.symbols', 'X64'),
    ]);
    expect(uploads.skip(1).map((u) => u.fields['minified_url']), [
      'app.android-arm64.symbols',
      'app.android-x64.symbols',
    ]);
    expect(
      out,
      contains(
        'Uploaded mapping.txt (r8-mapping) for fieldwork 1.2.3 build 45',
      ),
    );
  });

  test('sends no build field when there is no build', () async {
    final file = File('${dir.path}/app.ios-arm64.symbols')
      ..writeAsStringSync('S');
    final (code, _, _) = await run([
      '--service',
      'fieldwork',
      '--version',
      '1.0.0',
      '--dart-symbols',
      file.path,
    ]);
    expect(code, 0);
    expect(uploads.single.fields.containsKey('build'), isFalse);
    expect(uploads.single.fields['kind'], 'dart-symbols');
  });

  test('ends with 1 and the answer when the API refuses the file', () async {
    status = 403;
    final mapping = File('${dir.path}/mapping.txt')..writeAsStringSync('m');
    final (code, _, err) = await run([
      '--service',
      's',
      '--version',
      '1',
      '--r8-mapping',
      mapping.path,
    ]);
    expect(code, 1);
    expect(err, contains('HTTP 403: refused: bad key'));
  });

  test('ends with 2 and the usage for a wrong command line', () async {
    for (final args in [
      <String>['--service', 's', '--version', '1'],
      ['--version', '1', '--r8-mapping', 'm.txt'],
      ['--service', 's', '--version', '1', '--dart-symbols', '/no/such/dir'],
      ['--service', 's', '--version', '1', '--r8-mapping', '/no/such/file'],
      ['--service', 's', '--version', '1', '--sourcemap', 'x.map'],
      ['--service'],
    ]) {
      final (code, _, err) = await run(args);
      expect(code, 2, reason: '$args');
      expect(err, contains('Usage:'), reason: '$args');
    }
    expect(uploads, isEmpty);
  });

  test('needs the connection settings', () async {
    final err = StringBuffer();
    final code = await runUpload(
      ['--service', 's', '--version', '1', '--r8-mapping', 'm.txt'],
      environment: const {},
      out: StringBuffer(),
      err: err,
    );
    expect(code, 2);
    expect(err.toString(), contains('--api-url, --instance and --api-key'));
  });

  test('prints the usage for --help', () async {
    final (code, out, _) = await run(['--help']);
    expect(code, 0);
    expect(out, contains('--dart-symbols'));
  });
}
