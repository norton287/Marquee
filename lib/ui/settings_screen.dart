import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/backend.dart';
import '../core/car_log.dart';
import '../core/models.dart';
import '../core/network.dart';
import '../core/pro.dart';
import '../core/providers.dart';
import '../core/seerr.dart';
import '../core/storage.dart';
import 'add_server_screen.dart';
import 'phone_input.dart';
import 'libraries_screen.dart';
import 'pro_widgets.dart';
import 'theme.dart';
import 'widgets.dart';

/// Streaming quality choices; null = no limit.
final _qualityOptions = <(int?, String)>[
  for (final q in QualityOption.all)
    (q.kbps, q.kbps == null ? 'Original (no limit)' : q.label),
];

const _languages = <(String?, String)>[
  (null, 'Default'),
  ('eng', 'English'),
  ('spa', 'Spanish'),
  ('fra', 'French'),
  ('deu', 'German'),
  ('ita', 'Italian'),
  ('por', 'Portuguese'),
  ('nld', 'Dutch'),
  ('jpn', 'Japanese'),
  ('kor', 'Korean'),
  ('zho', 'Chinese'),
  ('hin', 'Hindi'),
  ('ara', 'Arabic'),
  ('rus', 'Russian'),
];

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLayout.of(context);
    final settings = ref.watch(settingsProvider);
    final servers = ref.watch(serversProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final hasDemo = servers.any((s) => s.kind == ServerKind.demo);

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: EdgeInsets.fromLTRB(l.gutter, 20, l.gutter, 40),
              children: [
                Text('Settings',
                    style: Theme.of(context).textTheme.headlineMedium),
                const _Heading('Servers'),
                _Card(children: [
                  for (final s in servers) ...[
                    ListTile(
                      leading: s.kind == ServerKind.plex &&
                              (s.userName != null || s.userThumb != null)
                          ? PlexAvatar(
                              name: s.userName ?? s.name,
                              thumb: s.userThumb,
                              size: 32,
                            )
                          : CircleAvatar(
                              radius: 16,
                              backgroundColor:
                                  serverColor(s.kind).withValues(alpha: 0.2),
                              child: Icon(Icons.dns_rounded,
                                  size: 16, color: serverColor(s.kind)),
                            ),
                      title: Text(s.name),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text([
                            switch (s.kind) {
                              ServerKind.plex => 'Plex',
                              ServerKind.jellyfin => 'Jellyfin',
                              ServerKind.demo => 'Built-in sample library',
                            },
                            ?s.userName,
                            if (s.kind != ServerKind.demo)
                              Uri.tryParse(s.baseUrl)?.host,
                          ].nonNulls.join(' · ')),
                          // Which maximum quality applies (home or away), on
                          // its own line so a long plex.direct host can't
                          // push it out of sight.
                          if (s.kind != ServerKind.demo)
                            _NetworkLabel(local: isLocalAddress(s.baseUrl)),
                        ],
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (s.kind == ServerKind.plex &&
                              (s.homeToken ?? s.accountToken) != null)
                            IconButton(
                              tooltip: 'Switch Plex profile',
                              icon: const Icon(Icons.switch_account_rounded),
                              onPressed: () =>
                                  showPlexProfileDialog(context, ref, server: s),
                            ),
                          IconButton(
                            tooltip: 'Remove ${s.name}',
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: () => _confirmRemove(context, ref, s),
                          ),
                        ],
                      ),
                    ),
                    _ServerLibraries(server: s),
                    const Divider(height: 1),
                  ],
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () =>
                              openAddServer(context, ref, 'plex'),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('Plex'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () =>
                              openAddServer(context, ref, 'jellyfin'),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('Jellyfin'),
                        ),
                        if (!hasDemo)
                          OutlinedButton.icon(
                            onPressed: () => ref
                                .read(serversProvider.notifier)
                                .add(demoServer),
                            icon: const Icon(Icons.add_rounded, size: 18),
                            label: const Text('Demo library'),
                          ),
                      ],
                    ),
                  ),
                ]),
                const _ProSection(),
                const _Heading('Playback'),
                _Card(children: [
                  _Choice<int?>(
                    title: 'Maximum quality at home',
                    subtitle: 'When the server is on your home network. '
                        'Videos at or under this play untouched; bigger '
                        'ones are converted down by the server.',
                    value: settings.maxBitrateKbps,
                    options: _qualityOptions,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(maxBitrateKbps: v)),
                  ),
                  _Choice<int?>(
                    title: 'Maximum quality away from home',
                    subtitle: 'When the server is reached over the internet. '
                        'Lower it if streams buffer.',
                    value: settings.remoteMaxBitrateKbps,
                    options: _qualityOptions,
                    onChanged: (v) => notifier
                        .change((s) => s.copyWith(remoteMaxBitrateKbps: v)),
                  ),
                  SwitchListTile(
                    title: const Text('Play HDR and 4K'),
                    subtitle: const Text(
                        'Turn off if HDR or 4K videos keep buffering. The '
                        'server then converts them to 1080p SDR; turn on HDR '
                        'tone mapping on the server so colours stay right.'),
                    value: settings.allowHdr,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(allowHdr: v)),
                  ),
                  _Choice<String?>(
                    title: 'Audio language',
                    value: settings.audioLanguage,
                    options: _languages,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(audioLanguage: v)),
                  ),
                  _Choice<String?>(
                    title: 'Subtitles',
                    value: settings.subtitleLanguage,
                    options: [
                      (null, 'Off'),
                      ..._languages.skip(1),
                    ],
                    onChanged: (v) => notifier
                        .change((s) => s.copyWith(subtitleLanguage: v)),
                  ),
                  SwitchListTile(
                    title: const Text('Play the next episode automatically'),
                    value: settings.autoPlayNext,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(autoPlayNext: v)),
                  ),
                  SwitchListTile(
                    title: const Text('Skip intros automatically'),
                    subtitle: const Text(
                        'When the server has intro markers for an episode'),
                    value: settings.autoSkipIntro,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(autoSkipIntro: v)),
                  ),
                  _Choice<int>(
                    title: 'Skip back',
                    subtitle: 'Back button, remote rewind and ← while '
                        'the controls are hidden.',
                    value: settings.skipBackSeconds,
                    options: [
                      for (final n in AppSettings.skipOptions)
                        (n, '$n seconds')
                    ],
                    onChanged: (v) => notifier
                        .change((s) => s.copyWith(skipBackSeconds: v)),
                  ),
                  _Choice<int>(
                    title: 'Skip forward',
                    subtitle: 'Forward button, remote fast-forward and → '
                        'while the controls are hidden.',
                    value: settings.skipForwardSeconds,
                    options: [
                      for (final n in AppSettings.skipOptions)
                        (n, '$n seconds')
                    ],
                    onChanged: (v) => notifier
                        .change((s) => s.copyWith(skipForwardSeconds: v)),
                  ),
                ]),
                const _Heading('Requests'),
                _Card(children: [
                  ListTile(
                    leading: const Icon(Icons.add_task_rounded),
                    title: Text(settings.hasSeerr
                        ? 'Connected to ${Uri.tryParse(settings.seerrUrl!)?.host ?? settings.seerrUrl}'
                        : 'Connect Seerr'),
                    subtitle: const Text(
                        'Works with Seerr, Overseerr and Jellyseerr. Powers '
                        'trending and requests in Explore.'),
                    trailing: settings.hasSeerr
                        ? TextButton(
                            onPressed: () => notifier.change((s) => s.copyWith(
                                seerrUrl: null,
                                seerrApiKey: null,
                                seerrCookie: null)),
                            child: const Text('Disconnect'),
                          )
                        : const Icon(Icons.chevron_right_rounded),
                    onTap: settings.hasSeerr
                        ? null
                        : () => showDialog<void>(
                              context: context,
                              builder: (_) => const _SeerrDialog(),
                            ),
                  ),
                ]),
                // Android Auto runs on phones and tablets, not on a TV.
                if (defaultTargetPlatform == TargetPlatform.android &&
                    !ref.watch(tvProvider)) ...[
                  const _Heading('Android Auto'),
                  const _Card(children: [_CarLibraryChoice(), _CarLogTile()]),
                ],
                const _Heading('Appearance'),
                _Card(children: [
                  _Choice<String>(
                    title: 'TV layout',
                    subtitle: 'Larger artwork and remote-friendly focus.',
                    value: settings.tvMode,
                    options: const [
                      ('auto', 'Automatic'),
                      ('on', 'Always'),
                      ('off', 'Never'),
                    ],
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(tvMode: v)),
                  ),
                  SwitchListTile(
                    title: const Text('True black background'),
                    subtitle: const Text('Best on OLED screens'),
                    value: settings.trueBlack,
                    onChanged: (v) =>
                        notifier.change((s) => s.copyWith(trueBlack: v)),
                  ),
                ]),
                const SizedBox(height: 24),
                const Center(
                  child: Text(
                    '${ClientInfo.product} ${ClientInfo.version}',
                    style: TextStyle(color: Palette.muted, fontSize: 12.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmRemove(
      BuildContext context, WidgetRef ref, ServerConfig s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${s.name}?'),
        content: const Text(
            'This signs the app out of the server. Nothing on the server '
            'changes.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) await ref.read(serversProvider.notifier).remove(s.id);
  }
}

/// Marquee Pro (RevenueCat): buy through the paywall, restore, manage.
/// Hidden where purchases can't work (desktop, builds without a key).
class _ProSection extends ConsumerWidget {
  const _ProSection();

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  static String _date(DateTime d) {
    final l = d.toLocal();
    return '${_months[l.month - 1]} ${l.day}, ${l.year}';
  }

  static String _summary(ProStatus s) {
    final end = s.expires;
    final plan = switch (s.plan) {
      ProPlan.lifetime => 'Lifetime',
      ProPlan.yearly => 'Yearly',
      ProPlan.monthly => 'Monthly',
      _ => 'Subscription',
    };
    if (s.billingIssue) {
      return "$plan · Google Play couldn't take the payment. Update it to keep Marquee Pro.";
    }
    if (s.plan == ProPlan.lifetime || end == null) return plan;
    return '$plan · ${s.willRenew ? 'renews' : 'ends'} ${_date(end)}';
  }

  void _say(BuildContext context, String text) =>
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _upgrade(BuildContext context, WidgetRef ref) async {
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

  Future<void> _manage(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(proProvider.notifier).manage();
    } on ProException catch (e) {
      if (context.mounted) _say(context, e.message);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pro = ref.watch(proProvider);
    if (!pro.available) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _Heading('Marquee Pro'),
        _Card(children: [
          ListTile(
            leading: Icon(
              pro.active ? Icons.workspace_premium_rounded : Icons.star_outline_rounded,
              color: Palette.accent,
            ),
            title: Text(pro.active ? 'Marquee Pro' : 'Get Marquee Pro'),
            subtitle: Text(pro.active
                ? _summary(pro)
                : 'Lifetime, yearly or monthly.'),
            onTap: pro.active ? null : () => _upgrade(context, ref),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                OutlinedButton(
                  onPressed: () => _restore(context, ref),
                  child: const Text('Restore purchases'),
                ),
                if (pro.active && pro.plan != ProPlan.lifetime)
                  OutlinedButton(
                    onPressed: () => _manage(context, ref),
                    child: const Text('Manage subscription'),
                  ),
              ],
            ),
          ),
        ]),
      ],
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 28, 4, 10),
        child: Text(
          text.toUpperCase(),
          style: const TextStyle(
            fontSize: 12,
            letterSpacing: 1.4,
            fontWeight: FontWeight.w800,
            color: Palette.muted,
          ),
        ),
      );
}

