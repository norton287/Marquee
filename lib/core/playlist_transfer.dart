/// Copy and restore of whole Plex playlists. One engine: a copy feeds it from
/// the current profile, a file restore from a [PlaylistBackup] on disk.
library;

import 'package:dio/dio.dart';

import 'backend.dart';
import 'models.dart';
import 'playlist_backup.dart';
import 'plex.dart';

typedef ProfileConnector = Future<PlexBackend> Function(
    {required ServerConfig server, required PlexHomeUser user, String? pin});

enum ClashChoice { skip, replace, keepBoth }

enum ResultStatus { copied, partial, skipped, failed }

class PlaylistResult {
  const PlaylistResult(
    this.title,
    this.status, {
    this.added = 0,
    this.total = 0,
    this.missing = const [],
    this.note,
  });

  final String title;
  final ResultStatus status;
  final int added;
  final int total;
  final List<String> missing;
  final String? note;
}

/// A backend signed in as another Plex Home user, for as long as the caller
/// keeps it. Nothing is saved and the app stays on its own profile.
Future<PlexBackend> connectProfile({
  required ServerConfig server,
  required PlexHomeUser user,
  String? pin,
  Future<String> Function(String, String, {String? pin}) switchUser =
      PlexAccount.switchHomeUser,
  Future<List<PlexResource>> Function(String) resources = PlexAccount.servers,
  PlexBackend Function(ServerConfig) create = PlexBackend.new,
}) async {
  final token = await switchUser(
      server.homeToken ?? server.accountToken ?? server.token, user.uuid,
      pin: pin);
  for (final r in await resources(token)) {
    if (r.machineId != server.machineId) continue;
    // The address in use is known to work from here.
    return create(server.copyWith(
      token: r.accessToken,
      accountToken: token,
      userId: user.uuid,
      userName: user.name,
    ));
  }
  throw const BackendException(
      'That profile doesn\'t have access to this server.');
}

Future<PlaylistBackup> readPlaylists(
        PlexBackend source, List<PlaylistHead> picked) async =>
    PlaylistBackup(
      machineId: await source.machineIdentifier(),
      created: DateTime.now(),
      playlists: [for (final h in picked) await source.readPlaylist(h)],
    );

bool _sameName(PlaylistHead h, BackupPlaylist p) =>
    h.title == p.title && h.type == p.type;

/// Indexes into [backup]'s playlists whose name [dest] already has.
Future<Set<int>> findClashes(PlaylistBackup backup, PlexBackend dest) async {
  final existing = await dest.allPlaylists();
  return {
    for (var i = 0; i < backup.playlists.length; i++)
      if (existing.any((h) => _sameName(h, backup.playlists[i]))) i
  };
}

Future<List<PlaylistResult>> restorePlaylists(
  PlaylistBackup backup,
  PlexBackend dest, {
  Map<int, ClashChoice> clashes = const {},
  bool Function()? cancelled,
  void Function(int done, int total)? onProgress,
}) async {
  // Read once, so lists made by this run never count as clashes.
  final existing = await dest.allPlaylists();
  final sameServer = backup.machineId == await dest.machineIdentifier();
  final sections = sameServer
      ? {for (final l in await dest.libraries()) l.id}
      : const <String>{};
  final restore = _Restore(dest, existing, sameServer, sections);
  final results = <PlaylistResult>[];
  final total = backup.playlists.length;
  for (var i = 0; i < total; i++) {
    final p = backup.playlists[i];
    if (cancelled?.call() ?? false) {
      results.add(PlaylistResult(p.title, ResultStatus.skipped,
          note: 'Cancelled'));
      continue;
    }
    try {
      results.add(await restore.one(p, clashes[i] ?? ClashChoice.skip));
    } catch (e) {
      results.add(
          PlaylistResult(p.title, ResultStatus.failed, note: _reason(e)));
    }
    onProgress?.call(i + 1, total);
  }
  return results;
}

/// Never the raw error: a [DioException] carries the request and its token.
String _reason(Object e) {
  if (e is BackendException) return e.message;
  if (e is PlaylistWriteError) return _reason(e.cause);
  final code = e is DioException ? e.response?.statusCode : null;
  if (code == 401 || code == 403) return 'Plex refused this.';
  return code == null ? 'Plex didn\'t answer.' : 'Plex error $code.';
}

String _label(BackupItem i) => i.grandparentTitle == null
    ? i.title
    : '${i.grandparentTitle} – ${i.title}';

/// The library a smart rule reads, or null when it can't be told.
String? _ruleSection(String content) {
  try {
    return RegExp(r'/library/sections/(\d+)/')
        .firstMatch(Uri.decodeComponent(content))
        ?.group(1);
  } on ArgumentError {
    return null;
  }
}

class _Restore {
  _Restore(this.dest, this.existing, this.sameServer, this.sections)
      : taken = {for (final h in existing) (h.title, h.type)};

  final PlexBackend dest;
  final List<PlaylistHead> existing;
  final bool sameServer;
  final Set<String> sections;
  final Set<(String, PlaylistType)> taken;
  final deleted = <String>{};

