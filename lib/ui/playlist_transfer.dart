/// Copy Plex playlists to another Home profile, or back them up and restore
/// them: one dialog, step by step, usable with a remote.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models.dart';
import '../core/playlist_backup.dart';
import '../core/playlist_transfer.dart';
import '../core/plex.dart';
import '../core/providers.dart';
import 'phone_input.dart';
import 'theme.dart';
import 'widgets.dart';

final homeUsersProvider = FutureProvider.autoDispose
    .family<List<PlexHomeUser>, String>(
        (ref, homeToken) => PlexAccount.homeUsers(homeToken));

Future<void> showPlaylistTransfer(BuildContext context, ServerConfig server) =>
    showDialog<void>(
      context: context,
      builder: (_) => _TransferDialog(server: server),
    );

enum _Step { action, lists, profile, pin, clashes, working, results }

/// Missing titles listed before "and N more".
const _listed = 20;

class _TransferDialog extends ConsumerStatefulWidget {
  const _TransferDialog({required this.server});
  final ServerConfig server;

  @override
  ConsumerState<_TransferDialog> createState() => _TransferDialogState();
}

class _TransferDialogState extends ConsumerState<_TransferDialog> {
  var _step = _Step.action;
  var _busy = false;
  Object? _error;

  List<PlaylistHead> _heads = const [];
  final _picked = <String>{};
  PlexHomeUser? _user;
  final _pin = TextEditingController();

  /// The current step's first choice, where the remote goes.
  final _first = FocusNode(debugLabel: 'transfer step');

  /// The other profile's connection: ours to close.
  PlexBackend? _dest;
  PlaylistBackup? _backup;
  List<int> _clashes = const [];
  final _choices = <int, ClashChoice>{};
  var _forAll = false;
  var _done = 0;
  var _cancel = false;
  List<PlaylistResult> _results = const [];

  PlexBackend get _source =>
      ref.read(backendsProvider)[widget.server.id]! as PlexBackend;

  @override
  void dispose() {
    _dest?.dispose();
    _pin.dispose();
    _first.dispose();
    super.dispose();
  }

  void _go(_Step step) {
    setState(() {
      _step = step;
      _error = null;
    });
    _focusFirst();
  }

