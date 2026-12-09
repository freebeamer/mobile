import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/di/service_locator.dart';
import '../../core/logging/connection_log.dart';
import '../../core/logging/log_review_service.dart';

/// Shows the diagnostic connection log live, with copy-all and clear.
class LogScreen extends StatefulWidget {
  const LogScreen({super.key});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen> {
  final IConnectionLog _log = sl<IConnectionLog>();
  final LogReviewService _review = sl<LogReviewService>();
  bool _sending = false;
  final ScrollController _scroll = ScrollController();
  StreamSubscription<void>? _sub;
  String? _path;

  @override
  void initState() {
    super.initState();
    _sub = _log.changes.listen((_) {
      if (!mounted) return;
      setState(() {});
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    });
    _log.filePath().then((p) {
      if (mounted) setState(() => _path = p);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// The whole saved log (every session, including the rotated `.1`
  /// part), falling back to this run's lines if the file can't be read.
  Future<String> _fullLogText() async {
    final path = await _log.filePath();
    if (path == null) return _log.exportText();
    final parts = <String>[];
    for (final p in ['$path.1', path]) {
      final f = File(p);
      if (await f.exists()) parts.add(await f.readAsString());
    }
    final text = parts.join();
    return text.trim().isEmpty ? _log.exportText() : text;
  }

  Future<void> _sendForReview() async {
    setState(() => _sending = true);
    String message;
    try {
      await _review.enqueue(await _fullLogText(), reason: 'sent from log screen');
      final sent = await _review.flush();
      message = sent > 0
          ? 'Log sent for review'
          : 'Saved; it will be sent when the phone is online'
              '${_review.lastError == null ? '' : ' (${_review.lastError})'}';
    } catch (e) {
      message = 'Could not queue the log: $e';
    }
    if (!mounted) return;
    setState(() => _sending = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: await _fullLogText()));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Log copied to clipboard')));
  }

  @override
  Widget build(BuildContext context) {
    final entries = _log.entries;
    final errorColor = Theme.of(context).colorScheme.error;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Connection log'),
        actions: [
          IconButton(
              tooltip: 'Send for review',
              icon: _sending
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_upload_outlined),
              onPressed: _sending ? null : _sendForReview),
          IconButton(
              tooltip: 'Copy all',
              icon: const Icon(Icons.copy),
              onPressed: _copy),
          IconButton(
            tooltip: 'Clear',
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              await _log.clear();
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListenableBuilder(
            listenable: _review,
            builder: (context, _) => _review.pending == 0 && _review.sent == 0
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: Text(
                      _review.pending > 0
                          ? '${_review.pending} log(s) waiting to be sent for review'
                              '${_review.lastError == null ? '' : ': ${_review.lastError}'}'
                          : 'All logs sent for review',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
          ),
          if (_path != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text('Saved to $_path',
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          Expanded(
            child: entries.isEmpty
                ? const Center(
                    child: Text('No log entries yet. Try connecting.'))
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(12),
                    itemCount: entries.length,
                    itemBuilder: (context, i) {
                      final e = entries[i];
                      final bad = e.message.contains('FAILED') ||
                          e.message.contains('WARNING') ||
                          e.message.contains('NEGATIVE') ||
                          e.message.contains('error');
                      final time = e.time.toIso8601String().substring(11, 23);
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 1),
                        child: SelectableText(
                          '$time [${e.tag}] ${e.message}',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: bad ? errorColor : null,
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
