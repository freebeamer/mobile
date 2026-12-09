import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/di/service_locator.dart';
import '../../core/ecu/ecu_identity_store.dart';
import '../../core/logging/connection_log.dart';

/// Live view of the DME identification for the current (or last)
/// connection: connection progress, each identification value as it
/// arrives, then the DME make/model and whether an XDF exists for its
/// software — so a missing XDF can be identified at the car.
class DmeIdentityScreen extends StatelessWidget {
  const DmeIdentityScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final store = sl<EcuIdentityStore>();
    return Scaffold(
      appBar: AppBar(title: const Text('DME identity')),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _Steps(store: store),
            const SizedBox(height: 16),
            if (store.results.isNotEmpty) ...[
              _Summary(store: store),
              const SizedBox(height: 16),
              Text('From the DME', style: Theme.of(context).textTheme.titleSmall),
              for (final r in store.results) _DidTile(result: r),
              if (store.svk.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text('Installed software (SVK)',
                    style: Theme.of(context).textTheme.titleSmall),
                for (final e in store.svk) _SvkTile(entry: e),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _Steps extends StatelessWidget {
  final EcuIdentityStore store;
  const _Steps({required this.store});

  @override
  Widget build(BuildContext context) {
    final p = store.phase;
    if (p == EcuIdentityPhase.idle) {
      return const Text('Not connected yet. Start a session to identify the DME.');
    }
    final reached = p.index;
    final failed = p == EcuIdentityPhase.failed;
    Widget step(String label, EcuIdentityPhase at, {String? detail}) {
      final done = !failed && reached > at.index ||
          p == EcuIdentityPhase.done;
      final active = !failed && reached == at.index;
      return ListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        leading: done
            ? const Icon(Icons.check_circle, color: Colors.green)
            : active
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(Icons.radio_button_unchecked,
                    color: Theme.of(context).disabledColor),
        title: Text(label),
        subtitle: detail == null ? null : Text(detail),
      );
    }

    return Column(children: [
      step('Connecting to DME', EcuIdentityPhase.connecting,
          detail: '${store.host}:${store.port}'),
      step('Connected', EcuIdentityPhase.connected,
          detail: store.protocol == null
              ? null
              : '${store.protocol!.toUpperCase()} on port ${store.port}, '
                  'DME address 0x${store.target!.toRadixString(16).toUpperCase()}'),
      step('Reading identification', EcuIdentityPhase.reading,
          detail: '${store.results.length}/4 values'),
      if (failed)
        ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.error, color: Theme.of(context).colorScheme.error),
          title: const Text('Connection failed'),
          subtitle: Text(store.failure ?? ''),
        ),
    ]);
  }
}

class _Summary extends StatelessWidget {
  final EcuIdentityStore store;
  const _Summary({required this.store});

  @override
  Widget build(BuildContext context) {
    final known = store.known;
    final supplier = store.result(0xF18A)?.ascii;
    final system = store.result(0xF197)?.ascii;
    final unknown = store.unknownPrograms;
    final done = store.phase == EcuIdentityPhase.done;
    final scheme = Theme.of(context).colorScheme;

    final rows = <(String, String)>[
      ('Make', known?.make ?? supplier ?? (done ? 'unknown' : '…')),
      ('Model', known?.model ?? system ?? (done ? 'unknown' : '…')),
      if (known != null) ('Engine', known.engine),
      if (store.vin != null) ('VIN', store.vin!),
      for (final e in store.programs) ('SWFL', e.code),
    ];

    Widget xdfLine;
    if (known?.xdf != null) {
      xdfLine = _Banner(
          color: Colors.green,
          icon: Icons.check_circle,
          text: 'XDF available: ${known!.xdf}');
    } else if (unknown.isNotEmpty) {
      xdfLine = _Banner(
          color: scheme.error,
          icon: Icons.warning_amber,
          text: 'No XDF for ${unknown.join(', ')}',
          copy: unknown.join('\n'));
    } else if (done && store.programs.isEmpty) {
      xdfLine = const _Banner(
          color: Colors.orange,
          icon: Icons.help_outline,
          text: 'Could not read the software IDs (SVK). See the raw values below.');
    } else {
      xdfLine = const SizedBox.shrink();
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(children: [
                  SizedBox(width: 72, child: Text(k, style: const TextStyle(fontWeight: FontWeight.w600))),
                  Expanded(child: SelectableText(v)),
                ]),
              ),
            const SizedBox(height: 8),
            xdfLine,
          ],
        ),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final Color color;
  final IconData icon;
  final String text;
  final String? copy;
  const _Banner(
      {required this.color, required this.icon, required this.text, this.copy});

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      Icon(icon, color: color),
      const SizedBox(width: 8),
      Expanded(child: Text(text, style: TextStyle(color: color))),
      if (copy != null)
        IconButton(
          tooltip: 'Copy',
          icon: const Icon(Icons.copy),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: copy!));
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('Copied')));
            }
          },
        ),
    ]);
  }
}

class _DidTile extends StatelessWidget {
  final EcuDidResult result;
  const _DidTile({required this.result});

  @override
  Widget build(BuildContext context) {
    final data = result.data;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text('${result.name}  (${result.didHex})'),
      subtitle: SelectableText(data == null
          ? result.error ?? ''
          : result.ascii ?? hex(data, max: 4096),
          style: const TextStyle(fontFamily: 'monospace')),
    );
  }
}

class _SvkTile extends StatelessWidget {
  final SvkEntry entry;
  const _SvkTile({required this.entry});

  @override
  Widget build(BuildContext context) {
    final k = knownDmeSoftware[entry.code];
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: SizedBox(width: 48, child: Text(entry.className)),
      title: SelectableText(entry.code,
          style: const TextStyle(fontFamily: 'monospace')),
      subtitle: k == null ? null : Text('${k.make} ${k.model} · ${k.engine}'),
    );
  }
}
