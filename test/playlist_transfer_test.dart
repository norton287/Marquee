import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marquee/core/playlist_backup.dart';

BackupItem _item(String key) =>
    BackupItem(ratingKey: key, type: 'movie', title: 'Movie $key');

const _notOurs = "This isn't a Marquee playlist backup.";

Matcher _format(String message) =>
    throwsA(isA<FormatException>().having((e) => e.message, 'message', message));

void main() {
  group('backup format', () {
    test('round-trips, order and repeats kept', () {
      final text = PlaylistBackup(
        machineId: 'abc',
        created: DateTime.utc(2026, 12, 30),
        playlists: [
          BackupPlaylist(
              title: 'Mix',
              type: PlaylistType.video,
              items: [_item('7'), _item('3'), _item('7')]),
          const BackupPlaylist(
              title: 'Rules',
              type: PlaylistType.audio,
              smart: true,
              smartContent: 'server://abc/x',
              items: []),
        ],
      ).encode();
      final back = PlaylistBackup.decode(text);
      expect(back.machineId, 'abc');
      expect(back.created, DateTime.utc(2026, 12, 30));
      expect(back.playlists.first.items.map((i) => i.ratingKey), ['7', '3', '7']);
      expect(back.playlists.last.type, PlaylistType.audio);
      expect(back.playlists.last.smart, isTrue);
      expect(back.playlists.last.smartContent, 'server://abc/x');
    });

    test('fromPlex keeps every guid and survives a round trip', () {
      final item = BackupItem.fromPlex({
        'ratingKey': '12',
        'type': 'episode',
        'title': 'Pilot',
        'parentTitle': 'Season 1',
        'grandparentTitle': 'Show',
        'year': 2001,
        'index': 1,
        'parentIndex': 1,
        'guid': 'plex://episode/1',
        'Guid': [
          {'id': 'imdb://tt1'}
        ],
      });
      final back = BackupItem.fromJson(
          jsonDecode(jsonEncode(item.toJson())) as Map<String, dynamic>);
      expect(back.guid, 'plex://episode/1');
      expect(back.guids, ['imdb://tt1']);
      expect(back.grandparentTitle, 'Show');
      expect([back.year, back.index, back.parentIndex], [2001, 1, 1]);
    });

    test('a file that is not ours gets one plain message', () {
      const head = '"format":"marquee-playlists","version":1,"machineId":"a",'
          '"created":"2026-12-30T00:00:00Z"';
      for (final text in [
        '{}',
        '[]',
        'nonsense',
        '{$head,"playl',
        '{$head,"playlists":5}',
        '{$head,"playlists":[{"title":"x","type":"video","items":5}]}',
        '{$head,"playlists":[{"title":3,"type":"video","items":[]}]}',
        '{$head,"playlists":[{"title":"x","type":"photo","items":[]}]}',
      ]) {
        expect(() => PlaylistBackup.decode(text), _format(_notOurs),
            reason: text);
      }
    });

    test('a newer version says so', () {
      expect(
          () => PlaylistBackup.decode(
              '{"format":"marquee-playlists","version":2}'),
          _format('This backup was made by a newer version of Marquee.'));
    });
  });
}
