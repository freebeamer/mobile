import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../core/ecu/ecu_identity_store.dart';
import '../../core/logging/connection_log.dart';
import '../../doip/frame.dart';
import '../../doip/payload_types.dart';
import '../../hsfz/frame.dart';
import 'doip_data_source.dart';
import 'ecu_identity.dart';
import 'enet_discovery.dart';
import 'hsfz_data_source.dart';

export 'enet_discovery.dart'
    show EnetProtocol, EnetEndpoint, EnetAnnouncement, IEnetEndpointMemory;

/// Settings for the fallback search. Mirrors pkg/enet.Options.
class EnetScanOptions {
  /// Ports tried, in order, after the requested one fails.
  final List<int> knownPorts;

  /// Ports never probed. 5377 is MHD's own channel to its adapter
  /// (observed 2026-11-27): not the car, and our frames could disturb it.
  final Set<int> skipPorts;

  /// Ports swept for open TCP services (null = 1-65535).
  final List<int>? sweepPorts;
  final Duration sweepTimeout;
  final int sweepConcurrency;
  final Duration sweepDeadline;

  /// UDP vehicle identification before the known ports.
  final bool discover;
  final bool discoverBroadcast;
  final Duration discoverWait;
  final int hsfzDiscoveryPort;
  final int doipDiscoveryPort;

  /// TCP ports dialled for a gateway found by discovery.
  final int hsfzPort;
  final int doipPort;

  /// Before sweeping, check that the host answers at all (see
  /// probeReachable) and stop with a clear error if it doesn't.
  final bool checkReachable;
  final List<int> reachabilityPorts;
  final Duration reachabilityTimeout;

  /// Turns the whole fallback off: only the requested port is tried.
  final bool enabled;

  const EnetScanOptions({
    this.knownPorts = const [
      hsfzDefaultTcpPort,
      defaultTcpPort,
      hsfzControlPort
    ],
    this.skipPorts = const {5377},
    this.sweepPorts,
    this.sweepTimeout = const Duration(milliseconds: 400),
    this.sweepConcurrency = 64,
    this.sweepDeadline = const Duration(seconds: 90),
    this.discover = true,
    this.discoverBroadcast = true,
    this.discoverWait = const Duration(milliseconds: 1500),
    this.hsfzDiscoveryPort = hsfzControlPort,
    this.doipDiscoveryPort = defaultTcpPort,
    this.hsfzPort = hsfzDefaultTcpPort,
    this.doipPort = defaultTcpPort,
    this.checkReachable = true,
    this.reachabilityPorts = const [
      80, 443, 22, 23, 53, 8080, 35000, //
      hsfzDefaultTcpPort, defaultTcpPort, hsfzControlPort
    ],
    this.reachabilityTimeout = const Duration(milliseconds: 1500),
    this.enabled = true,
  });
}

/// Connects to a BMW ENET endpoint without the caller knowing the
/// protocol or port. Mirrors pkg/enet.Connect.
///
/// [connect] only records host and port. [activate] then tries, stopping
/// at the first port where an ECU answers:
///  1. the requested port (HSFZ first, or DoIP first on 13400);
///  2. the endpoint that last worked for this adapter, if remembered;
///  3. gateways that answer UDP vehicle identification (HSFZ/DoIP);
///  4. the other known ENET ports;
///  5. if no TCP dial so far reached the host, a quick reachability
///     check: an unreachable host fails here instead of being swept;
///  6. a sweep of the host for open TCP ports, probing each.
/// The endpoint that answers is remembered for next time.
class EnetDataSourceImpl implements IDoipDataSource {
  final IDoipDataSource _doip;
  final HsfzDataSourceImpl _hsfz;
  final IConnectionLog _log;
  final EcuIdentityStore? _identity;
  final IEnetEndpointMemory? _memory;
  final EnetScanOptions scan;

  String? _host;
  int _port = hsfzDefaultTcpPort;
  Duration _dialTimeout = const Duration(seconds: 2);
  IDoipDataSource? _active;

  /// What the last successful [activate] found.
  EnetProtocol? protocol;
  int? activePort;
  String? activeHost;
  bool scanned = false;

  /// UDP discovery replies from the last [activate] (empty if it didn't run).
  List<EnetAnnouncement> discovered = const [];