/// "Home network" / "Over the internet" under a server: tells the user which
/// maximum quality (at home / away from home) applies to it.
class _NetworkLabel extends StatelessWidget {
  const _NetworkLabel({required this.local});
  final bool local;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(local ? Icons.home_rounded : Icons.public_rounded,
                size: 14, color: Palette.muted),
            const SizedBox(width: 4),
            Flexible(
              child: Text(local ? 'Home network' : 'Over the internet',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
      );
}

class _Card extends StatelessWidget {
  const _Card({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
        color: Palette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Palette.outline),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(children: children),
      );
}

/// Which music library the car uses (all, or one: then other servers aren't
/// contacted from the car, which keeps a slow one from holding it up).
class _CarLibraryChoice extends ConsumerWidget {
  const _CarLibraryChoice();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chosen = ref.watch(settingsProvider.select((s) => s.carMusicLibrary));
    final options = <(String?, String)>[(null, 'All music libraries')];
    var loading = false;
    for (final server in ref.watch(serversProvider)) {
      final async = ref.watch(librariesProvider(server.id));
      loading |= async.isLoading && !async.hasValue;
      final libs = async.value ?? const [];
      for (final l in libs.where((l) => l.kind == LibraryKind.music)) {
        options.add((AppSettings.libraryKey(server.id, l.id), '${server.name} · ${l.title}'));
      }
    }
    // A choice whose library is gone still shows (the car then uses all).
    if (chosen != null && !options.any((o) => o.$1 == chosen)) {
      options.add((chosen, loading ? '…' : 'Unavailable library'));
    }
    return _Choice<String?>(
      title: 'Music in the car',
      subtitle: 'One library loads faster; others are left out.',
      value: chosen,
      options: options,
      onChanged: (v) => ref
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(carMusicLibrary: v)),
    );
  }
}

