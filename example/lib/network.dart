import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// The HTTP client of the app's requests: `package:http` (`http`, the
/// default) or a `dart:io` HttpClient (`io`). Both SDKs record requests
/// from the HttpClient that dart:io makes, and package:http runs on it,
/// so each client must give the same resources and trace headers. The
/// comparison runs both (the scenario's `fetch`, scripts/compare/soak.sh
/// FETCH).
enum AppClient { http, io }

AppClient _client = AppClient.http;
void setAppClient(AppClient value) => _client = value;

/// Wraps each package:http client of the app, or null. The second
/// reference SDK records requests only through its own client wrapper
/// (telemetry/sentry.dart), which an app puts around its client. Each
/// request makes a new client, as `http.get` does, so the dart:io
/// HttpClient under it is made after every SDK started: an SDK that
/// records dart:io clients sees the request in either start order.
http.Client Function(http.Client inner)? _wrapHttpClient;
void setHttpClientWrapper(http.Client Function(http.Client inner)? value) =>
    _wrapHttpClient = value;

/// A GET of the app, as its screens make it. Gives the status code, or
/// throws when the request fails.
Future<int> appGet(String url) async {
  switch (_client) {
    case AppClient.http:
      final inner = http.Client();
      final client = _wrapHttpClient?.call(inner) ?? inner;
      try {
        final res = await client.get(Uri.parse(url));
        return res.statusCode;
      } finally {
        client.close();
      }
    case AppClient.io:
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        await res.transform(utf8.decoder).join();
        return res.statusCode;
      } finally {
        client.close();
      }
  }
}

/// The overrides of dart:io itself, with no SDK in them.
class _NoSdk extends HttpOverrides {}

/// A client for the control channel of the mock collector. No SDK sees its
/// requests, also in a live build, where the control channel is not the
/// collector that the SDKs skip.
HttpClient _controlClient() =>
    HttpOverrides.runWithHttpOverrides(HttpClient.new, _NoSdk());

/// A GET to the control channel of the mock collector.
Future<String> collectorGet(String url, {Duration? timeout}) async {
  final client = _controlClient();
  try {
    Future<String> get() async {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode >= 300) throw HttpException('HTTP ${res.statusCode}');
      return body;
    }

    return timeout == null ? await get() : await get().timeout(timeout);
  } finally {
    client.close(force: true);
  }
}

/// A POST of JSON to the control channel of the mock collector, as
/// [collectorGet].
Future<void> collectorPost(String url, String body) async {
  final client = _controlClient();
  try {
    final req = await client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.write(body);
    final res = await req.close();
    await res.drain<void>();
  } finally {
    client.close(force: true);
  }
}
