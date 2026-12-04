import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/pro.dart';
import '../core/pro_gate.dart';
import '../core/providers.dart';
import 'add_server_screen.dart' show demoServer;
import 'theme.dart';

/// Shown where a server is locked by the Marquee Pro gate (gated builds):
/// Resubscribe (the paywall), Restore purchases, and on Home the demo
/// library as a way to keep looking around.
class ProNeededCard extends ConsumerWidget {
  const ProNeededCard({super.key, this.serverName, this.offerDemo = false});

  /// The locked server, when the card stands for one.
  final String? serverName;
  final bool offerDemo;

  static void _say(BuildContext context, String text) =>
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _resubscribe(BuildContext context, WidgetRef ref) async {
    final outcome = await ref.read(proProvider.notifier).upgrade();
    if (!context.mounted) return;
    switch (outcome) {
      case ProOutcome.purchased:
        _say(context, 'Welcome to Marquee Pro');
      case ProOutcome.restored:
        _say(context, 'Purchases restored');
      case ProOutcome.alreadyActive:
        _say(context, 'Marquee Pro is already active');
      case ProOutcome.failed:
        _say(context, 'Couldn\'t open the store. Try again later.');
      case ProOutcome.cancelled:
        break;
    }
  }

  Future<void> _restore(BuildContext context, WidgetRef ref) async {
    try {
      final s = await ref.read(proProvider.notifier).restore();
      if (!context.mounted) return;
      _say(context,
          s.active ? 'Purchases restored' : 'No Marquee Pro purchases found for this account');
    } on ProException catch (e) {
      if (context.mounted) _say(context, e.message);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = serverName;
    return Material(
      color: Palette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Palette.outline),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.lock_outline_rounded, color: Palette.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text('Marquee Pro needed',
                    style: Theme.of(context).textTheme.titleMedium),
              ),
            ]),
            const SizedBox(height: 6),
            Text(
              name == null
                  ? 'Your servers are saved. Marquee Pro unlocks them again.'
                  : '$name is saved. Marquee Pro unlocks it again.',
              style: const TextStyle(color: Palette.muted),
            ),
            const SizedBox(height: 12),
            Wrap(spacing: 10, runSpacing: 10, children: [
              FilledButton(
                onPressed: () => _resubscribe(context, ref),
                child: const Text('Resubscribe'),
              ),
              OutlinedButton(
                onPressed: () => _restore(context, ref),
                child: const Text('Restore purchases'),
              ),
              if (offerDemo)
                OutlinedButton(
                  onPressed: () =>
                      ref.read(serversProvider.notifier).add(demoServer),
                  child: const Text('Look around with the demo library'),
                ),
            ]),
          ],
        ),
      ),
    );
  }
}

/// Connect Plex / Connect Jellyfin / add a server. While the Marquee Pro
/// gate is locked the paywall comes first; buying (or restoring) goes on to
/// the sign-in, anything else stays put.
Future<void> openAddServer(
    BuildContext context, WidgetRef ref, String kind) async {
  if (ref.read(proGateProvider) == ProGate.locked) {
    await ref.read(proProvider.notifier).upgrade();
    if (!context.mounted || ref.read(proGateProvider) == ProGate.locked) return;
  }
  await context.push('/add-server?kind=$kind');
}
