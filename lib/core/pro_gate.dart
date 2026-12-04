import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'models.dart';
import 'pro.dart';
import 'providers.dart';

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
  if (!s.known || !s.active) return ProGate.locked;
  // A cancelled plan whose paid period is over locks even while the cached
  // status still says active (offline, or RevenueCat blocked). Auto-renewing
  // plans stay trusted: a paying user offline is never locked out (final
  // review, 2026-12-04).
  final end = s.expires;
  if (!s.willRenew &&
      s.plan != ProPlan.lifetime &&
      end != null &&
      ref.watch(proClockProvider)().isAfter(end)) {
    return ProGate.locked;
  }
  return ProGate.open;
});

/// The clock the reminders read (tests pin it).
final proClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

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

/// Saved servers that have a live connection now (all of them unless the
/// gate is locked, then only the demo library). Home and Libraries build
/// their per-server sections from this.
final unlockedServersProvider = Provider<List<ServerConfig>>((ref) {
  final live = ref.watch(backendsProvider);
  return [
    for (final s in ref.watch(serversProvider))
      if (live.containsKey(s.id)) s,
  ];
});

/// Saved servers locked by the gate: kept (sign-ins and all), no
/// connection until Pro is active again.
final lockedServersProvider = Provider<List<ServerConfig>>((ref) {
  final live = ref.watch(backendsProvider);
  return [
    for (final s in ref.watch(serversProvider))
      if (!live.containsKey(s.id)) s,
  ];
});

/// A saved server that the Pro gate has locked (instead of "That server was
/// removed").
class ProLocked implements Exception {
  const ProLocked();
  @override
  String toString() => 'Marquee Pro needed for this server.';
}
