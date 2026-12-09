import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:freebeamer_mobile/data/datasources/doip_data_source.dart';
import 'package:freebeamer_mobile/core/logging/connection_log.dart';
import 'package:freebeamer_mobile/data/datasources/enet_data_source.dart';
import 'package:freebeamer_mobile/data/datasources/enet_discovery.dart';
import 'package:freebeamer_mobile/hsfz/frame.dart';
import 'package:freebeamer_mobile/data/datasources/hsfz_data_source.dart';
import 'package:freebeamer_mobile/doip/frame.dart';
import 'package:freebeamer_mobile/doip/payload_types.dart';

import 'hsfz_data_source_test.dart' show fakeHsfzGateway;

/// A fake DoIP entity answering routing activation as 0x0010; silent for
/// anything else (e.g. an HSFZ probe), like a real entity would be.
Future<ServerSocket> fakeDoipEntity() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) {
    socket.done.catchError((_) {});
    final buffer = <int>[];
    socket.listen((chunk) {
      buffer.addAll(chunk);
      if (buffer.length < headerSize) return;
      final DoipHeader header;
      try {
        header = parseHeader(Uint8List.fromList(buffer.sublist(0, headerSize)));
      } on DoipException {
        return; // not DoIP (e.g. an HSFZ probe): ignore it, as a real entity would
      }
      if (header.payloadType != payloadRoutingActivationRequest) return;
      if (buffer.length < headerSize + header.payloadLength) return;
      final body =
          buffer.sublist(headerSize, headerSize + header.payloadLength);
      socket.add(packMessage(
          protocolVersion2012,
          payloadRoutingActivationResponse,
          Uint8List.fromList(
              [body[0], body[1], 0x00, 0x10, routingSuccess, 0, 0, 0, 0])));
    }, onError: (_) {});
  });
  return server;
}

Future<ServerSocket> junkService() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((s) {
    s.listen((_) {}, onError: (_) {});
    s.done.catchError((_) {});
    s.add(Uint8List.fromList('HTTP/1.0 400 Bad\r\n\r\n'.codeUnits));
  });
  return server;
}

/// A localhost port with nothing listening.
Future<int> closedPort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

EnetDataSourceImpl enet(
        {List<int>? sweep,
        bool scan = true,
        IEnetEndpointMemory? memory,
        IConnectionLog? log}) =>
    EnetDataSourceImpl(
      doip: DoipDataSourceImpl(),
      hsfz: HsfzDataSourceImpl(),
      memory: memory,
      log: log ?? const NoopConnectionLog(),
      scan: EnetScanOptions(
        knownPorts: const [],
        sweepPorts: sweep ?? const [],
        sweepTimeout: const Duration(milliseconds: 200),
        discover: false,
        enabled: scan,
      ),
    );

const probe = Duration(milliseconds: 300);

