import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marquee/core/demo.dart';
import 'package:marquee/core/jellyfin.dart';
import 'package:marquee/core/letters.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/plex.dart';
import 'package:marquee/ui/add_server_screen.dart' show demoServer;
import 'package:marquee/ui/library_pages.dart';

MediaItem _item(String title, {String? sortTitle, String? sortName}) => MediaItem(
    serverId: 's', id: title, kind: MediaKind.album, title: title,
    sortTitle: sortTitle, sortName: sortName);

void main() {
  group('letter rule', () {
    test('first letter, accents folded; digits, punctuation and other scripts under #', () {
      expect(letterOfTitle('Beatles'), 'B');
      expect(letterOfTitle('R.E.M.'), 'R');
      expect(letterOfTitle('élan'), 'E');
      // Servers sort a leading bracket, quote or dot before the digits (Plex's
      // own jump bar files them under #).
      expect(letterOfTitle('...And Justice for All'), '#');
      expect(letterOfTitle('"Heroes"'), '#');
      expect(letterOfTitle("(What's the Story) Morning Glory?"), '#');
      expect(letterOfTitle('  Beatles'), 'B');
      expect(letterOfTitle('2Pac'), '#');
      expect(letterOfTitle('東京事変'), '#');
      expect(letterOfTitle(''), '#');
    });

    test("an item goes by the server's sort name", () {
      // No sort name: Plex sorts by the title as it is ("The Buggles" under
      // T, checked on the owner's PMS 2026-12-05).
      expect(letterOf(_item('The Buggles')), 'T');
      expect(letterOf(_item('The Beatles', sortName: 'beatles')), 'B');
      expect(letterOf(_item('The The', sortTitle: 'The')), 'T');
    });

    test('the column order', () {
      expect(letterKeys.length, 27);
      expect(letterKeys.first, '#');
      expect(letterKeys[1], 'A');
      expect(letterKeys.last, 'Z');
    });

    test('Plex and Jellyfin keep the sort name', () {
      final plex = PlexBackend(const ServerConfig(
          id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'));
      expect(plex.parse({'ratingKey': '1', 'type': 'album', 'title': 'The Wall',
          'titleSort': 'Wall'}).sortName, 'Wall');
      final jf = JellyfinBackend(const ServerConfig(
          id: 'j', kind: ServerKind.jellyfin, name: 'J', baseUrl: 'http://h',
          token: 't', userId: 'u'));
      final a = jf.parse({'Id': '1', 'Type': 'MusicAlbum', 'Name': 'The Wall',
          'SortName': 'wall'});
      expect(a.sortName, 'wall');
      expect(a.sortTitle, isNull);
    });
  });

  group('findLetterStart', () {
    late List<MediaItem> items;
    var reads = 0;
    Future<List<MediaItem>> read(int s, int c) async {
      reads++;
      return items.skip(s).take(c).toList();
    }
    Future<int> find(String letter, int? estimate) => findLetterStart(letter,
        total: items.length, estimate: estimate, read: read);
    void use(List<String> titles) {
      items = [for (final t in titles) _item(t)];
      reads = 0;
    }

    test('a small list is answered from one read, whatever the estimate', () async {
      use(['1999', 'A1', 'A2', 'B1', 'B2', 'C1']);
      expect(await find('B', 3), 3);
      expect(reads, 1);
      expect(await find('B', 1), 3);
      expect(await find('B', null), 3);
    });

    test('"#" is the top, without reading anything', () async {
      use(['1999', 'A1']);
      expect(await find('#', 0), 0);
      expect(await find('#', null), 0);
      expect(reads, 0);
    });

    // 3,016 titles: 16 digit ones, then ~116 per letter.
    List<String> big() => [
          for (var n = 0; n < 16; n++) '${1000 + n}',
          for (var i = 0; i < 3000; i++)
            '${letterKeys[1 + i * 26 ~/ 3000]}${i.toString().padLeft(4, '0')}',
        ];

    test('a right estimate is confirmed with one small read', () async {
      use(big());
      final r = items.indexWhere((i) => i.title.startsWith('R'));
      expect(await find('R', r), r);
      expect(reads, 1);
    });

    test('an estimate one off (Plex albums) is still one read', () async {
      use(big());
      final r = items.indexWhere((i) => i.title.startsWith('R'));
      expect(await find('R', r - 1), r);
      expect(reads, 1);
      reads = 0;
      expect(await find('R', r + 1), r);
      expect(reads, 1);
    });

    test('a wrong estimate falls back to a binary search', () async {
      use(big());
      final r = items.indexWhere((i) => i.title.startsWith('R'));
      expect(await find('R', 0), r);
      expect(reads, lessThanOrEqualTo(16));
      reads = 0;
      expect(await find('R', r + 700), r);
      expect(reads, lessThanOrEqualTo(16));
      reads = 0;
      expect(await find('R', null), r);
      expect(reads, lessThanOrEqualTo(16));
    });

    test('other scripts after Z stay after Z', () async {
      use(['A1', 'B1', 'M1', 'Z1', 'Z2', '東京', '大阪']);
      expect(await find('M', null), 2);
      expect(await find('Z', null), 3);
      use([
        for (var i = 0; i < 400; i++) 'M$i',
        for (var i = 0; i < 400; i++) '東京$i',
      ]);
      expect(await find('M', null), 0);
      expect(await find('Z', 300), 400);
    });

    test('a letter whose probe lands in the tail first', () async {
      use(['A1', for (var i = 0; i < 900; i++) '大阪$i']);
      expect(await find('A', null), 0);
      expect(await find('A', 500), 0);
    });

    test('a bracketed title first, then digits, still finds the letters', () async {
      use([
        "(What's the Story) Morning Glory?", '1999', '21', '4:44', '808s',
        for (final l in letterKeys.skip(1))
          for (var i = 0; i < 40; i++) '$l$i',
      ]);
      expect(await find('R', 5 + 17 * 40), 5 + 17 * 40);
      expect(await find('R', null), 5 + 17 * 40);
    });

    test('a stray symbol-led title inside a letter doesn\'t win over the real start', () async {
      use([
        for (var i = 0; i < 50; i++) 'A$i',
        'Æon Flux', // folds to nothing: '#', sorted among the A's
        for (var i = 0; i < 50; i++) 'B$i',
        for (var i = 0; i < 50; i++) 'C$i',
      ]);
      expect(await find('B', 51), 51);
    });

    test('an empty last letter ends the list without a search', () async {
      use([for (var i = 0; i < 300; i++) 'A$i', for (var i = 0; i < 300; i++) 'Y$i']);
      expect(await find('Z', 600), 600);
      expect(reads, 1);
    });

    test('an empty letter gives where the next one starts', () async {
      use(['A1', 'B1', 'D1']);
      expect(await find('C', null), 2);
    });
  });

  group('Demo letters', () {
    test('letterStart and lettersPresent match the list', () async {
      final demo = DemoBackend(demoServer);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      for (final view in [LibraryView.items, LibraryView.artists, LibraryView.tracks]) {
        final query = LibraryQuery(view: view);
        final all = (await demo.libraryItems(music, limit: 10000, query: query)).items;
        final present = {for (final i in all) letterOf(i)};
        expect(await demo.lettersPresent(music, query: query, total: all.length), present,
            reason: '$view');
        for (final l in present.where((l) => l != '#')) {
          expect(await demo.letterStart(music, l, query: query, total: all.length),
              all.indexWhere((i) => letterOf(i) == l), reason: '$view $l');
        }
      }
    });
  });

  group('LibraryPages', () {
    final all = [for (var i = 0; i < 250; i++) _item('A$i')];
    late List<(int, int)> calls;
    setUp(() => calls = []);
    PageLoader loader(List<MediaItem> items, {int? claimed, Object? failAt}) =>
        (start, limit) async {
          calls.add((start, limit));
          if (failAt == start) throw Exception('down');
          return Paged(items.skip(start).take(limit).toList(), claimed ?? items.length);
        };

    test('loads only the pages asked for, once', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all));
      expect(pages.total, 250);
      expect(pages.at(0)?.title, 'A0');
      expect(pages.at(60), isNull);
      pages.want(130);
      pages.want(130);
      await pages.ensure(130);
      expect(calls, [(0, 60), (120, 60)]);
      expect(pages.at(130)?.title, 'A130');
    });

    test("shrinks when the server's total was too big", () async {
      final pages = LibraryPages();
      await pages.reset(loader(all.take(180).toList(), claimed: 250));
      await pages.ensure(200);
      expect(pages.total, 180);
      final short = LibraryPages();
      await short.reset(loader(all.take(160).toList(), claimed: 250));
      await short.ensure(130);
      expect(short.total, 160);
    });

    test('a transient short mid-list page is refetched, not taken as the end', () async {
      final pages = LibraryPages();
      var shortOnce = true;
      await pages.reset((start, limit) async {
        calls.add((start, limit));
        if (start == 60 && shortOnce) {
          shortOnce = false;
          return Paged(all.skip(start).take(59).toList(), all.length);
        }
        return Paged(all.skip(start).take(limit).toList(), all.length);
      });
      await pages.ensure(70);
      expect(pages.total, 250); // not shrunk to the short page's end (119)
      expect(pages.at(70)?.title, 'A70');
      expect(pages.at(119)?.title, 'A119');
    });

    test('a page that stays short while the list goes on keeps the tail and can retry', () async {
      final pages = LibraryPages();
      await pages.reset((start, limit) async {
        calls.add((start, limit));
        return Paged(all.skip(start).take(start == 60 ? 59 : limit).toList(), all.length);
      });
      await pages.ensure(70);
      expect(pages.total, 250);
      expect(pages.at(60)?.title, 'A60'); // what arrived shows
      expect(pages.at(119), isNull); // the missing place stays grey
      expect(pages.at(120)?.title, 'A120'); // the next page was verified and kept
      final before = calls.where((c) => c.$1 == 60).length;
      pages.retryFailed();
      await pages.ensure(119);
      expect(calls.where((c) => c.$1 == 60).length, greaterThan(before));
      expect(pages.total, 250);
    });

    test("a stale query's page never lands", () async {
      final pages = LibraryPages();
      final slow = Completer<Paged>();
      final first = pages.reset((s, l) => slow.future);
      final second = pages.reset(loader([_item('B0')]));
      slow.complete(Paged([_item('OLD')], 1));
      await first;
      await second;
      expect(pages.at(0)?.title, 'B0');
    });

    test('a failed page waits for retryFailed', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all, failAt: 60));
      await pages.ensure(70);
      expect(pages.pageError, isNotNull);
      pages.want(70);
      await pumpEventQueue();
      expect(calls.where((c) => c.$1 == 60).length, 1);
      pages.retryFailed();
      pages.want(70);
      await pumpEventQueue();
      expect(calls.where((c) => c.$1 == 60).length, 2);
    });

    test('read gives items across pages, loading only those pages', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all));
      final got = await pages.read(118, 4);
      expect(got.map((i) => i.title), ['A118', 'A119', 'A120', 'A121']);
      expect(calls, [(0, 60), (60, 60), (120, 60)]);
      expect(await pages.read(248, 10), hasLength(2));
    });

    test('read fails when a page it needs fails (never shifts items)', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all, failAt: 60));
      await expectLater(pages.read(50, 20), throwsA(anything));
    });

    test('retryFailed tells the list to ask again', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all, failAt: 60));
      await pages.ensure(70);
      var told = 0;
      pages.addListener(() => told++);
      pages.retryFailed();
      expect(told, 1);
    });

    test('the first page failing is the error', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all, failAt: 0));
      expect(pages.error, isNotNull);
      expect(pages.started, isTrue);
    });

    test('runAround gives the loaded run around an index', () async {
      final pages = LibraryPages();
      await pages.reset(loader(all));
      await pages.ensure(70);
      final (run, at) = pages.runAround(70);
      expect(run.length, 120);
      expect(run[at].title, 'A70');
      final gap = LibraryPages();
      await gap.reset(loader(all));
      await gap.ensure(130);
      final (run2, at2) = gap.runAround(130);
      expect(run2.first.title, 'A120');
      expect(run2[at2].title, 'A130');
    });
  });
}
