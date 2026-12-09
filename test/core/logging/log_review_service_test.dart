import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:freebeamer_mobile/core/logging/log_review_service.dart';
import 'package:freebeamer_mobile/data/datasources/log_review_remote_data_source.dart';
import 'package:freebeamer_mobile/data/models/device_pairing.dart';

class _Remote implements ILogReviewRemoteDataSource {
  Object? failWith;
  final uploads = <(String relay, String token, Map<String, dynamic> body)>[];

  @override
  Future<void> upload(
      {required String relayUrl,
      required String sessionToken,
      required Map<String, dynamic> body,
      Duration timeout = const Duration(seconds: 30)}) async {
    if (failWith != null) throw failWith!;
    uploads.add((relayUrl, sessionToken, body));
  }
}

DevicePairing _pairing(String id, String relay, DateTime at) => DevicePairing(
    clientId: id,
    displayName: id,
    relayUrl: relay,
    privateKey: Uint8List(32),
    publicKey: Uint8List(32),
    pairedAt: at);

void main() {
  late Directory dir;
  late _Remote remote;
  late List<DevicePairing> pairings;
  late LogReviewService service;
  var auths = 0;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('outbox');
    remote = _Remote();
    auths = 0;
    pairings = [
      _pairing('old', 'https://a', DateTime(2026, 1, 1)),
      _pairing('new', 'https://b', DateTime(2026, 6, 1)),
    ];
    service = LogReviewService(
      remote: remote,
      listPairings: () async => pairings,
      authenticate: (p) async {
        auths++;
        return 'token-${p.clientId}';
      },
      outboxDir: () async => dir,
      retryEvery: const Duration(hours: 1),
    );
  });

  tearDown(() async {
    service.dispose();
    await dir.delete(recursive: true);
  });

  test('offline: logs stay queued, then publish once online', () async {
    remote.failWith = const SocketException('no internet');
    await service.enqueue('line 1', reason: 'session A');
    await service.enqueue('line 2', reason: 'session B');
    expect(await service.flush(), 0);
    expect(service.pending, 2);
    expect(service.lastError, contains('will retry'));

    remote.failWith = null;
    auths = 0;
    expect(await service.flush(), 2);
    expect(service.pending, 0);
    expect(remote.uploads.map((u) => u.$3['text']), ['line 1', 'line 2']);
    expect(auths, 1, reason: 'one session per relay per flush');
    final body = remote.uploads.first.$3;
    expect(body.keys, containsAll(['upload_id', 'reason', 'app_version', 'created_at', 'text']));
    expect(body.containsKey('client_id'), isFalse,
        reason: 'the relay attributes logs from the session, not the body');
  });

  test('goes to the pairing it came from, else the newest pairing', () async {
    await service.enqueue('x', reason: 'r', clientId: 'old');
    await service.enqueue('y', reason: 'r');
    await service.flush();
    expect(remote.uploads.map((u) => (u.$1, u.$2)),
        [('https://a', 'token-old'), ('https://b', 'token-new')]);
  });

  test('a rejected log is dropped instead of retried forever', () async {
    remote.failWith = LogUploadRejected('status 400');
    await service.enqueue('bad', reason: 'r');
    await service.flush();
    expect(service.pending, 0);
  });

  test('not paired yet: nothing is lost', () async {
    pairings = [];
    await service.enqueue('keep me', reason: 'r');
    expect(await service.flush(), 0);
    expect(service.pending, 1);
    expect(service.lastError, 'not paired with a relay yet');
  });

  test('very long logs keep the newest lines', () async {
    final text = 'A' * 10 + 'B' * maxPublishedLogChars;
    await service.enqueue(text, reason: 'r');
    await service.flush();
    final sent = remote.uploads.single.$3['text'] as String;
    expect(sent, startsWith('[earlier lines cut]'));
    expect(sent.contains('A'), isFalse);
  });
}
