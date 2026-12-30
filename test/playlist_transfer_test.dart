import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/playlist_backup.dart';
import 'package:marquee/core/plex.dart';

import 'fake_plex.dart';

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

  group('Plex playlist calls', () {
    test('allPlaylists ignores hidden libraries and skips photo ones', () async {
      final server = FakePlex()
        ..playlist('1', 'Films', ['10'], section: '1')
        ..playlist('2', 'Songs', ['20'], type: 'audio', section: '3')
        ..playlist('3', 'Pics', [], type: 'photo');
      final plex = server.backend(hidden: {'1'});
      final heads = await plex.allPlaylists();
      expect(heads.map((h) => h.title), ['Films', 'Songs']);
      expect(heads.last.type, PlaylistType.audio);
      expect(heads.first.count, 1);
    });

    test('2500 keys are written in batches of 100, in order', () async {
      final server = FakePlex();
      final keys = [for (var i = 1; i <= 2500; i++) '$i'];
      server.addItems(keys);
      final id = await server
          .backend()
          .createPlaylistFromKeys('Big', PlaylistType.video, keys);
      expect(server.writes.where((w) => w.startsWith('POST')).length, 1);
      expect(server.writes.where((w) => w.startsWith('PUT')).length, 24);
      expect(server.lists[id]!.keys, keys);
    });

    test('a failed later batch says what was created', () async {
      final server = FakePlex()..failPutsAfter = 0;
      final keys = [for (var i = 1; i <= 150; i++) '$i'];
      server.addItems(keys);
      await expectLater(
          server
              .backend()
              .createPlaylistFromKeys('Big', PlaylistType.video, keys),
          throwsA(isA<PlaylistWriteError>()
              .having((e) => e.id, 'id', isNotEmpty)));
    });

    test('itemsByKeys asks in batches and omits unseen keys', () async {
      final server = FakePlex();
      final keys = [for (var i = 1; i <= 150; i++) '$i'];
      server
        ..addItems(keys)
        ..unseen.addAll(['2', '149']);
      final got = await server.backend().itemsByKeys(keys);
      expect(got.length, 148);
      expect(server.gets.where((g) => g.startsWith('/library/metadata/')).length,
          2);
      expect(await server.backend().itemsByKeys(['2']), isEmpty);
    });

    test('reading a smart playlist keeps its rule and current items', () async {
      final server = FakePlex()
        ..playlist('1', 'Rules', ['10'], content: 'library:///directory/x');
      final plex = server.backend();
      final list = await plex.readPlaylist((await plex.allPlaylists()).single);
      expect(list.smart, isTrue);
      expect(list.smartContent, 'library:///directory/x');
      expect(list.items.single.guid, 'plex://movie/10');
    });
  });
}
