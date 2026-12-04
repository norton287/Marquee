import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'pro.dart';

/// Marquee Pro gating (branch pro-gating, 2026-12-04; spec
/// docs/superpowers/specs/2026-12-04-pro-gating-design.md): on gated builds
/// only the demo library works without Pro. Off unless the build says so:
/// `--dart-define=MARQUEE_GATED=true` (the gated Play bundle and the gated
/// debug APK). Windows, Fire TV and sideloaded builds stay free.
final proGatedProvider =
    Provider<bool>((ref) => const bool.fromEnvironment('MARQUEE_GATED'));

/// The store's start has finished (success or not).
final proSettledProvider =
    Provider<bool>((ref) => ref.watch(proProvider).settled);

enum ProGate { open, locked }

/// Open or locked. Free builds are always open. Gated: locked until the
/// store has started; open where purchases can't work at all; otherwise
/// open only while Pro is known to be active. RevenueCat's on-device cache
/// counts as known, so a paying user offline stays open; a status never
/// read stays locked (blocking RevenueCat doesn't unlock Pro).
final proGateProvider = Provider<ProGate>((ref) {
  if (!ref.watch(proGatedProvider)) return ProGate.open;
  final s = ref.watch(proProvider);
  if (!s.settled) return ProGate.locked;
  if (!s.available) return ProGate.open;
  return s.known && s.active ? ProGate.open : ProGate.locked;
});

/// Pro is active but will really end: cancelled (won't renew), or Google
/// Play couldn't take the payment. Never for Lifetime or auto-renewing.
bool proWillEnd(ProStatus s) =>
    s.active &&
    (s.billingIssue ||
        (!s.willRenew && s.plan != ProPlan.lifetime && s.expires != null));

/// Time until Pro ends (never negative), or null when it isn't ending.
Duration? proTimeLeft(ProStatus s, DateTime now) {
  final end = s.expires;
  if (!proWillEnd(s) || end == null) return null;
  final left = end.difference(now);
  return left.isNegative ? Duration.zero : left;
}
