import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/datasources/log_review_remote_data_source.dart';
import '../../data/models/device_pairing.dart';

/// App version sent with every published log (pubspec `version`).
const appVersion = '0.1.0';

/// Most a single published log carries; older lines are cut first. The
/// relay accepts up to 4 MiB.
const maxPublishedLogChars = 3 * 1024 * 1024;

/// Publishes connection logs to the relay this phone is paired with, for
/// review. Logs go into an on-disk outbox first, because at the car the
/// phone is on the adapter's WiFi with no internet; [flush] sends them
/// once the relay is reachable (on app start, after a session
/// authenticates, and on a timer while anything is waiting).
///
/// Each log is published under the phone's own pairing and session, so
/// the relay knows which phone sent it.
class LogReviewService extends ChangeNotifier {
  final ILogReviewRemoteDataSource _remote;
  final Future<List<DevicePairing>> Function() _listPairings;
  final Future<String> Function(DevicePairing) _authenticate;
  final Future<Directory> Function() _outboxDir;
  final Duration retryEvery;

  Timer? _retry;
  bool _flushing = false;
  int pending = 0;
  int sent = 0;
  String? lastError;
  DateTime? lastSentAt;

  LogReviewService({
    required ILogReviewRemoteDataSource remote,
    required Future<List<DevicePairing>> Function() listPairings,
    required Future<String> Function(DevicePairing) authenticate,
    Future<Directory> Function()? outboxDir,
    this.retryEvery = const Duration(minutes: 1),
  })  : _remote = remote,
        _listPairings = listPairings,
        _authenticate = authenticate,
        _outboxDir = outboxDir ?? _defaultOutbox;

  static Future<Directory> _defaultOutbox() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}/log_outbox').create(recursive: true);
  }

  /// Queues [text] for publishing. [clientId] picks which pairing (relay)
  /// it goes to; null means the most recently paired one.
  Future<void> enqueue(String text,
      {required String reason, String? clientId}) async {
    if (text.trim().isEmpty) return;
    if (text.length > maxPublishedLogChars) {
      text = '[earlier lines cut]\n'
          '${text.substring(text.length - maxPublishedLogChars)}';
    }
    final id = _newUploadId();
    final dir = await _outboxDir();
    final item = {
      'upload_id': id,
      'reason': reason.length > 200 ? reason.substring(0, 200) : reason,
      'app_version': appVersion,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'client_id': clientId,
      'text': text,
    };
    final tmp = File('${dir.path}/$id.tmp');
    await tmp.writeAsString(jsonEncode(item), flush: true);
    await tmp.rename('${dir.path}/$id.json');
    await _refreshPending();
  }

  /// Sends everything in the outbox. Never throws: failures are kept for
  /// the next attempt and reported in [lastError]. Returns how many logs
  /// were published by this call.
  Future<int> flush() async {
    if (_flushing) return 0;
    _flushing = true;
    var published = 0;
    try {
      final files = await _pendingFiles();
      if (files.isEmpty) {
        lastError = null;
        return 0;
      }
      final pairings = await _listPairings();
      if (pairings.isEmpty) {
        lastError = 'not paired with a relay yet';
        return 0;
      }
      final tokens = <String, String>{};
      for (final file in files) {
        Map<String, dynamic> item;
        try {
          item = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        } catch (_) {
          await file.delete(); // corrupt entry: nothing to send
          continue;
        }
        final pairing = _pick(pairings, item['client_id'] as String?);
        try {
          final token = tokens[pairing.clientId] ??= await _authenticate(pairing);
          await _remote.upload(
            relayUrl: pairing.relayUrl,
            sessionToken: token,
            body: {
              for (final k in ['upload_id', 'reason', 'app_version', 'created_at', 'text'])
                k: item[k],
            },
          );
          await file.delete();
          published++;
          sent++;
          lastSentAt = DateTime.now();
          lastError = null;
        } on LogUploadRejected catch (e) {
          await file.delete(); // would be rejected again
          lastError = '$e';
        } catch (e) {
          lastError = 'will retry: $e';
          break; // offline or relay down: keep the rest for later
        }
      }
    } finally {
      _flushing = false;
      await _refreshPending();
    }
    return published;
  }

  /// Flushes now and keeps retrying on a timer while logs are waiting.
  void start() {
    unawaited(flush());
  }

  DevicePairing _pick(List<DevicePairing> pairings, String? clientId) {
    for (final p in pairings) {
      if (p.clientId == clientId) return p;
    }
    final sorted = [...pairings]..sort((a, b) => b.pairedAt.compareTo(a.pairedAt));
    return sorted.first;
  }

  Future<List<File>> _pendingFiles() async {
    final dir = await _outboxDir();
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  Future<void> _refreshPending() async {
    pending = (await _pendingFiles()).length;
    _retry?.cancel();
    _retry = pending > 0 ? Timer(retryEvery, () => unawaited(flush())) : null;
    notifyListeners();
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  static String _newUploadId() {
    // Time-ordered prefix so the outbox sends oldest first.
    final ts = DateTime.now().toUtc().millisecondsSinceEpoch.toRadixString(36).padLeft(9, '0');
    final r = Random.secure();
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final suffix = List.generate(12, (_) => alphabet[r.nextInt(alphabet.length)]).join();
    return 'log_${ts}_$suffix';
  }
}
