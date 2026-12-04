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

/// What the reminders say, or null when Pro isn't about to end.
String? proEndingMessage(ProStatus s, DateTime now) {
  final left = proTimeLeft(s, now);
  if (left == null) return null;
  if (s.billingIssue) {
    return "Google Play couldn't take the payment. Update it to keep Marquee Pro.";
  }
  final days = (left.inMinutes / (24 * 60)).ceil();
  return days <= 1
      ? 'Marquee Pro ends tomorrow. Your servers will lock.'
      : 'Marquee Pro ends in $days days. Your servers will lock.';
}

/// Keep Pro: Google Play's subscriptions page (update the payment or
/// resubscribe there).
Future<void> _keepPro(BuildContext context, WidgetRef ref) async {
  try {
    await ref.read(proProvider.notifier).manage();
  } on ProException catch (e) {
    if (context.mounted) ProNeededCard._say(context, e.message);
  }
}

/// The banner's text: gated builds, in the last 3 days before Pro really
/// ends (cancelled, or a payment problem); null otherwise. Home adds the
/// banner only when this is set (an empty slot padded the top, final review).
final proBannerTextProvider = Provider<String?>((ref) {
  if (!ref.watch(proGatedProvider)) return null;
  if (ref.watch(proBannerDismissedProvider)) return null;
  final s = ref.watch(proProvider);
  final now = ref.watch(proClockProvider)();
  final left = proTimeLeft(s, now);
  if (left == null || left > const Duration(days: 3)) return null;
  return proEndingMessage(s, now);
});

/// The banner was dismissed (until the app restarts).
final proBannerDismissedProvider =
    NotifierProvider<_Dismissed, bool>(_Dismissed.new);

class _Dismissed extends Notifier<bool> {
  @override
  bool build() => false;
  void dismiss() => state = true;
}

/// Top of Home while [proBannerTextProvider] has something to say.
class ProEndingBanner extends ConsumerWidget {
  const ProEndingBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = ref.watch(proBannerTextProvider);
    if (text == null) return const SizedBox.shrink();
    return Material(
      color: Palette.surfaceHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Palette.accent),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
        child: Row(children: [
          const Icon(Icons.schedule_rounded, color: Palette.accent),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: () => _keepPro(context, ref),
            child: const Text('Keep Pro'),
          ),
          IconButton(
            tooltip: 'Dismiss',
            onPressed: () =>
                ref.read(proBannerDismissedProvider.notifier).dismiss(),
            icon: const Icon(Icons.close_rounded),
          ),
        ]),
      ),
    );
  }
}

/// The one-time "Marquee Pro ends tomorrow" pop-up (gated builds, within
/// 24 hours, once per subscription period: remembered by its end date in
/// AppSettings.proReminderShownFor). Checked when the status changes and
/// when the app comes back to the front.
class ProReminderHost extends ConsumerStatefulWidget {
  const ProReminderHost({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<ProReminderHost> createState() => _ProReminderHostState();
}

class _ProReminderHostState extends ConsumerState<ProReminderHost> {
  late final AppLifecycleListener _life;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _check);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  void _check() {
    if (!mounted || _showing || !ref.read(proGatedProvider)) return;
    final s = ref.read(proProvider);
    final now = ref.read(proClockProvider)();
    final left = proTimeLeft(s, now);
    final end = s.expires;
    final text = proEndingMessage(s, now);
    if (left == null || end == null || text == null) return;
    if (left > const Duration(hours: 24)) return;
    final period = end.toIso8601String();
    if (ref.read(settingsProvider).proReminderShownFor == period) return;
    ref
        .read(settingsProvider.notifier)
        .change((x) => x.copyWith(proReminderShownFor: period));
    _showing = true;
    showDialog<void>(
      context: context,
      builder: (dialog) => _ProEndingDialog(
        text: text,
        onKeep: () {
          Navigator.of(dialog).pop();
          _keepPro(context, ref);
        },
      ),
    ).whenComplete(() => _showing = false);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ProStatus>(proProvider, (_, _) => _check());
    return widget.child;
  }
}

/// "Marquee Pro ends tomorrow". Keeps the remote's focus: a page under it
/// that loads late (Home's Resume) would otherwise autofocus over it (TV).
class _ProEndingDialog extends StatefulWidget {
  const _ProEndingDialog({required this.text, required this.onKeep});
  final String text;
  final VoidCallback onKeep;

  @override
  State<_ProEndingDialog> createState() => _ProEndingDialogState();
}

class _ProEndingDialogState extends State<_ProEndingDialog> {
  final _keep = FocusNode(debugLabel: 'pro reminder: keep');
  final _area = FocusScopeNode(debugLabel: 'pro reminder');

  void _guard() {
    final f = FocusManager.instance.primaryFocus;
    if (!mounted || f == null) return;
    for (FocusNode? n = f; n != null; n = n.parent) {
      if (n == _area) return;
    }
    _keep.requestFocus();
  }

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_guard);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_guard);
    _keep.dispose();
    _area.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FocusScope(
        node: _area,
        child: AlertDialog(
          title: const Text('Marquee Pro ends tomorrow'),
          content: Text(widget.text),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Not now'),
            ),
            FilledButton(
              focusNode: _keep,
              autofocus: true,
              onPressed: widget.onKeep,
              child: const Text('Keep Pro'),
            ),
          ],
        ),
      );
}
