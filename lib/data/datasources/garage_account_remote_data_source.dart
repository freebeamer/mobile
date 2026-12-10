import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/garage_account.dart';
import '../models/telemetry_session.dart';

/// HTTP calls to a FreeBeamer garage server: discovery, auth (sign-in),
/// accounts (garage access tokens), garage (its name) and vehicles.
abstract class IGarageAccountRemoteDataSource {
  Future<GarageServices> discover(String server);
  Future<({String sessionToken, DateTime expiresAt})> login(
      GarageServices services, String username, String password);
  Future<void> logout(GarageServices services, String sessionToken);

  /// Throws [GarageChoiceRequired] when the account belongs to several
  /// garages and [garageId] is empty, [GarageSessionExpired] when the
  /// session is no longer valid.
  Future<AccessGrant> exchange(
      GarageServices services, String sessionToken, String garageId);
  Future<String> garageName(GarageServices services, String accessToken);
  Future<List<VehicleSummary>> vehicles(
      GarageServices services, String accessToken, String query);
  Future<LiveSessionStart> startLiveSession(
      GarageServices services, String accessToken, String vehicleId);
  Future<void> endLiveSession(GarageServices services, String accessToken,
      String vehicleId, String sessionId);
}

class GarageAccountRemoteDataSourceImpl
    implements IGarageAccountRemoteDataSource {
  final http.Client _client;
  final Duration _timeout;
  GarageAccountRemoteDataSourceImpl(
      {http.Client? client, Duration timeout = const Duration(seconds: 10)})
      : _client = client ?? http.Client(),
        _timeout = timeout;

  Future<http.Response> _send(String method, String url,
      {String? bearer, Map<String, dynamic>? body}) async {
    final request = http.Request(method, Uri.parse(url))
      ..followRedirects = false;
    if (bearer != null) request.headers['Authorization'] = 'Bearer $bearer';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final streamed = await _client.send(request).timeout(_timeout);
    return http.Response.fromStream(streamed).timeout(_timeout);
  }

  static Map<String, dynamic> _json(http.Response r) {
    try {
      final decoded = jsonDecode(r.body);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }

  static String _require(String url, String what) {
    if (url.isEmpty) {
      throw GarageAccountException('this garage server has no $what service');
    }
    return url;
  }

  @override
  Future<GarageServices> discover(String server) async {
    final http.Response r;
    try {
      r = await _send('GET', '$server/.well-known/freebeamer');
    } catch (_) {
      throw const GarageAccountException('could not reach that server');
    }
    final body = _json(r);
    if (r.statusCode != 200 || body['freebeamer'] != 1) {
      throw const GarageAccountException(
          "that address isn't a FreeBeamer garage server");
    }
    final services = GarageServices.fromJson(
        body['services'] as Map<String, dynamic>? ?? {});
    if (services.auth.isEmpty || services.accounts.isEmpty) {
      throw const GarageAccountException(
          "this garage server doesn't publish its sign-in services");
    }
    return services;
  }

  @override
  Future<({String sessionToken, DateTime expiresAt})> login(
      GarageServices services, String username, String password) async {
    final r = await _send('POST', '${services.auth}/v1/login',
        body: {'username': username, 'password': password});
    if (r.statusCode == 401 || r.statusCode == 400) {
      throw const GarageAccountException('wrong username or password');
    }
    if (r.statusCode != 200) {
      throw const GarageAccountException('could not reach the sign-in service');
    }
    final body = _json(r);
    return (
      sessionToken: body['session_token'] as String,
      expiresAt: DateTime.parse(body['expires_at'] as String),
    );
  }

  @override
  Future<void> logout(GarageServices services, String sessionToken) async {
    await _send('POST', '${services.auth}/v1/logout', bearer: sessionToken);
  }

  @override
  Future<AccessGrant> exchange(
      GarageServices services, String sessionToken, String garageId) async {
    final r = await _send('POST', '${services.accounts}/v1/tokens',
        bearer: sessionToken,
        body: garageId.isEmpty ? {} : {'garage_id': garageId});
    final body = _json(r);
    switch (body['error']) {
      case 'choose_garage':
        final garages =
            (body['garages'] as List? ?? const []).cast<Map<String, dynamic>>();
        throw GarageChoiceRequired([
          for (final g in garages)
            GarageChoice(
                garageId: g['garage_id'] as String,
                role: g['role'] as String? ?? ''),
        ]);
      case 'no_garage':
        throw const GarageAccountException(
            "your account isn't a member of any garage yet; ask the garage's owner to add you");
      case 'not_a_member':
        throw const GarageAccountException(
            'you are no longer a member of this garage');
      case 'invalid_session':
        throw const GarageSessionExpired();
    }
    if (r.statusCode != 200) {
      throw const GarageAccountException(
          'could not reach the accounts service');
    }
    return AccessGrant(
      token: body['access_token'] as String,
      expiresAt: DateTime.parse(body['expires_at'] as String),
      garageId: body['garage_id'] as String,
      role: body['role'] as String? ?? '',
      rights: (body['rights'] as List? ?? const []).cast<String>(),
    );
  }

  @override
  Future<String> garageName(GarageServices services, String accessToken) async {
    if (services.garage.isEmpty) return '';
    try {
      final r = await _send('GET', '${services.garage}/v1/garage',
          bearer: accessToken);
      return r.statusCode == 200 ? _json(r)['name'] as String? ?? '' : '';
    } catch (_) {
      return '';
    }
  }

  static GarageAccountException _failure(http.Response r, String fallback) {
    if (r.statusCode == 403) {
      return const GarageAccountException(
          "your role in this garage doesn't allow that");
    }
    final message = _json(r)['message'];
    if (r.statusCode < 500 && message is String && message.isNotEmpty) {
      return GarageAccountException(message);
    }
    return GarageAccountException(fallback);
  }

  @override
  Future<List<VehicleSummary>> vehicles(
      GarageServices services, String accessToken, String query) async {
    final base = _require(services.vehicles, 'vehicles');
    final uri = Uri.parse('$base/v1/vehicles').replace(queryParameters: {
      'limit': '100',
      if (query.trim().isNotEmpty) 'q': query.trim(),
    });
    final r = await _send('GET', uri.toString(), bearer: accessToken);
    if (r.statusCode != 200) throw _failure(r, 'could not load vehicles');
    return [
      for (final v in (_json(r)['vehicles'] as List? ?? const [])
          .cast<Map<String, dynamic>>())
        VehicleSummary.fromApi(v),
    ];
  }

  @override
  Future<LiveSessionStart> startLiveSession(
      GarageServices services, String accessToken, String vehicleId) async {
    final base = _require(services.vehicles, 'vehicles');
    final r = await _send('POST',
        '$base/v1/vehicles/${Uri.encodeComponent(vehicleId)}/live-sessions',
        bearer: accessToken, body: {});
    if (r.statusCode != 201) {
      throw _failure(r, 'could not start a live session');
    }
    final body = _json(r);
    return LiveSessionStart(
      vehicleId: vehicleId,
      sessionId: (body['session'] as Map<String, dynamic>)['id'] as String,
      telemetrySession: TelemetrySession.fromJson(
          body['telemetry_session'] as Map<String, dynamic>),
      warnings: (body['warnings'] as List? ?? const []).cast<String>(),
    );
  }

  @override
  Future<void> endLiveSession(GarageServices services, String accessToken,
      String vehicleId, String sessionId) async {
    final base = _require(services.vehicles, 'vehicles');
    final r = await _send('POST',
        '$base/v1/vehicles/${Uri.encodeComponent(vehicleId)}/live-sessions/${Uri.encodeComponent(sessionId)}/end',
        bearer: accessToken);
    // 409: already ended (e.g. by the idle timeout) — fine.
    if (r.statusCode != 200 && r.statusCode != 409) {
      throw _failure(r, 'could not end the live session');
    }
  }
}