/// Settings → Android Auto → Car log: what the car asked and what Marquee
/// answered, newest first, to copy and send when something goes wrong.
class _CarLogTile extends ConsumerWidget {
  const _CarLogTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final log = ref.watch(carLogProvider);
    return StreamBuilder<void>(
      stream: log.changes,
      builder: (context, _) {
        final n = log.entries.length;
        return ListTile(
          title: const Text('Car log'),
          subtitle: Text(n == 1 ? '1 entry' : '$n entries'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => showPanel<void>(context,
              width: 520, builder: (_) => _CarLogPanel(log: log)),
        );
      },
    );
  }
}

class _CarLogPanel extends StatelessWidget {
  const _CarLogPanel({required this.log});
  final CarLog log;

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
        stream: log.changes,
        builder: (context, _) {
          final lines = log.toText().split('\n').reversed.where((l) => l.isNotEmpty).toList();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 12, 4),
                child: Row(children: [
                  const Expanded(
                    child: Text('Car log',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  ),
                  TextButton(
                    autofocus: true,
                    onPressed: lines.isEmpty
                        ? null
                        : () async {
                            await Clipboard.setData(ClipboardData(text: log.toShareText()));
                            if (context.mounted) {
                              (panelMessenger(context)..hideCurrentSnackBar()).showSnackBar(
                                  const SnackBar(content: Text('Copied: paste it to send it')));
                            }
                          },
                    child: const Text('Copy'),
                  ),
                  TextButton(
                    onPressed: lines.isEmpty ? null : log.clear,
                    child: const Text('Clear'),
                  ),
                ]),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text('What the car asked Marquee for and what it answered, newest first.',
                    style: TextStyle(color: Palette.muted, fontSize: 12.5)),
              ),
              Expanded(
                child: lines.isEmpty
                    ? const Center(child: Text('Nothing yet: connect to Android Auto.'))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                        itemCount: lines.length,
                        itemBuilder: (_, i) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(lines[i],
                              style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                        ),
                      ),
              ),
            ],
          );
        },
      );
}

