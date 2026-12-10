import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:freebeamer_mobile/data/datasources/garage_account_remote_data_source.dart';
import 'package:freebeamer_mobile/data/models/garage_account.dart';
import 'package:freebeamer_mobile/data/repositories/garage_account_repository_impl.dart';

import '../../support/fake_secure_storage.dart';

const vin = 'WBAFR7C5XDC123456';

/// A garage server: discovery, auth, accounts, garage and vehicles.
class FakeGarageServer {
  final requests = <http.Request>[];
  List<Map<String, String>> memberships = [
    {'garage_id': 'g1', 'role': 'technician'}
  ];
  bool sessionValid = true;
  int exchanges = 0;
  int liveStarts = 0;
  final ended = <String>[];
  DateTime accessExpiry = DateTime.utc(2027, 1, 1, 12, 15);

  late final client = MockClient((r) async {
    requests.add(r);
    http.Response json(int status, Object body) =>
        http.Response(jsonEncode(body), status,
            headers: {'content-type': 'application/json'});
    final auth = r.headers['authorization'];
    switch ('${r.method} ${r.url.host}${r.url.path}') {
      case 'GET shop.example/.well-known/freebeamer':
        return json(200, {
          'freebeamer': 1,
          'services': {
            'auth': 'https://auth.shop.example',
            'accounts': 'https://accounts.shop.example',
            'garage': 'https://garage.shop.example',
            'vehicles': 'https://vehicles.shop.example',
            'relay': 'https://relay.shop.example',
          }
        });
      case 'POST auth.shop.example/v1/login':
        final body = jsonDecode(r.body) as Map<String, dynamic>;
        if (body['password'] != 'right-password') {
          return json(401, {'error': 'invalid_credentials'});
        }
        return json(200, {
          'session_token': 'session-1',
          'expires_at': '2027-01-31T00:00:00Z'
        });
      case 'POST auth.shop.example/v1/logout':
        return http.Response('', 204);
      case 'POST accounts.shop.example/v1/tokens':
        exchanges++;
        if (!sessionValid) return json(401, {'error': 'invalid_session'});
        final body = jsonDecode(r.body) as Map<String, dynamic>;
        final wanted = body['garage_id'] as String? ?? '';
        if (wanted.isEmpty && memberships.length > 1) {
          return json(409, {'error': 'choose_garage', 'garages': memberships});
        }
        final m = memberships
            .firstWhere((m) => wanted.isEmpty || m['garage_id'] == wanted);
        return json(200, {
          'access_token': 'access-$exchanges',
          'expires_at': accessExpiry.toIso8601String(),
          'garage_id': m['garage_id'],
          'role': m['role'],
          'rights': ['vehicles.read', 'live.record'],
        });
      case 'GET garage.shop.example/v1/garage':
        return json(200, {'id': 'g1', 'name': 'Sofia Tuning'});
      case 'GET vehicles.shop.example/v1/vehicles':
        if (auth != 'Bearer access-$exchanges') return json(401, {});
        return json(200, {
          'vehicles': [
            {
              'id': 'v1',
              'label': 'BMW 535i',
              'make': 'BMW',
              'model': '535i',
              'year': 2013,
              'vin': vin,
              'installed_software': '75P9EJ0B',
              'ecu_model': {'family': 'MEVD17.2.6'},
            }
          ]
        });
      case 'POST vehicles.shop.example/v1/vehicles/v1/live-sessions':
        liveStarts++;
        return json(201, {
          'session': {'id': 'live-1'},
          'telemetry_session': {
            'id': '0123456789abcdef0123456789abcdef',
            'catalog_id': 'mhd.mg1.monitor',
            'catalog_version': 1,
            'vehicle': {'label': 'BMW 535i', 'ecu_family': 'MEVD17.2.6'},
          },
          'warnings': ['no stock iteration yet'],
        });
      case 'POST vehicles.shop.example/v1/vehicles/v1/live-sessions/live-1/end':
        ended.add('live-1');
        return json(200, {});
    }
    return json(404, {'error': 'not_found'});
  });
}