  EnetDataSourceImpl({
    required IDoipDataSource doip,
    required HsfzDataSourceImpl hsfz,
    IConnectionLog log = const NoopConnectionLog(),
    EcuIdentityStore? identity,
    IEnetEndpointMemory? memory,
    this.scan = const EnetScanOptions(),
  })  : _doip = doip,
        _hsfz = hsfz,
        _log = log,
        _identity = identity,
        _memory = memory;

  @override
  int? get targetAddress => _active?.targetAddress;

  @override
  Future<void> connect(String address, int port,
      {Duration timeout = const Duration(seconds: 2)}) async {
    await close();
    _host = address;
    _port = port;
    _dialTimeout = timeout;
  }

  @override
  Future<int> activate(int sourceAddress, int activationType,
      {Duration timeout = const Duration(seconds: 2)}) async {
    final host = _host;
    if (host == null) throw DoipException('not connected; call connect first');
    final search = _Search(host);

    Future<int?> tryPort(String dialHost, int port,
        {EnetProtocol? first}) async {
      search.tried.add('$dialHost:$port');
      final preferred = first ??
          (port == defaultTcpPort ? EnetProtocol.doip : EnetProtocol.hsfz);
      final order = [
        preferred,
        ...EnetProtocol.values.where((p) => p != preferred)
      ];
      for (final p in order) {
        final source = p == EnetProtocol.hsfz ? _hsfz : _doip;
        try {
          await source.connect(dialHost, port, timeout: _dialTimeout);
        } catch (e) {
          // HSFZ and DoIP dial the same TCP port: if the dial itself
          // failed, the other protocol can't do better.
          await source.close();
          if (e is SocketException && isConnectionRefused(e)) {
            search.reachable = true;
          }
          _fail(search, dialHost, port, p, '$e', null);
          break;
        }
        search.reachable = true;
        try {
          final target = await source.activate(sourceAddress, activationType,
              timeout: timeout);
          _active = source;
          protocol = p;
          activePort = port;
          activeHost = dialHost;
          _log.log('enet',
              'connected: ${p.name} on ${dialHost == host ? '' : '$dialHost:'}port $port, target 0x${target.toRadixString(16)}');
          _identity?.connected(p.name, port, target);
          await _memory?.remember(host, EnetEndpoint(dialHost, port, p));
          await logEcuIdentity(source, _log, store: _identity);
          return target;
        } catch (e) {
          await source.close();
          _fail(search, dialHost, port, p, _message(e), e);
        }
      }
      return null;
    }

    scanned = false;
    discovered = const [];
    _identity?.startConnecting(host, _port);
    try {
      return await _search(host, search, tryPort);
    } catch (e) {
      _identity?.failed(e is DoipException ? e.message : '$e');
      rethrow;
    }
  }

  void _fail(_Search search, String dialHost, int port, EnetProtocol p,
      String message, Object? error) {
    final where = dialHost == search.host ? 'port $port' : '$dialHost:$port';
    _log.log('enet', '$where ${p.name}: $message');
    search.failures.add('$where ${p.name}: $message');
    final spokeIt = (error is HsfzException && error.identified) ||
        (error is DoipException &&
            error.message.startsWith('routing activation denied'));
    if (spokeIt) search.identified.add('$where speaks ${p.name} but: $message');
  }

  static String _message(Object e) => e is HsfzException
      ? e.message
      : e is DoipException
          ? e.message
          : '$e';

