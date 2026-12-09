// Helpers for finding a BMW ENET endpoint without scanning every port:
// UDP vehicle identification (HSFZ and DoIP), a quick reachability
// check before any sweep, and a memory of the endpoint that last
// worked for each adapter.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../core/logging/connection_log.dart';
import '../../doip/frame.dart';
import '../../hsfz/frame.dart';

enum EnetProtocol { hsfz, doip }

/// HSFZ control word for vehicle identification (request and reply).
const int hsfzControlVehicleIdent = 0x0011;

/// DoIP vehicle identification request / vehicle announcement payloads.
const int doipPayloadVehicleIdentRequest = 0x0001;
const int doipPayloadVehicleAnnouncement = 0x0004;

/// ISO 13400-2 lets a vehicle identification request use 0xFF ("default")
/// as its protocol version, which every DoIP entity must accept.
const int doipProtocolVersionDefault = 0xFF;

/// One vehicle/gateway that answered UDP vehicle identification.
class EnetAnnouncement {
  /// Where the reply came from: the address to dial.
  final String address;
  final EnetProtocol protocol;
  final String? vin;

  /// HSFZ DIAGADR or DoIP logical address.
  final int? diagAddress;
  final String? mac;

  const EnetAnnouncement(this.address, this.protocol,
      {this.vin, this.diagAddress, this.mac});

  @override
  String toString() => '${protocol.name} at $address'
      '${vin == null ? '' : ', VIN $vin'}'
      '${diagAddress == null ? '' : ', address 0x${diagAddress!.toRadixString(16)}'}'
      '${mac == null ? '' : ', MAC $mac'}';
}

/// Parses one UDP datagram as an HSFZ vehicle identification reply
/// ("DIAGADR10BMWMAC001A37...BMWVINWBA...") or a DoIP vehicle
/// announcement. Returns null for anything else, including our own
/// requests echoed back by a broadcast.
EnetAnnouncement? parseEnetAnnouncement(String address, Uint8List data) {
  if (data.length > hsfzHeaderSize) {
    final view = ByteData.sublistView(data);
    final length = view.getUint32(0, Endian.big);
    final control = view.getUint16(4, Endian.big);
    if (control == hsfzControlVehicleIdent &&
        length == data.length - hsfzHeaderSize) {
      final text = latin1.decode(data.sublist(hsfzHeaderSize));
      final diag = RegExp(r'DIAGADR(\d+)').firstMatch(text)?.group(1);
      return EnetAnnouncement(address, EnetProtocol.hsfz,
          vin: RegExp(r'BMWVIN([A-Z0-9]{17})').firstMatch(text)?.group(1),
          diagAddress: diag == null ? null : int.tryParse(diag),
          mac: RegExp(r'BMWMAC([0-9A-Fa-f]{12})').firstMatch(text)?.group(1));
    }
  }
  if (data.length >= headerSize) {
    try {
      final header = parseHeader(Uint8List.sublistView(data, 0, headerSize));
      final payload = Uint8List.sublistView(data, headerSize);
      if (header.payloadType == doipPayloadVehicleAnnouncement &&
          payload.length >= 19 &&
          payload.length == header.payloadLength) {
        final vin = latin1.decode(payload.sublist(0, 17)).trim();
        return EnetAnnouncement(address, EnetProtocol.doip,
            vin: vin.isEmpty ? null : vin,
            diagAddress: (payload[17] << 8) | payload[18]);
      }
    } on DoipException {
      // not DoIP
    }
  }
  return null;
}