  /// Autofocus alone is not enough: the button that moved us on has just gone,
  /// and the dialog has already put the remote somewhere else.
  void _focusFirst() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _first.context != null) _first.requestFocus();
      });

  /// One thing at a time; a failure stays on the step it happened on.
  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseCopy() => _run(() async {
        final heads = await _source.allPlaylists();
        if (!mounted) return;
        _heads = heads;
        _picked.clear();
        _go(_Step.lists);
      });

  Future<void> _connect(PlexHomeUser user, {String? pin}) async {
    if (user.protected && (pin == null || pin.isEmpty)) {
      _user = user;
      _pin.clear();
      _go(_Step.pin);
      return;
    }
    await _run(() async {
      final source = _source;
      final dest = await ref.read(profileConnectorProvider)(
          server: widget.server, user: user, pin: pin);
      // Closed while signing in.
      if (!mounted) return dest.dispose();
      _dest?.dispose();
      _dest = dest;
      _user = user;
      _backup = await readPlaylists(
          source, [for (final h in _heads) if (_picked.contains(h.id)) h]);
      if (!mounted) return;
      await _checkClashes();
    });
  }

  Future<void> _checkClashes() async {
    final found = await findClashes(_backup!, _dest!);
    if (!mounted) return;
    _choices.clear();
    _forAll = false;
    _clashes = found.toList()..sort();
    if (_clashes.isEmpty) {
      await _restore();
    } else {
      _go(_Step.clashes);
    }
  }

  void _choose(ClashChoice choice) {
    if (_busy) return;
    final left = [for (final i in _clashes) if (!_choices.containsKey(i)) i];
    for (final i in _forAll ? left : left.take(1)) {
      _choices[i] = choice;
    }
    if (_choices.length < _clashes.length) {
      setState(() {});
      _focusFirst();
    } else {
      _run(_restore);
    }
  }

  Future<void> _restore() async {
    final container = ProviderScope.containerOf(context, listen: false);
    _done = 0;
    _cancel = false;
    _go(_Step.working);
    final results = await restorePlaylists(
      _backup!,
      _dest!,
      clashes: _choices,
      cancelled: () => _cancel,
      onProgress: (done, _) {
        if (mounted) setState(() => _done = done);
      },
    );
    container.invalidate(playlistsProvider(widget.server.id));
    if (!mounted) return;
    _results = results;
    _go(_Step.results);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back while copying asks it to stop instead of closing on it.
      canPop: _step != _Step.working,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _cancel = true;
      },
      child: FocusTrap(
        child: AlertDialog(
          title: Text(_title),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              // A new step starts afresh, so its autofocus applies.
              child: Column(
                key: ValueKey((_step, _choices.length)),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ..._content(),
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
          actions: _actions(),
        ),
      ),
    );
  }

  String get _title => switch (_step) {
        _Step.action => 'Playlists',
        _Step.lists => 'Which playlists?',
        _Step.profile => 'Copy to which profile?',
        _Step.pin => 'Enter PIN',
        _Step.clashes => 'Same name',
        _Step.working => 'Copying…',
        _Step.results => 'Finished',
      };

  Widget _tile(String title,
          {String? subtitle,
          IconData? icon,
          bool first = false,
          required VoidCallback onTap}) =>
      ListTile(
        autofocus: first,
        focusNode: first ? _first : null,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        focusColor: Palette.surfaceHigh,
        leading: icon == null ? null : Icon(icon),
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle),
        onTap: onTap,
      );

  Widget _tick(String title, bool value,
          {bool first = false, required VoidCallback onTap}) =>
      CheckboxListTile(
        autofocus: first,
        focusNode: first ? _first : null,
        value: value,
        controlAffinity: ListTileControlAffinity.leading,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        title: Text(title),
        onChanged: (_) => onTap(),
      );

  List<PlexHomeUser> _others(List<PlexHomeUser> users) {
    final s = widget.server;
    return [
      for (final u in users)
        if (s.userId?.isNotEmpty == true
            ? u.uuid != s.userId
            : u.name != s.userName)
          u
    ];
  }

  List<Widget> _content() {
    final token = widget.server.homeToken ?? widget.server.accountToken;
    final users = token == null || token.isEmpty
        ? const AsyncData(<PlexHomeUser>[])
        : ref.watch(homeUsersProvider(token));
    switch (_step) {
      case _Step.action:
        final others = _others(users.value ?? const []);
        return [
          // There while the profiles load, so the remote starts on it and not
          // on Close.
          if (users.isLoading || others.isNotEmpty)
            _tile('Copy to another profile',
                subtitle: users.isLoading ? 'Looking for profiles…' : null,
                icon: Icons.switch_account_rounded,
                first: true,
                onTap: () {
                  if (!users.isLoading) _chooseCopy();
                })
          else
            const Text('There is no other profile to copy to.'),
        ];
      case _Step.lists:
        if (_heads.isEmpty) return [const Text('There are no playlists.')];
        final all = _picked.length == _heads.length;
        return [
          _tick('All', all, first: true, onTap: () {
            setState(() {
              all
                  ? _picked.clear()
                  : _picked.addAll(_heads.map((h) => h.id));
            });
          }),
          for (final h in _heads)
            _tick(h.title, _picked.contains(h.id), onTap: () {
              setState(() {
                if (!_picked.remove(h.id)) _picked.add(h.id);
              });
            }),
        ];
      case _Step.profile:
        final others = _others(users.value ?? const []);
        return [
          for (var i = 0; i < others.length; i++)
            _tile(others[i].name,
                subtitle: others[i].subtitle,
                icon: others[i].protected
                    ? Icons.lock_outline_rounded
                    : Icons.person_rounded,
                first: i == 0,
                onTap: () => _connect(others[i])),
          if (_busy) const LinearProgressIndicator(),
        ];
      case _Step.pin:
        return [
          Text(_user!.name),
          const SizedBox(height: 12),
          RemoteTextField(
            child: TextField(
              controller: _pin,
              focusNode: _first,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.done,
              maxLength: 4,
              decoration: InputDecoration(
                hintText: '4-digit PIN',
                prefixIcon: const Icon(Icons.lock_outline_rounded),
                suffixIcon: phoneTypeButton(context, _pin,
                    label: '4-digit PIN', obscure: true),
                counterText: '',
              ),
              onSubmitted: (v) => _connect(_user!, pin: v.trim()),
            ),
          ),
        ];
      case _Step.clashes:
        final next = _clashes.firstWhere((i) => !_choices.containsKey(i),
            orElse: () => _clashes.last);
        final left = _clashes.length - _choices.length;
        return [
          Text('“${_backup!.playlists[next].title}” is already there.'),
          const SizedBox(height: 8),
          _tile('Skip it',
              first: true, onTap: () => _choose(ClashChoice.skip)),
          _tile('Replace it',
              subtitle: 'The old one goes once the new one is complete',
              onTap: () => _choose(ClashChoice.replace)),
          _tile('Keep both', onTap: () => _choose(ClashChoice.keepBoth)),
          if (left > 1)
            _tick('Do this for all $left', _forAll,
                onTap: () => setState(() => _forAll = !_forAll)),
        ];
      case _Step.working:
        final total = _backup!.playlists.length;
        return [
          LinearProgressIndicator(value: _done / total),
          const SizedBox(height: 12),
          Text('$_done of $total done'),
        ];
      case _Step.results:
        return [for (final r in _results) _result(r)];
    }
  }

  Widget _result(PlaylistResult r) {
    final missing = r.missing.length <= _listed
        ? r.missing.join(', ')
        : '${r.missing.take(_listed).join(', ')} and '
            '${r.missing.length - _listed} more';
    final lines = [
      switch (r.status) {
        ResultStatus.copied => 'Copied, ${r.added} items',
        ResultStatus.partial => 'Partly copied, ${r.added} of ${r.total}',
        ResultStatus.skipped => 'Skipped',
        ResultStatus.failed => 'Failed',
      },
      ?r.note,
      if (missing.isNotEmpty) 'Missing: $missing',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(r.title, style: const TextStyle(fontWeight: FontWeight.w700)),
          for (final line in lines)
            Text(line, style: const TextStyle(color: Palette.muted)),
        ],
      ),
    );
  }

  List<Widget> _actions() {
    // Never disabled while busy: a disabled button drops the remote's focus.
    Widget button(String label, VoidCallback onPressed,
            {bool first = false}) =>
        TextButton(
            autofocus: first,
            focusNode: first ? _first : null,
            onPressed: onPressed,
            child: Text(label));
    void close() {
      if (!_busy) Navigator.pop(context);
    }

    return switch (_step) {
      _Step.action => [button('Close', close)],
      _Step.lists => [
          button('Cancel', close),
          button('Next', () {
            if (_picked.isNotEmpty && !_busy) _go(_Step.profile);
          }),
        ],
      _Step.profile => [button('Cancel', close)],
      _Step.pin => [
          button('Back', () {
            if (!_busy) _go(_Step.profile);
          }),
          button(_busy ? 'Signing in…' : 'Continue',
              () => _connect(_user!, pin: _pin.text.trim())),
        ],
      _Step.clashes => [button('Cancel', close)],
      _Step.working => [button('Stop', () => _cancel = true, first: true)],
      _Step.results => [button('Done', close, first: true)],
    };
  }
}
