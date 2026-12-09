import 'package:flutter/foundation.dart';

/// Where the identification of the current/last connection stands.
enum EcuIdentityPhase { idle, connecting, connected, reading, done, failed }

/// One ReadDataByIdentifier result, as it arrived.
class EcuDidResult {
  final int did;
  final String name;

  /// Full reply data after the 62 xx xx header, or null if not available.
  final List<int>? data;
  final String? ascii;

  /// Why there's no data (negative response or transport error).
  final String? error;

  const EcuDidResult(this.did, this.name,
      {this.data, this.ascii, this.error});

  String get didHex => did.toRadixString(16).toUpperCase().padLeft(4, '0');
}

/// One software/hardware module from the DME's SVK (DID 0xF101): a BMW
/// process class (SWFL = program, CAFD = coding, BTLD = bootloader, ...),
/// a 4-byte ID and a 3-byte version.
///
/// [code] is formatted the way MHD names files and log headers
/// ("#Ecu PRGID: 00000FEF81A001"): 8 hex digits of ID + 6 of version.
/// The SVK byte layout is taken from open-source BMW tooling and has not
/// been confirmed against the owner's car yet; the raw hex is always
/// shown alongside it.
class SvkEntry {
  final int processClass;
  final int id;
  final int main;
  final int sub;
  final int patch;
  const SvkEntry(this.processClass, this.id, this.main, this.sub, this.patch);

  String get className =>
      svkProcessClasses[processClass] ??
      '0x${processClass.toRadixString(16).padLeft(2, '0')}';

  String get code => '${_h(id, 8)}${_h(main, 2)}${_h(sub, 2)}${_h(patch, 2)}';

  static String _h(int v, int w) => v.toRadixString(16).toUpperCase().padLeft(w, '0');
}

const svkProcessClasses = <int, String>{
  0x01: 'HWEL',
  0x02: 'HWAP',
  0x03: 'HWFR',
  0x05: 'CAFD',
  0x06: 'BTLD',
  0x08: 'SWFL',
  0x09: 'SWFF',
  0x0A: 'SWPF',
  0x0B: 'ONPS',
  0x0F: 'FAFP',
  0x1A: 'TLRT',
  0x1B: 'TPRG',
  0x1C: 'BLUP',
  0x1D: 'FLUP',
};

/// What this app knows about a DME program (PRGID): make/model and
/// whether an XDF exists for it. Keyed by the full 14-digit [SvkEntry.code].
class KnownDmeSoftware {
  final String make;
  final String model;
  final String engine;
  final String? xdf;
  const KnownDmeSoftware(this.make, this.model, this.engine, {this.xdf});
}

/// Evidence: owner's MHD logs ("#Ecu PRGID: 00000FEF81A001",
/// "#Ecu CALID: 000015C581A007") and the stock bin, which identifies as
/// Bosch MEVD17.2.6, N55, software 75P9EJ0B. Add entries as XDFs arrive.
const knownDmeSoftware = <String, KnownDmeSoftware>{
  '00000FEF81A001': KnownDmeSoftware('Bosch', 'MEVD17.2.6', 'BMW N55',
      xdf: '00000FEF81A001.xdf'),
};

/// Known calibration IDs (CALID), for display only.
const knownCalibrations = <String>{'000015C581A007'};

/// Live, app-wide record of the DME identification for the current (or
/// most recent) connection. The ENET data source fills it in step by
/// step; the DME identity screen listens to it. Kept after the session
/// ends so it can still be read when streaming fails.
class EcuIdentityStore extends ChangeNotifier {
  EcuIdentityPhase phase = EcuIdentityPhase.idle;
  String? host;
  int? port;
  String? protocol;
  int? target;
  String? failure;
  final List<EcuDidResult> results = [];
  List<SvkEntry> svk = const [];
  DateTime? updatedAt;

  void startConnecting(String host, int port) {
    this.host = host;
    this.port = port;
    protocol = null;
    target = null;
    failure = null;
    results.clear();
    svk = const [];
    _set(EcuIdentityPhase.connecting);
  }

  void connected(String protocol, int port, int target) {
    this.protocol = protocol;
    this.port = port;
    this.target = target;
    _set(EcuIdentityPhase.connected);
  }

  void startReading() => _set(EcuIdentityPhase.reading);

  void addResult(EcuDidResult result) {
    results.add(result);
    if (result.did == 0xF101 && result.data != null) {
      svk = parseSvk(result.data!);
    }
    _set(phase);
  }

  void finished() => _set(EcuIdentityPhase.done);

  void failed(String message) {
    failure = message;
    _set(EcuIdentityPhase.failed);
  }

  void _set(EcuIdentityPhase p) {
    phase = p;
    updatedAt = DateTime.now();
    notifyListeners();
  }

  EcuDidResult? result(int did) {
    for (final r in results) {
      if (r.did == did) return r;
    }
    return null;
  }

  String? get vin => result(0xF190)?.ascii;

  /// Program entries (SWFL) — the PRGID/CALID candidates.
  List<SvkEntry> get programs =>
      svk.where((e) => e.processClass == 0x08).toList();

  /// The first SWFL this app has a record for, if any.
  KnownDmeSoftware? get known {
    for (final e in programs) {
      final k = knownDmeSoftware[e.code];
      if (k != null) return k;
    }
    return null;
  }

  /// SWFL codes that are neither a known program nor a known calibration:
  /// the ones an XDF would be needed for.
  List<String> get unknownPrograms => programs
      .map((e) => e.code)
      .where((c) =>
          !knownDmeSoftware.containsKey(c) && !knownCalibrations.contains(c))
      .toList();
}

/// Parses SVK reply data (after 62 F1 01): version, programming
/// dependencies, 2-byte entry count, then [count] 8-byte entries at the
/// end. Returns an empty list if the data doesn't fit that shape.
List<SvkEntry> parseSvk(List<int> data) {
  if (data.length < 4) return const [];
  final count = (data[2] << 8) | data[3];
  final need = count * 8;
  if (count == 0 || data.length < 4 + need) return const [];
  final start = data.length - need;
  final entries = <SvkEntry>[];
  for (var i = 0; i < count; i++) {
    final o = start + i * 8;
    final id =
        (data[o + 1] << 24) | (data[o + 2] << 16) | (data[o + 3] << 8) | data[o + 4];
    entries.add(SvkEntry(data[o], id, data[o + 5], data[o + 6], data[o + 7]));
  }
  if (entries.any((e) => !svkProcessClasses.containsKey(e.processClass))) {
    return const [];
  }
  return entries;
}