class _Choice<T> extends StatelessWidget {
  const _Choice({
    required this.title,
    required this.value,
    required this.options,
    required this.onChanged,
    this.subtitle,
  });
  final String title;
  final String? subtitle;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final current = options
            .where((o) => o.$1 == value)
            .map((o) => o.$2)
            .firstOrNull ??
        options.first.$2;
    return SelectMenu(
      alignmentOffset: const Offset(16, 0),
      items: [
        for (final (v, label) in options)
          SelectMenuItem(
            label: label,
            selected: v == value,
            icon: v == value ? Icons.check_rounded : null,
            onPressed: () => onChanged(v),
          ),
      ],
      builder: (context, focusNode, toggle) => ListTile(
        focusNode: focusNode,
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle!),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Long "Server · Library" names are cut, not overflowing.
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 180),
              child: Text(current,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Palette.text, fontWeight: FontWeight.w600)),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.unfold_more_rounded, size: 18),
          ],
        ),
        onTap: toggle,
      ),
    );
  }
}

class _SeerrDialog extends ConsumerStatefulWidget {
  const _SeerrDialog();

  @override
  ConsumerState<_SeerrDialog> createState() => _SeerrDialogState();
}

class _SeerrDialogState extends ConsumerState<_SeerrDialog> {
  final _url = TextEditingController();
  final _user = TextEditingController();
  final _secret = TextEditingController();
  String _mode = 'key';
  bool _busy = false;
  Object? _error;