void main() {
  test('HSFZ on the requested port: no scan', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final link = enet();
    await link.connect('127.0.0.1', server.port);
    expect(
        await link.activate(0x0E00, activationDefault, timeout: probe), 0x12);
    expect(link.protocol, EnetProtocol.hsfz);
    expect(link.scanned, isFalse);
    expect(await link.sendDiagnostic(Uint8List.fromList([0x2C, 0x88, 0x01])),
        [0x62, 0x2C, 0x88, 0x01]);
    await link.close();
  });

  test('falls back to the sweep when the requested port is closed', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final link = enet(sweep: [await closedPort(), server.port]);
    await link.connect('127.0.0.1', await closedPort());
    expect(
        await link.activate(0x0E00, activationDefault, timeout: probe), 0x12);
    expect(link.activePort, server.port);
    expect(link.scanned, isTrue);
    await link.close();
  });

  test('detects DoIP after the HSFZ probe gets no answer', () async {
    final server = await fakeDoipEntity();
    addTearDown(server.close);
    final link = enet();
    await link.connect('127.0.0.1', server.port);
    expect(
        await link.activate(0x0E00, activationDefault, timeout: probe), 0x0010);
    expect(link.protocol, EnetProtocol.doip);
    await link.close();
  });

  test('reports the open ports when nothing answers', () async {
    final junk = await junkService();
    addTearDown(junk.close);
    final link = enet(sweep: [junk.port]);
    await link.connect('127.0.0.1', await closedPort());
    await expectLater(
      link.activate(0x0E00, activationDefault, timeout: probe),
      throwsA(isA<DoipException>().having((e) => e.message, 'message',
          contains('open port(s) [${junk.port}]'))),
    );
  });

  test('an HSFZ gateway with a silent ECU is named in the error', () async {
    final server = await fakeHsfzGateway(ecuAnswers: false);
    addTearDown(server.close);
    final link = enet(scan: false);
    await link.connect('127.0.0.1', server.port);
    await expectLater(
      link.activate(0x0E00, activationDefault, timeout: probe),
      throwsA(isA<DoipException>()
          .having((e) => e.message, 'message', contains('speaks hsfz but'))),
    );
  });

  test('scanning disabled: only the requested port is tried', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final link = enet(sweep: [server.port], scan: false);
    await link.connect('127.0.0.1', await closedPort());
    await expectLater(link.activate(0x0E00, activationDefault, timeout: probe),
        throwsA(isA<DoipException>()));
  });

  test('skip ports are never probed', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final link = EnetDataSourceImpl(
      doip: DoipDataSourceImpl(),
      hsfz: HsfzDataSourceImpl(),
      scan: EnetScanOptions(
          knownPorts: const [],
          sweepPorts: [server.port],
          skipPorts: {server.port}),
    );
    await link.connect('127.0.0.1', await closedPort());
    await expectLater(link.activate(0x0E00, activationDefault, timeout: probe),
        throwsA(isA<DoipException>()));
  });

  group('discovery', discoveryTests);
  group('endpoint memory', memoryTests);
  group('reachability', reachabilityTests);
}

/// A UDP responder on localhost that answers any datagram with [reply].
Future<RawDatagramSocket> udpResponder(List<int> reply) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    final d = socket.receive();
    if (d == null) return;
    socket.send(reply, d.address, d.port);
  });
  return socket;
}

List<int> hsfzIdentReply(String text) =>
    packHsfzFrame(hsfzControlVehicleIdent, text.codeUnits);

List<int> doipAnnouncement(String vin, int logical) => packMessage(
    protocolVersion2012,
    doipPayloadVehicleAnnouncement,
    Uint8List.fromList([
      ...vin.codeUnits,
      logical >> 8, logical & 0xFF,
      ...List.filled(12, 0), // EID + GID
      0x00, // further action
    ]));

void discoveryTests() {
  test('parses an HSFZ vehicle identification reply', () {
    final a = parseEnetAnnouncement('192.168.4.1',
        Uint8List.fromList(hsfzIdentReply(
            'DIAGADR10BMWMAC001A37ABCDEFBMWVINWBAFR1C50BC123456')))!;
    expect(a.protocol, EnetProtocol.hsfz);
    expect(a.vin, 'WBAFR1C50BC123456');
    expect(a.diagAddress, 10);
    expect(a.mac, '001A37ABCDEF');
  });

  test('our own requests echoed by a broadcast are not announcements', () {
    expect(
        parseEnetAnnouncement('192.168.4.4',
            packHsfzFrame(hsfzControlVehicleIdent, const [])),
        isNull);
    expect(
        parseEnetAnnouncement(
            '192.168.4.4',
            packMessage(doipProtocolVersionDefault,
                doipPayloadVehicleIdentRequest, Uint8List(0))),
        isNull);
  });

  test('HSFZ discovery reply leads to the gateway port', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final udp = await udpResponder(
        hsfzIdentReply('DIAGADR10BMWVINWBAFR1C50BC123456'));
    addTearDown(udp.close);
    final link = EnetDataSourceImpl(
      doip: DoipDataSourceImpl(),
      hsfz: HsfzDataSourceImpl(),
      scan: EnetScanOptions(
        knownPorts: const [],
        sweepPorts: const [],
        discoverBroadcast: false,
        discoverWait: const Duration(milliseconds: 300),
        hsfzDiscoveryPort: udp.port,
        doipDiscoveryPort: await closedPort(),
        hsfzPort: server.port,
      ),
    );
    await link.connect('127.0.0.1', await closedPort());
    expect(
        await link.activate(0x0E00, activationDefault, timeout: probe), 0x12);
    expect(link.activePort, server.port);
    expect(link.discovered.single.vin, 'WBAFR1C50BC123456');
    await link.close();
  });

  test('DoIP announcement leads to the DoIP port', () async {
    final server = await fakeDoipEntity();
    addTearDown(server.close);
    final udp = await udpResponder(doipAnnouncement('WBA5A31000G123456', 0x10));
    addTearDown(udp.close);
    final link = EnetDataSourceImpl(
      doip: DoipDataSourceImpl(),
      hsfz: HsfzDataSourceImpl(),
      scan: EnetScanOptions(
        knownPorts: const [],
        sweepPorts: const [],
        discoverBroadcast: false,
        discoverWait: const Duration(milliseconds: 300),
        hsfzDiscoveryPort: await closedPort(),
        doipDiscoveryPort: udp.port,
        doipPort: server.port,
      ),
    );
    await link.connect('127.0.0.1', await closedPort());
    expect(await link.activate(0x0E00, activationDefault, timeout: probe),
        0x0010);
    expect(link.protocol, EnetProtocol.doip);
    expect(link.discovered.single.diagAddress, 0x10);
    await link.close();
  });
}

