// Uploads the files that Oodle needs to turn release stack traces back
// into source locations: the R8 mapping of the Android build, and the
// Dart symbol files that `flutter build --split-debug-info` writes. Run
// it after each release build, with the same service, version and build
// that the app sends.
//
//   dart run oodle_rum_flutter:upload --service <name> --version <version> ...
//
// It uses dart:io only, so it runs from the app's package without
// Flutter and adds no dependency to the app.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const String usage = '''
Usage:
  dart run oodle_rum_flutter:upload --service <name> --version <version> [--build <build>]
      [--r8-mapping <mapping.txt>] [--dart-symbols <dir or file.symbols>]

Give --r8-mapping, --dart-symbols, or both.
  --r8-mapping    build/app/outputs/mapping/release/mapping.txt (Android)
  --dart-symbols  the --split-debug-info directory of the build, or one
                  .symbols file in it

Connection (flags or environment variables):
  --api-url   OODLE_API_URL    Oodle API URL, for example https://<instance>.api.oodle.ai
  --instance  OODLE_INSTANCE   Oodle instance ID
  --api-key   OODLE_API_KEY    API key that can write RUM settings (not the RUM ingest key)''';

const Set<String> _valueOptions = {
  'api-url',
  'instance',
  'api-key',
  'service',
  'version',
  'build',
  'r8-mapping',
  'dart-symbols',
};

/// A wrong command line: the message and the usage go to stderr, and the
/// exit code is 2, as with the React Native SDK's upload tool.
class UsageError implements Exception {
  const UsageError(this.message);
  final String message;
}

/// `--name value` and `--name=value` options, and `-h` / `--help`.
Map<String, String> parseArgs(List<String> args) {
  final out = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '-h' || arg == '--help') {
      out['help'] = 'true';
      continue;
    }
    if (!arg.startsWith('--')) throw UsageError('unexpected argument "$arg"');
    final eq = arg.indexOf('=');
    final name = arg.substring(2, eq < 0 ? arg.length : eq);
    if (!_valueOptions.contains(name)) {
      throw UsageError('unknown option "--$name"');
    }
    if (eq >= 0) {
      out[name] = arg.substring(eq + 1);
    } else if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      out[name] = args[++i];
    } else {
      throw UsageError('option "--$name" needs a value');
    }
  }
  return out;
}

/// One file to upload.
class UploadFile {
  const UploadFile({
    required this.kind,
    required this.fileName,
    required this.minifiedUrl,
    required this.data,
  });

  /// `r8-mapping` or `dart-symbols`.
  final String kind;
  final String fileName;

  /// The name that stack frames give for the file. The backend keeps one
  /// file for each service, version, build and name: a Dart symbol file
  /// is for one target architecture, so its own name tells them apart.
  final String minifiedUrl;
  final List<int> data;
}

/// The Dart symbol files of [path]: the file itself, or the `*.symbols`
/// files in the directory (one for each target architecture).
List<File> dartSymbolFiles(String path) {
  final type = FileSystemEntity.typeSync(path);
  if (type == FileSystemEntityType.file) return [File(path)];
  if (type != FileSystemEntityType.directory) {
    throw UsageError('cannot read the Dart symbols: "$path" does not exist');
  }
  final files =
      Directory(path)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.symbols'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) {
    throw UsageError('no .symbols file in "$path"');
  }
  return files;
}

String _baseName(String path) => path.split(RegExp(r'[/\\]')).last;

/// A multipart/form-data body with the fields in order, then the file.
({String contentType, List<int> body}) multipartBody(
  Map<String, String> fields,
  String fileName,
  List<int> data,
) {
  final random = Random.secure();
  final boundary =
      'oodle-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  final body = BytesBuilder(copy: false);
  void text(String s) => body.add(utf8.encode(s));
  String quoted(String s) => s
      .replaceAll('\\', '\\\\')
      .replaceAll('"', r'\"')
      .replaceAll('\r', ' ')
      .replaceAll('\n', ' ');
  fields.forEach((name, value) {
    text('--$boundary\r\n');
    text('Content-Disposition: form-data; name="${quoted(name)}"\r\n\r\n');
    text('$value\r\n');
  });
  text('--$boundary\r\n');
  text(
    'Content-Disposition: form-data; name="file"; filename="${quoted(fileName)}"\r\n',
  );
  text('Content-Type: application/octet-stream\r\n\r\n');
  body.add(data);
  text('\r\n--$boundary--\r\n');
  return (
    contentType: 'multipart/form-data; boundary=$boundary',
    body: body.takeBytes(),
  );
}

/// Runs the tool and gives its exit code: 0 when every file was uploaded,
/// 1 when the API refused one, 2 for a wrong command line.
Future<int> runUpload(
  List<String> args, {
  Map<String, String>? environment,
  StringSink? out,
  StringSink? err,
}) async {
  final env = environment ?? Platform.environment;
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  try {
    final opts = parseArgs(args);
    if (opts['help'] != null) {
      stdoutSink.writeln(usage);
      return 0;
    }
    final apiUrl = (opts['api-url'] ?? env['OODLE_API_URL'] ?? '').replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    final instance = opts['instance'] ?? env['OODLE_INSTANCE'] ?? '';
    final apiKey = opts['api-key'] ?? env['OODLE_API_KEY'] ?? '';
    if (apiUrl.isEmpty || instance.isEmpty || apiKey.isEmpty) {
      throw const UsageError(
        '--api-url, --instance and --api-key are required',
      );
    }
    final service = opts['service'] ?? '';
    final version = opts['version'] ?? '';
    final build = opts['build'];
    if (service.isEmpty || version.isEmpty) {
      throw const UsageError('--service and --version are required');
    }
    final mapping = opts['r8-mapping'];
    final symbols = opts['dart-symbols'];
    if (mapping == null && symbols == null) {
      throw const UsageError('give --r8-mapping, --dart-symbols, or both');
    }

    final files = <UploadFile>[];
    if (mapping != null) {
      final List<int> data;
      try {
        data = File(mapping).readAsBytesSync();
      } on FileSystemException catch (e) {
        throw UsageError('cannot read the mapping file: ${e.message}');
      }
      files.add(
        UploadFile(
          kind: 'r8-mapping',
          fileName: 'mapping.txt',
          minifiedUrl: 'mapping.txt',
          data: data,
        ),
      );
    }
    if (symbols != null) {
      for (final f in dartSymbolFiles(symbols)) {
        final name = _baseName(f.path);
        final List<int> data;
        try {
          data = f.readAsBytesSync();
        } on FileSystemException catch (e) {
          throw UsageError('cannot read the Dart symbols: ${e.message}');
        }
        files.add(
          UploadFile(
            kind: 'dart-symbols',
            fileName: name,
            minifiedUrl: name,
            data: data,
          ),
        );
      }
    }

    final url = Uri.parse(
      '$apiUrl/v1/api/instance/${Uri.encodeComponent(instance)}/rum/source-maps',
    );
    final client = HttpClient();
    try {
      for (final file in files) {
        final form = multipartBody(
          {
            'service': service,
            'version': version,
            if (build != null && build.isNotEmpty) 'build': build,
            'kind': file.kind,
            'minified_url': file.minifiedUrl,
          },
          file.fileName,
          file.data,
        );
        final request = await client.postUrl(url);
        request.headers
          ..set('X-API-KEY', apiKey)
          ..set('X-OODLE-INSTANCE', instance)
          ..set(HttpHeaders.contentTypeHeader, form.contentType);
        request.contentLength = form.body.length;
        request.add(form.body);
        final response = await request.close();
        final text = await response.transform(utf8.decoder).join();
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final shown = text.length > 500 ? text.substring(0, 500) : text;
          stderrSink.writeln(
            'oodle_rum_flutter:upload: HTTP ${response.statusCode}: $shown',
          );
          return 1;
        }
        stdoutSink.writeln(
          'Uploaded ${file.fileName} (${file.kind}) for $service $version'
          '${build != null && build.isNotEmpty ? ' build $build' : ''}',
        );
      }
    } on SocketException catch (e) {
      stderrSink.writeln('oodle_rum_flutter:upload: ${e.message} ($url)');
      return 1;
    } on HttpException catch (e) {
      stderrSink.writeln('oodle_rum_flutter:upload: ${e.message} ($url)');
      return 1;
    } finally {
      client.close(force: true);
    }
    return 0;
  } on UsageError catch (e) {
    stderrSink.writeln('oodle_rum_flutter:upload: ${e.message}\n\n$usage');
    return 2;
  }
}

Future<void> main(List<String> args) async {
  final code = await runUpload(args);
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