  @override
  void dispose() {
    _url.dispose();
    _user.dispose();
    _secret.dispose();
    super.dispose();
  }

  String? get _plexToken => ref
      .read(serversProvider)
      .map((s) => s.accountToken)
      .nonNulls
      .firstOrNull;

  Future<void> _connect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final url = _url.text.trim();
      if (url.isEmpty) throw const FormatException('Enter the Seerr address');
      String? key, cookie;
      switch (_mode) {
        case 'key':
          key = _secret.text.trim();
        case 'plex':
          cookie = await SeerrClient.signIn(url,
              mode: 'plex', secret: _plexToken ?? '');
        default:
          cookie = await SeerrClient.signIn(url,
              mode: _mode, user: _user.text.trim(), secret: _secret.text);
      }
      // Prove the credentials work before saving them.
      final probe = SeerrClient(url, apiKey: key, cookie: cookie);
      try {
        await probe.whoAmI();
      } finally {
        probe.close();
      }
      ref.read(settingsProvider.notifier).change((s) =>
          s.copyWith(seerrUrl: url, seerrApiKey: key, seerrCookie: cookie));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasPlex = _plexToken != null;
    return AlertDialog(
      title: const Text('Connect Seerr'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              RemoteTextField(
                child: TextField(
                controller: _url,
                autofocus: true,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                    hintText: 'Address, e.g. 192.168.1.20:5055',
                    suffixIcon: phoneTypeButton(context, _url,
                        label: 'Seerr address')),
              )),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (id, label) in [
                    ('key', 'API key'),
                    if (hasPlex) ('plex', 'My Plex account'),
                    ('jellyfin', 'Jellyfin login'),
                    ('local', 'Email login'),
                  ])
                    ChoiceChip(
                      label: Text(label),
                      selected: _mode == id,
                      onSelected: (_) => setState(() => _mode = id),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              if (_mode == 'jellyfin' || _mode == 'local') ...[
                RemoteTextField(
                  child: TextField(
                  controller: _user,
                  autocorrect: false,
                  decoration: InputDecoration(
                      hintText: _mode == 'local' ? 'Email' : 'Username',
                      suffixIcon: phoneTypeButton(context, _user,
                          label: _mode == 'local' ? 'Email' : 'Username')),
                )),
                const SizedBox(height: 10),
              ],
              if (_mode != 'plex')
                RemoteTextField(
                  child: TextField(
                  controller: _secret,
                  obscureText: true,
                  decoration: InputDecoration(
                      hintText: _mode == 'key' ? 'API key' : 'Password',
                      suffixIcon: phoneTypeButton(context, _secret,
                          label: _mode == 'key' ? 'API key' : 'Password',
                          obscure: _mode != 'key')),
                  onSubmitted: (_) => _connect(),
                ))
              else
                const Text(
                  'Signs in to Seerr with the Plex account already linked '
                  'to this app.',
                  style: TextStyle(color: Palette.muted),
                ),
              if (_mode == 'key')
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    'Found in Seerr under Settings → General. Requests made '
                    'with the API key are filed as the admin user.',
                    style: TextStyle(color: Palette.muted, fontSize: 12.5),
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(friendlyError(_error!),
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _connect,
          child: Text(_busy ? 'Connecting…' : 'Connect'),
        ),
      ],
    );
  }
}

