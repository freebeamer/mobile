import 'dart:convert';

import '../../domain/repositories/garage_account_repository.dart';
import '../datasources/garage_account_remote_data_source.dart';
import '../datasources/secure_storage_data_source.dart';
import '../models/garage_account.dart';

const garageAccountStorageKey = 'garage_account_v1';

/// Accepts "shop.example.com" or a full URL; https is assumed.
String normalizeGarageServer(String server) {
  var s = server.trim();
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  if (s.isNotEmpty && !s.contains('://')) s = 'https://$s';
  final uri = Uri.tryParse(s);
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const GarageAccountException(
        "enter your garage server's address, e.g. shop.example.com");
  }
  return s;
}

class GarageAccountRepositoryImpl implements IGarageAccountRepository {
  final IGarageAccountRemoteDataSource _remote;
  final ISecureStorageDataSource _storage;
  final DateTime Function() _now;
  GarageAccount? _account;
  AccessGrant? _access;

  GarageAccountRepositoryImpl(this._remote, this._storage,
      {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  @override
  Future<GarageAccount?> restore() async {
    final raw = await _storage.read(garageAccountStorageKey);
    if (raw == null) return null;
    try {
      final account =
          GarageAccount.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (_now().isAfter(account.sessionExpiresAt)) {
        await _storage.delete(garageAccountStorageKey);
        return null;
      }
      return _account = account;
    } catch (_) {
      await _storage.delete(garageAccountStorageKey);
      return null;
    }
  }

  @override
  Future<GarageAccount> signIn(
      {required String server,
      required String username,
      required String password,
      String garageId = ''}) async {
    server = normalizeGarageServer(server);
    username = username.trim();
    if (username.isEmpty || password.isEmpty) {
      throw const GarageAccountException('enter your username and password');
    }
    final services = await _remote.discover(server);
    final login = await _remote.login(services, username, password);
    final AccessGrant grant;
    try {
      grant = await _remote.exchange(services, login.sessionToken, garageId);
    } on GarageChoiceRequired {
      // Nothing is kept until a garage is chosen.
      await _remote.logout(services, login.sessionToken).catchError((_) {});
      rethrow;
    }
    final previous = _account;
    final account = GarageAccount(
      server: server,
      services: services,
      username: username,
      sessionToken: login.sessionToken,
      sessionExpiresAt: login.expiresAt,
      garageId: grant.garageId,
      garageName: await _remote.garageName(services, grant.token),
      vehicle: previous != null &&
              previous.server == server &&
              previous.garageId == grant.garageId
          ? previous.vehicle
          : null,
    );
    if (previous != null && previous.sessionToken != account.sessionToken) {
      _remote
          .logout(previous.services, previous.sessionToken)
          .catchError((_) {});
    }
    _access = grant;
    await _save(account);
    return account;
  }

  @override
  Future<void> signOut() async {
    final account = _account;
    _account = null;
    _access = null;
    await _storage.delete(garageAccountStorageKey);
    if (account != null) {
      await _remote
          .logout(account.services, account.sessionToken)
          .catchError((_) {});
    }
  }

  @override
  Future<List<VehicleSummary>> vehicles(String query) async {
    final account = _signedIn();
    return _remote.vehicles(account.services, await _accessToken(), query);
  }

  @override
  Future<GarageAccount> selectVehicle(VehicleSummary? vehicle) async {
    final account = _signedIn().withVehicle(vehicle);
    await _save(account);
    return account;
  }

  @override
  Future<LiveSessionStart?> startLiveSession() async {
    final account = _account;
    final vehicle = account?.vehicle;
    if (account == null || vehicle == null) return null;
    return _remote.startLiveSession(
        account.services, await _accessToken(), vehicle.id);
  }

  @override
  Future<void> endLiveSession(LiveSessionStart session) async {
    final account = _account;
    if (account == null) return;
    await _remote.endLiveSession(account.services, await _accessToken(),
        session.vehicleId, session.sessionId);
  }

  GarageAccount _signedIn() {
    final account = _account;
    if (account == null) throw const GarageAccountException('not signed in');
    return account;
  }

  /// A garage access token valid for at least another minute.
  Future<String> _accessToken() async {
    final account = _signedIn();
    final access = _access;
    if (access != null &&
        access.expiresAt.difference(_now()) > const Duration(minutes: 1)) {
      return access.token;
    }
    if (_now().isAfter(account.sessionExpiresAt)) {
      await _forget();
      throw const GarageSessionExpired();
    }
    try {
      _access = await _remote.exchange(
          account.services, account.sessionToken, account.garageId);
    } on GarageSessionExpired {
      await _forget();
      rethrow;
    }
    return _access!.token;
  }

  Future<void> _forget() async {
    _account = null;
    _access = null;
    await _storage.delete(garageAccountStorageKey);
  }

  Future<void> _save(GarageAccount account) async {
    _account = account;
    await _storage.write(garageAccountStorageKey, jsonEncode(account.toJson()));
  }
}
