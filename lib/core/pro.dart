import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:purchases_ui_flutter/purchases_ui_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

/// Marquee Pro (RevenueCat, 2026-11-30): one entitlement, sold as Lifetime
/// (one-time), Yearly or Monthly. Products and the offering live in the
/// RevenueCat dashboard; the app only asks whether this entitlement is
/// active.
const proEntitlement = 'marquee_pro';

/// RevenueCat's Test Store key: simulated purchases, no Play product needed.
/// Debug builds only: the SDK crashes a release build that uses a Test Store
/// key, on purpose (Play testing tracks included). Public SDK keys are meant
/// to ship inside apps.
const revenueCatTestStoreKey = 'test_CssksWpQSkzmWGFfaqMZcVlJkgE';

/// The Play production key (`goog_…`) for release builds (public, like the
/// Test Store key). A build can still swap it:
/// `--dart-define=REVENUECAT_GOOGLE_KEY=goog_…`.
const revenueCatGoogleKey = String.fromEnvironment('REVENUECAT_GOOGLE_KEY',
    defaultValue: 'goog_QUfWGGIhfZUHZqUJPYJkRvZMkRO');

/// Which key a build uses, or null when it has no purchases: Windows and
/// Linux (RevenueCat doesn't support them) and iOS/macOS (not set up).
String? revenueCatKey({required bool android, required bool debug}) {
  if (!android) return null;
  if (debug) return revenueCatTestStoreKey;
  return revenueCatGoogleKey.isEmpty ? null : revenueCatGoogleKey;
}

/// RevenueCat's Customer Center for "Manage subscription": only on its Pro
/// and Enterprise plans, and when it can't load it still closes normally, so
/// the app can't tell (review, 2026-11-30). Off unless the build says so
/// (`--dart-define=REVENUECAT_CUSTOMER_CENTER=true`); otherwise Google Play's
/// own subscriptions page.
const revenueCatCustomerCenter =
    bool.fromEnvironment('REVENUECAT_CUSTOMER_CENTER');

enum ProPlan { lifetime, yearly, monthly, other }

/// The plan behind a product id: `lifetime`, `yearly`, `monthly`, also as
/// part of a longer id; Play subscriptions add `:<base plan>`.
ProPlan planOf(String productId) {
  final id = productId.split(':').first.toLowerCase();
  if (id.contains('lifetime')) return ProPlan.lifetime;
  if (id.contains('year') || id.contains('annual')) return ProPlan.yearly;
  if (id.contains('month')) return ProPlan.monthly;
  return ProPlan.other;
}

/// What the app knows about Marquee Pro on this device.
@immutable
class ProStatus {
  const ProStatus({
    this.available = false,
    this.active = false,
    this.plan,
    this.expires,
    this.willRenew = false,
    this.billingIssue = false,
    this.managementUrl,
    this.known = false,
    this.settled = true,
  });

  /// Before the store has started: nothing known yet (the gate holds).
  static const unavailable = ProStatus(settled: false);

  /// A status has been read from the store (live or its on-device cache).
  /// The Pro gate treats an unknown status as locked.
  final bool known;

  /// The store's start has finished, whether purchases work here or not.
  final bool settled;

  final bool available;
  final bool active;
  final ProPlan? plan;

  /// When an active subscription ends or renews; null for Lifetime.
  final DateTime? expires;
  final bool willRenew;

  /// The store couldn't take the last renewal payment.
  final bool billingIssue;

  /// The store's page for managing subscriptions (Play on Android).
  final String? managementUrl;

  /// From the [proEntitlement] entitlement's fields (null = never bought).
  factory ProStatus.fromEntitlement(
    ({
      bool isActive,
      String productId,
      String? expires,
      bool willRenew,
      String? billingIssue,
    })? e, {
    required String? managementUrl,
  }) {
    if (e == null || !e.isActive) {
      return ProStatus(
          available: true, known: true, managementUrl: managementUrl);
    }
    final expires = e.expires;
    return ProStatus(
      available: true,
      known: true,
      active: true,
      plan: planOf(e.productId),
      expires: expires == null ? null : DateTime.tryParse(expires),
      willRenew: e.willRenew,
      billingIssue: e.billingIssue != null,
      managementUrl: managementUrl,
    );
  }

  factory ProStatus.of(CustomerInfo info) {
    final e = info.entitlements.all[proEntitlement];
    return ProStatus.fromEntitlement(
      e == null
          ? null
          : (
              isActive: e.isActive,
              productId: e.productIdentifier,
              expires: e.expirationDate,
              willRenew: e.willRenew,
              billingIssue: e.billingIssueDetectedAt,
            ),
      managementUrl: info.managementURL,
    );
  }
}

/// How the paywall ended.
enum ProOutcome { purchased, restored, alreadyActive, cancelled, failed }

/// A store refusal, worded for the user.
class ProException implements Exception {
  const ProException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The purchase side of Marquee Pro. [RevenueCatProStore] in the app; tests
/// use a fake (RevenueCat's platform channel would never answer there).
abstract class ProStore {
  /// Sets the store up; false when purchases can't work on this device.
  Future<bool> start();
  Future<ProStatus> currentStatus();

  /// Called whenever the store learns something new (a purchase, a renewal,
  /// an expiry, a refund).
  void onChange(void Function(ProStatus) listener);

