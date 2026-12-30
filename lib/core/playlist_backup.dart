/// A Plex playlist backup: what a file holds, and what a copy carries from one
/// profile to another. No tokens, ever.
library;

import 'dart:convert';

import 'models.dart';

const _format = 'marquee-playlists';
const _version = 1;
const _notOurs = "This isn't a Marquee playlist backup.";

enum PlaylistType { audio, video }

/// Plex item ids are numbers. They go into request paths, so nothing else does.
bool isRatingKey(String key) => RegExp(r'^\d+$').hasMatch(key);

/// One entry, with enough to find it again on a rebuilt server.
class BackupItem {
  const BackupItem({
    required this.ratingKey,
    required this.type,
    required this.title,
    this.guid,
    this.guids = const [],
    this.parentTitle,
    this.grandparentTitle,
    this.year,
    this.index,
    this.parentIndex,
  });

  final String ratingKey;
  final String type;
  final String title;
  final String? guid;

  /// External ids (`imdb://…`), when the server sends them.
  final List<String> guids;
  final String? parentTitle;
  final String? grandparentTitle;
  final int? year;
  final int? index;
  final int? parentIndex;

  factory BackupItem.fromPlex(Map<String, dynamic> m) => BackupItem(
        ratingKey: '${m['ratingKey']}',
        type: '${m['type']}',
        title: '${m['title'] ?? ''}',
        guid: m['guid'] as String?,
        guids: [
          for (final g in (m['Guid'] as List?) ?? const []) '${(g as Map)['id']}'
        ],
        parentTitle: m['parentTitle'] as String?,
        grandparentTitle: m['grandparentTitle'] as String?,
        year: asInt(m['year']),
        index: asInt(m['index']),
        parentIndex: asInt(m['parentIndex']),
      );

  factory BackupItem.fromJson(Map<String, dynamic> m) => BackupItem(
        ratingKey: isRatingKey(m['ratingKey'] as String)
            ? m['ratingKey'] as String
            : throw const FormatException(_notOurs),
        type: m['type'] as String,
        title: m['title'] as String,
        guid: m['guid'] as String?,
        guids: ((m['guids'] as List?) ?? const []).cast<String>().toList(),
        parentTitle: m['parentTitle'] as String?,
        grandparentTitle: m['grandparentTitle'] as String?,
        year: m['year'] as int?,
        index: m['index'] as int?,
        parentIndex: m['parentIndex'] as int?,
      );

  Map<String, dynamic> toJson() => {
        'ratingKey': ratingKey,
        'type': type,
        'title': title,
        'guid': ?guid,
        if (guids.isNotEmpty) 'guids': guids,
        'parentTitle': ?parentTitle,
        'grandparentTitle': ?grandparentTitle,
        'year': ?year,
        'index': ?index,
        'parentIndex': ?parentIndex,
      };
}

class BackupPlaylist {
  const BackupPlaylist({
    required this.title,
    required this.type,
    required this.items,
    this.smart = false,
    this.smartContent,
  });

  final String title;
  final PlaylistType type;
  final bool smart;

  /// A smart playlist's rule (Plex `content` URI), good on its own server only.
  final String? smartContent;
  final List<BackupItem> items;

  factory BackupPlaylist.fromJson(Map<String, dynamic> m) => BackupPlaylist(
        title: m['title'] as String,
        type: PlaylistType.values.byName(m['type'] as String),
        smart: (m['smart'] as bool?) ?? false,
        smartContent: m['smartContent'] as String?,
        items: [
          for (final i in m['items'] as List)
            BackupItem.fromJson(i as Map<String, dynamic>)
        ],
      );

  Map<String, dynamic> toJson() => {
        'title': title,
        'type': type.name,
        if (smart) 'smart': true,
        'smartContent': ?smartContent,
        'items': [for (final i in items) i.toJson()],
      };
}

class PlaylistBackup {
  const PlaylistBackup({
    required this.machineId,
    required this.created,
    required this.playlists,
  });

  final String machineId;
  final DateTime created;
  final List<BackupPlaylist> playlists;

  String encode() => jsonEncode({
        'format': _format,
        'version': _version,
        'machineId': machineId,
        'created': created.toUtc().toIso8601String(),
        'playlists': [for (final p in playlists) p.toJson()],
      });

  /// Throws [FormatException] with a message fit to show.
  static PlaylistBackup decode(String text) {
    try {
      final m = jsonDecode(text) as Map<String, dynamic>;
      if (m['format'] != _format) throw const FormatException(_notOurs);
      if ((m['version'] as int) > _version) {
        throw const FormatException(
            'This backup was made by a newer version of Marquee.');
      }
      return PlaylistBackup(
        machineId: m['machineId'] as String,
        created: DateTime.parse(m['created'] as String),
        playlists: [
          for (final p in m['playlists'] as List)
            BackupPlaylist.fromJson(p as Map<String, dynamic>)
        ],
      );
    } on FormatException catch (e) {
      if (e.message.startsWith('This backup')) rethrow;
      throw const FormatException(_notOurs);
    } catch (_) {
      // Wrong field types in a damaged or hand-edited file.
      throw const FormatException(_notOurs);
    }
  }
}