void main() {
  late FakeGarageServer server;
  late FakeSecureStorage storage;
  var now = DateTime.utc(2027, 1, 1, 12);

  GarageAccountRepositoryImpl repo() => GarageAccountRepositoryImpl(
      GarageAccountRemoteDataSourceImpl(client: server.client), storage,
      now: () => now);

  setUp(() {
    server = FakeGarageServer();
    storage = FakeSecureStorage();
    now = DateTime.utc(2027, 1, 1, 12);
  });

  test('normalizes server addresses', () {
    expect(normalizeGarageServer(' shop.example/ '), 'https://shop.example');
    expect(normalizeGarageServer('http://127.0.0.1:8080'),
        'http://127.0.0.1:8080');
    for (final bad in ['', 'ftp://x', 'https://u:p@x', 'https://x?a=1']) {
      expect(() => normalizeGarageServer(bad),
          throwsA(isA<GarageAccountException>()),
          reason: bad);
    }
  });

  test(
      'signs in, keeps the session but never the password, picks a vehicle '
      'and records a live session to it', () async {
    final r = repo();
    final account = await r.signIn(
        server: 'shop.example', username: 'otto', password: 'right-password');
    expect(account.garageName, 'Sofia Tuning');
    expect(account.sessionToken, 'session-1');
    final saved = storage.values[garageAccountStorageKey]!;
    expect(saved, isNot(contains('right-password')));

    final vehicles = await r.vehicles('535');
    expect(vehicles.single.ecuFamily, 'MEVD17.2.6');
    expect(server.requests.last.url.queryParameters['q'], '535');
    await r.selectVehicle(vehicles.single);

    // A fresh start restores the sign-in and the vehicle.
    final restored = repo();
    expect((await restored.restore())!.vehicle!.label, 'BMW 535i');
    final live = await restored.startLiveSession();
    expect(live!.telemetrySession.id, '0123456789abcdef0123456789abcdef');
    expect(live.telemetrySession.vehicle!.label, 'BMW 535i');
    expect(live.warnings, ['no stock iteration yet']);
    await restored.endLiveSession(live);
    expect(server.ended, ['live-1']);
  });

  test('wrong password', () async {
    await expectLater(
        repo()
            .signIn(server: 'shop.example', username: 'otto', password: 'nope'),
        throwsA(isA<GarageAccountException>().having(
            (e) => e.message, 'message', 'wrong username or password')));
    expect(storage.values, isEmpty);
  });

  test('not a garage server', () async {
    await expectLater(
        repo().signIn(
            server: 'elsewhere.example',
            username: 'otto',
            password: 'right-password'),
        throwsA(isA<GarageAccountException>()));
  });

  test('several garages: choose one', () async {
    server.memberships = [
      {'garage_id': 'g1', 'role': 'technician'},
      {'garage_id': 'g2', 'role': 'owner'},
    ];
    final r = repo();
    await expectLater(
        r.signIn(
            server: 'shop.example',
            username: 'otto',
            password: 'right-password'),
        throwsA(isA<GarageChoiceRequired>()
            .having((e) => e.choices.length, 'choices', 2)));
    expect(storage.values, isEmpty);
    final account = await r.signIn(
        server: 'shop.example',
        username: 'otto',
        password: 'right-password',
        garageId: 'g2');
    expect(account.garageId, 'g2');
  });

  test('renews the access token near expiry; a revoked session signs out',
      () async {
    final r = repo();
    await r.signIn(
        server: 'shop.example', username: 'otto', password: 'right-password');
    await r.vehicles('');
    expect(server.exchanges, 1);
    now = now.add(const Duration(minutes: 14, seconds: 30));
    server.accessExpiry = now.add(const Duration(minutes: 15));
    await r.vehicles('');
    expect(server.exchanges, 2);

    now = now.add(const Duration(minutes: 15));
    server.sessionValid = false;
    await expectLater(r.vehicles(''), throwsA(isA<GarageSessionExpired>()));
    expect(storage.values, isEmpty);
    expect(await r.startLiveSession(), isNull);
  });

  test('an expired saved session is forgotten', () async {
    await repo().signIn(
        server: 'shop.example', username: 'otto', password: 'right-password');
    now = DateTime.utc(2027, 2, 1);
    expect(await repo().restore(), isNull);
    expect(storage.values, isEmpty);
  });

  test('no vehicle selected: no live session', () async {
    final r = repo();
    await r.signIn(
        server: 'shop.example', username: 'otto', password: 'right-password');
    expect(await r.startLiveSession(), isNull);
    expect(server.liveStarts, 0);
  });

  test('sign-out ends the session at auth and forgets it', () async {
    final r = repo();
    await r.signIn(
        server: 'shop.example', username: 'otto', password: 'right-password');
    await r.signOut();
    expect(storage.values, isEmpty);
    expect(server.requests.last.url.path, '/v1/logout');
    expect(server.requests.last.headers['authorization'], 'Bearer session-1');
  });
}