  /// RevenueCat's paywall for the current offering (Lifetime, Yearly,
  /// Monthly); not shown when Pro is already active.
  Future<ProOutcome> showPaywall();

  /// Restores earlier purchases on this store account. Throws
  /// [ProException].
  Future<ProStatus> restore();

  /// Lets the user manage or cancel their subscription. Throws
  /// [ProException].
  Future<void> manage();
}

class RevenueCatProStore implements ProStore {
  RevenueCatProStore({String? apiKey})
      : _key = apiKey ??
            revenueCatKey(
                android: !kIsWeb && Platform.isAndroid, debug: kDebugMode);

  final String? _key;
  bool _started = false;
  String? _managementUrl;

  @override
  Future<bool> start() async {
    final key = _key;
    if (key == null) return false;
    if (_started) return true;
    try {
      if (kDebugMode) await Purchases.setLogLevel(LogLevel.debug);
      await Purchases.configure(PurchasesConfiguration(key));
      _started = true;
    } on PlatformException catch (e) {
      debugPrint('Marquee Pro: RevenueCat didn\'t start: $e');
    } on MissingPluginException {
      // No native side (an engine without plugins).
    }
    return _started;
  }

  ProStatus _remember(CustomerInfo info) {
    _managementUrl = info.managementURL;
    return ProStatus.of(info);
  }

  @override
  Future<ProStatus> currentStatus() async {
    try {
      return _remember(await Purchases.getCustomerInfo());
    } on PlatformException catch (e) {
      throw ProException(_message(e));
    }
  }

  @override
  void onChange(void Function(ProStatus) listener) =>
      Purchases.addCustomerInfoUpdateListener((i) => listener(_remember(i)));

  @override
  Future<ProOutcome> showPaywall() async {
    try {
      final result = await RevenueCatUI.presentPaywallIfNeeded(proEntitlement);
      return switch (result) {
        PaywallResult.purchased => ProOutcome.purchased,
        PaywallResult.restored => ProOutcome.restored,
        PaywallResult.notPresented => ProOutcome.alreadyActive,
        PaywallResult.cancelled => ProOutcome.cancelled,
        PaywallResult.error => ProOutcome.failed,
      };
    } on PlatformException catch (e) {
      debugPrint('Marquee Pro: paywall failed: $e');
      return ProOutcome.failed;
    }
  }

  @override
  Future<ProStatus> restore() async {
    try {
      return _remember(await Purchases.restorePurchases());
    } on PlatformException catch (e) {
      throw ProException(_message(e));
    }
  }

  @override
  Future<void> manage() async {
    if (revenueCatCustomerCenter) {
      try {
        await RevenueCatUI.presentCustomerCenter();
        return;
      } on PlatformException catch (e) {
        debugPrint('Marquee Pro: Customer Center failed: $e');
      }
    }
    // The store's own subscriptions page.
    final url = _managementUrl;
    if (url == null ||
        !await launchUrl(Uri.parse(url),
            mode: LaunchMode.externalApplication)) {
      throw const ProException(
          'Manage your subscription in Google Play: Payments & subscriptions.');
    }
  }

  static String _message(PlatformException e) =>
      switch (PurchasesErrorHelper.getErrorCode(e)) {
        PurchasesErrorCode.networkError ||
        PurchasesErrorCode.offlineConnectionError =>
          'Can\'t reach the store. Check the connection and try again.',
        PurchasesErrorCode.storeProblemError ||
        PurchasesErrorCode.purchaseNotAllowedError =>
          'Google Play couldn\'t do that right now. Try again later.',
        PurchasesErrorCode.configurationError ||
        PurchasesErrorCode.invalidCredentialsError =>
          'Purchases aren\'t set up in this version of Marquee.',
        _ => e.message ?? 'The store refused: ${e.code}',
      };
}

final proStoreProvider = Provider<ProStore>((ref) => RevenueCatProStore());

/// Marquee Pro's status, kept current from the store. Starts at launch
/// (main) and stays [ProStatus.unavailable] where purchases can't work.
final proProvider = NotifierProvider<ProNotifier, ProStatus>(ProNotifier.new);

class ProNotifier extends Notifier<ProStatus> {
  ProStore get _store => ref.read(proStoreProvider);

  @override
  ProStatus build() {
    Future.microtask(_start);
    return ProStatus.unavailable;
  }

  Future<void> _start() async {
    final store = _store;
    if (!await store.start()) {
      // Purchases can't work here: settled, unavailable (no Pro section, and
      // a gated build behaves as free).
      state = const ProStatus();
      return;
    }
    state = const ProStatus(available: true);
    store.onChange((s) => state = s);
    try {
      state = await store.currentStatus();
    } on ProException catch (e) {
      debugPrint('Marquee Pro: status unknown: $e');
    }
  }

  /// Shows the paywall; the status follows from the store's update.
  Future<ProOutcome> upgrade() async {
    final outcome = await _store.showPaywall();
    if (outcome != ProOutcome.cancelled && outcome != ProOutcome.failed) {
      try {
        state = await _store.currentStatus();
      } on ProException catch (_) {
        // The listener brings it once the store answers.
      }
    }
    return outcome;
  }

  /// Throws [ProException].
  Future<ProStatus> restore() async => state = await _store.restore();

  /// Throws [ProException].
  Future<void> manage() => _store.manage();
}
