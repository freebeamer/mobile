import 'dart:convert';

import 'package:http/http.dart' as http;

/// Thrown when the relay rejects a log upload outright (bad request):
/// retrying the same upload would fail the same way.
class LogUploadRejected implements Exception {
  final String message;
  LogUploadRejected(this.message);
  @override
  String toString() => 'LogUploadRejected: $message';
}

/// Publishes one connection log to a relay's POST /v1/logs, under the
/// device's own session token. Any other failure (offline, 401, 5xx) is
/// thrown as-is so the caller keeps the log queued and retries.
abstract class ILogReviewRemoteDataSource {
  Future<void> upload({
    required String relayUrl,
    required String sessionToken,
    required Map<String, dynamic> body,
    Duration timeout = const Duration(seconds: 30),
  });
}

class LogReviewRemoteDataSourceImpl implements ILogReviewRemoteDataSource {
  final http.Client _client;
  LogReviewRemoteDataSourceImpl({http.Client? client})
      : _client = client ?? http.Client();

  @override
  Future<void> upload({
    required String relayUrl,
    required String sessionToken,
    required Map<String, dynamic> body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final base = relayUrl.endsWith('/')
        ? relayUrl.substring(0, relayUrl.length - 1)
        : relayUrl;
    final request = http.Request('POST', Uri.parse('$base/v1/logs'))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json'
      ..headers['Authorization'] = 'Bearer $sessionToken'
      ..body = jsonEncode(body);
    final response =
        await http.Response.fromStream(await _client.send(request).timeout(timeout));
    if (response.statusCode == 202 || response.statusCode == 200) return;
    if (response.statusCode == 400 || response.statusCode == 413) {
      throw LogUploadRejected('status ${response.statusCode}: ${response.body}');
    }
    throw http.ClientException('log upload: status ${response.statusCode}');
  }
}
