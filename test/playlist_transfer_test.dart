import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:marquee/core/backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/playlist_backup.dart';
import 'package:marquee/core/playlist_transfer.dart';
import 'package:marquee/core/plex.dart';
import 'package:marquee/core/providers.dart';
import 'package:marquee/core/storage.dart';
import 'package:marquee/ui/libraries_screen.dart';
import 'package:marquee/ui/playlist_transfer.dart';
import 'package:marquee/ui/theme.dart';

import 'fake_plex.dart';

BackupItem _item(String key) =>
    BackupItem(ratingKey: key, type: 'movie', title: 'Movie $key');

const _notOurs = "This isn't a Marquee playlist backup.";

Matcher _format(String message) =>
    throwsA(isA<FormatException>().having((e) => e.message, 'message', message));

const _server = ServerConfig(
    id: 'plex-machine',
    kind: ServerKind.plex,
    name: 'Plex',
    baseUrl: 'http://plex',
    token: 'secret-token',
    homeToken: 'secret-home',
    userId: 'u1',
    userName: 'me',
    machineId: 'machine');

const _me = PlexHomeUser(uuid: 'u1', name: 'me', admin: true);
const _them = PlexHomeUser(uuid: 'u2', name: 'Test');
const _locked = PlexHomeUser(uuid: 'u3', name: 'Locked', protected: true);

/// The dialog (or [home]) over a fake server; [other] is the other profile's
/// view of it.
Future<void> _open(
  WidgetTester tester, {
  required FakePlex mine,
  required FakePlex other,
  bool tv = false,
  List<PlexHomeUser> users = const [_me, _them],
  Widget? home,
  List<Override> overrides = const [],
}) async {
  tester.view.physicalSize = tv ? const Size(1920, 1080) : const Size(400, 900);
  tester.view.devicePixelRatio = tv ? 2 : 1;
  addTearDown(tester.view.reset);
  final storage = AppStorage(MemoryStore());
  await storage.load();
  await storage.saveServers([_server]);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      storageProvider.overrideWithValue(storage),
      deviceIsTvProvider.overrideWithValue(tv),
      backendsProvider.overrideWithValue({_server.id: mine.backend()}),
      homeUsersProvider.overrideWith((ref, token) async => users),
      profileConnectorProvider.overrideWithValue(
          ({required server, required user, pin}) async {
        if (user.protected && pin != '1234') {
          throw const BackendException("That PIN wasn't right.");
        }
        return other.backend();
      }),
      ...overrides,
    ],
    retry: (_, _) => null,
    child: AppLayout(
      width: tv ? 960 : 400,
      tv: tv,
      child: MaterialApp(
        home: home ??
            Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                      autofocus: true,
                      onPressed: () => showPlaylistTransfer(context, _server),
                      child: const Text('open'))),
            ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  if (home == null) {
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }
}

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

/// Arrows down until [label]'s control has the remote.
Future<void> _downTo(WidgetTester tester, String label) async {
  for (var i = 0; i < 20; i++) {
    if (Focus.of(tester.element(find.text(label))).hasFocus) return;
    await _press(tester, LogicalKeyboardKey.arrowDown);
  }
  fail('The remote never reached "$label"');
}