/// The libraries on one server: show or hide each across the app, and ask
/// the server to scan for new files.
class _ServerLibraries extends ConsumerStatefulWidget {
  const _ServerLibraries({required this.server});
  final ServerConfig server;

  @override
  ConsumerState<_ServerLibraries> createState() => _ServerLibrariesState();
}

class _ServerLibrariesState extends ConsumerState<_ServerLibraries> {
  /// Library ids with a scan request in flight; '*' is "scan all".
  final _scanning = <String>{};

  String get _serverId => widget.server.id;

  Future<void> _scan(Library? library) async {
    final key = library?.id ?? '*';
    setState(() => _scanning.add(key));
    final messenger = ScaffoldMessenger.of(context);
    final what = library?.title ?? 'all libraries';
    try {
      await scanLibrary(
          ProviderScope.containerOf(context, listen: false), _serverId, library);
      messenger.showSnackBar(SnackBar(
        content: Text('Scanning $what on ${widget.server.name}. New items '
            'appear once the server finishes.'),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(friendlyError(e))));
    } finally {
      if (mounted) setState(() => _scanning.remove(key));
    }
  }

  Widget _scanButton(Library library) {
    final busy = _scanning.contains(library.id);
    return IconButton(
      tooltip: 'Scan ${library.title}',
      onPressed: busy ? null : () => _scan(library),
      icon: busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.sync_rounded),
    );
  }

  @override
  Widget build(BuildContext context) {
    final libs = ref.watch(allLibrariesProvider(_serverId));
    final hidden =
        ref.watch(settingsProvider.select((s) => s.hiddenOn(_serverId)));
    final canScan =
        ref.watch(backendsProvider)[_serverId]?.canScanLibraries ?? false;
    final list = libs.value;

    final subtitle = switch (libs) {
      AsyncData(:final value) => value.isEmpty
          ? 'No libraries'
          : '${value.where((l) => !hidden.contains(l.id)).length} of '
              '${value.length} shown',
      AsyncError() => 'Couldn\'t load libraries',
      _ => 'Loading…',
    };

    return ExpansionTile(
      // Keyed per server so expansion state doesn't jump between servers
      // when one is removed.
      key: PageStorageKey('libraries-$_serverId'),
      tilePadding: const EdgeInsets.only(left: 16, right: 12),
      childrenPadding: const EdgeInsets.only(bottom: 8),
      shape: const Border(),
      collapsedShape: const Border(),
      leading: const Icon(Icons.video_library_outlined, color: Palette.muted),
      title: const Text('Libraries'),
      subtitle: Text(subtitle),
      children: [
        if (libs case AsyncError(:final error))
          ListTile(
            title: Text(friendlyError(error)),
            trailing: TextButton(
              onPressed: () => ref.invalidate(allLibrariesProvider(_serverId)),
              child: const Text('Retry'),
            ),
          )
        else if (list == null)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          )
        else ...[
          for (final lib in list)
            Builder(builder: (context) {
              final shown = !hidden.contains(lib.id);
              void toggle() => ref
                  .read(settingsProvider.notifier)
                  .setLibraryHidden(_serverId, lib.id, shown);
              return ListTile(
                contentPadding: const EdgeInsets.only(left: 32, right: 12),
                leading: Icon(libraryIcon(lib.kind),
                    color: shown ? Palette.text : Palette.muted),
                title: Text(
                  lib.title,
                  style: TextStyle(color: shown ? null : Palette.muted),
                ),
                subtitle: shown ? null : const Text('Hidden'),
                onTap: toggle,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canScan) _scanButton(lib),
                    Switch(
                      value: shown,
                      onChanged: (_) => toggle(),
                    ),
                  ],
                ),
              );
            }),
          if (canScan && list.length > 1)
            Padding(
              padding: const EdgeInsets.only(left: 24, top: 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _scanning.contains('*') ? null : () => _scan(null),
                  icon: _scanning.contains('*')
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync_rounded, size: 18),
                  label: const Text('Scan all libraries'),
                ),
              ),
            ),
        ],
      ],
    );
  }
}