  Future<int> _search(
      String host,
      _Search search,
      Future<int?> Function(String, int, {EnetProtocol? first})
          tryPort) async {
    bool tried(String h, int port) => search.tried.contains('$h:$port');

    _log.log('enet', 'trying $host:$_port (auto-detect)');
    final direct = await tryPort(host, _port);
    if (direct != null) return direct;
    if (!scan.enabled) throw _notFound(search, null);

    scanned = true;

    final remembered = await _memory?.recall(host);
    if (remembered != null && !tried(remembered.host, remembered.port)) {
      _log.log('enet', 'fallback: trying remembered endpoint $remembered');
      final target = await tryPort(remembered.host, remembered.port,
          first: remembered.protocol);
      if (target != null) return target;
    }

    if (scan.discover) {
      _log.log('enet',
          'fallback: UDP vehicle identification (HSFZ ${scan.hsfzDiscoveryPort}, DoIP ${scan.doipDiscoveryPort})');
      discovered = await discoverEnet(host,
          hsfzPort: scan.hsfzDiscoveryPort,
          doipPort: scan.doipDiscoveryPort,
          broadcast: scan.discoverBroadcast,
          wait: scan.discoverWait,
          log: _log);
      _log.log('enet', 'discovery: ${discovered.length} reply(ies)');
      for (final a in discovered) {
        if (a.address == host) search.reachable = true;
        final port =
            a.protocol == EnetProtocol.hsfz ? scan.hsfzPort : scan.doipPort;
        if (tried(a.address, port)) continue;
        final target = await tryPort(a.address, port, first: a.protocol);
        if (target != null) return target;
      }
    }

    for (final port in scan.knownPorts) {
      if (tried(host, port)) continue;
      _log.log('enet', 'fallback: trying known ENET port $port');
      final target = await tryPort(host, port);
      if (target != null) return target;
    }

    if (scan.checkReachable && !search.reachable) {
      final ports = scan.reachabilityPorts
          .where((p) => !scan.skipPorts.contains(p))
          .toList();
      _log.log('enet', 'checking $host is reachable (ports $ports)');
      if (!await probeReachable(host, ports,
          timeout: scan.reachabilityTimeout)) {
        throw await _unreachable(host);
      }
      _log.log('enet', '$host is reachable');
    }

    _log.log('enet', 'fallback: sweeping $host for open TCP ports');
    final open = await _sweep(host, search.tried);
    _log.log('enet', 'sweep found ${open.length} open port(s): $open');
    for (final port in open) {
      final target = await tryPort(host, port);
      if (target != null) return target;
    }
    throw _notFound(search, open);
  }

  @override
  Future<Uint8List> sendDiagnostic(Uint8List request,
      {Duration timeout = const Duration(seconds: 2)}) {
    final active = _active;
    if (active == null) {
      throw DoipException('not activated; call activate first');
    }
    return active.sendDiagnostic(request, timeout: timeout);
  }

  @override
  Future<void> close() async {
    await _active?.close();
    _active = null;
    protocol = null;
    activePort = null;
    activeHost = null;
  }

  Future<List<int>> _sweep(String host, Set<String> tried) async {
    final ports = (scan.sweepPorts ?? List<int>.generate(65535, (i) => i + 1))
        .where((p) => !tried.contains('$host:$p') && !scan.skipPorts.contains(p))
        .toList();
    final open = <int>[];
    final deadline = DateTime.now().add(scan.sweepDeadline);
    var next = 0;
    var checked = 0;
    Future<void> worker() async {
      while (next < ports.length) {
        if (DateTime.now().isAfter(deadline)) return;
        final port = ports[next++];
        try {
          final socket =
              await Socket.connect(host, port, timeout: scan.sweepTimeout);
          socket.destroy();
          open.add(port);
        } catch (_) {
          // closed or filtered
        }
        if (++checked % 5000 == 0) {
          _log.log('enet', 'sweep: $checked/${ports.length} ports checked');
        }
      }
    }

    await Future.wait(List.generate(scan.sweepConcurrency, (_) => worker()));
    if (next < ports.length) {
      _log.log('enet',
          'sweep stopped at the ${scan.sweepDeadline.inSeconds}s deadline');
    }
    open.sort();
    return open;
  }

  Future<Exception> _unreachable(String host) async {
    var addresses = '';
    try {
      final ips = (await NetworkInterface.list(
              includeLoopback: false, type: InternetAddressType.IPv4))
          .expand((i) => i.addresses.map((a) => '${i.name} ${a.address}'))
          .toList();
      addresses = ips.isEmpty ? ' (phone has no IPv4 address)' : ' (phone: ${ips.join(', ')})';
    } catch (_) {}
    return DoipException(
        'adapter $host is not reachable: no TCP port answered or refused and '
        'no UDP discovery reply — is the phone joined to the adapter Wi-Fi?'
        '$addresses');
  }

  Exception _notFound(_Search search, List<int>? open) {
    final parts = [
      'no HSFZ or DoIP diagnostic service found on ${search.host}',
      ...search.identified,
      if (search.failures.isNotEmpty) search.failures.first,
      open == null
          ? 'fallback scan disabled'
          : 'sweep found open port(s) $open, none answered as HSFZ or DoIP',
    ];
    return DoipException(parts.join('; '));
  }
}

/// Bookkeeping for one [EnetDataSourceImpl.activate] call.
class _Search {
  final String host;
  final Set<String> tried = {};
  final List<String> failures = [];
  final List<String> identified = [];

  /// Some TCP dial to [host] connected or was refused, or [host] answered
  /// discovery: it is on the network, so a sweep can find something.
  bool reachable = false;

  _Search(this.host);
}