/// From a list to the dialog's Next button, as a remote does it: down to the
/// buttons, then right.
Future<void> _toNext(WidgetTester tester) async {
  bool on(String label) =>
      Focus.of(tester.element(find.text(label))).hasFocus;
  for (var i = 0; i < 20 && !on('Cancel') && !on('Next'); i++) {
    await _press(tester, LogicalKeyboardKey.arrowDown);
  }
  if (on('Cancel')) await _press(tester, LogicalKeyboardKey.arrowRight);
  expect(on('Next'), isTrue, reason: 'the remote never reached Next');
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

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

    test('an item id that is not a number is refused', () {
      for (final key in ['1/../../accounts', '1?X-Plex-Token=x', '', '1,2']) {
        final text = jsonEncode({
          'format': 'marquee-playlists',
          'version': 1,
          'machineId': 'a',
          'created': '2026-12-30T00:00:00Z',
          'playlists': [
            {
              'title': 'x',
              'type': 'video',
              'items': [
                {'ratingKey': key, 'type': 'movie', 'title': 't'}
              ]
            }
          ],
        });
        expect(() => PlaylistBackup.decode(text), _format(_notOurs),
            reason: key);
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

    test('ids that are not numbers never reach an address', () async {
      final server = FakePlex()..addItems(['1']);
      final plex = server.backend();
      final got = await plex.itemsByKeys(['1', '2/../../accounts']);
      expect(got.map((i) => i.ratingKey), ['1']);
      expect(server.gets, ['/library/metadata/1']);
      await expectLater(
          plex.createPlaylistFromKeys('x', PlaylistType.video, ['1?a=b']),
          throwsA(isA<ArgumentError>()));
      expect(server.writes, isEmpty);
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

  group('restore', () {
    BackupItem movie(String key,
            {String? guid, String? title, int? year}) =>
        BackupItem(
            ratingKey: key,
            type: 'movie',
            title: title ?? 'Movie $key',
            guid: guid ?? 'plex://movie/$key',
            year: year);

    PlaylistBackup backup(List<BackupPlaylist> lists,
            {String machine = 'machine'}) =>
        PlaylistBackup(
            machineId: machine,
            created: DateTime.utc(2026),
            playlists: lists);

    BackupPlaylist list(String title, List<BackupItem> items,
            {bool smart = false, String? content}) =>
        BackupPlaylist(
            title: title,
            type: PlaylistType.video,
            items: items,
            smart: smart,
            smartContent: content);

    Iterable<FakeList> named(FakePlex s, String title) =>
        s.lists.values.where((l) => l.title == title);

    test('same server copies in order by ratingKey', () async {
      final server = FakePlex()..addItems(['7', '3', '5']);
      final result = (await restorePlaylists(
              backup([
                list('Mix', [movie('7'), movie('3'), movie('7'), movie('5')])
              ]),
              server.backend()))
          .single;
      expect(result.status, ResultStatus.copied);
      expect(result.added, 3);
      expect(result.total, 3);
      expect(result.missing, isEmpty);
      expect(named(server, 'Mix').single.keys, ['7', '3', '5']);
    });

    test('a reused ratingKey with another guid falls back to the guid',
        () async {
      final server = FakePlex()
        ..item('7', title: 'Something else')
        ..item('90', title: 'Heat', guid: 'plex://movie/heat');
      await restorePlaylists(
          backup([
            list('Mix', [movie('7', guid: 'plex://movie/heat', title: 'Heat')])
          ]),
          server.backend());
      expect(named(server, 'Mix').single.keys, ['90']);
    });

    test('other server: guid, then a single title match, never the key',
        () async {
      final server = FakePlex(machineId: 'new')
        ..item('1', title: 'Wrong film at this key')
        ..item('50', title: 'Heat', guid: 'plex://movie/heat')
        ..item('60', title: 'Alien', guid: 'local://a', year: 1979)
        ..item('70', title: 'Twin', guid: 'local://b')
        ..item('71', title: 'Twin', guid: 'local://c');
      final result = (await restorePlaylists(
              backup([
                list('Mix', [
                  movie('1', guid: 'plex://movie/heat', title: 'Heat'),
                  movie('2', title: 'Alien', year: 1979),
                  movie('3', title: 'Twin'),
                ])
              ], machine: 'old'),
              server.backend()))
          .single;
      expect(named(server, 'Mix').single.keys, ['50', '60']);
      expect(result.status, ResultStatus.partial);
      expect(result.missing, ['Twin']);
    });

    test('unseen items are listed and never written, even by search',
        () async {
      final server = FakePlex()
        ..addItems(['1', '2'])
        ..unseen.add('2');
      final result = (await restorePlaylists(
              backup([
                list('Mix', [movie('1'), movie('2')])
              ]),
              server.backend()))
          .single;
      expect(named(server, 'Mix').single.keys, ['1']);
      expect(result.status, ResultStatus.partial);
      expect(result.missing, ['Movie 2']);
    });

    test('nothing visible creates nothing; an empty list is skipped', () async {
      final server = FakePlex()
        ..addItems(['1'])
        ..unseen.add('1');
      final results = await restorePlaylists(
          backup([
            list('Hidden', [movie('1')]),
            list('Empty', []),
          ]),
          server.backend());
      expect(results.map((r) => r.status),
          [ResultStatus.skipped, ResultStatus.skipped]);
      expect(server.writes, isEmpty);
    });

    test('a clash is skipped unless told otherwise', () async {
      final server = FakePlex()..playlist('1', 'Mix', ['9']);
      final source = backup([
        list('Mix', [movie('9')])
      ]);
      expect(await findClashes(source, server.backend()), {0});
      final result =
          (await restorePlaylists(source, server.backend())).single;
      expect(result.status, ResultStatus.skipped);
      expect(server.writes, isEmpty);
    });

    test('keep both takes the next free number', () async {
      final server = FakePlex()
        ..playlist('1', 'Mix', ['9'])
        ..playlist('2', 'Mix (2)', ['9']);
      await restorePlaylists(
          backup([
            list('Mix', [movie('9')])
          ]),
          server.backend(),
          clashes: {0: ClashChoice.keepBoth});
      expect(named(server, 'Mix (3)'), hasLength(1));
    });

    test('replace deletes the old one only when the new one is complete',
        () async {
      final server = FakePlex()
        ..playlist('1', 'Good', ['9'])
        ..playlist('2', 'Short', ['9'])
        ..addItems(['8'])
        ..unseen.add('8');
      final results = await restorePlaylists(
          backup([
            list('Good', [movie('9')]),
            list('Short', [movie('9'), movie('8')]),
          ]),
          server.backend(),
          clashes: {0: ClashChoice.replace, 1: ClashChoice.replace});
      expect(server.lists.containsKey('1'), isFalse);
      expect(server.lists.containsKey('2'), isTrue);
      expect(named(server, 'Short'), hasLength(2));
      expect(results.last.note, contains('Kept the old one'));
    });

    test('replace with two of that name deletes neither', () async {
      final server = FakePlex()
        ..playlist('1', 'Mix', ['9'])
        ..playlist('2', 'Mix', ['9']);
      final result = (await restorePlaylists(
              backup([
                list('Mix', [movie('9')])
              ]),
              server.backend(),
              clashes: {0: ClashChoice.replace}))
          .single;
      expect(named(server, 'Mix'), hasLength(3));
      expect(result.note, contains('Several'));
    });

    const rule = 'library:///directory/%2Flibrary%2Fsections%2F1%2Fall%3Ftype%3D1';

    test('smart: the rule on the same server', () async {
      final server = FakePlex()
        ..addItems(['4'])
        ..smartResult = ['4'];
      final result = (await restorePlaylists(
              backup([
                list('Rules', [movie('4')], smart: true, content: rule)
              ]),
              server.backend()))
          .single;
      expect(result.status, ResultStatus.copied);
      expect(named(server, 'Rules').single.content, rule);
    });

    test('smart: items instead when the rule library is hidden or elsewhere',
        () async {
      for (final machine in ['machine', 'other']) {
        final server = FakePlex()
          ..addItems(['4'])
          ..sections.remove('1');
        final result = (await restorePlaylists(
                backup([
                  list('Rules', [movie('4')], smart: true, content: rule)
                ], machine: machine),
                server.backend()))
            .single;
        expect(named(server, 'Rules').single.content, isNull, reason: machine);
        expect(result.note, contains('normal playlist'), reason: machine);
      }
    });

    test('smart: an empty result never replaces the old one', () async {
      final server = FakePlex()..playlist('1', 'Rules', ['9']);
      await restorePlaylists(
          backup([
            list('Rules', [movie('9')], smart: true, content: rule)
          ]),
          server.backend(),
          clashes: {0: ClashChoice.replace});
      expect(server.lists.containsKey('1'), isTrue);
    });

    test('two source lists with one title both copy', () async {
      final server = FakePlex()..addItems(['1', '2']);
      final results = await restorePlaylists(
          backup([
            list('Mix', [movie('1')]),
            list('Mix', [movie('2')]),
          ]),
          server.backend());
      expect(results.map((r) => r.status),
          [ResultStatus.copied, ResultStatus.copied]);
      expect(named(server, 'Mix'), hasLength(2));
    });

    test('a write failing halfway keeps the old one and runs the next',
        () async {
      final keys = [for (var i = 1; i <= 150; i++) '$i'];
      final server = FakePlex()
        ..playlist('900', 'Big', ['1'])
        ..addItems(keys)
        ..failPutsAfter = 0;
      final results = await restorePlaylists(
          backup([
            list('Big', [for (final k in keys) movie(k)]),
            list('Small', [movie('1')]),
          ]),
          server.backend(),
          clashes: {0: ClashChoice.replace});
      expect(results.first.status, ResultStatus.partial);
      expect(results.first.added, 100);
      expect(server.lists.containsKey('900'), isTrue);
      expect(results.last.status, ResultStatus.copied);
    });

    test('cancel stops between playlists', () async {
      final server = FakePlex()..addItems(['1']);
      var done = 0;
      final results = await restorePlaylists(
          backup([
            list('A', [movie('1')]),
            list('B', [movie('1')]),
          ]),
          server.backend(),
          cancelled: () => done > 0,
          onProgress: (d, t) => done = d);
      expect(results.map((r) => r.status),
          [ResultStatus.copied, ResultStatus.skipped]);
      expect(results.last.note, 'Cancelled');
    });
  });

  group('another profile', () {
    const server = ServerConfig(
        id: 's',
        kind: ServerKind.plex,
        name: 'Plex',
        baseUrl: 'http://home:32400',
        token: 'mine',
        accountToken: 'my-account',
        homeToken: 'home',
        machineId: 'machine');
    const other = PlexHomeUser(uuid: 'u2', name: 'Test');
    PlexResource resource(String machine) => PlexResource(
        name: 'Plex',
        machineId: machine,
        accessToken: 'theirs',
        connections: const ['https://elsewhere'],
        owned: false);

    test('uses the other profile\'s tokens and the current address', () async {
      final asked = <String>[];
      final plex = await connectProfile(
        server: server,
        user: other,
        pin: '1234',
        switchUser: (home, uuid, {pin}) async {
          asked.add('$home $uuid $pin');
          return 'their-account';
        },
        resources: (token) async => [resource('machine')],
      );
      expect(asked, ['home u2 1234']);
      expect(plex.config.token, 'theirs');
      expect(plex.config.accountToken, 'their-account');
      expect(plex.config.baseUrl, 'http://home:32400');
      plex.dispose();
    });

    test('a profile without this server says so', () async {
      await expectLater(
          connectProfile(
            server: server,
            user: other,
            switchUser: (home, uuid, {pin}) async => 'their-account',
            resources: (token) async => [resource('different')],
          ),
          throwsA(isA<BackendException>().having((e) => e.message, 'message',
              'That profile doesn\'t have access to this server.')));
    });
  });

  group('copy screen', () {
    FakePlex mine() => FakePlex()
      ..playlist('1', 'Films', ['10'])
      ..playlist('2', 'Songs', ['20'], type: 'audio');

    testWidgets('TV: copy two playlists with the remote only', (tester) async {
      final other = FakePlex()..addItems(['10', '20']);
      await _open(tester, mine: mine(), other: other, tv: true);
      await _press(tester, LogicalKeyboardKey.enter); // Copy
      expect(find.text('All'), findsOneWidget);
      await _press(tester, LogicalKeyboardKey.enter); // tick All
      await _toNext(tester);
      await _press(tester, LogicalKeyboardKey.enter);
      await _downTo(tester, 'Test');
      await _press(tester, LogicalKeyboardKey.enter);
      expect(other.lists.values.map((l) => l.title), ['Films', 'Songs']);
      await _downTo(tester, 'Done');
      await _press(tester, LogicalKeyboardKey.enter);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('a wrong PIN stays on the PIN step, selection kept',
        (tester) async {
      final other = FakePlex()..addItems(['10']);
      await _open(tester,
          mine: mine(), other: other, users: const [_me, _locked]);
      await _tap(tester, 'Copy to another profile');
      await _tap(tester, 'Films');
      await _tap(tester, 'Next');
      await _tap(tester, 'Locked');
      await tester.enterText(find.byType(TextField), '0000');
      await _tap(tester, 'Continue');
      expect(find.text("That PIN wasn't right."), findsOneWidget);
      await tester.enterText(find.byType(TextField), '1234');
      await _tap(tester, 'Continue');
      expect(other.lists.values.map((l) => l.title), ['Films']);
    });

    testWidgets('no other Home user: no copy action', (tester) async {
      await _open(tester, mine: mine(), other: FakePlex(), users: const [_me]);
      expect(find.text('Copy to another profile'), findsNothing);
    });

    testWidgets('a clash defaults to Skip', (tester) async {
      final other = FakePlex()..playlist('9', 'Films', ['10']);
      await _open(tester, mine: mine(), other: other, tv: true);
      await _press(tester, LogicalKeyboardKey.enter);
      await _press(tester, LogicalKeyboardKey.arrowDown); // Films
      await _press(tester, LogicalKeyboardKey.enter);
      await _toNext(tester);
      await _press(tester, LogicalKeyboardKey.enter);
      await _downTo(tester, 'Test');
      await _press(tester, LogicalKeyboardKey.enter);
      expect(find.textContaining('already there'), findsOneWidget);
      await _press(tester, LogicalKeyboardKey.enter); // Skip has the remote
      expect(other.writes, isEmpty);
      expect(find.text('Already there'), findsOneWidget);
    });

    testWidgets('a profile with no playlists still shows the button',
        (tester) async {
      await _open(tester,
          mine: FakePlex(),
          other: FakePlex(),
          home: const LibrariesScreen());
      expect(find.text('Copy or back up playlists'), findsOneWidget);
    });
  });

  group('file', () {
    final saved = <String, Uint8List>{};
    String? picked;
    var opens = 0;

    setUp(() {
      saved.clear();
      picked = null;
      opens = 0;
      final save = saveBackupFile;
      final open = openBackupFile;
      saveBackupFile = (name, bytes) async {
        saved[name] = bytes;
        return true;
      };
      openBackupFile = () async {
        opens++;
        return picked;
      };
      addTearDown(() {
        saveBackupFile = save;
        openBackupFile = open;
      });
    });

    testWidgets('backup saves the ticked playlists, dated, without tokens',
        (tester) async {
      final mine = FakePlex()
        ..playlist('1', 'Films', ['10'])
        ..playlist('2', 'More', ['20']);
      await _open(tester, mine: mine, other: FakePlex());
      await _tap(tester, 'Back up to a file');
      await _tap(tester, 'Films');
      await _tap(tester, 'Next');
      expect(saved.keys.single,
          matches(r'^marquee-playlists-\d{4}-\d{2}-\d{2}\.json$'));
      final text = utf8.decode(saved.values.single);
      expect(PlaylistBackup.decode(text).playlists.map((p) => p.title),
          ['Films']);
      expect(text, isNot(contains('secret')));
      expect(find.text('Saved 1 playlist.'), findsOneWidget);
    });

    testWidgets('restore from a file into the current profile',
        (tester) async {
      final mine = FakePlex()..addItems(['10']);
      picked = PlaylistBackup(
          machineId: 'machine',
          created: DateTime.utc(2026),
          playlists: const [
            BackupPlaylist(title: 'Films', type: PlaylistType.video, items: [
              BackupItem(
                  ratingKey: '10',
                  type: 'movie',
                  title: 'Movie 10',
                  guid: 'plex://movie/10')
            ])
          ]).encode();
      await _open(tester, mine: mine, other: FakePlex());
      await _tap(tester, 'Restore from a file');
      await _tap(tester, 'All');
      await _tap(tester, 'Next');
      await _tap(tester, 'This profile');
      expect(mine.lists.values.map((l) => l.title), ['Films']);
      expect(find.text('Copied, 1 items'), findsNothing);
      expect(find.text('Copied, 1 item'), findsOneWidget);
    });

    testWidgets('a cancelled picker does nothing', (tester) async {
      await _open(tester, mine: FakePlex(), other: FakePlex());
      await _tap(tester, 'Restore from a file');
      expect(opens, 1);
      expect(find.text('Restore from a file'), findsOneWidget);
    });

    testWidgets('a wrong file says so', (tester) async {
      picked = 'holiday photos';
      await _open(tester, mine: FakePlex(), other: FakePlex());
      await _tap(tester, 'Restore from a file');
      expect(find.text("This isn't a Marquee playlist backup."),
          findsOneWidget);
    });

    testWidgets('a computer using the TV layout keeps the file actions',
        (tester) async {
      await _open(tester,
          mine: FakePlex(),
          other: FakePlex(),
          overrides: [tvProvider.overrideWithValue(true)]);
      expect(find.text('Back up to a file'), findsOneWidget);
      expect(find.text('Restore from a file'), findsOneWidget);
    });

    testWidgets('TV has no file actions', (tester) async {
      await _open(tester, mine: FakePlex(), other: FakePlex(), tv: true);
      expect(find.text('Copy to another profile'), findsOneWidget);
      expect(find.text('Back up to a file'), findsNothing);
      expect(find.text('Restore from a file'), findsNothing);
    });
  });
}