/// Asks [host] (and, with [broadcast], the whole local network) to
/// identify itself over UDP: HSFZ on [hsfzPort], DoIP on [doipPort].
/// Collects replies for [wait]. Never throws: no answer is an empty list.
Future<List<EnetAnnouncement>> discoverEnet(
  String host, {
  int hsfzPort = hsfzControlPort,
  int doipPort = 13400,
  bool broadcast = true,
  Duration wait = const Duration(milliseconds: 1500),
  IConnectionLog log = const NoopConnectionLog(),
}) async {
  final found = <String, EnetAnnouncement>{};
  RawDatagramSocket? socket;
  try {
    socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = broadcast;
    final hsfzRequest = packHsfzFrame(hsfzControlVehicleIdent, const []);
    final doipRequest = packMessage(doipProtocolVersionDefault,
        doipPayloadVehicleIdentRequest, Uint8List(0));
    final targets = <InternetAddress>[
      if (InternetAddress.tryParse(host) case final a?) a,
      if (broadcast) InternetAddress('255.255.255.255'),
    ];
    final done = Completer<void>();
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket!.receive();
      if (datagram == null) return;
      final announcement =
          parseEnetAnnouncement(datagram.address.address, datagram.data);
      if (announcement == null) return;
      final key = '${announcement.address}/${announcement.protocol.name}';
      if (found.containsKey(key)) return;
      found[key] = announcement;
      log.log('enet', 'discovery reply: $announcement');
    }, onError: (_) {}, onDone: () {
      if (!done.isCompleted) done.complete();
    });
    for (final target in targets) {
      for (final (request, port) in [
        (hsfzRequest, hsfzPort),
        (doipRequest, doipPort)
      ]) {
        try {
          socket.send(request, target, port);
        } catch (e) {
          log.log('enet', 'discovery send to ${target.address}:$port failed: $e');
        }
      }
    }
    await Future.any([Future<void>.delayed(wait), done.future]);
  } catch (e) {
    log.log('enet', 'discovery failed: $e');
  } finally {
    socket?.close();
  }
  return found.values.toList();
}

/// Whether anything at [host] answers on TCP: a port that accepts or
/// actively refuses (RST) proves the host is there. Timeouts and
/// "network unreachable" on every port mean it isn't, and a full port
/// sweep would only wait out each timeout in turn.
Future<bool> probeReachable(String host, Iterable<int> ports,
    {Duration timeout = const Duration(milliseconds: 1500)}) async {
  final results = await Future.wait(ports.map((port) async {
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      socket.destroy();
      return true;
    } on SocketException catch (e) {
      return isConnectionRefused(e);
    } catch (_) {
      return false;
    }
  }));
  return results.any((r) => r);
}

bool isConnectionRefused(SocketException e) =>
    const {111, 61, 10061}.contains(e.osError?.errorCode) ||
    e.message.toLowerCase().contains('refused');

/// An endpoint that worked: dial [host]:[port] with [protocol].
class EnetEndpoint {
  final String host;
  final int port;
  final EnetProtocol protocol;
  const EnetEndpoint(this.host, this.port, this.protocol);

  Map<String, dynamic> toJson() =>
      {'host': host, 'port': port, 'protocol': protocol.name};

  static EnetEndpoint? fromJson(Object? json) {
    if (json is! Map) return null;
    final host = json['host'];
    final port = json['port'];
    final protocol = EnetProtocol.values
        .where((p) => p.name == json['protocol'])
        .firstOrNull;
    if (host is! String || port is! int || protocol == null) return null;
    return EnetEndpoint(host, port, protocol);
  }

  @override
  String toString() => '${protocol.name} on $host:$port';
}

/// Remembers, per configured adapter address, the endpoint that last
/// answered, so an adapter on a custom port is only searched for once.
abstract class IEnetEndpointMemory {
  Future<EnetEndpoint?> recall(String adapter);
  Future<void> remember(String adapter, EnetEndpoint endpoint);
}

class InMemoryEnetEndpointMemory implements IEnetEndpointMemory {
  final Map<String, EnetEndpoint> entries = {};
  @override
  Future<EnetEndpoint?> recall(String adapter) async => entries[adapter];
  @override
  Future<void> remember(String adapter, EnetEndpoint endpoint) async =>
      entries[adapter] = endpoint;
}

/// Stores the endpoints as JSON in the app's documents folder. Storage
/// failures are swallowed: memory is an optimisation, never a reason a
/// connection fails.
class FileEnetEndpointMemory implements IEnetEndpointMemory {
  final Future<Directory> Function() _directory;
  FileEnetEndpointMemory({Future<Directory> Function()? directory})
      : _directory = directory ?? getApplicationDocumentsDirectory;

  Future<File> _file() async =>
      File('${(await _directory()).path}/enet_endpoints.json');

  Future<Map<String, dynamic>> _read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return {};
      final json = jsonDecode(await file.readAsString());
      return json is Map<String, dynamic> ? json : {};
    } catch (_) {
      return {};
    }
  }

  @override
  Future<EnetEndpoint?> recall(String adapter) async =>
      EnetEndpoint.fromJson((await _read())[adapter]);

  @override
  Future<void> remember(String adapter, EnetEndpoint endpoint) async {
    try {
      final all = await _read();
      all[adapter] = endpoint.toJson();
      await (await _file()).writeAsString(jsonEncode(all));
    } catch (_) {}
  }
}
