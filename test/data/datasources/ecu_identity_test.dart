import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:freebeamer_mobile/core/ecu/ecu_identity_store.dart';
import 'package:freebeamer_mobile/core/logging/connection_log.dart';
import 'package:freebeamer_mobile/data/datasources/doip_data_source.dart';
import 'package:freebeamer_mobile/data/datasources/ecu_identity.dart';

class _FakeLink implements IDoipDataSource {
  final Map<int, List<int>> replies;
  final requests = <List<int>>[];
  _FakeLink(this.replies);

  @override
  Future<Uint8List> sendDiagnostic(Uint8List request,
      {Duration timeout = const Duration(seconds: 2)}) async {
    requests.add(request);
    final did = (request[1] << 8) | request[2];
    final reply = replies[did];
    if (reply == null) throw Exception('timed out');
    return Uint8List.fromList(reply);
  }

  @override
  Future<void> connect(String address, int port,
      {Duration timeout = const Duration(seconds: 2)}) async {}
  @override
  Future<int> activate(int sourceAddress, int activationType,
          {Duration timeout = const Duration(seconds: 2)}) async =>
      0x12;
  @override
  int? get targetAddress => 0x12;
  @override
  Future<void> close() async {}
}

/// SVK: version, prog-dep, count=3, then BTLD, SWFL (program), SWFL (cal).
const _svk = [
  0x62, 0xF1, 0x01, 0x01, 0x01, 0x00, 0x03, //
  0x06, 0x00, 0x00, 0x0A, 0xBC, 0x01, 0x02, 0x03,
  0x08, 0x00, 0x00, 0x0F, 0xEF, 0x81, 0xA0, 0x01,
  0x08, 0x00, 0x00, 0x15, 0xC5, 0x81, 0xA0, 0x07,
];

void main() {
  test('parseSvk formats entries like MHD PRGIDs', () {
    final entries = parseSvk(_svk.sublist(3));
    expect(entries.map((e) => '${e.className} ${e.code}'), [
      'BTLD 00000ABC010203',
      'SWFL 00000FEF81A001',
      'SWFL 000015C581A007',
    ]);
  });

  test('parseSvk rejects data of the wrong shape', () {
    expect(parseSvk([0x01, 0x00, 0x00, 0x05, 0x08]), isEmpty);
    expect(parseSvk([0x01, 0x00, 0x00, 0x01, 0x77, 0, 0, 0, 0, 0, 0, 0]),
        isEmpty);
  });

  test('fills the store as replies arrive and identifies the known DME',
      () async {
    final log = ConnectionLogImpl(writeToFile: false);
    final store = EcuIdentityStore()..startConnecting('192.168.4.1', 6801);
    store.connected('hsfz', 6801, 0x12);
    final link = _FakeLink({
      0xF190: [0x62, 0xF1, 0x90, ...'TESTVIN0000000001'.codeUnits],
      0xF18A: [0x7F, 0x22, 0x31],
      // 0xF197 missing: transport error.
      0xF101: _svk,
    });

    await logEcuIdentity(link, log, store: store);

    expect(link.requests.map((r) => r[0]), everyElement(0x22));
    expect(store.phase, EcuIdentityPhase.done);
    expect(store.vin, 'TESTVIN0000000001');
    expect(store.result(0xF18A)!.error, 'not available (7f 22 31)');
    expect(store.result(0xF197)!.error, startsWith('failed'));
    expect(store.known!.model, 'MEVD17.2.6');
    expect(store.unknownPrograms, isEmpty);
    expect(log.exportText(),
        contains('SVK SWFL 00000FEF81A001 = Bosch MEVD17.2.6 (BMW N55), XDF 00000FEF81A001.xdf'));
  });

  test('an unknown program is reported as missing an XDF', () async {
    final store = EcuIdentityStore()..startConnecting('h', 6801);
    final svk = List<int>.from(_svk)..[19] = 0xEE; // 00000FEF -> 00000FEE
    await logEcuIdentity(_FakeLink({0xF101: svk}),
        ConnectionLogImpl(writeToFile: false),
        store: store);
    expect(store.known, isNull);
    expect(store.unknownPrograms, ['00000FEE81A001']);
  });
}
