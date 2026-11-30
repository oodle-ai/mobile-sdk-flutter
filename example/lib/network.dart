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

/// A GET of the app, as its screens make it. Gives the status code, or
/// throws when the request fails.
Future<int> appGet(String url) async {
  switch (_client) {
    case AppClient.http:
      final res = await http.get(Uri.parse(url));
      return res.statusCode;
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

/// A GET to the control channel of the mock collector. It runs on a
/// dart:io HttpClient; neither SDK records a request to the collector.
Future<String> collectorGet(String url, {Duration? timeout}) async {
  final client = HttpClient();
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