void memoryTests() {
  test('the remembered endpoint is tried before any sweep', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final memory = InMemoryEnetEndpointMemory();
    await memory.remember(
        '127.0.0.1', EnetEndpoint('127.0.0.1', server.port, EnetProtocol.hsfz));
    final log = ConnectionLogImpl(writeToFile: false);
    final link = enet(memory: memory, log: log);
    await link.connect('127.0.0.1', await closedPort());
    expect(
        await link.activate(0x0E00, activationDefault, timeout: probe), 0x12);
    expect(link.activePort, server.port);
    expect(log.exportText(), contains('remembered endpoint'));
    expect(log.exportText(), isNot(contains('sweeping')));
    await link.close();
  });

  test('a port found by the sweep is remembered', () async {
    final server = await fakeHsfzGateway();
    addTearDown(server.close);
    final memory = InMemoryEnetEndpointMemory();
    final link = enet(sweep: [server.port], memory: memory);
    await link.connect('127.0.0.1', await closedPort());
    await link.activate(0x0E00, activationDefault, timeout: probe);
    final saved = memory.entries['127.0.0.1']!;
    expect((saved.port, saved.protocol), (server.port, EnetProtocol.hsfz));
    await link.close();
  });

  test('file memory survives a new instance', () async {
    final dir = await Directory.systemTemp.createTemp('enet_memory');
    addTearDown(() => dir.delete(recursive: true));
    await FileEnetEndpointMemory(directory: () async => dir).remember(
        '192.168.4.1', const EnetEndpoint('192.168.4.1', 6801, EnetProtocol.hsfz));
    final back =
        await FileEnetEndpointMemory(directory: () async => dir).recall('192.168.4.1');
    expect((back!.host, back.port, back.protocol),
        ('192.168.4.1', 6801, EnetProtocol.hsfz));
  });
}

void reachabilityTests() {
  test('an unreachable adapter fails fast instead of being swept', () async {
    final log = ConnectionLogImpl(writeToFile: false);
    final link = EnetDataSourceImpl(
      doip: DoipDataSourceImpl(),
      hsfz: HsfzDataSourceImpl(),
      log: log,
      scan: const EnetScanOptions(
        knownPorts: [],
        sweepPorts: [1, 2, 3],
        discoverBroadcast: false,
        discoverWait: Duration(milliseconds: 200),
        reachabilityTimeout: Duration(milliseconds: 300),
      ),
    );
    // TEST-NET-1: never routed, so every dial times out or is unreachable.
    await link.connect('192.0.2.1', 6801,
        timeout: const Duration(milliseconds: 300));
    final started = DateTime.now();
    await expectLater(
      link.activate(0x0E00, activationDefault, timeout: probe),
      throwsA(isA<DoipException>()
          .having((e) => e.message, 'message', contains('not reachable'))),
    );
    expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 5)));
    expect(log.exportText(), isNot(contains('sweeping')));
  });

  test('a refused dial counts as reachable, so the sweep still runs', () async {
    final log = ConnectionLogImpl(writeToFile: false);
    final link = enet(sweep: [await closedPort()], log: log);
    await link.connect('127.0.0.1', await closedPort());
    await expectLater(link.activate(0x0E00, activationDefault, timeout: probe),
        throwsA(isA<DoipException>()));
    expect(log.exportText(), contains('sweeping'));
    expect(log.exportText(), isNot(contains('checking 127.0.0.1 is reachable')));
  });
}
