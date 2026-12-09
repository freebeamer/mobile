import 'dart:convert';
import 'dart:typed_data';

import '../../core/ecu/ecu_identity_store.dart';
import '../../core/logging/connection_log.dart';
import 'doip_data_source.dart';

/// Read-only UDS ReadDataByIdentifier (0x22) requests made once per
/// connection, so the app shows which DME and software the car actually
/// runs — needed to know whether a given XDF/A2L matches it.
///
/// None of these write anything or change the ECU's session.
const ecuIdentityDids = <int, String>{
  0xF190: 'VIN',
  0xF18A: 'Supplier',
  0xF197: 'System name',
  0xF101: 'SVK (installed software)',
};

/// Sends each of [ecuIdentityDids], logging every reply (full hex, plus
/// ASCII where printable) and reporting it to [store] as it arrives.
/// Best effort: a refusal or timeout is recorded and skipped, never
/// thrown — identification must not block streaming.
Future<void> logEcuIdentity(IDoipDataSource link, IConnectionLog log,
    {EcuIdentityStore? store,
    Duration timeout = const Duration(seconds: 2)}) async {
  log.log('ident', 'reading ECU identification (read-only, service 0x22)');
  store?.startReading();
  for (final entry in ecuIdentityDids.entries) {
    final did = entry.key;
    final name = entry.value;
    final didHex = did.toRadixString(16).toUpperCase();
    EcuDidResult result;
    try {
      final reply = await link.sendDiagnostic(
          Uint8List.fromList([0x22, did >> 8, did & 0xFF]),
          timeout: timeout);
      if (reply.length >= 3 &&
          reply[0] == 0x62 &&
          reply[1] == did >> 8 &&
          reply[2] == (did & 0xFF)) {
        final data = reply.sublist(3);
        final text = printableAscii(data);
        log.log('ident', '$didHex $name: ${hex(data, max: 4096)}');
        if (text != null) log.log('ident', '$didHex $name (ascii): $text');
        result = EcuDidResult(did, name, data: data, ascii: text);
      } else {
        final why = 'not available (${hex(reply)})';
        log.log('ident', '$didHex $name: $why');
        result = EcuDidResult(did, name, error: why);
      }
    } catch (e) {
      log.log('ident', '$didHex $name: failed: $e');
      result = EcuDidResult(did, name, error: 'failed: $e');
    }
    store?.addResult(result);
    if (did == 0xF101 && result.data != null) {
      final entries = parseSvk(result.data!);
      if (entries.isEmpty) {
        log.log('ident', 'SVK layout not recognised; raw hex above');
      }
      for (final e in entries) {
        final k = knownDmeSoftware[e.code];
        log.log(
            'ident',
            'SVK ${e.className} ${e.code}'
                '${k == null ? '' : ' = ${k.make} ${k.model} (${k.engine}), XDF ${k.xdf ?? 'MISSING'}'}');
      }
    }
  }
  store?.finished();
}

/// The data as ASCII if, ignoring 0x00/0xFF padding, every byte is
/// printable; otherwise null.
String? printableAscii(List<int> data) {
  final trimmed = data.where((b) => b != 0x00 && b != 0xFF).toList();
  if (trimmed.isEmpty) return null;
  if (!trimmed.every((b) => b >= 0x20 && b < 0x7F)) return null;
  return ascii.decode(trimmed);
}