  Future<PlaylistResult> one(BackupPlaylist p, ClashChoice choice) async {
    final old = [
      for (final h in existing)
        if (_sameName(h, p) && !deleted.contains(h.id)) h
    ];
    if (old.isNotEmpty && choice == ClashChoice.skip) {
      return PlaylistResult(p.title, ResultStatus.skipped,
          note: 'Already there');
    }
    var title = p.title;
    if (old.isNotEmpty && choice == ClashChoice.keepBoth) {
      var n = 2;
      while (taken.contains(('${p.title} ($n)', p.type))) {
        n++;
      }
      title = '${p.title} ($n)';
    }

    final content = p.smartContent;
    String? note;
    PlaylistResult result;
    if (p.smart && !sameServer) {
      note = 'Made a normal playlist: smart rules don\'t move between servers.';
      result = await _items(p, title);
    } else if (p.smart &&
        content != null &&
        sections.contains(_ruleSection(content))) {
      result = await _smart(p, title, content);
    } else {
      if (p.smart) {
        note = 'Made a normal playlist: this profile can\'t see the library '
            'its rule uses.';
      }
      result = await _items(p, title);
    }
    if (result.status == ResultStatus.copied ||
        result.status == ResultStatus.partial) {
      taken.add((title, p.type));
    }
    final notes = [?note, ?result.note];

    if (old.isNotEmpty &&
        choice == ClashChoice.replace &&
        result.status != ResultStatus.skipped) {
      if (old.length > 1) {
        notes.add('Several playlists have this name, so none were deleted.');
      } else if (result.status != ResultStatus.copied) {
        notes.add('Kept the old one: the new copy isn\'t complete.');
      } else {
        try {
          await dest.deletePlaylistById(old.single.id);
          deleted.add(old.single.id);
        } catch (e) {
          notes.add('Couldn\'t delete the old one. ${_reason(e)}');
        }
      }
    }
    return PlaylistResult(title, result.status,
        added: result.added,
        total: result.total,
        missing: result.missing,
        note: notes.isEmpty ? null : notes.join(' '));
  }

  Future<List<String>> _readBack(String id, PlaylistType type) async => [
        for (final i in (await dest.readPlaylist(
                (id: id, title: '', type: type, smart: false, count: 0)))
            .items)
          i.ratingKey
      ];

  Future<PlaylistResult> _smart(
      BackupPlaylist p, String title, String content) async {
    final id = await dest.createSmartPlaylist(title, p.type, content);
    final got = await _readBack(id, p.type);
    return PlaylistResult(
        title, got.isEmpty ? ResultStatus.partial : ResultStatus.copied,
        added: got.length,
        total: got.length,
        note: got.isEmpty ? 'Its rule matches nothing here.' : null);
  }

  Future<PlaylistResult> _items(BackupPlaylist p, String title) async {
    if (p.items.isEmpty) {
      return PlaylistResult(title, ResultStatus.skipped,
          note: 'Empty playlist');
    }
    final matched = await _match(p.items);
    // Plex keeps each item once.
    final wanted = <String, BackupItem>{};
    final missing = <String>[];
    var unmatched = 0;
    for (var i = 0; i < p.items.length; i++) {
      final key = matched[i];
      if (key == null) {
        final label = _label(p.items[i]);
        if (!missing.contains(label)) {
          missing.add(label);
          unmatched++;
        }
      } else {
        wanted.putIfAbsent(key, () => p.items[i]);
      }
    }
    final total = wanted.length + unmatched;
    if (wanted.isEmpty) {
      return PlaylistResult(title, ResultStatus.skipped,
          total: total,
          missing: missing,
          note: 'None of its items are available here.');
    }
    String id;
    String? note;
    try {
      id = await dest.createPlaylistFromKeys(
          title, p.type, wanted.keys.toList());
    } on PlaylistWriteError catch (e) {
      id = e.id;
      note = 'Stopped partway. ${_reason(e)}';
    }
    final got = (await _readBack(id, p.type)).toSet();
    missing.addAll([
      for (final e in wanted.entries)
        if (!got.contains(e.key)) _label(e.value)
    ]);
    return PlaylistResult(
        title, missing.isEmpty ? ResultStatus.copied : ResultStatus.partial,
        added: wanted.keys.where(got.contains).length,
        total: total,
        missing: missing,
        note: note);
  }

  /// For each item, its key on [dest] or null. Every answer has been seen by
  /// this profile: Plex accepts writes of items a profile can't open.
  Future<List<String?>> _match(List<BackupItem> items) async {
    final byKey = <String, BackupItem>{};
    if (sameServer) {
      final keys = {for (final i in items) i.ratingKey}.toList();
      for (final found in await dest.itemsByKeys(keys)) {
        byKey[found.ratingKey] = found;
      }
    }
    return [
      for (final item in items)
        byKey[item.ratingKey] != null && byKey[item.ratingKey]!.guid == item.guid
            ? item.ratingKey
            : await _search(item)
    ];
  }

  bool _fits(BackupItem want, BackupItem got) =>
      (want.parentTitle == null || want.parentTitle == got.parentTitle) &&
      (want.grandparentTitle == null ||
          want.grandparentTitle == got.grandparentTitle) &&
      (want.year == null || want.year == got.year) &&
      (want.index == null || want.index == got.index) &&
      (want.parentIndex == null || want.parentIndex == got.parentIndex);

  Future<List<BackupItem>> _seen(List<BackupItem> found) async => found.isEmpty
      ? const []
      : dest.itemsByKeys([for (final i in found) i.ratingKey]);

  Future<String?> _search(BackupItem item) async {
    final guid = item.guid;
    if (guid != null) {
      final hits = await _seen(await dest.itemsByGuid(guid));
      if (hits.isNotEmpty) {
        final close = hits.where((h) => _fits(item, h));
        return (close.isEmpty ? hits : close).first.ratingKey;
      }
    }
    final titled = [
      for (final h in await dest.itemsByTitle(item.title, item.type))
        if (_fits(item, h)) h
    ];
    final hits = await _seen(titled);
    return hits.length == 1 ? hits.single.ratingKey : null;
  }
}
