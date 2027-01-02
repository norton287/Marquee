import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart' as as_;
import 'package:audio_session/audio_session.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:marquee/app.dart';
import 'package:marquee/core/audio_focus.dart';
import 'package:marquee/core/audio_handler.dart';
import 'package:marquee/core/backend.dart';
import 'package:marquee/core/car_library.dart';
import 'package:marquee/core/car_log.dart';
import 'package:marquee/core/car_watch.dart';
import 'package:marquee/core/demo.dart';
import 'package:marquee/core/letters.dart';
import 'package:marquee/core/jellyfin.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/music_engine.dart';
import 'package:marquee/core/network.dart';
import 'package:marquee/core/phone_input.dart';
import 'package:marquee/core/plex.dart';
import 'package:marquee/core/pro.dart';
import 'package:marquee/core/pro_gate.dart';
import 'package:marquee/core/providers.dart';
import 'package:marquee/core/storage.dart';
import 'package:marquee/core/voice_search.dart';
import 'package:marquee/ui/add_server_screen.dart';
import 'package:marquee/ui/home_screen.dart';
import 'package:marquee/ui/libraries_screen.dart';
import 'package:marquee/ui/letter_column.dart';
import 'package:marquee/ui/theme.dart' show AppLayout, Palette;
import 'package:marquee/ui/library_screen.dart';
import 'package:marquee/ui/manage.dart';
import 'package:marquee/ui/music.dart';
import 'package:marquee/ui/nav.dart';
import 'package:marquee/ui/pro_widgets.dart';
import 'package:marquee/ui/phone_input.dart';
import 'package:media_kit/media_kit.dart';
import 'package:marquee/ui/player/player_screen.dart';
import 'package:marquee/ui/player/player_widgets.dart';
import 'package:marquee/ui/player/up_next.dart';
import 'package:marquee/ui/shell.dart';
import 'package:marquee/ui/widgets.dart';

Future<AppStorage> _storage(
    {bool demo = true, List<ServerConfig> extra = const []}) async {
  final storage = AppStorage(MemoryStore());
  await storage.load();
  if (demo || extra.isNotEmpty) {
    await storage.saveServers([if (demo) demoServer, ...extra]);
  }
  return storage;
}

Future<void> _pump(WidgetTester tester, Size size,
    {bool tv = false,
    bool demo = true,
    List<ServerConfig> servers = const [],
    List<Override> overrides = const []}) async {
  Artwork.network = false;
  DemoBackend.resetSubtitles();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final storage = await _storage(demo: demo, extra: servers);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      storageProvider.overrideWithValue(storage),
      deviceIsTvProvider.overrideWithValue(tv),
      ...overrides,
    ],
    retry: (_, _) => null,
    child: const MarqueeApp(),
  ));
  await tester.pumpAndSettle();
}

/// A [TrackPlayer] that records what the engine asks and lets a test say
/// when a track ends or fails.
class FakeTrackPlayer implements TrackPlayer {
  final calls = <String>[];
  final _playing = StreamController<bool>.broadcast(sync: true);
  final _position = StreamController<Duration>.broadcast(sync: true);
  final _duration = StreamController<Duration>.broadcast(sync: true);
  final _completed = StreamController<void>.broadcast(sync: true);
  final _error = StreamController<String>.broadcast(sync: true);
  final _buffering = StreamController<bool>.broadcast(sync: true);

  @override
  Stream<bool> get buffering => _buffering.stream;
  void buffer(bool b) => _buffering.add(b);
  @override
  Stream<bool> get playing => _playing.stream;
  @override
  Stream<Duration> get position => _position.stream;
  @override
  Stream<Duration> get duration => _duration.stream;
  @override
  Stream<void> get completed => _completed.stream;
  @override
  Stream<String> get error => _error.stream;

  @override
  Future<void> open(String url, Map<String, String> headers,
      {Duration? start}) async {
    calls.add('open $url${start == null ? '' : ' @${start.inSeconds}'}');
    _position.add(Duration.zero); // as media_kit does on every open
  }
  @override
  Future<void> play() async {
    calls.add('play');
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    _playing.add(false);
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration to) async => calls.add('seek ${to.inSeconds}');
  @override
  Future<void> dispose() async => calls.add('dispose');

  void at(Duration d) => _position.add(d);
  void finish() => _completed.add(null);
  void lasts(Duration d) => _duration.add(d);
  void fail(String e) => _error.add(e);
}

/// The demo library, recording stream requests and play reports; streams
/// are `u:<track id>` so a test can tell which track was opened.
class RecordingDemo extends DemoBackend {
  RecordingDemo() : super(demoServer);
  final resolved = <String>[];
  final reports = <String>[];
  int failNext = 0;

  /// While set, stream lookups wait for it (a slow server).
  Completer<void>? gate;

  /// An album that gains a track (the server changed behind the car).
  String? extraTrackFor;
  /// While set, container reads wait for it (a slow album lookup).
  Completer<void>? childrenGate;

  @override
  Future<List<MediaItem>> children(MediaItem parent) async {
    await childrenGate?.future;
    final list = await super.children(parent);
    return parent.id == extraTrackFor
        ? [...list, MediaItem(serverId: 'demo', id: 'new-track', kind: MediaKind.track, title: 'New')]
        : list;
  }

  @override
  Future<PlaybackSource> playback(MediaItem item, PlaybackRequest request) async {
    resolved.add(item.id);
    await gate?.future;
    if (failNext > 0) {
      failNext--;
      throw DioException(
          requestOptions: RequestOptions(path: '/x'),
          type: DioExceptionType.connectionError);
    }
    return PlaybackSource(
        url: 'u:${item.id}', method: PlayMethod.directPlay, sessionId: 's');
  }

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) async {
    reports.add('${item.id} ${state.name}');
  }
}

/// A server that's offline: every music call fails.
class OfflineDemo extends DemoBackend {
  OfflineDemo() : super(demoServer);
  Never _down() => throw StateError('offline');
  @override
  Future<List<FilterValue>> musicGenres(Library library) async => _down();
  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) async => _down();
  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
          {String? artistLetter, int limit = 500}) async =>
      _down();
  @override
  Future<List<MediaItem>> genreTracks(Library library, FilterValue genre,
          {int limit = 200}) async =>
      _down();
  @override
  Future<Paged> libraryItems(Library library,
          {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async =>
      _down();
  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) async => _down();
  @override
  Future<List<MediaItem>> playlistsFor(MediaItem item) async => _down();
  @override
  Future<List<MediaItem>> musicPlaylists() async => _down();
  @override
  Future<List<MediaItem>> search(String query) async => _down();
  @override
  Future<List<MediaItem>> randomTracks(Library library, {int limit = 200}) async => _down();
}

/// A server that answers its library slowly, or drops the connection once.
class FlakyDemo extends DemoBackend {
  FlakyDemo({this.delay = Duration.zero, this.dropFirst = false}) : super(demoServer);
  final Duration delay;
  bool dropFirst;
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    await Future<void>.delayed(delay);
    if (dropFirst) {
      dropFirst = false;
      throw DioException(
          requestOptions: RequestOptions(path: '/x'),
          type: DioExceptionType.connectionError);
    }
    return super.libraryItems(library, start: start, limit: limit, query: query);
  }
}

/// A server whose track lists can be held back, like a slow real one.
class SlowListDemo extends DemoBackend {
  SlowListDemo() : super(demoServer);

  Completer<void>? gate;
  @override
  Future<List<MediaItem>> children(MediaItem item) async {
    await gate?.future;
    return super.children(item);
  }
}

/// A server whose library list can be held back, like a slow real one.
class SlowLibrariesDemo extends DemoBackend {
  SlowLibrariesDemo(super.config);

  Completer<void>? gate;
  @override
  Future<List<Library>> libraries() async {
    await gate?.future;
    return super.libraries();
  }
}

/// A server with a smart music playlist that can't be added to by hand.
class SmartListDemo extends DemoBackend {
  SmartListDemo() : super(demoServer);

  /// What each playlist read asked for; "Smart mix" holds 2000 tracks.
  final limits = <int?>[];
  @override
  Future<List<MediaItem>> playlistTracks(MediaItem playlist, {int? limit}) async {
    limits.add(limit);
    if (playlist.id != 'smart1') return super.playlistTracks(playlist, limit: limit);
    final all = [
      for (var i = 0; i < 2000; i++)
        MediaItem(serverId: 'demo', id: 'st$i', kind: MediaKind.track, title: 'Song $i'),
    ];
    return limit == null ? all : all.take(limit).toList();
  }

  @override
  Future<List<MediaItem>> musicPlaylists() async => [
        ...await super.musicPlaylists(),
        const MediaItem(serverId: 'demo', id: 'smart1', kind: MediaKind.playlist,
            title: 'Smart mix', smart: true),
      ];
}

/// A server at an address that no longer answers (home IP on mobile data):
/// every read hangs.
class UnreachableDemo extends DemoBackend {
  UnreachableDemo() : super(demoServer);
  final _never = Completer<Never>();
  @override
  Future<Paged> libraryItems(Library library,
          {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) =>
      _never.future;
  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) => _never.future;
  @override
  Future<List<MediaItem>> musicPlaylists() => _never.future;
}

/// A server object whose connection was closed (replaced after an address
/// change): every read fails the way a closed Dio does.
class ClosedDemo extends DemoBackend {
  ClosedDemo() : super(demoServer);
  Never _closed() => throw DioException(
      requestOptions: RequestOptions(path: '/x'),
      type: DioExceptionType.connectionError,
      message: "Dio can't establish a new connection after it was closed.");
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    await Future<void>.delayed(const Duration(milliseconds: 40));
    _closed();
  }
}

/// A server object whose connection was closed, for what a tap reads (an
/// album's or playlist's tracks, one track).
class ClosedReadsDemo extends DemoBackend {
  ClosedReadsDemo() : super(demoServer);
  int calls = 0;
  Never _closed() => throw DioException(
      requestOptions: RequestOptions(path: '/x'),
      type: DioExceptionType.connectionError,
      message: "Dio can't establish a new connection after it was closed.");
  @override
  Future<List<MediaItem>> children(MediaItem parent) async {
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    _closed();
  }

  @override
  Future<List<MediaItem>> playlistTracks(MediaItem playlist, {int? limit}) async {
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    _closed();
  }

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    _closed();
  }
}

/// The demo's music genres under other names ([names]: demo genre id →
/// title); [count] overrides the song count (a "big" genre).
class NamedGenresDemo extends DemoBackend {
  NamedGenresDemo(this.names, {this.count, this.countFails = false}) : super(demoServer);
  final Map<String, String> names;
  final int? count;
  final bool countFails;

  /// How often the genres were read, and which genres' albums were counted.
  int genreReads = 0;
  final counted = <String>[];
  @override
  Future<List<FilterValue>> musicGenres(Library library) async {
    genreReads++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return [for (final e in names.entries) FilterValue(e.key, e.value)];
  }
  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) async {
    counted.add(genre.title);
    if (countFails) throw StateError('count failed');
    return count ?? await super.genreTrackCount(library, genre);
  }
}

/// One artist with [albums] albums of 8 songs each (ids `a<n>-t<k>`).
/// A genre whose songs come from artists spelled alike ("Beatles" / "The
/// Beatles"), albums interleaving.
class SpellingsDemo extends NamedGenresDemo {
  SpellingsDemo() : super({'g-indie': 'Indie'});
  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
          {String? artistLetter, int limit = 500}) async =>
      [
        for (final (id, artist, album) in [
          ('1', 'The Beatles', 'Abbey Road'), ('2', 'Beatles', 'Help'),
          ('3', 'The Beatles', 'Revolver'), ('4', 'Beatles', 'Abbey Road'),
        ])
          MediaItem(serverId: 'demo', id: id, kind: MediaKind.track, title: 'Song $id',
              grandparentTitle: artist, parentTitle: album),
      ];
}

class ManyAlbumsDemo extends DemoBackend {
  ManyAlbumsDemo(this.albums) : super(demoServer);
  final int albums;
  @override
  Future<List<MediaItem>> children(MediaItem parent) async => switch (parent.kind) {
        MediaKind.artist => [
            for (var a = 0; a < albums; a++)
              MediaItem(serverId: 'demo', id: 'a$a', kind: MediaKind.album,
                  title: 'Album $a', childCount: 8),
          ],
        MediaKind.album => [
            for (var t = 0; t < 8; t++)
              MediaItem(serverId: 'demo', id: '${parent.id}-t$t', kind: MediaKind.track,
                  title: 'Song $t', parentId: parent.id),
          ],
        _ => super.children(parent),
      };
}

/// A car list's song rows: an album's list starts with a Shuffle row.
List<as_.MediaItem> songsOf(List<as_.MediaItem> rows) =>
    [for (final r in rows) if (r.id.startsWith('track:')) r];
List<CarNode> songNodes(List<CarNode> rows) =>
    [for (final r in rows) if (r.id.startsWith('track:')) r];

/// A music library whose every album holds one song: no Shuffle rows.
/// [knownCount] false: artists' albums don't say how many songs they hold.
class OneSongDemo extends DemoBackend {
  OneSongDemo({this.knownCount = true}) : super(demoServer);
  final bool knownCount;
  @override
  Future<List<MediaItem>> children(MediaItem parent) async {
    final all = await super.children(parent);
    return switch (parent.kind) {
      MediaKind.album => all.take(1).toList(),
      MediaKind.artist => [
          for (final a in all.take(1))
            MediaItem(serverId: a.serverId, id: a.id, kind: a.kind, title: a.title,
                parentTitle: a.parentTitle, childCount: knownCount ? 1 : null),
        ],
      _ => all,
    };
  }
}

/// The saved address fails (not hangs) after a while: "no route to host".
class FailsLaterDemo extends DemoBackend {
  FailsLaterDemo() : super(demoServer);
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    throw DioException(
        requestOptions: RequestOptions(path: '/x'),
        type: DioExceptionType.connectionError);
  }
}

/// Its library list fails once (a dead zone), then works.
class LibrariesFailOnceDemo extends DemoBackend {
  LibrariesFailOnceDemo() : super(demoServer);
  int calls = 0;
  @override
  Future<List<Library>> libraries() async {
    if (calls++ == 0) {
      throw DioException(
          requestOptions: RequestOptions(path: '/library/sections'),
          type: DioExceptionType.connectionTimeout);
    }
    return super.libraries();
  }
}

/// Counts every music call, to prove a server isn't contacted.
/// A second server whose genre songs (and counts) hang while [hang].
class HangingGenresDemo extends DemoBackend {
  HangingGenresDemo() : super(demoServer);
  bool hang = false;
  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) =>
      hang ? Completer<int>().future : super.genreTrackCount(library, genre);
  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
          {String? artistLetter, int limit = 500}) =>
      hang
          ? Completer<List<MediaItem>>().future
          : super.genreSongs(library, genre, artistLetter: artistLetter, limit: limit);
}

/// A second server whose music lists hang while [hang] (counted in [calls]).
class HangingDemo extends DemoBackend {
  HangingDemo() : super(demoServer);
  bool hang = true;
  int calls = 0;
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) {
    calls++;
    if (hang) return Completer<Paged>().future;
    return super.libraryItems(library, start: start, limit: limit, query: query);
  }
}

class CountingDemo extends DemoBackend {
  CountingDemo() : super(demoServer);
  int calls = 0;
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) {
    calls++;
    return super.libraryItems(library, start: start, limit: limit, query: query);
  }

  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) {
    calls++;
    return super.recentMusic(library, limit: limit);
  }

  @override
  Future<List<MediaItem>> musicPlaylists() {
    calls++;
    return super.musicPlaylists();
  }

  @override
  Future<List<MediaItem>> search(String query) {
    calls++;
    return super.search(query);
  }

  @override
  Future<List<MediaItem>> randomTracks(Library library, {int limit = 200}) {
    calls++;
    return super.randomTracks(library, limit: limit);
  }
}

/// A car library that breaks on every list (something unexpected).
class BrokenCarLibrary extends CarLibrary {
  BrokenCarLibrary() : super(() => const {}, (_) async => const []);
  @override
  Future<List<CarNode>> children(String parentId) => Future.error(StateError('boom'));
  @override
  Future<List<CarNode>> search(String query) => Future.error(StateError('boom'));
}

/// A server that refuses to list an album's tracks.
class AlbumFailsDemo extends DemoBackend {
  AlbumFailsDemo() : super(demoServer);
  @override
  Future<List<MediaItem>> children(MediaItem parent) async {
    if (parent.kind == MediaKind.album) throw StateError('album gone');
    return super.children(parent);
  }
}

/// Records the limits the car asks for.
class LimitDemo extends DemoBackend {
  LimitDemo(this.limits) : super(demoServer);
  final Map<String, int> limits;
  @override
  Future<List<MediaItem>> recentTracks(Library library, {int limit = 200}) {
    limits['recent'] = limit;
    return super.recentTracks(library, limit: limit);
  }

  @override
  Future<List<MediaItem>> topTracks(Library library, {int limit = 200}) {
    limits['top'] = limit;
    return super.topTracks(library, limit: limit);
  }
}

void main() {
  const sizes = {
    'phone': (Size(390, 844), false),
    'tablet': (Size(900, 1200), false),
    'desktop': (Size(1440, 900), false),
    'tv': (Size(1920, 1080), true),
  };

  for (final MapEntry(key: name, value: (size, tv)) in sizes.entries) {
    testWidgets('home, detail and tabs lay out on $name', (tester) async {
      await _pump(tester, size, tv: tv);
      expect(find.text('Continue watching'), findsOneWidget);
      expect(find.text('CONTINUE WATCHING'), findsOneWidget);
      // Shelves further down are built lazily: scroll to one, then back.
      final page = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(find.text('New in Movies'), 250,
          scrollable: page);
      expect(find.text('New in Movies'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Details'), -250,
          scrollable: page);
      await tester.pumpAndSettle();

      // Hero → details for the item in progress.
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Resume'), findsOneWidget);
      expect(find.text('Cast & crew'), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      for (final tab in ['Libraries', 'Search', 'Explore', 'Settings']) {
        await tester.tap(find.text(tab).last);
        await tester.pumpAndSettle();
      }
      expect(find.text('Maximum quality at home'), findsOneWidget);
    });
  }

  testWidgets('show page lists seasons and episodes', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Libraries').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('TV Shows'));
    await tester.pumpAndSettle();
    // TV libraries open on Recommended; the show grid is under All.
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Signal Fire'));
    await tester.pumpAndSettle();
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('3. Episode 3'), findsOneWidget);
    expect(find.text('Shuffle'), findsOneWidget);
  });

  testWidgets('playlist page offers Play and Shuffle', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Libraries').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Friday Night'));
    await tester.pumpAndSettle();
    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Shuffle'), findsOneWidget);
  });

  testWidgets(
      'TV: coming back up to the header Play button restores the top of the page, header image whole',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
      trackPlayerFactoryProvider.overrideWithValue(() => FakeTrackPlayer()),
    ]);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    final demo = DemoBackend(demoServer);
    final music = await demo.libraryItems(const Library(
        serverId: 'demo',
        id: 'music',
        title: 'Music',
        kind: LibraryKind.music));
    openItem(tester.element(find.byType(HomeScreen)), music.items.first);
    await tester.pumpAndSettle();

    final playFinder = find.text('Play', skipOffstage: false);
    double scrollPx() =>
        Scrollable.of(tester.element(playFinder)).position.pixels;
    String? focusedLabel() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      Text? label;
      void findText(Element e) {
        if (label != null) return;
        if (e.widget is Text) {
          label = e.widget as Text;
          return;
        }
        e.visitChildren(findText);
      }

      (ctx as Element).visitChildren(findText);
      return label?.data;
    }

    final initialPlayTop = tester.getTopLeft(playFinder).dy;
    expect(scrollPx(), 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();

    bool inMini() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<MiniPlayer>() !=
        null;
    for (var i = 0; i < 80 && !inMini(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(inMini(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPanel), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    // Back up through the tracks to the header buttons. Traversal's minimal
    // reveal used to pin Play at the top edge (poster cut off above it,
    // further Up doing nothing); the page must return to its top instead.
    for (var i = 0; i < 20; i++) {
      if (focusedLabel() == 'Play' || focusedLabel() == 'Shuffle') break;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
    }
    await tester.pumpAndSettle();
    expect(focusedLabel(), isIn(['Play', 'Shuffle']));
    expect(scrollPx(), closeTo(0, 0.5));
    expect(tester.getTopLeft(playFinder).dy, closeTo(initialPlayTop, 1));
  });

  testWidgets('TV: Play and Shuffle keep the remote focus while they work',
      (tester) async {
    final player = FakeTrackPlayer();
    final slow = SlowListDemo();
    await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
      trackPlayerFactoryProvider.overrideWithValue(() => player),
      backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': slow}),
    ]);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    final demo = DemoBackend(demoServer);
    final music = await demo.libraryItems(const Library(
        serverId: 'demo',
        id: 'music',
        title: 'Music',
        kind: LibraryKind.music));
    openItem(tester.element(find.byType(HomeScreen)), music.items.first);
    await tester.pumpAndSettle();

    // The button's own node, not just something on screen around its label.
    bool focused(String label) =>
        Focus.of(tester.element(find.text(label))).hasPrimaryFocus;

    for (final label in ['Play', 'Shuffle']) {
      if (label == 'Shuffle') {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      expect(focused(label), isTrue, reason: 'before pressing $label');
      final before = player.calls.length;
      final gate = slow.gate = Completer<void>();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      // The spinner animates, so pumpAndSettle would never return here.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(focused(label), isTrue, reason: 'while $label is loading');
      gate.complete();
      slow.gate = null;
      await tester.pumpAndSettle();
      expect(player.calls.length, greaterThan(before), reason: label);
      expect(focused(label), isTrue, reason: 'after pressing $label');
    }
  });

  testWidgets('TV: Next keeps the remote focus on reaching the last track',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
      trackPlayerFactoryProvider.overrideWithValue(() => FakeTrackPlayer()),
    ]);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    ProviderScope.containerOf(tester.element(find.byType(HomeScreen)))
        .read(musicProvider.notifier)
        .playQueue(const [
      MediaItem(serverId: 'demo', id: 't1', kind: MediaKind.track, title: 'One'),
      MediaItem(serverId: 'demo', id: 't2', kind: MediaKind.track, title: 'Two'),
    ], 0);
    await tester.pumpAndSettle();
    showPanel<void>(tester.element(find.byType(HomeScreen)),
        builder: (_) => const NowPlayingPanel());
    await tester.pumpAndSettle();

    // The mini player behind the panel has its own Next.
    bool onNext() => Focus.of(tester.element(find.descendant(
            of: find.byType(NowPlayingPanel),
            matching: find.byIcon(Icons.skip_next_rounded))))
        .hasPrimaryFocus;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(onNext(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    final music = ProviderScope.containerOf(
            tester.element(find.byType(NowPlayingPanel)))
        .read(musicProvider);
    expect(music.index, 1);
    expect(onNext(), isTrue);
    // Pressing again on the last track does nothing and stays put.
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(
        ProviderScope.containerOf(tester.element(find.byType(NowPlayingPanel)))
            .read(musicProvider)
            .index,
        1);
    expect(onNext(), isTrue);
  });

  testWidgets('TV: Up and Down between a show\'s buttons, season chips and episodes land on fixed targets',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    final demo = DemoBackend(demoServer);
    final shows = await demo.libraryItems(const Library(
        serverId: 'demo',
        id: 'shows',
        title: 'TV Shows',
        kind: LibraryKind.shows));
    final show = shows.items.first;
    final seasons = await demo.children(show);
    expect(seasons.length, greaterThan(1));
    openItem(tester.element(find.byType(HomeScreen)), show);
    await tester.pumpAndSettle();

    String? label() {
      final f = FocusManager.instance.primaryFocus;
      final ctx = f?.context;
      if (ctx == null) return null;
      final chip = ctx.findAncestorWidgetOfExactType<ChoiceChip>();
      if (chip != null) return 'chip:${(chip.label as Text).data}';
      if (ctx.findAncestorWidgetOfExactType<Pressable>() != null) return 'episode';
      if (ctx.findAncestorWidgetOfExactType<FilledButton>() != null) return 'Play';
      return 'other:${f?.debugLabel}';
    }

    Future<void> key(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pumpAndSettle();
    }

    final selected = 'chip:${seasons.first.title}';
    expect(label(), 'Play');
    // Down from Play, and from a button far to its right, both reach the
    // selected season, not whichever chip sits beneath them.
    await key(LogicalKeyboardKey.arrowDown);
    expect(label(), selected);
    await key(LogicalKeyboardKey.arrowUp);
    expect(label(), 'Play');
    for (var i = 0; i < 3; i++) {
      await key(LogicalKeyboardKey.arrowRight);
    }
    expect(label(), isNot('Play'));
    await key(LogicalKeyboardKey.arrowDown);
    expect(label(), selected);
    // Right steps to the next season; Down goes to the first episode and Up
    // from it returns to the selected chip.
    await key(LogicalKeyboardKey.arrowRight);
    expect(label(), 'chip:${seasons[1].title}');
    await key(LogicalKeyboardKey.arrowLeft);
    expect(label(), selected);
    await key(LogicalKeyboardKey.arrowDown);
    expect(label(), 'episode');
    await key(LogicalKeyboardKey.arrowDown);
    await key(LogicalKeyboardKey.arrowUp);
    expect(label(), 'episode', reason: 'Up within the list moves one row');
    await key(LogicalKeyboardKey.arrowUp);
    expect(label(), selected);
    await key(LogicalKeyboardKey.arrowUp);
    expect(label(), 'Play');
  });

  testWidgets(
      'TV: Libraries page while its libraries load offers no backup button to land on; the first library gets the remote',
      (tester) async {
    const plexCfg = ServerConfig(
        id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't');
    final slow = SlowLibrariesDemo(plexCfg)..gate = Completer<void>();
    await _pump(tester, const Size(1920, 1080), tv: true, demo: false, servers: [
      plexCfg
    ], overrides: [
      backendsProvider.overrideWithValue(<String, MediaBackend>{'p': slow}),
    ]);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    await tester.tap(find.text('Libraries').first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    // Right from the rail, mid-load: nothing on the page yet to focus.
    String? label() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      if (ctx.findAncestorWidgetOfExactType<OutlinedButton>() != null) return 'button';
      if (ctx.findAncestorWidgetOfExactType<Pressable>() != null) return 'tile';
      return 'other';
    }

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 300));
    expect(label(), isNot('button'));
    slow.gate!.complete();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(label(), 'tile');
  });

  testWidgets(
      'TV: opening Libraries from the rail and pressing Right enters at the first library, not the backup button',
      (tester) async {
    const plexCfg = ServerConfig(
        id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't');
    await _pump(tester, const Size(1920, 1080), tv: true, demo: false, servers: [
      plexCfg
    ], overrides: [
      backendsProvider.overrideWithValue(
          <String, MediaBackend>{'p': DemoBackend(plexCfg)}),
    ]);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final ctx = FocusManager.instance.primaryFocus?.context;
    expect(ctx?.findAncestorWidgetOfExactType<OutlinedButton>(), isNull,
        reason: 'not the backup button');
    expect(ctx?.findAncestorWidgetOfExactType<Pressable>(), isNotNull);
    expect(find.descendant(of: find.byWidget(ctx!.findAncestorWidgetOfExactType<Pressable>()!),
        matching: find.text('Movies')), findsOneWidget,
        reason: 'the first library tile');
  });

  testWidgets('search finds demo titles across kinds', (tester) async {
    await _pump(tester, const Size(390, 844));
    await tester.tap(find.text('Search').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'tide');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('The Long Tide'), findsOneWidget);
  });

  testWidgets('first run shows the welcome screen', (tester) async {
    await _pump(tester, const Size(390, 844), demo: false);
    expect(find.text('Connect Plex'), findsOneWidget);
    expect(find.text('Connect Jellyfin'), findsOneWidget);
    await tester.tap(find.text('Look around with a demo library'));
    await tester.pumpAndSettle();
    expect(find.text('Continue watching'), findsOneWidget);
  });

  test('Plex metadata maps to the shared model', () {
    final backend = PlexBackend(const ServerConfig(
        id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h:32400',
        token: 't'));
    final item = backend.parse({
      'ratingKey': '42',
      'type': 'episode',
      'title': 'Pilot',
      'grandparentTitle': 'Show',
      'grandparentRatingKey': '7',
      'parentRatingKey': '8',
      'index': 1,
      'parentIndex': 2,
      'duration': 3600000,
      'viewOffset': 900000,
      'thumb': '/library/metadata/42/thumb/1',
      'guid': 'plex://episode/abc',
      'Guid': [
        {'id': 'tmdb://123'}
      ],
      'Media': [
        {
          'id': 1,
          'videoResolution': '4k',
          'videoCodec': 'hevc',
          'audioChannels': 6,
          'bitrate': 40000,
          'Part': [
            {
              'id': 5,
              'key': '/library/parts/5/file.mkv',
              'Stream': [
                {'id': 1, 'streamType': 1, 'colorTrc': 'smpte2084'},
                {'id': 2, 'streamType': 2, 'languageCode': 'eng', 'selected': true},
                {'id': 3, 'streamType': 3, 'languageCode': 'spa', 'key': '/library/streams/3'},
              ],
            }
          ],
        }
      ],
      'Marker': [
        {'type': 'intro', 'startTimeOffset': 5000, 'endTimeOffset': 65000}
      ],
    });
    expect(item.kind, MediaKind.episode);
    expect(item.episodeCode, 'S2 · E1');
    expect(item.progress, 0.25);
    expect(item.externalIds, {'plex': 'plex://episode/abc', 'tmdb': '123'});
    final v = item.versions.single;
    expect(v.resolution, '4K');
    expect(v.hdr, 'HDR10');
    expect(v.subtitles.single.url,
        'http://h:32400/library/streams/3?X-Plex-Token=t');
    expect(item.markers.single.end, const Duration(seconds: 65));
    expect(item.thumb!.url(300, aspect: 16 / 9), contains('width=320&height=180'));
  });

  test('Jellyfin items map to the shared model', () {
    final backend = JellyfinBackend(const ServerConfig(
        id: 'j', kind: ServerKind.jellyfin, name: 'J', baseUrl: 'http://h:8096',
        token: 't', userId: 'u'));
    final item = backend.parse({
      'Id': 'e1',
      'Type': 'Episode',
      'Name': 'Pilot',
      'SeriesId': 's1',
      'SeriesName': 'Show',
      'SeasonId': 'se1',
      'IndexNumber': 3,
      'ParentIndexNumber': 1,
      'RunTimeTicks': 36000000000,
      'UserData': {'PlaybackPositionTicks': 18000000000, 'IsFavorite': true},
      'ImageTags': {'Primary': 'abc'},
      'ProviderIds': {'Tmdb': '99'},
      'Chapters': [
        {'StartPositionTicks': 600000000, 'Name': 'Cold open'}
      ],
      'MediaSources': [
        {
          'Id': 'e1',
          'Container': 'mkv',
          'Bitrate': 8000000,
          'MediaStreams': [
            {'Index': 0, 'Type': 'Video', 'Codec': 'h264', 'Width': 1920, 'Height': 1080, 'VideoRangeType': 'SDR'},
            {'Index': 1, 'Type': 'Audio', 'Codec': 'aac', 'Channels': 2, 'Language': 'eng'},
          ],
        }
      ],
    });
    expect(item.kind, MediaKind.episode);
    expect(item.duration, const Duration(hours: 1));
    expect(item.progress, 0.5);
    expect(item.isFavorite, isTrue);
    expect(item.grandparentId, 's1');
    expect(item.chapters.single.start, const Duration(minutes: 1));
    expect(item.versions.single.resolution, '1080p');
    expect(item.versions.single.bitrateKbps, 8000);
    expect(item.poster!.url(200), 'http://h:8096/Items/s1/Images/Primary?fillWidth=240&quality=90');
  });

  test('language preferences match loosely', () {
    expect(languageMatches('eng', 'en'), isTrue);
    expect(languageMatches('eng', 'en-US'), isTrue);
    expect(languageMatches('fra', 'fre'), isTrue);
    expect(languageMatches('spa', 'eng'), isFalse);
  });

  test('settings and servers round-trip through storage', () async {
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    await a.saveServers(const [
      ServerConfig(id: 'x', kind: ServerKind.plex, name: 'X',
          baseUrl: 'http://x', token: 'secret', accountToken: 'acct'),
    ]);
    await a.saveSettings(
        const AppSettings(maxBitrateKbps: 8000, seerrApiKey: 'k', seerrUrl: 'u'));
    final b = AppStorage(store);
    await b.load();
    expect(b.clientId, a.clientId);
    expect(b.servers.single.token, 'secret');
    expect(b.servers.single.accountToken, 'acct');
    expect(b.settings.maxBitrateKbps, 8000);
    expect(b.settings.hasSeerr, isTrue);
    // Tokens never land in the plain server list.
    expect(await store.read('servers'), isNot(contains('secret')));
    expect(DemoBackend.demoId, 'demo');
  });

  test('plex accounts group by home token and remember the last switched',
      () async {
    const a = ServerConfig(id: 'a', kind: ServerKind.plex, name: 'A',
        baseUrl: 'http://a', homeToken: 'h1', accountToken: 'u1');
    const b = ServerConfig(id: 'b', kind: ServerKind.plex, name: 'B',
        baseUrl: 'http://b', homeToken: 'h1', accountToken: 'u1');
    const c = ServerConfig(id: 'c', kind: ServerKind.plex, name: 'C',
        baseUrl: 'http://c', accountToken: 'h2'); // old save: no homeToken
    const bare = ServerConfig(id: 'd', kind: ServerKind.plex, name: 'D',
        baseUrl: 'http://d');
    const servers = [demoServer, a, bare, b, c];

    expect(plexAccounts(servers).map((g) => g.map((s) => s.id).toList()),
        [['a', 'b'], ['c']]);
    expect(profileServer(servers, 'c')?.id, 'c');
    expect(profileServer(servers, 'b')?.id, 'a'); // that account's first server
    expect(profileServer(servers, 'gone')?.id, 'a'); // removed: first account
    expect(profileServer(servers, null)?.id, 'a');
    expect(profileServer(const [demoServer, bare], null), isNull);

    final store = MemoryStore();
    final s1 = AppStorage(store);
    await s1.load();
    await s1.saveSettings(const AppSettings(profileServerId: 'c'));
    final s2 = AppStorage(store);
    await s2.load();
    expect(s2.settings.profileServerId, 'c');
    expect(s2.settings.copyWith(autoPlayNext: false).profileServerId, 'c');
  });

  Future<void> pumpPlexAccounts(WidgetTester tester, List<ServerConfig> servers) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = await _storage(demo: false);
    await storage.saveServers([demoServer, ...servers]);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
      ],
      retry: (_, _) => null,
      child: const MarqueeApp(),
    ));
    await tester.pumpAndSettle();
  }

  const john = ServerConfig(id: 'pj', kind: ServerKind.plex, name: 'Den',
      baseUrl: 'http://127.0.0.1:9', homeToken: 'h1', accountToken: 'u1',
      userName: 'John');
  const sarah = ServerConfig(id: 'ps', kind: ServerKind.plex, name: 'Garage',
      baseUrl: 'http://127.0.0.1:9', homeToken: 'h2', accountToken: 'u2',
      userName: 'Sarah');

  testWidgets('TV: profile item asks which Plex account when there are two',
      (tester) async {
    await pumpPlexAccounts(tester, const [john, sarah]);
    await tester.tap(find.text('John').first);
    await tester.pumpAndSettle();

    expect(find.text('Which Plex account?'), findsOneWidget);
    final dialog = find.byType(Dialog);
    final rows = find.descendant(of: dialog, matching: find.byType(ListTile));
    expect(rows, findsNWidgets(2));
    expect(find.descendant(of: dialog, matching: find.text('Plex · Garage')),
        findsOneWidget);
    bool focusedIn(Finder f) {
      final ctx = FocusManager.instance.primaryFocus?.context;
      final target = tester.element(f);
      var hit = identical(ctx, target);
      ctx?.visitAncestorElements((e) => !(hit = hit || identical(e, target)));
      return hit;
    }
    expect(focusedIn(rows.at(0)), isTrue, reason: 'current account focused');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedIn(rows.at(1)), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('Which Plex account?'), findsNothing);
    expect(find.text("Who's watching?"), findsOneWidget);
  });

  testWidgets('one Plex account skips the account chooser', (tester) async {
    await pumpPlexAccounts(tester, const [john]);
    await tester.tap(find.text('John').first);
    await tester.pumpAndSettle();
    expect(find.text('Which Plex account?'), findsNothing);
    expect(find.text("Who's watching?"), findsOneWidget);
  });

  test('music stops only for the switched account\'s servers', () {
    const t = MediaItem(serverId: 'pj', id: '1', kind: MediaKind.track, title: 'T');
    const other = MediaItem(serverId: 'demo', id: '2', kind: MediaKind.track, title: 'U');
    expect(musicFromServers(const [other, t], {'pj', 'pk'}), isTrue);
    expect(musicFromServers(const [other], {'pj'}), isFalse);
    expect(musicFromServers(const [], {'pj'}), isFalse);
  });

  test('Plex Home profile survives storage and keeps tokens secret', () async {
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    await a.saveServers(const [
      ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
          baseUrl: 'http://p', token: 'srv', accountToken: 'kid-token',
          homeToken: 'home-token', userId: 'u2', userName: 'Kid',
          userThumb: 'https://plex.tv/kid.png'),
    ]);
    final b = AppStorage(store);
    await b.load();
    final s = b.servers.single;
    expect(s.accountToken, 'kid-token');
    expect(s.homeToken, 'home-token');
    expect(s.userId, 'u2');
    expect(s.userName, 'Kid');
    expect(s.userThumb, 'https://plex.tv/kid.png');
    final plain = await store.read('servers');
    expect(plain, isNot(contains('home-token')));
    expect(plain, isNot(contains('kid-token')));
  });

  test('servers saved before profiles existed treat the account as home', () {
    final s = ServerConfig.fromJson(
      {'id': 'p', 'kind': 'plex', 'name': 'P', 'baseUrl': 'http://p'},
      {'token': 't', 'accountToken': 'acct'},
    );
    expect(s.homeToken, 'acct');
  });

  test('ServerConfig.copyWith keeps unspecified fields', () {
    const s = ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
        baseUrl: 'http://p', token: 't', homeToken: 'h',
        userThumb: 'thumb', connections: ['http://a', 'http://b']);
    final moved = s.copyWith(baseUrl: 'http://b');
    expect(moved.baseUrl, 'http://b');
    expect(moved.token, 't');
    expect(moved.homeToken, 'h');
    expect(moved.userThumb, 'thumb');
    expect(moved.connections, ['http://a', 'http://b']);
    // A profile without a picture clears the previous one.
    expect(s.copyWith(userThumb: null).userThumb, isNull);
  });

  test('Plex Home users parse from plex.tv', () {
    final admin = PlexHomeUser.parse({
      'uuid': 'a1', 'title': 'Alex', 'username': 'alex42',
      'thumb': 'https://plex.tv/a.png', 'admin': true, 'protected': true,
    });
    expect(admin.uuid, 'a1');
    expect(admin.name, 'Alex');
    expect(admin.subtitle, 'Admin');
    expect(admin.protected, isTrue);

    final kid = PlexHomeUser.parse({
      'id': 7, 'title': '  ', 'friendlyName': 'Kiddo', 'thumb': '',
      'restricted': 1,
    });
    expect(kid.uuid, '7');
    expect(kid.name, 'Kiddo');
    expect(kid.thumb, isNull);
    expect(kid.subtitle, 'Managed profile');
    expect(PlexHomeUser.parse(const {}).name, 'Plex user');
  });

  test('hidden libraries round-trip and empty servers are dropped', () async {
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    var settings = const AppSettings()
        .withLibraryHidden('srv', '1', true)
        .withLibraryHidden('srv', '2', true)
        .withLibraryHidden('other', '9', true)
        .withLibraryHidden('other', '9', false);
    expect(settings.hiddenLibraries, {'srv': {'1', '2'}});
    await a.saveSettings(settings);
    final b = AppStorage(store);
    await b.load();
    settings = b.settings;
    expect(settings.isHidden('srv', '1'), isTrue);
    expect(settings.isHidden('srv', '3'), isFalse);
    expect(settings.hiddenOn('other'), isEmpty);
  });

  test('Plex items know their library', () {
    final backend = PlexBackend(const ServerConfig(
        id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h',
        token: 't'))
      ..hiddenLibraries = {'2'};
    final a = backend.parse(
        {'ratingKey': '1', 'type': 'movie', 'title': 'A', 'librarySectionID': 1});
    final b = backend.parse(
        {'ratingKey': '2', 'type': 'movie', 'title': 'B', 'librarySectionID': 2});
    final c = backend.parse({'ratingKey': '3', 'type': 'movie', 'title': 'C'});
    expect(a.libraryId, '1');
    expect(backend.visible([a, b, c]).map((i) => i.title), ['A', 'C']);
  });

  test('a hidden library disappears from libraries, shelves and search',
      () async {
    final container = ProviderContainer(overrides: [
      storageProvider.overrideWithValue(await _storage()),
    ]);
    addTearDown(container.dispose);
    const demo = DemoBackend.demoId;

    container.read(settingsProvider.notifier)
        .setLibraryHidden(demo, 'movies', true);

    final libs = await container.read(librariesProvider(demo).future);
    expect(libs.map((l) => l.id), ['shows', 'music']);
    final all = await container.read(allLibrariesProvider(demo).future);
    expect(all, hasLength(3));

    final sub = container.listen(searchProvider('the long tide'), (_, _) {});
    final found = await container.read(searchProvider('the long tide').future);
    expect(found, isEmpty);
    sub.close();

    final discover = await container.read(discoverProvider.future);
    expect(discover.expand((s) => s.items).where((i) => i.kind == MediaKind.movie),
        isEmpty);

    container.read(settingsProvider.notifier)
        .setLibraryHidden(demo, 'movies', false);
    expect(await container.read(librariesProvider(demo).future), hasLength(3));
  });

  testWidgets('settings lists libraries and hides one across the app',
      (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    expect(find.text('3 of 3 shown'), findsOneWidget);
    await tester.tap(find.text('Libraries').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('TV Shows'));
    await tester.pumpAndSettle();
    expect(find.text('2 of 3 shown'), findsOneWidget);
    expect(find.text('Hidden'), findsOneWidget);

    await tester.tap(find.text('Libraries').first); // the nav tab
    await tester.pumpAndSettle();
    expect(find.text('Movies'), findsWidgets);
    expect(find.text('TV Shows'), findsNothing);
  });

  testWidgets('settings shows home network / over the internet on its own line',
      (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = await _storage();
    await storage.saveServers(const [
      demoServer,
      ServerConfig(id: 'home', kind: ServerKind.jellyfin, name: 'Den',
          baseUrl: 'http://192.168.1.20:8096'),
      ServerConfig(id: 'away', kind: ServerKind.jellyfin, name: 'Cabin',
          baseUrl: 'https://jf.example.com'),
    ]);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(false),
      ],
      retry: (_, _) => null,
      child: const MarqueeApp(),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();

    // Separate Text widgets, not appended to the host line.
    expect(find.text('Home network'), findsOneWidget);
    expect(find.text('Over the internet'), findsOneWidget);
    expect(find.text('Jellyfin · 192.168.1.20'), findsOneWidget);
    expect(find.text('Jellyfin · jf.example.com'), findsOneWidget);
    expect(find.byIcon(Icons.home_rounded), findsOneWidget);
    expect(find.byIcon(Icons.public_rounded), findsOneWidget);
  });

  test('Jellyfin drops hidden-library items from similar and collections',
      () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = o.queryParameters;
        calls.add('${o.path} ids=${q['ids']} parentId=${q['parentId']}');
        Map<String, dynamic> items(List<String> ids) => {
              'Items': [for (final id in ids) {'Id': id, 'Name': id, 'Type': 'Movie'}]
            };
        final data = switch (o.path) {
          '/Items/m1/Similar' => items(['a', 'b', 'c']),
          // Which of these ids live in the hidden library: only b.
          '/Items' when q['ids'] != null && q['parentId'] == 'kids' =>
            items(['b']),
          '/Items' when q['parentId'] == 'box1' => items(['a', 'b']),
          _ => <String, dynamic>{},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final movie = jf.parse({'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie'});
    final box = jf.parse({'Id': 'box1', 'Name': 'Saga', 'Type': 'BoxSet'});

    // Nothing hidden: no extra lookups.
    expect((await jf.similar(movie)).map((i) => i.id), ['a', 'b', 'c']);
    expect(calls.where((c) => c.contains('ids=a')), isEmpty);

    jf.hiddenLibraries = {'kids'};
    expect((await jf.similar(movie)).map((i) => i.id), ['a', 'c']);
    expect(calls.last, '/Items ids=a,b,c parentId=kids');
    expect((await jf.children(box)).map((i) => i.id), ['a']);

    // A big collection is checked in batches (a URL can't hold 300 ids).
    final big = [for (var n = 0; n < 250; n++) jf.parse(
        {'Id': 'x$n', 'Name': 'x$n', 'Type': 'Movie'})];
    calls.clear();
    final kept = await jf.dropHiddenForTest(big);
    expect(kept, hasLength(250));
    final lookups = calls.where((c) => c.startsWith('/Items ids='));
    expect(lookups, hasLength(3));
    expect(lookups.every((c) => c.split(',').length <= 100), isTrue);
  });

  test('Jellyfin scopes queries to visible libraries when some are hidden',
      () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.path}?parentId=${o.queryParameters['parentId']}');
        final data = switch (o.path) {
          '/UserViews' => {
              'Items': [
                {'Id': 'movies', 'Name': 'Movies', 'CollectionType': 'movies'},
                {'Id': 'kids', 'Name': 'Kids', 'CollectionType': 'movies'},
                {'Id': 'tunes', 'Name': 'Music', 'CollectionType': 'music'},
              ]
            },
          _ => {
              'Items': [
                {'Id': 'x-${o.queryParameters['parentId']}', 'Type': 'Movie',
                 'Name': 'X'},
              ]
            },
        };
        h.resolve(Response(requestOptions: o, data: data, statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);

    await jf.continueWatching();
    expect(calls, ['/UserItems/Resume?parentId=null']);

    calls.clear();
    jf.hiddenLibraries = {'kids'};
    final resume = await jf.continueWatching();
    // Music is skipped for video-only queries; Kids is hidden.
    expect(calls, ['/UserViews?parentId=null', '/UserItems/Resume?parentId=movies']);
    expect(resume.map((i) => i.id), ['x-movies']);

    calls.clear();
    await jf.search('x');
    expect(calls, ['/Items?parentId=movies', '/Items?parentId=tunes']);
  });

  test('Plex playlists in a hidden library drop out of the lists', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add(o.path);
        final data = switch (o.path) {
          '/playlists' => {'MediaContainer': {'Metadata': [
              // Server set librarySectionID on this one: filtered directly.
              {'ratingKey': '1', 'type': 'playlist', 'title': 'Kids Mix',
               'librarySectionID': 2},
              // No librarySectionID: resolver reads the first child.
              {'ratingKey': '2', 'type': 'playlist', 'title': 'Grown-ups'},
              {'ratingKey': '3', 'type': 'playlist', 'title': 'Mixed'},
            ]}},
          '/playlists/2/items' => {'MediaContainer': {'Metadata': [
              {'ratingKey': 'm20', 'type': 'movie', 'title': 'Heat',
               'librarySectionID': 1},
            ]}},
          '/playlists/3/items' => {'MediaContainer': {'Metadata': [
              {'ratingKey': 'm30', 'type': 'movie', 'title': 'Up',
               'librarySectionID': 2},
            ]}},
          _ => <String, dynamic>{},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)),
            statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio)
      ..hiddenLibraries = {'2'};
    final out = await plex.playlists();
    expect(out.map((p) => p.title), ['Grown-ups']);
    // Playlist 1 was skipped by its own librarySectionID; 2 and 3 were
    // resolved through their first child (2 keeps, 3 drops).
    expect(calls, containsAll(['/playlists', '/playlists/2/items',
        '/playlists/3/items']));
    expect(calls.where((c) => c == '/playlists/1/items'), isEmpty);
  });

  test('Jellyfin drops playlists whose first item lives in a hidden library',
      () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = o.queryParameters;
        calls.add('${o.path} '
            'types=${q['includeItemTypes']} '
            'ids=${q['ids']} '
            'parentId=${q['parentId']}');
        Map<String, dynamic> items(List<Map<String, dynamic>> xs) =>
            {'Items': xs};
        final data = switch (o.path) {
          // The playlist list itself.
          '/Items' when q['includeItemTypes'] == 'Playlist' => items([
              {'Id': 'pl1', 'Name': 'Kid Night', 'Type': 'Playlist',
               'MediaType': 'Video'},
              {'Id': 'pl2', 'Name': 'Movies', 'Type': 'Playlist',
               'MediaType': 'Video'},
            ]),
          // First-item reads for the resolver.
          '/Playlists/pl1/Items' => items([
              {'Id': 'k1', 'Name': 'Cars', 'Type': 'Movie'},
            ]),
          '/Playlists/pl2/Items' => items([
              {'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie'},
            ]),
          // Probe: is this id in the hidden library? Only k1 is.
          '/Items' when q['parentId'] == 'kids' && q['ids'] == 'k1' =>
            items([{'Id': 'k1', 'Name': 'Cars', 'Type': 'Movie'}]),
          '/Items' when q['parentId'] == 'kids' => items(const []),
          _ => <String, dynamic>{'Items': const []},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)),
            statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio)
      ..hiddenLibraries = {'kids'};
    final out = await jf.playlists();
    expect(out.map((p) => p.title), ['Movies']);
  });

  group('Episodes come in series order whatever the server sends', () {
    // A show set to "Newest first" (Plex) or a reversed display order
    // (Jellyfin) hands episodes back last to first.
    MediaItem ep(int season, int n) => MediaItem(
        serverId: 's', id: 'e$season$n', kind: MediaKind.episode,
        title: 'S${season}E$n', parentIndex: season, index: n);

    test('inSeriesOrder sorts by season then episode and leaves other lists alone', () {
      final eps = [ep(2, 1), ep(1, 3), ep(1, 1), ep(2, 2), ep(1, 2)];
      expect(inSeriesOrder(eps).map((e) => e.title),
          ['S1E1', 'S1E2', 'S1E3', 'S2E1', 'S2E2']);
      final noNumber = [ep(1, 2), const MediaItem(serverId: 's', id: 'x',
          kind: MediaKind.episode, title: 'Extra')];
      expect(inSeriesOrder(noNumber), noNumber);
      final movies = [const MediaItem(serverId: 's', id: 'm2', kind: MediaKind.movie, title: 'B'),
          const MediaItem(serverId: 's', id: 'm1', kind: MediaKind.movie, title: 'A')];
      expect(inSeriesOrder(movies), movies);
    });

    test('Plex lists a season, and finds the next episode, in order', () async {
      Map<String, dynamic> eps(List<int> order) => {'MediaContainer': {'Metadata': [
            for (final n in order)
              {'ratingKey': 'e$n', 'type': 'episode', 'title': 'Ep $n',
               'index': n, 'parentIndex': 1, 'grandparentRatingKey': 'show'},
          ]}};
      final dio = Dio(BaseOptions(baseUrl: 'http://h'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          final data = switch (o.path) {
            '/library/metadata/season1/children' => eps([3, 2, 1]),
            '/library/metadata/show/allLeaves' => eps([3, 2, 1]),
            _ => <String, dynamic>{},
          };
          h.resolve(Response(requestOptions: o,
              data: jsonDecode(jsonEncode(data)), statusCode: 200));
        }));
      final plex = PlexBackend(
          const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
              baseUrl: 'http://h', token: 't'),
          dio: dio);
      final list = await plex.children(const MediaItem(
          serverId: 'p', id: 'season1', kind: MediaKind.season, title: 'Season 1'));
      expect(list.map((e) => e.title), ['Ep 1', 'Ep 2', 'Ep 3']);
      final next = await plex.nextEpisode(list.first);
      expect(next?.title, 'Ep 2');
      expect(await plex.nextEpisode(list.last), isNull);
    });

    test('Jellyfin lists a season, and finds the next episode, in order', () async {
      final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          final data = {'Items': [
            for (final n in [3, 2, 1])
              {'Id': 'e$n', 'Name': 'Ep $n', 'Type': 'Episode',
               'IndexNumber': n, 'ParentIndexNumber': 1, 'SeriesId': 'show'},
          ]};
          h.resolve(Response(requestOptions: o,
              data: jsonDecode(jsonEncode(data)), statusCode: 200));
        }));
      final jf = JellyfinBackend(
          const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
              baseUrl: 'http://jf', token: 't', userId: 'u'),
          dio: dio);
      final list = await jf.children(const MediaItem(
          serverId: 'j', id: 'season1', kind: MediaKind.season,
          title: 'Season 1', parentId: 'show'));
      expect(list.map((e) => e.title), ['Ep 1', 'Ep 2', 'Ep 3']);
      final next = await jf.nextEpisode(list.first.copyWith());
      expect(next?.title, 'Ep 2');
    });
  });

  test('Demo playlists in a hidden library are dropped from the lists',
      () async {
    final demo = DemoBackend(demoServer)
      ..hiddenLibraries = {'movies'};
    // The built-in playlist's first entries are movies, so hiding the
    // movies library should hide it. (The built-in holds more episodes than
    // movies, but the resolver stops at the first libraried child.)
    final out = await demo.playlists();
    expect(out.any((p) => p.id == 'p0'), isFalse);
  });

  testWidgets('TV remote can reach the side menu and come back',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    FocusNode? focus() => FocusManager.instance.primaryFocus;
    bool inNav() => focus()?.debugLabel?.startsWith('nav ') ?? false;

    // Down into a shelf, then keep pressing left until the rail takes focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inNav(), isFalse);
    FocusNode? lastInPage;
    for (var i = 0; i < 12 && !inNav(); i++) {
      lastInPage = focus();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    expect(focus()?.debugLabel, 'nav Home');

    // Right goes back to the card we left from.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focus(), same(lastInPage));

    // Into the rail, down to Libraries, open it, then right lands on that
    // tab rather than a card in the hidden Home tab underneath.
    for (var i = 0; i < 12 && !inNav(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focus()?.debugLabel, 'nav Libraries');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(inNav(), isFalse);
    expect(
        focus()?.context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
        isNotNull);
  });

  // The user on the TV, 2026-11-30: Back at a tab's first page left the app.
  // TV: Back steps out — page → that tab's rail item → Home → "press Back
  // again to exit" (user's pick). Deeper pages still go back a page.
  testWidgets('TV Back: page, rail, Home, then press again to exit',
      (tester) async {
    final exits = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add(call.method);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await _pump(tester, const Size(1920, 1080), tv: true);
    FocusNode? focus() => FocusManager.instance.primaryFocus;
    bool inNav() => focus()?.debugLabel?.startsWith('nav ') ?? false;
    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    // Into the Libraries tab, onto a card.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    for (var i = 0; i < 12 && !inNav(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focus()?.context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
        isNotNull);

    // A deeper page still goes back a page.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(LibraryScreen), findsOneWidget);
    await back();
    expect(find.byType(LibraryScreen), findsNothing);
    expect(find.byType(LibrariesScreen), findsOneWidget);

    // The tab's first page: Back goes to its rail item, and Right returns.
    final card = focus();
    expect(inNav(), isFalse);
    await back();
    expect(focus()?.debugLabel, 'nav Libraries');
    expect(find.byType(LibrariesScreen), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(focus(), same(card));

    // In the rail on another tab: Back goes Home.
    await back();
    expect(focus()?.debugLabel, 'nav Libraries');
    await back();
    expect(focus()?.debugLabel, 'nav Home');
    expect(find.byType(HomeScreen), findsOneWidget);

    // On Home: Back asks first; a late second press asks again; a quick
    // one leaves.
    await back();
    expect(find.text('Press Back again to exit'), findsOneWidget);
    expect(exits, isEmpty);
    await tester.pump(const Duration(seconds: 3));
    await back();
    expect(exits, isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(exits, ['SystemNavigator.pop']);
    await tester.pumpAndSettle();
  });

  testWidgets('phone Back at a tab\'s first page still leaves the app',
      (tester) async {
    final exits = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add(call.method);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await _pump(tester, const Size(390, 844));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(exits, ['SystemNavigator.pop']);
  });

  // The Google TV, 2026-12-02: with nothing remembered (a tab opened from the
  // rail), Right landed on the first card's inner node, which drew no
  // highlight. It must land on the card itself.
  testWidgets('TV: Right into a fresh tab focuses a whole card', (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    FocusNode? focus() => FocusManager.instance.primaryFocus;
    bool inNav() => focus()?.debugLabel?.startsWith('nav ') ?? false;
    for (var i = 0; i < 12 && !inNav(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focus()?.debugLabel, 'nav Libraries');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    // Back to the rail without touching the page (it has no focus history).
    for (var i = 0; i < 12 && !inNav(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
    }
    expect(focus()?.debugLabel, 'nav Libraries');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(inNav(), isFalse);
    expect(focus()?.context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
        isNotNull);
    expect(
        focus()!
            .ancestors
            .takeWhile((a) => a is! FocusScopeNode)
            .every((a) => !a.canRequestFocus || a.skipTraversal),
        isTrue,
        reason: 'focus is inside another control');
  });

  // The Google TV, 2026-12-02: after hiding a library in Settings, Right from
  // the rail on the Libraries tab did nothing. The remembered card was the
  // hidden library's: removed, but Flutter's cached `ancestors` still listed
  // the page, so it passed as usable and the request went to a dead node.
  testWidgets('TV: Right from the rail survives the remembered card going away',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    FocusNode? focus() => FocusManager.instance.primaryFocus;
    bool inNav() => focus()?.debugLabel?.startsWith('nav ') ?? false;
    Future<void> press(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pumpAndSettle();
    }
    Future<void> toRail() async {
      for (var i = 0; i < 12 && !inNav(); i++) {
        await press(LogicalKeyboardKey.arrowLeft);
      }
    }
    String text() {
      var t = '';
      void walk(Element e) {
        if (t.isEmpty && e.widget is Text) t = (e.widget as Text).data ?? '';
        e.visitChildren(walk);
      }
      final ctx = focus()?.context;
      if (ctx is Element) ctx.visitChildren(walk);
      return t;
    }

    // Libraries: onto the Movies card, then to the rail (it's remembered).
    await press(LogicalKeyboardKey.arrowDown);
    await toRail();
    await press(LogicalKeyboardKey.arrowDown);
    expect(focus()?.debugLabel, 'nav Libraries');
    await press(LogicalKeyboardKey.enter);
    await press(LogicalKeyboardKey.arrowRight);
    expect(text(), 'Movies');
    await toRail();

    // Settings: hide Movies, by keys.
    for (var i = 0; i < 3; i++) {
      await press(LogicalKeyboardKey.arrowDown);
    }
    expect(focus()?.debugLabel, 'nav Settings');
    await press(LogicalKeyboardKey.enter);
    await press(LogicalKeyboardKey.arrowRight); // the server's Libraries row
    await press(LogicalKeyboardKey.enter); // expand
    await press(LogicalKeyboardKey.arrowDown);
    expect(text(), 'Movies');
    await press(LogicalKeyboardKey.enter); // hide it
    await toRail();

    // Back to Libraries: Right lands on a card on the page.
    for (var i = 0; i < 3; i++) {
      await press(LogicalKeyboardKey.arrowUp);
    }
    expect(focus()?.debugLabel, 'nav Libraries');
    await press(LogicalKeyboardKey.enter);
    await press(LogicalKeyboardKey.arrowRight);
    expect(inNav(), isFalse, reason: 'Right stayed on the rail');
    expect(focus()?.context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
        isNotNull);
    // On a control that shows it's focused: the outermost one, not a node
    // inside a card (it drew no highlight on the TV).
    expect(
        focus()!
            .ancestors
            .takeWhile((a) => a is! FocusScopeNode)
            .every((a) => !a.canRequestFocus || a.skipTraversal),
        isTrue,
        reason: 'focus is inside another control');
  });

  testWidgets('drop-down menus take focus for the remote and give it back',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;

    await tester.tap(find.text('Maximum quality at home'));
    await tester.pumpAndSettle();
    // Lands on the current choice ("Original" is first).
    expect(focused(), 'menu item 0');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focused(), 'menu item 1');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(QualityOption.all[1].label), findsOneWidget);
    expect(focused(), 'menu button');

    // Reopening starts on the new choice.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(focused(), 'menu item 1');

    // Back closes the open menu first (review, 2026-11-30: TV Back at a
    // tab's first page went to the rail and left the menu open).
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsNothing);
    expect(focused(), 'menu button');
  });

  testWidgets('option panels focus their current row and scroll to it',
      (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Center(
          child: TextButton(
            onPressed: () => showPanel<void>(context,
                builder: (_) => OptionPanel(title: 'Subtitles', children: [
                      for (var i = 0; i < 40; i++)
                        OptionTile(
                          label: 'Track $i',
                          selected: i == 33,
                          autofocus: i == 33,
                          onTap: () {},
                        ),
                    ])),
            child: const Text('Open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final ctx = FocusManager.instance.primaryFocus!.context!;
    expect(ctx.findAncestorWidgetOfExactType<OptionTile>()!.label, 'Track 33');
    final box = tester.getRect(find.text('Track 33'));
    expect(box.top, greaterThanOrEqualTo(0));
    expect(box.bottom, lessThanOrEqualTo(1080));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(
        FocusManager.instance.primaryFocus!.context!
            .findAncestorWidgetOfExactType<OptionTile>()!
            .label,
        'Track 34');
  });

  testWidgets('video libraries open on Recommended', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    final chip = tester.widget<ChoiceChip>(
        find.widgetWithText(ChoiceChip, 'Recommended'));
    expect(chip.selected, isTrue);
    expect(find.text('Recently added'), findsOneWidget);
    expect(find.text('Top rated movies'), findsOneWidget);
    // Sorting and the unwatched filter belong to the All grid.
    expect(find.text('Unwatched'), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    expect(find.text('Unwatched'), findsOneWidget);
    expect(find.text('Recently added'), findsNothing);
  });

  test('Plex library hubs become Recommended rows', () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        expect(o.path, '/hubs/sections/3');
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'MediaContainer': {
            'Hub': [
              {
                'hubIdentifier': 'movie.inprogress.3',
                'title': 'Continue Watching',
                'Metadata': [
                  {'ratingKey': '1', 'type': 'movie', 'title': 'A'}
                ],
              },
              {'hubIdentifier': 'movie.empty', 'title': 'Empty'},
              {
                'hubIdentifier': 'movie.recentlyadded.3',
                'title': 'Recently Added Movies',
                'Metadata': [
                  {'ratingKey': '2', 'type': 'movie', 'title': 'B'}
                ],
              },
            ],
          },
        }));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    final rows = await plex.recommended(const Library(
        serverId: 'p', id: '3', title: 'Movies', kind: LibraryKind.movies));
    expect(rows.map((r) => r.title),
        ['Continue Watching', 'Recently Added Movies']);
    expect(rows.map((r) => r.landscape), [true, false]);
  });

  test('Jellyfin builds Recommended rows scoped to the library', () async {
    final paths = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        paths.add(o.path);
        expect(o.queryParameters['parentId'], 'tv');
        final empty = o.path == '/Items/Latest';
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'Items': [
            if (!empty) {'Id': 'x', 'Type': 'Series', 'Name': 'X'},
          ],
        }));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final rows = await jf.recommended(const Library(
        serverId: 'j', id: 'tv', title: 'TV', kind: LibraryKind.shows));
    expect(paths, containsAll(['/UserItems/Resume', '/Shows/NextUp', '/Items']));
    // The empty "Recently added" row is dropped.
    expect(rows.map((r) => r.title),
        ['Continue watching', 'Next up', 'Top rated shows']);
    expect(rows.map((r) => r.landscape), [true, true, false]);
  });


  // A maximized window on a big screen fits the first 60 albums: nothing to
  // scroll, so the next page (loaded on scroll) never came (Windows,
  // 2026-11-20). Pages keep loading until the grid can scroll.
  testWidgets('a grid that fits on screen keeps loading until it scrolls', (tester) async {
    await _pump(tester, const Size(3840, 2160), overrides: [
      backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': ManyAlbumsLibraryDemo()}),
    ]);
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Music').last);
    await tester.pumpAndSettle();
    final grid = find.byType(Scrollable).evaluate()
        .map((e) => (e as StatefulElement).state as ScrollableState)
        .firstWhere((s) => s.position.axis == Axis.vertical);
    expect(grid.position.maxScrollExtent, greaterThan(0));
  });


  group('Letter jump', () {
    Future<(ProviderContainer, BigMusicDemo)> openBig(WidgetTester tester,
        {Size size = const Size(1440, 900), bool tv = false, BigMusicDemo? backend}) async {
      final big = backend ?? BigMusicDemo();
      await _pump(tester, size, tv: tv, overrides: [
        trackPlayerFactoryProvider.overrideWithValue(() => FakeTrackPlayer()),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': big}),
      ]);
      if (tv) tester.view.devicePixelRatio = 2;
      await tester.tap(find.text('Libraries').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Music').last);
      await tester.pumpAndSettle();
      return (ProviderScope.containerOf(tester.element(find.byType(MarqueeApp))), big);
    }

    Finder column() => find.byType(LetterColumn);
    Finder letter(String l) => find.descendant(of: column(), matching: find.text(l));
    String highlighted(WidgetTester tester) => tester
        .widgetList<Text>(find.descendant(of: column(), matching: find.byType(Text)))
        // Accent; or, under the remote's focus, drawn on an accent circle.
        .firstWhere((t) => t.style?.color == Palette.accent,
            orElse: () => tester
                .widgetList<Text>(find.descendant(of: column(), matching: find.byType(Text)))
                .firstWhere((t) => t.style?.color == Palette.onAccent))
        .data!;
    ScrollPosition libraryScroll(WidgetTester tester) => tester
        .state<ScrollableState>(find.descendant(
            of: find.byType(LibraryScreen), matching: find.byType(Scrollable)).first)
        .position;
    String? focusedText() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      final texts = find.descendant(
          of: find.byElementPredicate((e) => e == ctx), matching: find.byType(Text));
      return texts.evaluate().isEmpty ? null : (texts.evaluate().first.widget as Text).data;
    }
    /// The cards in the top row on screen.
    List<String> topRow(WidgetTester tester) {
      final cards = find.descendant(
          of: find.byType(LibraryScreen), matching: find.byType(MediaCard)).hitTestable();
      final all = cards.evaluate().map((e) => e.widget as MediaCard).toList();
      double y(MediaCard c) => tester.getTopLeft(find.byWidget(c)).dy;
      final top = all.map(y).reduce((a, b) => a < b ? a : b);
      return [for (final c in all) if (y(c) == top) c.item.title];
    }

    testWidgets('shown in Title order on the paged tabs of a big library only', (tester) async {
      await openBig(tester);
      expect(column(), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      expect(column(), findsOneWidget);
      await tester.tap(find.widgetWithText(ActionChip, 'Title'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Date added').last);
      await tester.pumpAndSettle();
      expect(column(), findsNothing);
      await tester.tap(find.widgetWithText(ActionChip, 'Date added'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Title').last);
      await tester.pumpAndSettle();
      expect(column(), findsOneWidget);
      // Title again flips to descending.
      await tester.tap(find.widgetWithText(ActionChip, 'Title'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Title').last);
      await tester.pumpAndSettle();
      expect(column(), findsNothing);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Collections'));
      await tester.pumpAndSettle();
      expect(column(), findsNothing);
    });

    testWidgets('a small library has no column', (tester) async {
      await _pump(tester, const Size(1440, 900));
      await tester.tap(find.text('Libraries').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Music').last);
      await tester.pumpAndSettle();
      expect(column(), findsNothing);
    });

    testWidgets('tapping R shows the first R album at the top, skipping the pages before', (tester) async {
      final (_, big) = await openBig(tester);
      await tester.tap(letter('R'));
      await tester.pumpAndSettle();
      // A grid row can start a few albums before the letter.
      expect(topRow(tester), contains('R Album 394'));
      expect(highlighted(tester), 'R');
      // Pages in between were never loaded as pages (the search reads
      // single items and a window, not 60-item pages).
      // (Page 1 loads with the first screen: the page ahead.)
      expect(big.calls.where((c) => c.$3 == 60 && c.$2 >= 120 && c.$2 < 300), isEmpty,
          reason: '${big.calls}');
      libraryScroll(tester).jumpTo(libraryScroll(tester).maxScrollExtent);
      await tester.pumpAndSettle();
      expect(highlighted(tester), 'Z');
    });

    testWidgets('TV: Right reaches the column on the current letter; OK lands on the first R album; Left returns',
        (tester) async {
      await openBig(tester, size: const Size(1920, 1080), tv: true);
      await tester.pumpAndSettle();
      final first = find.text(BigMusicDemo.titleAt(0));
      Focus.of(tester.element(first)).requestFocus();
      await tester.pumpAndSettle();
      bool inColumn() =>
          FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<LetterColumn>() != null;
      for (var i = 0; i < 10 && !inColumn(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      // On the letter it highlights.
      expect(focusedText(), highlighted(tester));
      // Left goes back to the card it came from.
      final before = BigMusicDemo.titleAt(AppLayout.tvSquareColumns - 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(focusedText(), before);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(inColumn(), isTrue);
      for (var i = 0; i < 30 && focusedText() != 'R'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      expect(focusedText(), 'R');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedText(), 'R Album 394');
    });

    testWidgets('Tracks with a filter jumps within the filtered songs', (tester) async {
      await openBig(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Genre'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Jazz'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(letter('R'));
      await tester.pumpAndSettle();
      // Jazz songs are the odd ones: the first R one is 395.
      final rows = find.descendant(of: find.byType(LibraryScreen),
          matching: find.textContaining(' Song ')).hitTestable();
      final tops = {
        for (final e in rows.evaluate())
          (e.widget as Text).data!: tester.getTopLeft(find.byWidget(e.widget)).dy,
      };
      final firstShown = (tops.entries.toList()..sort((a, b) => a.value.compareTo(b.value))).first.key;
      expect(firstShown, 'R Song 395');
    });

    testWidgets("off counts (Plex albums): nothing dimmed first; an empty letter dims once tried",
        (tester) async {
      await openBig(tester, backend: BigMusicDemo(exact: false, countError: 40, noQ: true));
      double alpha(String l) => tester.widget<Text>(letter(l)).style!.color!.a;
      expect(alpha('Q'), alpha('P'));
      await tester.tap(letter('Q'));
      await tester.pumpAndSettle();
      expect(topRow(tester).where((t) => t.startsWith('R Album')), isNotEmpty);
      expect(alpha('Q'), lessThan(alpha('P')));
    });

    testWidgets("a jump whose page fails says why and keeps the column's focus", (tester) async {
      final (_, big) = await openBig(tester, size: const Size(1920, 1080), tv: true);
      await tester.pumpAndSettle();
      final first = find.text(BigMusicDemo.titleAt(0));
      Focus.of(tester.element(first)).requestFocus();
      await tester.pumpAndSettle();
      bool inColumn() =>
          FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<LetterColumn>() != null;
      for (var i = 0; i < 10 && !inColumn(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      for (var i = 0; i < 30 && focusedText() != 'R'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      big.failPagesFrom = 300;
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('Server unreachable'), findsOneWidget);
      expect(focusedText(), 'R');
    });

    testWidgets('changing the sort mid-jump drops the jump', (tester) async {
      final (_, big) = await openBig(tester);
      big.pageGate = Completer();
      await tester.tap(letter('R'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ActionChip, 'Title'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Date added').last);
      await tester.pump();
      big.pageGate!.complete();
      await tester.pumpAndSettle();
      expect(libraryScroll(tester).pixels, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a jump on Tracks asks for one page, nothing else', (tester) async {
      final (_, big) = await openBig(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      big.calls.clear();
      big.countCalls = 0;
      await tester.tap(letter('R'));
      await tester.pumpAndSettle();
      expect(big.countCalls, 0);
      expect(big.calls.where((c) => c.$3 != 60), isEmpty, reason: '${big.calls}');
      // The page with the first R song (394), and the page ahead.
      expect(big.calls.map((c) => c.$2).toSet(), {360, 420});
      expect(find.text('R Song 394'), findsOneWidget);
    });

    testWidgets('album counts one off still land on the letter in one page', (tester) async {
      final (_, big) = await openBig(tester, backend: BigMusicDemo(exact: false, countError: -1));
      big.calls.clear();
      await tester.tap(letter('R'));
      await tester.pumpAndSettle();
      expect(topRow(tester), contains('R Album 394'));
      expect(big.calls.where((c) => c.$3 != 60), isEmpty, reason: '${big.calls}');
    });

    testWidgets("letters that can't be counted leave the list and offer every letter", (tester) async {
      final big = BigMusicDemo()..lettersFail = true;
      await openBig(tester, backend: big);
      expect(find.text(BigMusicDemo.titleAt(4)), findsOneWidget);
      expect(column(), findsOneWidget);
    });

    testWidgets('a jump that finishes under another page neither scrolls nor takes focus', (tester) async {
      final (_, big) = await openBig(tester);
      big.pageGate = Completer();
      await tester.tap(letter('R'));
      await tester.pump();
      await tester.tap(find.text(BigMusicDemo.titleAt(4)));
      await tester.pumpAndSettle();
      expect(find.byType(LibraryScreen), findsNothing);
      big.pageGate!.complete();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(libraryScroll(tester).pixels, 0);
    });

    testWidgets('the newest jump wins, whichever finishes first', (tester) async {
      final (_, big) = await openBig(tester);
      big.letterGates['M'] = Completer();
      big.letterGates['R'] = Completer();
      await tester.tap(letter('M'));
      await tester.pump();
      await tester.tap(letter('R'));
      await tester.pump();
      big.letterGates['R']!.complete();
      await tester.pumpAndSettle();
      big.letterGates['M']!.complete();
      await tester.pumpAndSettle();
      expect(topRow(tester), contains('R Album 394'));
    });

    testWidgets('the next page loads before the remote reaches it', (tester) async {
      final (_, big) = await openBig(tester);
      final a = tester.getTopLeft(find.text(BigMusicDemo.titleAt(0)));
      final cols = topRow(tester).length;
      final b = tester.getTopLeft(find.text(BigMusicDemo.titleAt(cols)));
      final row = b.dy - a.dy;
      // Row 11 at the top (the grid starts below the tabs): rows 11–15 on
      // screen are page 1 (60–119); page 2 is the page ahead.
      expect(cols, 6);
      libraryScroll(tester).jumpTo(row * 12);
      await tester.pumpAndSettle();
      expect(big.calls.any((c) => c.$3 == 60 && c.$2 == 120), isTrue,
          reason: '${big.calls.where((c) => c.$3 == 60)}');
    });

    testWidgets('after a resize the column still shows the top row\'s letter', (tester) async {
      await openBig(tester);
      await tester.tap(letter('R'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1000, 900);
      await tester.pumpAndSettle();
      expect(highlighted(tester), letterOfTitle(topRow(tester).last));
    });
  });

  group('Letter column', () {
    late List<String> jumps;
    late int leaves;
    setUp(() {
      jumps = [];
      leaves = 0;
    });
    Future<void> pumpColumn(WidgetTester tester,
        {String current = 'M', Set<String>? lit, double height = 600, bool button = false}) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (button)
                TextButton(onPressed: () {}, child: const Text('Card')),
              const Spacer(),
              SizedBox(
                width: 32,
                height: height,
                child: LetterColumn(
                  current: current,
                  lit: lit ?? letterKeys.toSet(),
                  onJump: jumps.add,
                  onLeave: () => leaves++,
                ),
              ),
            ],
          ),
        ),
      ));
    }

    String? focusedLetter() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      final texts = find.descendant(
          of: find.byElementPredicate((e) => e == ctx), matching: find.byType(Text));
      return texts.evaluate().isEmpty
          ? null
          : (texts.evaluate().first.widget as Text).data;
    }

    testWidgets('27 letters; the current one stands out, empty ones are dim', (tester) async {
      await pumpColumn(tester, lit: letterKeys.toSet()..remove('Q'));
      for (final l in letterKeys) {
        expect(find.text(l), findsOneWidget);
      }
      Color colorOf(String l) => tester.widget<Text>(find.text(l)).style!.color!;
      expect(colorOf('M'), Palette.accent);
      expect(colorOf('Q').a, lessThan(colorOf('R').a));
    });

    testWidgets('remote: Right lands on the current letter; Up/Down skip dim ones; OK jumps; Left leaves',
        (tester) async {
      await pumpColumn(tester, lit: letterKeys.toSet()..remove('N'), button: true);
      Focus.of(tester.element(find.text('Card'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focusedLetter(), 'M');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(focusedLetter(), 'O');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(focusedLetter(), 'M');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(jumps, ['O']);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(leaves, 1);
    });

    testWidgets('touch: tap jumps; a drag jumps once per letter, not to dim ones', (tester) async {
      await pumpColumn(tester, lit: letterKeys.toSet()..remove('C'));
      await tester.tap(find.text('R'));
      expect(jumps, ['R']);
      jumps.clear();
      final from = tester.getCenter(find.text('A'));
      final to = tester.getCenter(find.text('D'));
      final g = await tester.startGesture(from);
      for (var i = 1; i <= 12; i++) {
        await g.moveTo(Offset.lerp(from, to, i / 12)!);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(jumps.last, 'D');
      expect(jumps.toSet().length, jumps.length);
      expect(jumps, isNot(contains('C')));
    });

    testWidgets('fits a short screen', (tester) async {
      await pumpColumn(tester, height: 300);
      expect(tester.takeException(), isNull);
    });
  });

  group('Library paging', () {
    Future<(ProviderContainer, BigMusicDemo)> openBig(WidgetTester tester,
        {Size size = const Size(1440, 900), bool tv = false, BigMusicDemo? backend}) async {
      final big = backend ?? BigMusicDemo();
      await _pump(tester, size, tv: tv, overrides: [
        trackPlayerFactoryProvider.overrideWithValue(() => FakeTrackPlayer()),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': big}),
      ]);
      await tester.tap(find.text('Libraries').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Music').last);
      await tester.pumpAndSettle();
      return (ProviderScope.containerOf(tester.element(find.byType(MarqueeApp))), big);
    }

    ScrollPosition libraryScroll(WidgetTester tester) => tester
        .state<ScrollableState>(find.descendant(
            of: find.byType(LibraryScreen), matching: find.byType(Scrollable)).first)
        .position;

    testWidgets('a big library loads the pages in view, not the ones before', (tester) async {
      final (_, big) = await openBig(tester);
      expect(find.text('600'), findsOneWidget);
      // Pages (the letter column's counts read single items, not pages).
      final pages = big.calls.where((c) => c.$3 == 60);
      expect(pages.every((c) => c.$2 < 120), isTrue, reason: '${big.calls}');
      final pos = libraryScroll(tester);
      // The list is full length: its end is there before anything loads.
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(big.calls.any((c) => c.$2 == 540), isTrue);
      expect(big.calls.where((c) => c.$3 == 60 && c.$2 >= 120 && c.$2 < 420), isEmpty,
          reason: '${big.calls}');
      expect(find.text('Z Album 599'), findsOneWidget);
    });

    testWidgets('a song plays on through the loaded songs around it', (tester) async {
      final (c, _) = await openBig(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(BigMusicDemo.titleAt(3).replaceFirst('Album', 'Song')));
      await tester.pumpAndSettle();
      final music = c.read(musicProvider);
      expect(music.index, 3);
      // Page 0, and page 1 (the page ahead) once it's in.
      expect(music.queue.length, isIn([60, 120]));
    });

    testWidgets('Shuffle with a filter plays up to 500 of the filtered songs', (tester) async {
      final (c, big) = await openBig(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Genre'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rock'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      big.calls.clear();
      await tester.tap(find.widgetWithText(ActionChip, 'Shuffle'));
      await tester.pumpAndSettle();
      expect(big.calls, [(LibraryView.tracks, 0, 500)]);
      final queue = c.read(musicProvider).queue;
      expect(queue.length, 300);
      expect(queue.every((t) => t.genres.contains('Rock')), isTrue);
    });

    testWidgets('back from an album keeps the place and the loaded pages', (tester) async {
      final (_, big) = await openBig(tester);
      final pos = libraryScroll(tester);
      pos.jumpTo(2000);
      await tester.pumpAndSettle();
      final firstPages = big.calls.where((c) => c.$2 == 0).length;
      final card = find.descendant(of: find.byType(LibraryScreen),
          matching: find.textContaining(' Album ')).hitTestable().first;
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(find.byType(LibraryScreen), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(libraryScroll(tester).pixels, 2000);
      expect(big.calls.where((c) => c.$2 == 0).length, firstPages);
    });
  });

  group('Music Tracks tab', () {
    Future<ProviderContainer> openMusic(WidgetTester tester,
        {Size size = const Size(1440, 900), bool tv = false, MediaBackend? backend}) async {
      final fake = FakeTrackPlayer();
      await _pump(tester, size, tv: tv, overrides: [
        trackPlayerFactoryProvider.overrideWithValue(() => fake),
        if (backend != null)
          backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': backend}),
      ]);
      await tester.tap(find.text('Libraries').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Music').last);
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    }

    testWidgets('music libraries have a Tracks tab', (tester) async {
      await openMusic(tester);
      expect(find.widgetWithText(ChoiceChip, 'Albums'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Artists'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Tracks'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Movies').last);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ChoiceChip, 'Tracks'), findsNothing);
    });

    testWidgets('Tracks lists songs and plays from the one selected', (tester) async {
      final c = await openMusic(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      final rows = find.byType(ListTile);
      expect(rows, findsWidgets);
      final fourth = tester.widget<ListTile>(rows.at(3));
      await tester.tap(rows.at(3));
      await tester.pumpAndSettle();
      final music = c.read(musicProvider);
      expect(music.index, 3);
      expect(music.queue[3].title, (fourth.title! as Text).data);
      expect(music.queue.length, greaterThan(3));
    });

    testWidgets("Tracks Sort offers Most played; Albums doesn't; each keeps its own", (tester) async {
      await openMusic(tester);
      await tester.tap(find.widgetWithText(ActionChip, 'Title'));
      await tester.pumpAndSettle();
      expect(find.text('Most played'), findsNothing); // Albums
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Title'));
      await tester.pumpAndSettle();
      expect(find.text('Rating'), findsNothing); // means nothing for songs
      await tester.tap(find.text('Most played').last);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ActionChip, 'Most played'), findsOneWidget);
      // Albums keeps its own sort; Tracks keeps Most played.
      await tester.tap(find.widgetWithText(ChoiceChip, 'Albums'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ActionChip, 'Title'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ActionChip, 'Most played'), findsOneWidget);
    });

    testWidgets('Shuffle plays songs', (tester) async {
      final c = await openMusic(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Shuffle'));
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).queue, isNotEmpty);
      expect(c.read(musicProvider).queue.every((t) => t.kind == MediaKind.track), isTrue);
    });

    testWidgets("Shuffle says why when the server can't be reached", (tester) async {
      final c = await openMusic(tester, backend: ShuffleFailsDemo());
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Shuffle'));
      await tester.pumpAndSettle();
      expect(find.text('Server unreachable'), findsOneWidget);
      expect(c.read(musicProvider).queue, isEmpty);
    });

    testWidgets('a song without album, artist or length shows no "null"', (tester) async {
      await openMusic(tester, backend: BareSongDemo());
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      expect(find.text('Bare Song'), findsOneWidget);
      expect(find.textContaining('null'), findsNothing);
    });

    // An album's Playlists button adds the whole album; ⓘ opens one song's
    // own page, whose Playlists button adds just that song (user, 2026-11-21).
    testWidgets("TV: Right from an album's song reaches ⓘ; OK opens that song", (tester) async {
      tester.view.devicePixelRatio = 2;
      await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Tidal'), 200,
          scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(find.text('Tidal').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tidal').first);
      await tester.pumpAndSettle();
      Focus.of(tester.element(find.text('Track 3'))).requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      final focused = FocusManager.instance.primaryFocus?.context;
      expect(focused?.findAncestorWidgetOfExactType<Tooltip>()?.message, 'Song details');
      // Left goes back to the row.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      // The song's own page: its title, Play, and its own Playlists button.
      expect(find.text('Track 3'), findsWidgets);
      expect(find.text('Track 1'), findsNothing); // not the album page any more
      expect(find.byTooltip('Playlists'), findsOneWidget);
      // The remote lands on the page (its Play button), and Right reaches Playlists.
      final onPage = FocusManager.instance.primaryFocus?.context;
      expect(onPage, isNotNull);
      expect(find.descendant(of: find.byWidget(onPage!.widget), matching: find.text('Play')).evaluate().isNotEmpty ||
          onPage.findAncestorWidgetOfExactType<FilledButton>() != null, isTrue, reason: '${onPage.widget}');
      for (var i = 0; i < 6 && FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<Tooltip>()?.message != 'Playlists'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
      }
      expect(FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<Tooltip>()?.message, 'Playlists');
    });

    testWidgets("a long press on an album's song opens its page; the row still plays", (tester) async {
      final c = await openMusic(tester);
      await tester.tap(find.text('Tidal').first);
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Track 2'));
      await tester.pumpAndSettle();
      // Track 2's own page: the album's other songs aren't listed.
      expect(find.text('Track 1'), findsNothing);
      expect(find.text('Track 2'), findsWidgets);
      expect(find.byTooltip('Playlists'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Track 2'));
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current?.title, 'Track 2');
    });

    testWidgets('Tracks rows have ⓘ too', (tester) async {
      await openMusic(tester);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Song details'), findsWidgets);
      await tester.tap(find.byTooltip('Song details').first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Playlists'), findsOneWidget);
      expect(find.byTooltip('Song details'), findsNothing); // the song's page
    });

    testWidgets('TV: Tracks rows take focus and Down moves row to row', (tester) async {
      tester.view.devicePixelRatio = 2;
      await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      // Demo songs share titles ("Track 1" on every album): compare where the
      // focused row is, and that it is a song row.
      double? focusedRowTop() {
        final ctx = FocusManager.instance.primaryFocus?.context;
        if (ctx == null || ctx.findAncestorWidgetOfExactType<ListTile>() == null) return null;
        return (ctx.findRenderObject() as RenderBox).localToGlobal(Offset.zero).dy;
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      final first = focusedRowTop();
      expect(first, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      final second = focusedRowTop();
      expect(second, isNotNull);
      expect(second, greaterThan(first!));
    });

    // The Google TV, 2026-12-04: leaving the app (Home, or Back to exit, which
    // destroys the engine on TV) left the MP3 playing: the native player had
    // no Dart left to stop it, and after a relaunch the old song played under
    // the new one. On TV music stays in the app: hiding it pauses the music.
    for (final tv in [true, false]) {
      testWidgets('leaving the app: ${tv ? 'TV pauses music' : 'a phone keeps playing'}',
          (tester) async {
        final c = await openMusic(tester, size: const Size(1920, 1080), tv: tv);
        await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(ListTile).first);
        await tester.pumpAndSettle();
        expect(c.read(musicProvider).playing, isTrue);
        for (final s in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(s);
          await tester.pump();
        }
        expect(c.read(musicProvider).playing, !tv);
        // Coming back doesn't start it again by itself.
        for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive,
            AppLifecycleState.resumed]) {
          tester.binding.handleAppLifecycleStateChanged(s);
          await tester.pump();
        }
        expect(c.read(musicProvider).playing, !tv);
        expect(c.read(musicProvider).current, isNotNull); // still queued
      });
    }

    testWidgets('TV: a song still loading when the app is hidden stays paused',
        (tester) async {
      final slow = SlowPlaybackDemo();
      final c = await openMusic(tester,
          size: const Size(1920, 1080), tv: true, backend: slow);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pump();
      // Hidden while the stream is still being looked up.
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden]) {
        tester.binding.handleAppLifecycleStateChanged(s);
        await tester.pump();
      }
      slow.release();
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).playing, isFalse,
          reason: 'it started playing in the background');
      expect(c.read(musicProvider).current, isNotNull);
      // Back in the app: still paused until asked; then it plays.
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(s);
        await tester.pump();
      }
      expect(c.read(musicProvider).playing, isFalse);
      c.read(musicProvider.notifier).toggle();
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).playing, isTrue);
    });

    for (final tv in [true, false]) {
      testWidgets('music keeps the screen on while it plays: ${tv ? 'TV' : 'not on a phone or desktop'}',
          (tester) async {
        final calls = <bool>[];
        final old = keepScreenOn;
        keepScreenOn = (on) async => calls.add(on);
        addTearDown(() => keepScreenOn = old);
        final c = await openMusic(tester, size: const Size(1920, 1080), tv: tv);
        await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(ListTile).first);
        await tester.pumpAndSettle();
        expect(c.read(musicProvider).playing, isTrue);
        expect(calls, tv ? [true] : isEmpty);
        c.read(musicProvider.notifier).pause();
        await tester.pumpAndSettle();
        expect(calls, tv ? [true, false] : isEmpty);
        c.read(musicProvider.notifier).toggle();
        await tester.pumpAndSettle();
        expect(calls, tv ? [true, false, true] : isEmpty);
        await c.read(musicProvider.notifier).stop();
        await tester.pumpAndSettle();
        expect(calls, tv ? [true, false, true, false] : isEmpty);
      });
    }

    testWidgets("TV: music held for a video never lets the video's screen sleep",
        (tester) async {
      final calls = <bool>[];
      final old = keepScreenOn;
      keepScreenOn = (on) async => calls.add(on);
      addTearDown(() => keepScreenOn = old);
      final c = await openMusic(tester, size: const Size(1920, 1080), tv: true);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      expect(calls, [true]);
      // A video opens (it holds the screen itself): music pausing then must
      // not turn the screen lock off under it.
      c.read(musicProvider.notifier).holdForVideo(true);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).playing, isFalse);
      expect(calls, [true]);
      // The video closes (it may never have taken the lock if it failed to
      // start): music's own wish applies again — paused, so the screen may sleep.
      c.read(musicProvider.notifier).holdForVideo(false);
      await tester.pumpAndSettle();
      expect(calls, [true, false]);
      c.read(musicProvider.notifier).toggle();
      await tester.pumpAndSettle();
      c.read(musicProvider.notifier).pause();
      await tester.pumpAndSettle();
      expect(calls, [true, false, true, false]);
    });

    testWidgets('TV: Down past the last item of an open menu stays in the menu',
        (tester) async {
      tester.view.devicePixelRatio = 2;
      final c = await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);
      // Open the Sort menu with the remote, then press Down past its end.
      Focus.of(tester.element(find.descendant(
              of: find.byType(ActionChip), matching: find.text('Title'))))
          .requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      bool inMenu() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<MenuItemButton>() !=
          null;
      expect(inMenu(), isTrue);
      for (var i = 0; i < 12; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(inMenu(), isTrue);
      expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<MiniPlayer>(),
          isNull);
    });

    testWidgets('TV: Down from the page reaches the mini player, Up comes back',
        (tester) async {
      tester.view.devicePixelRatio = 2;
      final c = await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);
      expect(find.byType(MiniPlayer), findsOneWidget);

      // Back to the (one-row) album grid, focus its chip, then press Down.
      await tester.tap(find.widgetWithText(ChoiceChip, 'Albums'));
      await tester.pumpAndSettle();
      Focus.of(tester.element(find.text('Albums').last)).requestFocus();
      await tester.pumpAndSettle();
      bool inMini() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<MiniPlayer>() !=
          null;
      FocusNode? lastInPage;
      for (var i = 0; i < 10 && !inMini(); i++) {
        lastInPage = FocusManager.instance.primaryFocus;
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(inMini(), isTrue);

      // Up goes back to where the page was left.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, same(lastInPage));

      // Down again, OK opens Now playing with Play/Pause focused.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(inMini(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byType(NowPlayingPanel), findsOneWidget);
      final focused = FocusManager.instance.primaryFocus?.context;
      expect(focused?.findAncestorWidgetOfExactType<NowPlayingPanel>(), isNotNull);
    });

    testWidgets(
        'TV: arrows from the mini player and the rail never reach a page '
        'hidden under the open one', (tester) async {
      // On the TV (2026-11-25): from the mini bar on a library page, the cursor
      // vanished — Right/Down/Up went to cards of the Libraries page hidden
      // under it (Flutter keeps covered routes focusable).
      tester.view.devicePixelRatio = 2;
      final c = await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select); // first row is focused
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);

      FocusNode focused() => FocusManager.instance.primaryFocus!;
      bool inMini() =>
          focused().context?.findAncestorWidgetOfExactType<MiniPlayer>() != null;
      // Wherever focus goes, it is on the page on top (or the shell around
      // it) and on the screen.
      void visible(String step) {
        final ctx = focused().context!;
        expect(ModalRoute.of(ctx)!.isCurrent, isTrue,
            reason: '$step: focus is on a covered page (${focused()})');
        // Other tabs' pages are offstage but still focusable.
        expect(ctx.findAncestorWidgetOfExactType<Offstage>()?.offstage ?? false,
            isFalse,
            reason: '$step: focus is on another tab (${focused()})');
        final box = ctx.findRenderObject()! as RenderBox;
        final r = box.localToGlobal(Offset.zero) & box.size;
        expect(r.top >= 0 && r.bottom <= 540, isTrue,
            reason: '$step: focus is off screen at $r');
      }

      Future<void> press(LogicalKeyboardKey k, String step) async {
        await tester.sendKeyEvent(k);
        await tester.pumpAndSettle();
        visible(step);
      }

      FocusNode? lastInPage;
      for (var i = 0; i < 80 && !inMini(); i++) {
        lastInPage = focused();
        await press(LogicalKeyboardKey.arrowDown, 'down the list');
      }
      expect(inMini(), isTrue);
      final mini = focused();

      // Right steps across the bar's controls (track → Pause/Play → Next →
      // Stop) and stays on Stop at the right edge; Down stays on the bar.
      await press(LogicalKeyboardKey.arrowRight, 'mini right to play/pause');
      expect(inMini(), isTrue);
      expect(focused(), isNot(same(mini)));
      await press(LogicalKeyboardKey.arrowRight, 'mini right to next');
      expect(inMini(), isTrue);
      await press(LogicalKeyboardKey.arrowRight, 'mini right to stop');
      expect(inMini(), isTrue);
      final stopBtn = focused();
      await press(LogicalKeyboardKey.arrowRight, 'mini right past stop');
      expect(focused(), same(stopBtn));
      await press(LogicalKeyboardKey.arrowDown, 'mini down on stop');
      expect(focused(), same(stopBtn));

      // Left steps back across the controls to the bar, then into the selected
      // rail item (Libraries), not the nearest one.
      await press(LogicalKeyboardKey.arrowLeft, 'mini left to next');
      await press(LogicalKeyboardKey.arrowLeft, 'mini left to play/pause');
      await press(LogicalKeyboardKey.arrowLeft, 'mini left to bar');
      expect(focused(), same(mini));
      await press(LogicalKeyboardKey.arrowDown, 'mini down');
      expect(focused(), same(mini));
      await press(LogicalKeyboardKey.arrowLeft, 'mini left to rail');
      expect(focused().debugLabel, 'nav Libraries');

      // Up and down the rail stay in the rail, past both of its ends.
      for (var i = 0; i < 7; i++) {
        await press(LogicalKeyboardKey.arrowDown, 'rail down $i');
      }
      expect(focused().debugLabel, 'nav Settings');
      for (var i = 0; i < 7; i++) {
        await press(LogicalKeyboardKey.arrowUp, 'rail up $i');
      }
      expect(focused().debugLabel, 'nav Home');

      // Right goes back where the rail was entered from: the mini bar; Up
      // from there to the row the page was left at.
      await press(LogicalKeyboardKey.arrowDown, 'rail to Libraries');
      expect(focused().debugLabel, 'nav Libraries');
      await press(LogicalKeyboardKey.arrowRight, 'rail right');
      expect(focused(), same(mini));
      await press(LogicalKeyboardKey.arrowUp, 'mini up');
      expect(focused(), same(lastInPage));

      // Back while on the mini bar closes the library page the bar was
      // entered from: Up then goes to the Libraries page now on top.
      await press(LogicalKeyboardKey.arrowDown, 'down to mini again');
      expect(inMini(), isTrue);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ChoiceChip, 'Tracks'), findsNothing);
      await press(LogicalKeyboardKey.arrowUp, 'mini up after Back');
      expect(inMini(), isFalse);
      expect(focused().context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
          isNotNull);

      // Music stopped while the bar has focus: the bar goes away and Flutter
      // hands focus back to the page (the scope's last focused node).
      for (var i = 0; i < 40 && !inMini(); i++) {
        await press(LogicalKeyboardKey.arrowDown, 'down to mini once more');
      }
      expect(inMini(), isTrue);
      await c.read(musicProvider.notifier).stop();
      await tester.pumpAndSettle();
      expect(find.byType(MiniPlayer), findsOneWidget); // empty now
      expect(inMini(), isFalse);
      visible('after stop');
      expect(focused().context?.findAncestorWidgetOfExactType<LibrariesScreen>(),
          isNotNull);
    });

    testWidgets(
        'TV: D-pad reaches Stop on the mini player and in Now playing, '
        'stopping music and returning focus to the page', (tester) async {
      tester.view.devicePixelRatio = 2;
      final c = await openMusic(tester, size: const Size(1920, 1080), tv: true);
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tracks'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);

      bool inMini() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<MiniPlayer>() !=
          null;
      FocusNode? lastInPage;
      for (var i = 0; i < 80 && !inMini(); i++) {
        lastInPage = FocusManager.instance.primaryFocus;
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(inMini(), isTrue);

      // Right × 3 lands on the Stop (close) button on the mini player; pressing
      // OK stops playback, hides the bar, and returns focus to the page row.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // Pause/Play
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // Next
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // Stop
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<IconButton>()
            ?.tooltip,
        'Stop',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNull);
      expect(inMini(), isFalse);
      expect(FocusManager.instance.primaryFocus, same(lastInPage));

      // Start music again, open NowPlayingPanel from the mini bar, and verify
      // Stop is D-pad reachable there too (Right from Play/Pause → Next → Stop).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);
      for (var i = 0; i < 80 && !inMini(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(inMini(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byType(NowPlayingPanel), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // Next
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight); // Stop
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<IconButton>()
            ?.tooltip,
        'Stop',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNull);
      expect(find.byType(NowPlayingPanel), findsNothing);
    });
  });

  testWidgets('TV library grid fits four posters across', (tester) async {
    // A 1080p TV at the usual 2x density: 960x540 logical pixels.
    tester.view.devicePixelRatio = 2;
    await _pump(tester, const Size(1920, 1080), tv: true);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();

    final cards = find.byType(MediaCard);
    final tops = [
      for (final e in cards.evaluate()) tester.getTopLeft(find.byWidget(e.widget)).dy
    ];
    final firstRow = tops.where((t) => t == tops.first).length;
    expect(firstRow, AppLayout.tvPosterColumns);
    // One full row fits, and the next peeks in so it's clear there is more.
    final rowTops = tops.toSet().toList()..sort();
    expect(rowTops.length, greaterThanOrEqualTo(2));
    final firstRowBottom = tester.getBottomLeft(find.byWidget(cards.evaluate().first.widget)).dy;
    expect(firstRowBottom, lessThanOrEqualTo(540));
    final secondRowTop = tester.getTopLeft(find.byWidget(cards.evaluate().elementAt(AppLayout.tvPosterColumns).widget)).dy;
    expect(secondRowTop, lessThan(540));
  });

  testWidgets('phone library grid shows three posters across', (tester) async {
    await _pump(tester, const Size(390, 844));
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    final cards = find.byType(MediaCard);
    final tops = [
      for (final e in cards.evaluate()) tester.getTopLeft(find.byWidget(e.widget)).dy
    ];
    expect(tops.where((t) => t == tops.first).length, AppLayout.phonePosterColumns);
    // (390 - 2 * 16 gutter - 2 * 12 gap) / 3
    expect(tester.getSize(find.byWidget(cards.evaluate().first.widget)).width,
        closeTo((390 - 32 - 24) / 3, 0.5));
  });

  testWidgets('TV shelves use the same compact cards as grids',
      (tester) async {
    // 1080p TV at 2x: 960 logical px wide. Content = 960 - rail - gutters.
    tester.view.devicePixelRatio = 2;
    await _pump(tester, const Size(1920, 1080), tv: true);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    const content = 960 - 104 - 48 * 2;
    const poster = (content - 14 * 3) / 4; // ~179.5
    const wide = (content - 14 * 3) / 4; // ~179.5, was 340

    final widths = {
      for (final e in find.byType(MediaCard).evaluate())
        (e.widget as MediaCard).shape:
            tester.getSize(find.byWidget(e.widget)).width,
    };
    expect(widths[CardShape.landscape], closeTo(wide, 0.5));
    // "New in Movies" is further down the page.
    await tester.scrollUntilVisible(find.text('New in Movies'), 200,
        scrollable: find.byType(Scrollable).first);
    final posterCard = find.byWidgetPredicate(
        (w) => w is MediaCard && w.shape == CardShape.poster);
    expect(tester.getSize(posterCard.first).width, closeTo(poster, 0.5));

    // A grid poster in a library is exactly the same size.
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(MediaCard).first).width,
        closeTo(poster, 0.5));
  });

  test("removing a server forgets the car's library choice on it", () async {
    final container = ProviderContainer(overrides: [
      storageProvider.overrideWithValue(await _storage()),
      deviceIsTvProvider.overrideWithValue(false),
    ], retry: (_, _) => null);
    addTearDown(container.dispose);
    container.read(settingsProvider.notifier)
        .change((s) => s.copyWith(carMusicLibrary: 'demo/music'));
    await container.read(serversProvider.notifier).remove('demo');
    expect(container.read(settingsProvider).carMusicLibrary, isNull);
  });

  test('the car music library choice round-trips (null = all)', () async {
    expect(const AppSettings().carMusicLibrary, isNull);
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    await a.saveSettings(const AppSettings(carMusicLibrary: 'p/7'));
    final b = AppStorage(store);
    await b.load();
    expect(b.settings.carMusicLibrary, 'p/7');
    expect(b.settings.copyWith(carMusicLibrary: null).carMusicLibrary, isNull);
    expect(b.settings.copyWith(trueBlack: true).carMusicLibrary, 'p/7');
  });

  testWidgets('Settings: choose the music library the car uses (phones only)',
      (tester) async {
    await _pump(tester, const Size(390, 844));
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Music in the car'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.text('All music libraries'), findsOneWidget);
    await tester.tap(find.text('Music in the car'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Demo library · Music').last);
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(container.read(settingsProvider).carMusicLibrary, 'demo/music');
  });

  testWidgets('Settings: no car option on a TV', (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    GoRouter.of(tester.element(find.byType(AppShell))).go('/settings');
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).carMusicLibrary, isNull);
    expect(find.text('Music in the car'), findsNothing);
  });

  // The TV, 2026-11-24: music videos (no credits marker) jumped to the next
  // one about 10 s before they ended: "Up next" came 25 s from the end with a
  // fixed 12 s countdown. Without credits the countdown is the time left.
  group('Up next timing', () {
    const total = Duration(minutes: 4);
    test('without a credits marker it counts down to the real end', () {
      final t = UpNextTiming.of(total, null);
      expect(t.from, total - const Duration(seconds: 25));
      expect(t.toEnd, isTrue);
      expect(t.secondsLeft(total, total - const Duration(seconds: 25)), 25);
      expect(t.secondsLeft(total, total - const Duration(milliseconds: 9200)), 10); // rounds up
      expect(t.secondsLeft(total, total), 0);
      expect(t.secondsLeft(total, total + const Duration(seconds: 1)), 0);
    });

    test('with credits it starts at the credits and keeps its own countdown', () {
      final t = UpNextTiming.of(total, const Duration(minutes: 3, seconds: 20));
      expect(t.from, const Duration(minutes: 3, seconds: 20));
      expect(t.toEnd, isFalse);
    });

    test('credits in the first half are not an ending: counts to the end', () {
      final t = UpNextTiming.of(total, const Duration(minutes: 1));
      expect(t.toEnd, isTrue);
      expect(t.from, total - const Duration(seconds: 25));
    });

    // The TV, 2026-11-27: the countdown stopped at 1 and hung. Counting down
    // to the end waits for the player's "end of file", which never comes when
    // the stream stops just short of its stated length; the position then
    // stands still. Standing still while playing in the last 2 s is the end.
    test('a stream that stops just short of its end counts as ended', () {
      final t = UpNextTiming.of(total, null);
      final nearEnd = total - const Duration(milliseconds: 600);
      expect(t.stalledAtEnd(total, nearEnd, const Duration(seconds: 3)), isTrue);
      // Not yet: briefly still (a frame or two of buffering).
      expect(t.stalledAtEnd(total, nearEnd, const Duration(seconds: 2)), isFalse);
      // Not near the end: buffering mid-countdown waits.
      expect(
          t.stalledAtEnd(total, total - const Duration(seconds: 8),
              const Duration(seconds: 10)),
          isFalse);
      // Reopening (quality / track change) clears the length until the new
      // stream loads: an unknown length is never "the end" (review).
      expect(
          t.stalledAtEnd(Duration.zero, const Duration(seconds: 200),
              const Duration(seconds: 5)),
          isFalse);
      // With credits the countdown is a timer of its own: never applies.
      final credits = UpNextTiming.of(total, const Duration(minutes: 3, seconds: 20));
      expect(credits.stalledAtEnd(total, nearEnd, const Duration(seconds: 9)), isFalse);
    });
  });

  // Marquee Pro (RevenueCat), 2026-11-30: one entitlement, marquee_pro, sold
  // as Lifetime / Yearly / Monthly. Nothing is gated yet.
  group('Marquee Pro', () {
    test('which RevenueCat key a build uses', () {
      // Windows, Linux (and iOS/macOS until set up): no purchases.
      expect(revenueCatKey(android: false, debug: true), isNull);
      // Debug Android builds use the Test Store key.
      expect(revenueCatKey(android: true, debug: true), revenueCatTestStoreKey);
      // A release build must never use it (the SDK crashes on purpose): it
      // uses the Play production key.
      expect(revenueCatKey(android: true, debug: false), revenueCatGoogleKey);
      expect(revenueCatGoogleKey, startsWith('goog_'));
    });

    test('the plan comes from the product id', () {
      expect(planOf('lifetime'), ProPlan.lifetime);
      expect(planOf('yearly'), ProPlan.yearly);
      expect(planOf('monthly'), ProPlan.monthly);
      // Play subscription ids carry the base plan after a colon.
      expect(planOf('yearly:annual-base'), ProPlan.yearly);
      expect(planOf('marquee_monthly'), ProPlan.monthly);
      expect(planOf('something_else'), ProPlan.other);
    });

    test('status from the marquee_pro entitlement', () {
      final none = ProStatus.fromEntitlement(null, managementUrl: null);
      expect(none.available, isTrue);
      expect(none.active, isFalse);
      final yearly = ProStatus.fromEntitlement(
          (
            isActive: true,
            productId: 'yearly',
            expires: '2027-03-01T10:00:00Z',
            willRenew: true,
            billingIssue: null,
          ),
          managementUrl: 'https://play.google.com/store/account/subscriptions');
      expect(yearly.active, isTrue);
      expect(yearly.plan, ProPlan.yearly);
      expect(yearly.expires, DateTime.utc(2027, 3, 1, 10));
      expect(yearly.willRenew, isTrue);
      final lifetime = ProStatus.fromEntitlement(
          (
            isActive: true,
            productId: 'lifetime',
            expires: null,
            willRenew: false,
            billingIssue: null,
          ),
          managementUrl: null);
      expect(lifetime.plan, ProPlan.lifetime);
      expect(lifetime.expires, isNull);
      final lapsed = ProStatus.fromEntitlement(
          (
            isActive: false,
            productId: 'monthly',
            expires: '2026-01-01T00:00:00Z',
            willRenew: false,
            billingIssue: null,
          ),
          managementUrl: null);
      expect(lapsed.active, isFalse);
    });

    Future<FakeProStore> openSettings(WidgetTester tester, FakeProStore store) async {
      await _pump(tester, const Size(390, 844),
          overrides: [proStoreProvider.overrideWithValue(store)]);
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      return store;
    }

    testWidgets('no Pro section where purchases can\'t work', (tester) async {
      await openSettings(tester, FakeProStore(available: false));
      expect(find.text('MARQUEE PRO'), findsNothing); // the heading
      expect(find.text('Restore purchases'), findsNothing);
      expect(find.text('Get Marquee Pro'), findsNothing);
    });

    testWidgets('upgrade through the paywall, then manage', (tester) async {
      final store = await openSettings(tester, FakeProStore());
      expect(find.text('MARQUEE PRO'), findsOneWidget); // the heading
      expect(find.text('Get Marquee Pro'), findsOneWidget);
      expect(find.text('Manage subscription'), findsNothing);
      store
        ..paywallOutcome = ProOutcome.purchased
        ..afterPaywall = ProStatus(
            available: true,
            active: true,
            plan: ProPlan.yearly,
            expires: DateTime.utc(2027, 3, 1, 12), // midday: the date shows in local time
            willRenew: true);
      await tester.tap(find.text('Get Marquee Pro'));
      await tester.pumpAndSettle();
      expect(store.calls, ['paywall']);
      expect(find.text('Welcome to Marquee Pro'), findsOneWidget);
      expect(find.text('Get Marquee Pro'), findsNothing);
      expect(find.textContaining('Yearly · renews Mar 1, 2027'), findsOneWidget);
      await tester.ensureVisible(find.text('Manage subscription'));
      await tester.tap(find.text('Manage subscription'));
      await tester.pumpAndSettle();
      expect(store.calls, ['paywall', 'manage']);
    });

    testWidgets('a lifetime unlock has nothing to manage', (tester) async {
      await openSettings(
          tester,
          FakeProStore(
              status: const ProStatus(
                  available: true, active: true, plan: ProPlan.lifetime)));
      expect(find.textContaining('Lifetime'), findsOneWidget);
      expect(find.text('Manage subscription'), findsNothing);
      expect(find.text('Restore purchases'), findsOneWidget);
    });

    testWidgets('restore says when there is nothing to restore', (tester) async {
      final store = await openSettings(tester, FakeProStore());
      await tester.ensureVisible(find.text('Restore purchases'));
      await tester.tap(find.text('Restore purchases'));
      await tester.pumpAndSettle();
      expect(store.calls, ['restore']);
      expect(find.text('No Marquee Pro purchases found for this account'),
          findsOneWidget);
    });
  });

  // Marquee Pro gating (branch pro-gating, 2026-12-04): on gated builds only
  // the demo library works without Pro. Spec:
  // docs/superpowers/specs/2026-12-04-pro-gating-design.md
  group('Marquee Pro gate', () {
    const activeYearly = ProStatus(
        available: true, known: true, active: true, plan: ProPlan.yearly,
        willRenew: true);
    const knownFree = ProStatus(available: true, known: true);

    Future<ProviderContainer> gate(FakeProStore store, {required bool gated}) async {
      final c = ProviderContainer(overrides: [
        proStoreProvider.overrideWithValue(store),
        proGatedProvider.overrideWithValue(gated),
      ]);
      addTearDown(c.dispose);
      c.read(proProvider);
      return c;
    }

    test('free builds never lock', () async {
      final c = await gate(FakeProStore(status: knownFree), gated: false);
      await pumpEventQueue();
      expect(c.read(proGateProvider), ProGate.open);
    });

    test('gated: locked until a status is known', () async {
      final c = await gate(FakeProStore(status: activeYearly), gated: true);
      expect(c.read(proSettledProvider), isFalse);
      expect(c.read(proGateProvider), ProGate.locked);
      await pumpEventQueue();
      expect(c.read(proSettledProvider), isTrue);
      expect(c.read(proGateProvider), ProGate.open);
    });

    test('gated: a store that cannot start leaves the app open', () async {
      final c = await gate(FakeProStore(available: false), gated: true);
      await pumpEventQueue();
      expect(c.read(proSettledProvider), isTrue);
      expect(c.read(proGateProvider), ProGate.open);
    });

    test('gated: known inactive is locked, active is open', () async {
      final store = FakeProStore(status: knownFree);
      final c = await gate(store, gated: true);
      await pumpEventQueue();
      expect(c.read(proGateProvider), ProGate.locked);
      store.push(activeYearly);
      expect(c.read(proGateProvider), ProGate.open);
    });

    test('gated: a status never read stays locked', () async {
      final store = FakeProStore(status: activeYearly)..failStatus = true;
      final c = await gate(store, gated: true);
      await pumpEventQueue();
      expect(c.read(proGateProvider), ProGate.locked);
    });

    test('a failed refresh keeps the last known status', () async {
      final store = FakeProStore(status: activeYearly)
        ..paywallOutcome = ProOutcome.alreadyActive;
      final c = await gate(store, gated: true);
      await pumpEventQueue();
      expect(c.read(proGateProvider), ProGate.open);
      store.failStatus = true; // offline now
      await c.read(proProvider.notifier).upgrade();
      expect(c.read(proGateProvider), ProGate.open);
      expect(c.read(proProvider).active, isTrue);
    });

    test('a cancelled plan whose paid period has passed locks', () async {
      // Final review: the cached status stays "active" offline (or with
      // RevenueCat blocked); the spec locks once the paid period is over.
      final now = DateTime.utc(2026, 12, 10);
      ProStatus cached(bool renews) => ProStatus(
          available: true, known: true, active: true, plan: ProPlan.monthly,
          willRenew: renews, expires: DateTime.utc(2026, 12, 9));
      for (final (renews, want) in [(false, ProGate.locked), (true, ProGate.open)]) {
        final c = ProviderContainer(overrides: [
          proStoreProvider.overrideWithValue(FakeProStore(status: cached(renews))),
          proGatedProvider.overrideWithValue(true),
          proClockProvider.overrideWithValue(() => now),
        ]);
        addTearDown(c.dispose);
        c.read(proProvider);
        await pumpEventQueue();
        expect(c.read(proGateProvider), want, reason: 'willRenew=$renews');
      }
    });

    test('proWillEnd and proTimeLeft', () {
      final now = DateTime.utc(2026, 12, 4, 12);
      expect(proWillEnd(activeYearly), isFalse); // renews
      expect(proTimeLeft(activeYearly, now), isNull);
      final cancelled = ProStatus(
          available: true, known: true, active: true, plan: ProPlan.monthly,
          expires: now.add(const Duration(days: 2)));
      expect(proWillEnd(cancelled), isTrue);
      expect(proTimeLeft(cancelled, now), const Duration(days: 2));
      const lifetime = ProStatus(
          available: true, known: true, active: true, plan: ProPlan.lifetime);
      expect(proWillEnd(lifetime), isFalse);
      final unpaid = ProStatus(
          available: true, known: true, active: true, plan: ProPlan.yearly,
          willRenew: true, billingIssue: true,
          expires: now.add(const Duration(hours: 5)));
      expect(proWillEnd(unpaid), isTrue);
      expect(proTimeLeft(unpaid, now), const Duration(hours: 5));
      final past = ProStatus(
          available: true, known: true, active: true, plan: ProPlan.monthly,
          expires: now.subtract(const Duration(hours: 1)));
      expect(proTimeLeft(past, now), Duration.zero);
    });

    const plex = ServerConfig(
        id: 'plex1', kind: ServerKind.plex, name: 'Basement Plex',
        baseUrl: 'http://192.168.1.50:32400', token: 'tok', accountToken: 'acct');

    Future<ProviderContainer> gated(WidgetTester tester, FakeProStore store,
        {bool tv = false,
        bool demo = true,
        bool gatedBuild = true,
        List<Override> extra = const []}) async {
      await _pump(tester, tv ? const Size(1920, 1080) : const Size(390, 844),
          tv: tv, demo: demo, servers: const [plex], overrides: [
        ...extra,
        proStoreProvider.overrideWithValue(store),
        proGatedProvider.overrideWithValue(gatedBuild),
        trackPlayerFactoryProvider.overrideWithValue(FakeTrackPlayer.new),
      ]);
      return ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    }

    testWidgets('locked: only the demo library connects', (tester) async {
      final c = await gated(tester, FakeProStore(status: knownFree));
      expect(c.read(backendsProvider).keys, [demoServer.id]);
      expect(c.read(lockedServersProvider).map((s) => s.id), ['plex1']);
      expect(c.read(unlockedServersProvider).map((s) => s.id), [demoServer.id]);
      await tester.tap(find.text('Libraries').last);
      await tester.pumpAndSettle();
      // Below the demo library's shelves (the list builds lazily).
      await tester.scrollUntilVisible(find.text('Basement Plex'), 300,
          scrollable: find
              .descendant(
                  of: find.byType(LibrariesScreen),
                  matching: find.byType(Scrollable))
              .first);
      expect(find.text('Basement Plex'), findsOneWidget);
      expect(find.textContaining('Marquee Pro needed'), findsWidgets);
    });

    testWidgets('unlocking connects saved servers without re-entry',
        (tester) async {
      final store = FakeProStore(status: knownFree);
      final c = await gated(tester, store);
      expect(c.read(backendsProvider).containsKey('plex1'), isFalse);
      store.push(activeYearly);
      await tester.pumpAndSettle();
      expect(c.read(backendsProvider).containsKey('plex1'), isTrue);
      expect(c.read(serversProvider).firstWhere((s) => s.id == 'plex1').token,
          'tok');
    });

    testWidgets('start-up never connects a locked server', (tester) async {
      final store = FakeProStore(status: knownFree)..startGate = Completer();
      final c = await gated(tester, store);
      // The store hasn't answered yet: held, only the demo.
      expect(c.read(proSettledProvider), isFalse);
      expect(c.read(backendsProvider).keys, [demoServer.id]);
      store.startGate!.complete();
      await tester.pumpAndSettle();
      expect(c.read(backendsProvider).keys, [demoServer.id]);
    });

    testWidgets('a lapse stops music from a locked server', (tester) async {
      final store = FakeProStore(status: activeYearly);
      final c = await gated(tester, store);
      expect(c.read(backendsProvider).containsKey('plex1'), isTrue);
      const track = MediaItem(
          serverId: 'plex1', id: 't1', kind: MediaKind.track, title: 'Song');
      unawaited(c.read(musicProvider.notifier).playQueue(const [track], 0));
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNotNull);
      store.push(knownFree); // Pro ended
      await tester.pumpAndSettle();
      expect(c.read(musicProvider).current, isNull);
    });

    testWidgets('a locked server explains instead of failing', (tester) async {
      final c = await gated(tester, FakeProStore(status: knownFree));
      Object? error;
      try {
        c.read(itemProvider((serverId: 'plex1', id: '1', kind: MediaKind.movie)));
        await c.read(itemProvider(
            (serverId: 'plex1', id: '1', kind: MediaKind.movie)).future);
      } catch (e) {
        error = e;
      }
      expect(error, isA<ProLocked>());
      expect(friendlyError(error!), 'Marquee Pro needed for this server.');
    });

    testWidgets('Home with only locked servers offers Pro and the demo',
        (tester) async {
      final c = await gated(tester, FakeProStore(status: knownFree), demo: false);
      expect(find.text('Marquee Pro needed'), findsOneWidget);
      expect(find.text('Resubscribe'), findsOneWidget);
      await tester.tap(find.text('Look around with the demo library'));
      await tester.pumpAndSettle();
      expect(c.read(serversProvider).map((s) => s.id), contains(demoServer.id));
      expect(c.read(backendsProvider).keys, [demoServer.id]);
      expect(find.text('Look around with the demo library'), findsNothing);
    });

    testWidgets('a link to a locked item shows Marquee Pro needed',
        (tester) async {
      final c = await gated(tester, FakeProStore(status: knownFree));
      c.read(routerProvider).go('/home/item?s=plex1&id=1&k=movie');
      await tester.pumpAndSettle();
      // The card, not an error line (final review: the spec's screen).
      expect(find.text('Marquee Pro needed'), findsOneWidget);
      expect(find.text('Resubscribe'), findsOneWidget);
      expect(find.text('Look around with the demo library'), findsOneWidget);
      expect(find.text('Something went wrong'), findsNothing);
      expect(find.textContaining('removed'), findsNothing);
    });

    testWidgets('TV: the Pro card is reachable by keys', (tester) async {
      await gated(tester, FakeProStore(status: knownFree), tv: true, demo: false);
      String? focusedText() {
        final ctx = FocusManager.instance.primaryFocus?.context;
        String? t;
        void walk(Element e) {
          if (t == null && e.widget is Text) t = (e.widget as Text).data;
          e.visitChildren(walk);
        }
        if (ctx is Element) ctx.visitChildren(walk);
        return t;
      }
      for (var i = 0; i < 6 && focusedText() != 'Resubscribe'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(focusedText(), 'Resubscribe');
    });

    Future<FakeProStore> welcome(WidgetTester tester, FakeProStore store,
        {bool gatedBuild = true}) async {
      await _pump(tester, const Size(390, 844), demo: false, overrides: [
        proStoreProvider.overrideWithValue(store),
        proGatedProvider.overrideWithValue(gatedBuild),
      ]);
      expect(find.byType(WelcomeScreen), findsOneWidget);
      return store;
    }

    testWidgets('locked: Connect Plex opens the paywall first', (tester) async {
      final store = await welcome(tester, FakeProStore(status: knownFree));
      await tester.tap(find.text('Connect Plex'));
      await tester.pumpAndSettle();
      expect(store.calls, ['paywall']);
      expect(find.byType(AddServerScreen), findsNothing);
      expect(find.byType(WelcomeScreen), findsOneWidget);
    });

    testWidgets('buying on the paywall continues to the sign-in',
        (tester) async {
      final store = FakeProStore(status: knownFree)
        ..paywallOutcome = ProOutcome.purchased
        ..afterPaywall = activeYearly;
      await welcome(tester, store);
      await tester.tap(find.text('Connect Jellyfin'));
      await tester.pumpAndSettle();
      expect(store.calls, ['paywall']);
      expect(find.byType(AddServerScreen), findsOneWidget);
    });

    testWidgets('free build: Connect Plex goes straight to the sign-in',
        (tester) async {
      final store =
          await welcome(tester, FakeProStore(status: knownFree), gatedBuild: false);
      await tester.tap(find.text('Connect Plex'));
      await tester.pumpAndSettle();
      expect(store.calls, isEmpty);
      expect(find.byType(AddServerScreen), findsOneWidget);
    });

    testWidgets('locked: adding a server in Settings opens the paywall',
        (tester) async {
      final store = FakeProStore(status: knownFree);
      await gated(tester, store);
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, 'Jellyfin'));
      await tester.pumpAndSettle();
      expect(store.calls, ['paywall']);
      expect(find.byType(AddServerScreen), findsNothing);
    });

    test('AppSettings proReminderShownFor round-trips', () {
      const a = AppSettings(proReminderShownFor: '2026-12-09T12:00:00.000Z');
      final b = AppSettings.fromJson(a.toJson(), const {});
      expect(b.proReminderShownFor, '2026-12-09T12:00:00.000Z');
      expect(b.copyWith(proReminderShownFor: null).proReminderShownFor, isNull);
      expect(b.copyWith().proReminderShownFor, '2026-12-09T12:00:00.000Z');
    });

    final now = DateTime.utc(2026, 12, 4, 12);
    ProStatus ending(Duration left, {bool billing = false, bool renews = false}) =>
        ProStatus(
            available: true, known: true, active: true, plan: ProPlan.monthly,
            willRenew: renews, billingIssue: billing, expires: now.add(left));
    final clock = proClockProvider.overrideWithValue(() => now);

    testWidgets('banner: a cancelled plan ending in 2 days', (tester) async {
      await gated(tester, FakeProStore(status: ending(const Duration(days: 2))),
          extra: [clock]);
      expect(find.text('Marquee Pro ends in 2 days. Your servers will lock.'),
          findsOneWidget);
      expect(find.text('Keep Pro'), findsOneWidget);
      expect(find.text('Marquee Pro ends tomorrow'), findsNothing); // no pop-up yet
    });

    testWidgets('no reminders for auto-renew, Lifetime or free builds',
        (tester) async {
      await gated(tester,
          FakeProStore(status: ending(const Duration(hours: 20), renews: true)),
          extra: [clock]);
      expect(find.text('Keep Pro'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await gated(tester, FakeProStore(status: const ProStatus(
          available: true, known: true, active: true, plan: ProPlan.lifetime)),
          extra: [clock]);
      expect(find.text('Keep Pro'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await gated(tester, FakeProStore(status: ending(const Duration(hours: 20))),
          gatedBuild: false, extra: [clock]);
      expect(find.text('Keep Pro'), findsNothing);
    });

    testWidgets('pop-up once per period, the day before', (tester) async {
      final store = FakeProStore(status: ending(const Duration(hours: 20)));
      final c = await gated(tester, store, extra: [clock]);
      expect(find.text('Marquee Pro ends tomorrow'), findsOneWidget);
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(find.text('Marquee Pro ends tomorrow'), findsNothing);
      expect(c.read(settingsProvider).proReminderShownFor,
          now.add(const Duration(hours: 20)).toIso8601String());
      store.push(ending(const Duration(hours: 20))); // same period again
      await tester.pumpAndSettle();
      expect(find.text('Marquee Pro ends tomorrow'), findsNothing);
      store.push(ending(const Duration(hours: 22))); // a new period
      await tester.pumpAndSettle();
      expect(find.text('Marquee Pro ends tomorrow'), findsOneWidget);
    });

    testWidgets('payment problem wording', (tester) async {
      await gated(tester,
          FakeProStore(
              status: ending(const Duration(days: 2), billing: true, renews: true)),
          extra: [clock]);
      expect(
          find.text("Google Play couldn't take the payment. Update it to keep Marquee Pro."),
          findsOneWidget);
    });

    testWidgets('no banner, no space for one, when Pro is not ending',
        (tester) async {
      // Final review: an empty banner slot still padded Home's top by the
      // status bar, pushing the edge-to-edge hero down (free builds too).
      await gated(tester, FakeProStore(status: activeYearly), gatedBuild: false,
          extra: [clock]);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(ProEndingBanner, skipOffstage: false), findsNothing);
    });

    testWidgets('TV: the pop-up focuses Keep Pro', (tester) async {
      await gated(tester, FakeProStore(status: ending(const Duration(hours: 20))),
          tv: true, extra: [clock]);
      final ctx = FocusManager.instance.primaryFocus?.context;
      expect(ctx?.findAncestorWidgetOfExactType<FilledButton>(), isNotNull);
      String? label;
      void walk(Element e) {
        if (label == null && e.widget is Text) label = (e.widget as Text).data;
        e.visitChildren(walk);
      }
      if (ctx is Element) ctx.visitChildren(walk);
      expect(label, 'Keep Pro');
    });
  });

  test('skip lengths default to 10/30, round-trip, and reject odd values',
      () async {
    expect(const AppSettings().skipBackSeconds, 10);
    expect(const AppSettings().skipForwardSeconds, 30);
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    await a.saveSettings(
        const AppSettings(skipBackSeconds: 5, skipForwardSeconds: 60));
    final b = AppStorage(store);
    await b.load();
    expect(b.settings.skipBackSeconds, 5);
    expect(b.settings.skipForwardSeconds, 60);
    final odd = AppSettings.fromJson(
        {'skipBackSeconds': 7, 'skipForwardSeconds': 'x'}, const {});
    expect((odd.skipBackSeconds, odd.skipForwardSeconds), (10, 30));
  });

  testWidgets('skip lengths are chosen in Settings', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Skip back'), 200,
        scrollable: find.byType(Scrollable).last);
    // Let the scroll come to rest: a menu closes if its page scrolls.
    await tester.pumpAndSettle();
    await tester.tap(find.text('Skip back'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('45 seconds').last);
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(container.read(settingsProvider).skipBackSeconds, 45);
    expect(container.read(settingsProvider).skipForwardSeconds, 30);
  });

  testWidgets('a menu low on a TV page stays open while arrowing through it',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Skip forward'), 200,
        scrollable: find.byType(Scrollable).last);
    await tester.pumpAndSettle();
    final tile = find.ancestor(
        of: find.text('Skip forward'), matching: find.byType(ListTile));
    Focus.of(tester.element(find.text('Skip forward'))).requestFocus();
    await tester.pumpAndSettle();
    expect(tile, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;
    expect(focused(), 'menu item 4'); // 30 seconds
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(focused(), 'menu item 6');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(container.read(settingsProvider).skipForwardSeconds, 60);
  });

  testWidgets('scrubber steps back and forward by their own lengths',
      (tester) async {
    final seeks = <Duration>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SeekBar(
          position: ValueNotifier(const Duration(seconds: 100)),
          buffer: ValueNotifier(Duration.zero),
          duration: const Duration(minutes: 10),
          onSeek: seeks.add,
          step: const Duration(seconds: 45),
          backStep: const Duration(seconds: 5),
        ),
      ),
    ));
    Focus.of(tester.element(find.descendant(
            of: find.byType(SeekBar), matching: find.byType(Semantics))
        .first))
        .requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(seeks, [const Duration(seconds: 95), const Duration(seconds: 145)]);
  });

  testWidgets('skip icons show the length', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Row(children: [
        SkipIcon(seconds: 10, forward: false),
        SkipIcon(seconds: 45, forward: true),
      ]),
    ));
    expect(find.byIcon(Icons.replay_10_rounded), findsOneWidget);
    expect(find.text('45'), findsOneWidget);
  });

  test('Plex manage and playlist calls', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        calls.add('${o.method} ${o.path} $q');
        Object? data = const <String, dynamic>{};
        if (o.path == '/library/sections') {
          data = {
            'MediaContainer': {
              'Directory': [
                {'key': '1', 'agent': 'tv.plex.agents.movie', 'language': 'en-US'}
              ]
            }
          };
        } else if (o.path.endsWith('/matches')) {
          data = {
            'MediaContainer': {
              'SearchResult': [
                {'guid': 'plex://movie/abc', 'name': 'Heat', 'year': 1995,
                 'score': 98, 'thumb': 'https://img/heat.jpg'}
              ]
            }
          };
        } else if (o.path.endsWith('/posters')) {
          data = {
            'MediaContainer': {
              'Metadata': [
                {'ratingKey': 'https://img/p1.jpg', 'thumb': 'https://img/p1.jpg',
                 'selected': true, 'provider': 'tmdb'},
                {'ratingKey': 'upload://posters/x', 'thumb': '/library/metadata/42/file?url=x'},
              ]
            }
          };
        } else if (o.path.endsWith('/refresh') && o.method == 'PUT') {
          return h.reject(DioException(
              requestOptions: o,
              response: Response(requestOptions: o, statusCode: 403)));
        }
        h.resolve(Response(requestOptions: o, statusCode: 200, data: data));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'mach'),
        dio: dio);
    final movie = plex.parse({'ratingKey': '42', 'type': 'movie',
        'title': 'Heat', 'librarySectionID': 1});

    // This fake server doesn't allow deletion, so Delete isn't offered;
    // Delete playlist is for playlists only.
    expect(
        await plex.manageActions(movie),
        ManageAction.values.toSet()
          ..remove(ManageAction.delete)
          ..remove(ManageAction.deleteVersion)
          ..remove(ManageAction.removeFromPlaylist)
          ..remove(ManageAction.deletePlaylist));
    final matches = await plex.searchMatches(movie, title: 'Heat', year: 1995);
    expect(calls.last, contains('/library/metadata/42/matches'));
    expect(calls.last, contains('agent: tv.plex.agents.movie'));
    expect(calls.last, contains('language: en-US'));
    expect((matches.single.id, matches.single.score, matches.single.source),
        ('plex://movie/abc', 98, 'Plex'));
    await plex.applyMatch(movie, matches.single);
    expect(calls.last,
        'PUT /library/metadata/42/match {guid: plex://movie/abc, name: Heat, year: 1995}');

    final posters = await plex.artwork(movie, ArtworkKind.poster);
    expect(posters.map((p) => (p.id, p.selected)),
        [('https://img/p1.jpg', true), ('upload://posters/x', false)]);
    await plex.setArtwork(movie, ArtworkKind.poster, posters[1]);
    expect(calls.last, 'PUT /library/metadata/42/poster {url: upload://posters/x}');

    await expectLater(plex.refreshMetadata(movie),
        throwsA(isA<BackendException>().having((e) => e.message, 'message',
            contains('server owner'))));

    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Mine'});
    await plex.addToPlaylist(playlist, movie);
    expect(calls.last, 'PUT /playlists/9/items '
        '{uri: server://mach/com.plexapp.plugins.library/library/metadata/42}');
    await plex.createPlaylist('Friday', movie);
    expect(calls.last, startsWith('POST /playlists {type: video, title: Friday, smart: 0'));
  });

  testWidgets('music plays through the engine: mini player, Next, reconnect',
      (tester) async {
    final fake = FakeTrackPlayer();
    await _pump(tester, const Size(1440, 900), overrides: [
      trackPlayerFactoryProvider.overrideWithValue(() => fake),
    ]);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final lib = (await demo.libraries())
        .firstWhere((l) => l.kind == LibraryKind.music);
    final album = (await demo.recentlyAdded(lib)).first;
    final tracks = await demo.children(album);
    await container.read(musicProvider.notifier).playQueue(tracks, 0);
    await tester.pump();
    expect(find.text(tracks[0].title), findsWidgets);
    expect(fake.calls.take(2), [startsWith('open '), 'play']);

    await tester.tap(find.byTooltip('Next'));
    await tester.pump();
    expect(container.read(musicProvider).index, 1);
    expect(find.text(tracks[1].title), findsWidgets);

    // A stream that fails is reopened once (after reconnecting).
    final opens = fake.calls.where((c) => c.startsWith('open ')).length;
    fake.fail('connection lost');
    await tester.pump();
    expect(fake.calls.where((c) => c.startsWith('open ')).length, opens + 1);
    expect(container.read(musicProvider).index, 1);
    await container.read(musicProvider.notifier).stop();
    await tester.pump();
  });

  group('MarqueeAudioHandler', () {
    late RecordingDemo demo;
    late FakeTrackPlayer player;
    late MusicEngine engine;
    late CarLibrary car;
    late MarqueeAudioHandler handler;
    final notified = <String>[];
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

    setUp(() async {
      demo = RecordingDemo();
      player = FakeTrackPlayer();
      notified.clear();
      engine = MusicEngine(player: player, backendFor: (_) => demo);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      handler = MarqueeAudioHandler(engine, car,
          notifyChanged: (id) async => notified.add(id),
          keepFreshFor: Duration.zero);
    });
    tearDown(() async {
      await handler.dispose();
      await engine.dispose();
    });

    // The deprecated notifyChildrenChanged sent no options, androidx threw
    // ("options cannot be null"), and the failed first redraw ended the music
    // session's start-up in main() before the session watch and the refresh
    // hooks were set up (two drives with no "car sees" line).
    test('a redraw that fails is logged and never throws', () async {
      final log = CarLog();
      final failing = MarqueeAudioHandler(engine, car,
          log: log,
          notifyChanged: (id) async => throw PlatformException(
              code: 'options cannot be null in notifyChildrenChanged'));
      await failing.refreshRoot();
      await failing.refreshAll(clear: true);
      expect(log.entries.map((e) => e.message),
          contains(allOf(startsWith('redraw root failed'), contains('options cannot be null'))));
      await failing.dispose();
    });

    testWidgets('list changes reach Android with options', (tester) async {
      const channel = MethodChannel('com.ryanheise.audio_service.handler.methods');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await notifyCarListChanged('root');
      expect(calls.single.method, 'notifyChildrenChanged');
      expect(calls.single.arguments,
          {'parentMediaId': 'root', 'options': <String, dynamic>{}});
    });

    test('the car browses the tabs', () async {
      final root = await handler.getChildren('root');
      expect(root.map((m) => m.title), ['Recent', 'Playlists', 'Library', 'Tracks']);
      expect(root.every((m) => m.playable == false), isTrue);
    });

    test('a tapped track plays and the car sees it; pause shows Play',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks[2].id);
      await settle();
      expect(handler.mediaItem.value?.title, tracks[2].title);
      expect(handler.playbackState.value.playing, isTrue);
      expect(handler.playbackState.value.controls, contains(as_.MediaControl.pause));
      expect(handler.queue.value, hasLength(tracks.length));
      expect(handler.playbackState.value.queueIndex, 2);

      await handler.pause();
      await settle();
      expect(handler.playbackState.value.playing, isFalse);
      expect(handler.playbackState.value.controls, contains(as_.MediaControl.play));
      await handler.skipToNext();
      await settle();
      expect(handler.mediaItem.value?.title, tracks[3].title);
      // The notification can be closed: a Stop control (after the drive).
      expect(handler.playbackState.value.controls, contains(as_.MediaControl.stop));
    });

    test("a skipped track's message doesn't stay on the car while music plays",
        () async {
      demo.failNext = 2; // the first track fails twice and is skipped
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks.first.id);
      await settle();
      expect(engine.state.error, isNotNull); // the app still says why
      expect(handler.playbackState.value.playing, isTrue);
      expect(handler.playbackState.value.errorMessage, isNull);
    });

    test('voice: "play <album>" plays it; an empty query shuffles all',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      expect((await handler.search(album.title)).map((m) => m.title),
          contains(album.title));
      await handler.playFromSearch(album.title);
      await settle();
      expect(handler.playbackState.value.playing, isTrue);
      await handler.playFromSearch('');
      await settle();
      expect(engine.state.queue, isNotEmpty);
    });

    // Android Auto's now-playing screen showed no art: a private file:// link
    // is unreadable to the car. The playing song gets the car's own art link.
    test("the playing song's art is a link the car can open", () async {
      final both = MarqueeAudioHandler(engine, car,
          localArt: (remote) async => Uri.file('/cache/${remote.pathSegments.last}.jpg'),
          carArt: (remote, {required mode}) async =>
              Uri.tryParse('content://com.spindlecrank.marquee.art/${remote.pathSegments.last}.jpg'));
      final album = (await both.getChildren('tab:albums')).first;
      final tracks = songsOf(await both.getChildren(album.id));
      await both.playFromMediaId(tracks.first.id);
      await settle();
      expect(both.mediaItem.value?.id, tracks.first.id);
      expect(both.mediaItem.value?.artUri?.scheme, 'content');
      expect(both.mediaItem.value?.artUri?.host, 'com.spindlecrank.marquee.art');
      await both.dispose();
    });

    test("the playing song's art falls back to the private copy if the car's copy fails", () async {
      final both = MarqueeAudioHandler(engine, car,
          localArt: (remote) async => Uri.file('/cache/${remote.pathSegments.last}.jpg'),
          // Typed like the app's own (a Future<Never> breaks timeout's null fallback).
          carArt: (remote, {required mode}) =>
              Future<Uri?>.error(const FileSystemException('disk full')));
      final album = (await both.getChildren('tab:albums')).first;
      final tracks = songsOf(await both.getChildren(album.id));
      await both.playFromMediaId(tracks.first.id);
      await settle();
      expect(both.mediaItem.value?.artUri?.scheme, 'file');
      await both.dispose();
    });

    test('no server link (with its token) leaves the app; art is a local file',
        () async {
      final local = MarqueeAudioHandler(engine, car,
          localArt: (remote) async => Uri.file('/cache/${remote.pathSegments.last}.jpg'));
      final albums = await local.getChildren('tab:albums');
      expect(albums.every((m) => m.artUri == null), isTrue);
      final rows = await local.getChildren(albums.first.id);
      // No server link; the app's own icons (Shuffle) are no server link.
      expect(rows.every((m) => m.artUri == null || m.artUri!.scheme == 'android.resource'),
          isTrue);
      final tracks = songsOf(rows);
      expect(tracks.every((m) => m.artUri == null), isTrue);
      await local.playFromMediaId(tracks.first.id);
      await settle();
      expect(local.queue.value.every((m) => m.artUri == null), isTrue);
      expect(local.mediaItem.value?.artUri?.scheme, 'file');
      // A length the player finds out later reaches the car too.
      player.lasts(const Duration(minutes: 3, seconds: 7));
      await settle();
      expect(local.mediaItem.value?.duration, const Duration(minutes: 3, seconds: 7));
      await local.dispose();
    });

    test('car lists get art through the in-app provider, never a server link',
        () async {
      final modes = <CarArtMode>[];
      final withArt = MarqueeAudioHandler(engine, car,
          carArt: (remote, {required mode}) async {
            modes.add(mode);
            return mode == CarArtMode.wait
                ? Uri.parse('content://com.spindlecrank.marquee.art/${remote.pathSegments.last}.jpg')
                : null;
          });
      final albums = await withArt.getChildren('tab:albums');
      expect(albums.first.artUri?.scheme, 'content');
      expect(albums.every((m) => m.artUri == null || m.artUri!.scheme == 'content'), isTrue);
      // Only what's on screen is waited for.
      expect(modes.take(CarArt.waitFor).every((m) => m == CarArtMode.wait), isTrue);
      expect(modes.skip(CarArt.waitFor).every((m) => m != CarArtMode.wait), isTrue);
      expect((await withArt.search(albums.first.title)).first.artUri?.scheme, 'content');
      await withArt.dispose();
    });

    test('a long list only fetches art near the top', () {
      CarArtMode at(int row) => CarArt.modeFor(row);
      expect(at(0), CarArtMode.wait);
      expect(at(CarArt.waitFor - 1), CarArtMode.wait);
      expect(at(CarArt.waitFor), CarArtMode.background);
      expect(at(CarArt.prefetchTo - 1), CarArtMode.background);
      // Further down: only what was fetched before (no flood of downloads).
      expect(at(CarArt.prefetchTo), CarArtMode.cachedOnly);
      expect(at(499), CarArtMode.cachedOnly);
    });

    test('car art file names are stable and reveal nothing', () {
      const url = 'http://192.168.1.5:32400/photo/:/transcode?url=/x&X-Plex-Token=secret';
      final a = carArtName(url), b = carArtName(url);
      expect(a, b);
      expect(a, matches(RegExp(r'^[0-9a-f]{16}\.jpg$')));
      expect(carArtName('$url&w=1'), isNot(a));
    });

    test('slow artwork never holds up a car list', () async {
      final slow = MarqueeAudioHandler(engine, car,
          carArt: (remote, {required mode}) async {
            await Future<void>.delayed(const Duration(seconds: 5));
            return Uri.parse('content://x/y');
          },
          artDeadline: const Duration(milliseconds: 100));
      final watch = Stopwatch()..start();
      final albums = await slow.getChildren('tab:albums');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(albums, isNotEmpty);
      expect(albums.every((m) => m.artUri == null), isTrue);
      await slow.dispose();
    });

    test('the car shows loading while a track starts', () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      demo.gate = Completer<void>();
      final playing = handler.playFromMediaId(tracks.first.id);
      await settle();
      expect(handler.playbackState.value.processingState,
          as_.AudioProcessingState.buffering);
      demo.gate!.complete();
      demo.gate = null;
      await playing;
      await settle();
      expect(handler.playbackState.value.processingState,
          as_.AudioProcessingState.ready);
    });

    test('car lists are kept: reopening answers at once and refreshes quietly',
        () async {
      final counting = CountingDemo();
      final servers = <String, MediaBackend>{'demo': counting};
      final music = (await counting.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final kept = MarqueeAudioHandler(
          engine,
          CarLibrary(() => servers, (_) async => [music],
              timeout: const Duration(milliseconds: 100)),
          notifyChanged: (id) async => notified.add(id),
          keepFreshFor: Duration.zero);
      final first = await kept.getChildren('tab:albums');
      expect(first, isNotEmpty);
      // Now the server is slow to answer (a song is starting to stream).
      servers['demo'] = UnreachableDemo();
      final again = await kept
          .getChildren('tab:albums')
          .timeout(const Duration(milliseconds: 200));
      expect(again.map((m) => m.id), first.map((m) => m.id)); // from memory
      // The refresh tried meanwhile gives up (and changes nothing).
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // When the server answers the same again, nothing is redrawn.
      servers['demo'] = counting;
      final calls = counting.calls;
      await kept.getChildren('tab:albums');
      await settle();
      expect(counting.calls, greaterThan(calls)); // refreshed behind it
      expect(notified, isEmpty);
      await kept.dispose();
    });

    // A drive's log (2026-11-23): Artists → F took 12.4 s with two servers,
    // and a server that misses the 12 s limit used to leave its part out
    // without a word, the rest kept as if complete.
    test("a list missing a server that didn't answer is logged and read again",
        () async {
      final near = CountingDemo();
      final far = HangingDemo();
      final servers = <String, MediaBackend>{'demo': near, 'far': far};
      final music = (await near.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final log = CarLog();
      final h = MarqueeAudioHandler(
          engine,
          CarLibrary(() => servers, (_) async => [music],
              timeout: const Duration(milliseconds: 100)),
          notifyChanged: (id) async => notified.add(id),
          log: log,
          keepFreshFor: const Duration(hours: 1),
          partialFreshFor: Duration.zero);
      final partial = await h.getChildren('tab:albums');
      expect(partial, isNotEmpty); // the near server's albums
      expect(log.entries.map((e) => e.message),
          contains(allOf(startsWith('list tab:albums: far '), contains('no answer'))));
      // Next look: answered from memory, but read again (not trusted for an hour).
      far.hang = false;
      final calls = far.calls;
      await h.getChildren('tab:albums');
      await settle();
      expect(far.calls, greaterThan(calls));
      final complete = await h.getChildren('tab:albums');
      expect(complete.length, greaterThan(partial.length));
      // Complete now: trusted for keepFreshFor again.
      final after = far.calls;
      await h.getChildren('tab:albums');
      await settle();
      expect(far.calls, after);
      await h.dispose();
    });

    test("a partial list isn't read again before partialFreshFor", () async {
      final near = CountingDemo();
      final far = HangingDemo();
      final music = (await near.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final h = MarqueeAudioHandler(
          engine,
          CarLibrary(() => {'demo': near, 'far': far}, (_) async => [music],
              timeout: const Duration(milliseconds: 100)),
          keepFreshFor: const Duration(hours: 1),
          partialFreshFor: const Duration(hours: 1));
      await h.getChildren('tab:albums');
      final calls = far.calls;
      // A server that's down for good isn't asked on every look.
      await h.getChildren('tab:albums');
      await h.getChildren('tab:albums');
      await settle();
      expect(far.calls, calls);
      await h.dispose();
    });

    test("a genre page missing a server's songs is logged", () async {
      final near = demo;
      final far = HangingGenresDemo();
      final music = (await near.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final log = CarLog();
      final h = MarqueeAudioHandler(
          engine,
          CarLibrary(() => {'demo': near, 'far': far},
              (id) async => [Library(serverId: id, id: music.id, title: music.title, kind: music.kind)],
              timeout: const Duration(milliseconds: 100)),
          log: log);
      await h.getChildren('tracks:genres');
      far.hang = true;
      final indie = await h.getChildren('genre:Indie');
      expect(indie, isNotEmpty);
      expect(log.entries.map((e) => e.message),
          contains(startsWith('list genre:Indie: far ')));
      await h.dispose();
    });

    test("an empty list isn't kept (it may have been a dead spot)", () async {
      var down = true;
      final flaky = MarqueeAudioHandler(
          engine,
          CarLibrary(() => {'demo': demo},
              (_) async => down ? const <Library>[] : [
                    (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music)
                  ]),
          notifyChanged: (id) async => notified.add(id));
      expect(await flaky.getChildren('tab:albums'), isEmpty);
      down = false;
      expect(await flaky.getChildren('tab:albums'), isNotEmpty);
      await flaky.dispose();
    });

    test('a list that changed behind the car redraws it', () async {
      final album = (await handler.getChildren('tab:albums')).first;
      await handler.getChildren(album.id);
      // The server's album gained a track since.
      demo.extraTrackFor = album.id.split(':').last;
      await handler.getChildren(album.id);
      await settle();
      expect(notified, contains(album.id));
      expect((await handler.getChildren(album.id)).length,
          greaterThan(0));
    });

    test('changing the car library clears what was kept', () async {
      await handler.getChildren('tab:albums');
      await handler.refreshAll(clear: true);
      expect(handler.keptLists, 0);
    });

    test('the car can ask what the playing item is, and resume it', () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks[1].id);
      await settle();
      final now = handler.mediaItem.value!;
      expect((await handler.getMediaItem(now.id))?.title, now.title);
      expect((await handler.getMediaItem(tracks[2].id))?.title, tracks[2].title);
      // Android's "recent" root (resume card): the current track.
      final recent = await handler.getChildren('recent');
      expect(recent.single.title, now.title);
      expect(recent.single.playable, isTrue);
    });

    test('a tap shows the tapped item loading at once, before the lookup',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      // A voice/search hit: nothing about it was listed before.
      final fresh = MarqueeAudioHandler(engine, CarLibrary(() => {'demo': demo},
          (_) async => [(await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music)]),
          notifyChanged: (id) async => notified.add(id));
      final hit = (await fresh.search(album.title)).firstWhere((m) => m.title == album.title);
      demo.childrenGate = Completer<void>(); // the album lookup is slow
      final playing = fresh.playFromMediaId(hit.id);
      await settle();
      expect(fresh.mediaItem.value?.title, album.title);
      expect(fresh.playbackState.value.processingState, as_.AudioProcessingState.loading);
      demo.childrenGate!.complete();
      demo.childrenGate = null;
      await playing;
      await settle();
      expect(engine.state.queue, isNotEmpty);
      await fresh.dispose();
    });

    test('a track just browsed plays without looking its album up again',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      demo.childrenGate = Completer<void>(); // the server is slow now
      await handler.playFromMediaId(tracks[2].id).timeout(const Duration(milliseconds: 300));
      demo.childrenGate!.complete();
      demo.childrenGate = null;
      expect(engine.state.queue, hasLength(tracks.length));
      expect(engine.state.index, 2);
    });

    test("a tap that can't be played says so", () async {
      await handler.playFromMediaId('track:gone:x@album:y');
      expect(handler.playbackState.value.processingState, as_.AudioProcessingState.error);
      expect(handler.playbackState.value.errorMessage, isNotEmpty);
    });

    test('an error reaches the car only when nothing can play', () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      demo.failNext = 2; // first track skipped, the next plays
      await handler.playFromMediaId(tracks.first.id);
      await settle();
      await handler.pause();
      await settle();
      expect(handler.playbackState.value.errorMessage, isNull);
      expect(handler.playbackState.value.processingState,
          isNot(as_.AudioProcessingState.error));
      // The last track failing twice: nothing left to play.
      demo.failNext = 2;
      await handler.playFromMediaId(tracks.last.id);
      await settle();
      expect(handler.playbackState.value.processingState, as_.AudioProcessingState.error);
      expect(handler.playbackState.value.errorMessage, isNotNull);
    });

    test('no private file links go to the car (playing item, resume card)',
        () async {
      final local = MarqueeAudioHandler(engine, car,
          localArt: (remote) async => Uri.file('/private/art.jpg'));
      final album = (await local.getChildren('tab:albums')).first;
      final tracks = songsOf(await local.getChildren(album.id));
      await local.playFromMediaId(tracks.first.id);
      await settle();
      final id = local.mediaItem.value!.id;
      expect((await local.getMediaItem(id))?.artUri, isNull);
      expect((await local.getChildren('recent')).single.artUri, isNull);
      await local.dispose();
    });

    test('servers changing refresh even kept lists (redraw only on change)',
        () async {
      final counting = CountingDemo();
      final music = (await counting.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      // Kept for an hour, yet a change of servers must look again.
      final longKeep = MarqueeAudioHandler(engine,
          CarLibrary(() => {'demo': counting}, (_) async => [music]),
          notifyChanged: (id) async => notified.add(id),
          keepFreshFor: const Duration(hours: 1));
      await longKeep.getChildren('tab:recent');
      final calls = counting.calls;
      notified.clear();
      await longKeep.refreshAll();
      await settle();
      expect(counting.calls, greaterThan(calls)); // looked again
      expect(notified, isNot(contains('tab:recent'))); // same: not redrawn
      await longKeep.dispose();
    });

    test('a list loading while the memory is cleared is not kept', () async {
      demo.childrenGate = Completer<void>();
      final album = 'album:demo:${(await demo.recentlyAdded((await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music))).first.id}';
      final loading = handler.getChildren(album);
      await settle();
      await handler.refreshAll(clear: true);
      demo.childrenGate!.complete();
      demo.childrenGate = null;
      await loading;
      expect(handler.keptLists, 0);
    });

    test('a list request never fails back to the car ("could not browse")',
        () async {
      final broken = MarqueeAudioHandler(engine, BrokenCarLibrary());
      expect(await broken.getChildren('tab:albums'), isEmpty);
      expect(await broken.search('x'), isEmpty);
      await broken.dispose();
    });

    test('a slow first load answers in time, then fills the list in',
        () async {
      demo.childrenGate = Completer<void>();
      final album = 'album:demo:${(await demo.recentlyAdded((await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music))).first.id}';
      final quick = MarqueeAudioHandler(engine, car,
          notifyChanged: (id) async => notified.add(id),
          answerWithin: const Duration(milliseconds: 100));
      expect(await quick.getChildren(album), isEmpty); // in time, for now
      demo.childrenGate!.complete();
      demo.childrenGate = null;
      await settle();
      expect(notified, contains(album)); // the car reloads it
      expect(await quick.getChildren(album), isNotEmpty);
      await quick.dispose();
    });

    test('changing the car library redraws every list the car may show',
        () async {
      final first = (await handler.getChildren('tab:albums')).first.title;
      final folder = 'az:albums:${first[0].toUpperCase()}';
      expect(await handler.getChildren(folder), isNotEmpty);
      notified.clear();
      await handler.refreshAll(clear: true);
      expect(notified, contains(folder));
    });

    // Android Auto's queue screen jumps back to the playing song on every
    // new play state: one each second (each position tick) made the queue
    // impossible to scroll (user, 2026-11-21).
    test('position ticks alone send no new play state; real changes do', () async {
      var now = DateTime(2026, 11, 21, 12);
      final timed = MarqueeAudioHandler(engine, car, clock: () => now);
      final album = (await timed.getChildren('tab:albums')).first;
      await timed.playFromMediaId(album.id);
      await settle();
      expect(timed.playbackState.value.playing, isTrue);
      final sent = <as_.PlaybackState>[];
      final sub = timed.playbackState.skip(1).listen(sent.add);
      for (var s = 1; s <= 20; s++) {
        now = now.add(const Duration(seconds: 1));
        player.at(Duration(seconds: s));
        await settle(); // the engine's states arrive asynchronously
      }
      expect(sent, isEmpty, reason: 'the system moves the position on by itself');
      // A seek is a real change.
      now = now.add(const Duration(seconds: 1));
      player.at(const Duration(minutes: 2));
      await settle();
      expect(sent, hasLength(1));
      expect(sent.last.updatePosition, const Duration(minutes: 2));
      // So is a pause; while paused, ticks change nothing either.
      await timed.pause();
      await settle();
      expect(sent.last.playing, isFalse);
      final paused = sent.length;
      now = now.add(const Duration(seconds: 1));
      player.at(const Duration(minutes: 2));
      await settle();
      expect(sent, hasLength(paused));
      await sub.cancel();
      await timed.dispose();
    });

    test("the car's Shuffle button shuffles what's queued; the song plays on", () async {
      final t = await handler.getChildren('az:tracks:T');
      expect(t.length, greaterThan(3));
      await handler.playFromMediaId(t[2].id);
      await settle();
      expect(handler.playbackState.value.controls.map((c) => c.label), contains('Shuffle'));
      final opens = player.calls.where((c) => c.startsWith('open ')).length;
      final before = handler.queue.value.map((m) => m.id).toSet();
      await handler.customAction('shuffle');
      await settle();
      // Same song, still playing, not opened again; it leads the new order.
      expect(handler.mediaItem.value?.id, t[2].id);
      expect(handler.playbackState.value.playing, isTrue);
      expect(handler.playbackState.value.queueIndex, 0);
      expect(player.calls.where((c) => c.startsWith('open ')).length, opens);
      final after = handler.queue.value.map((m) => m.id).toList();
      expect(after.first, t[2].id);
      expect(after.toSet(), before); // the same songs, ids as the car knows them
      // Next plays the new second song.
      final second = engine.state.queue[1].id;
      await handler.skipToNext();
      await settle();
      expect(engine.state.current?.id, second);
    });

    test('Shuffle after Next keeps each song under its own id', () async {
      final t = await handler.getChildren('az:tracks:T');
      await handler.playFromMediaId(t[2].id);
      await settle();
      await handler.skipToNext();
      await settle();
      expect(handler.mediaItem.value?.id, t[3].id);
      await handler.customAction('shuffle');
      await settle();
      // The song playing (t[3]) keeps its id; the tapped one (t[2]) its own.
      expect(handler.mediaItem.value?.id, t[3].id);
      final ids = handler.queue.value.map((m) => m.id).toList();
      expect(ids.toSet(), hasLength(ids.length), reason: 'ids must be unique');
      expect(ids.toSet(), {for (final r in t) r.id});
      // Tapping the first song again (within 10 s) plays it: it isn't playing.
      await handler.playFromMediaId(t[2].id);
      await settle();
      expect(handler.mediaItem.value?.id, t[2].id);
    });

    test('no Shuffle button for a single song', () async {
      final t = await handler.getChildren('az:tracks:T');
      // A song's id without a list (e.g. from voice) plays just that song.
      await handler.playFromMediaId(t.first.id.split('@').first);
      await settle();
      expect(engine.state.queue, hasLength(1));
      expect(handler.playbackState.value.controls.map((c) => c.label), isNot(contains('Shuffle')));
    });

    test('the playing item has the id the car tapped (else "Could not load")',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks[2].id);
      await settle();
      expect(handler.mediaItem.value?.id, tracks[2].id);
      // The next ones match their rows in the same list.
      await handler.skipToNext();
      await settle();
      expect(handler.mediaItem.value?.id, tracks[3].id);
      expect(handler.queue.value.map((m) => m.id), tracks.map((m) => m.id));
      // Something played as a whole (an album from search): its id first.
      await handler.playFromMediaId(album.id.replaceFirst(RegExp('^album'), 'album'));
      await settle();
      expect(handler.mediaItem.value?.id, album.id);
    });

    test('prepare gets the tapped song ready; play starts it, once', () async {
      final log = CarLog();
      final logged = MarqueeAudioHandler(engine, car, log: log);
      final album = (await logged.getChildren('tab:albums')).first;
      final tracks = songsOf(await logged.getChildren(album.id));
      await logged.prepareFromMediaId(tracks[1].id);
      await settle();
      // Ready, shown, but not playing: prepare never starts music by itself.
      expect(logged.mediaItem.value?.id, tracks[1].id);
      expect(player.calls, isNot(contains('play')));
      expect(demo.resolved, isEmpty);
      await logged.play();
      await settle();
      expect(engine.state.current?.title, tracks[1].title);
      expect(logged.mediaItem.value?.id, tracks[1].id);
      // The same tap's play right after prepare doesn't start it again.
      await logged.playFromMediaId(tracks[1].id);
      await settle();
      expect(demo.resolved.where((id) => id.endsWith('-2')), hasLength(1));
      expect(demo.reports.where((r) => r.endsWith(' started')), hasLength(1));
      expect(log.toText(), contains('prepare ${tracks[1].id}'));
      await logged.prepare(); // on connect, nothing named: no surprise playback
      await logged.playFromUri(Uri.parse('content://x/y'));
      expect(log.toText(), contains('prepare (nothing named)'));
      expect(log.toText(), contains('play from a link: not supported'));
      await logged.dispose();
    });

    test('a tap while a song plays keeps showing the tapped one while it loads',
        () async {
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks[0].id);
      await settle();
      // Another album, slow to look up, while track 0 plays on.
      final other = (await handler.getChildren('tab:albums'))[1];
      final others = await handler.getChildren(other.id);
      demo.childrenGate = Completer<void>();
      handler.forgetTracksForTest();
      final tapping = handler.playFromMediaId(others[0].id);
      await settle();
      player.at(const Duration(seconds: 5)); // the old song moves on
      player.at(const Duration(seconds: 7));
      await settle();
      expect(handler.mediaItem.value?.id, others[0].id);
      expect(handler.playbackState.value.processingState, as_.AudioProcessingState.loading);
      demo.childrenGate!.complete();
      demo.childrenGate = null;
      await tapping;
      await settle();
      expect(handler.mediaItem.value?.id, others[0].id);
    });

    test("remembered lists from another library or profile aren't used",
        () async {
      String? saved;
      var key = 'demo/music|demo|u1';
      final first = MarqueeAudioHandler(engine, car,
          remember: (json) async => saved = json,
          rememberKey: () => key,
          rememberAfter: const Duration(milliseconds: 10));
      final big = await first.getChildren('tab:albums');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await first.dispose();
      final restored = MarqueeAudioHandler(engine, car, rememberKey: () => key)
        ..restore(saved);
      expect(restored.keptLists, greaterThan(0));
      key = 'demo/other|demo|u1';
      final other = MarqueeAudioHandler(engine, car, rememberKey: () => key)
        ..restore(saved);
      expect(other.keptLists, 0);
      expect(big, isNotEmpty);
    });

    const browsableHint = 'android.media.browse.CONTENT_STYLE_BROWSABLE_HINT';
    const playableHint = 'android.media.browse.CONTENT_STYLE_PLAYABLE_HINT';
    const groupHint = 'android.media.browse.CONTENT_STYLE_GROUP_TITLE_HINT';
    const icon = 'android.resource://com.spindlecrank.marquee/drawable/';

    test('the car is told content styles are supported', () {
      expect(MarqueeAudioHandler.rootExtras, {
        'android.media.browse.SEARCH_SUPPORTED': true,
        'android.media.browse.CONTENT_STYLE_SUPPORTED': true,
        browsableHint: 1,
        playableHint: 1,
      });
    });

    test('car rows carry their styles and icons', () async {
      final root = {for (final m in await handler.getChildren('root')) m.id: m};
      expect(root['tab:recent']!.extras, {playableHint: 2});
      expect('${root['tab:recent']!.artUri}', '${icon}car_recent');
      expect(root['tab:playlists']!.extras, {browsableHint: 2});
      expect(root['tab:library']!.extras, {browsableHint: 3});
      expect('${root['tab:tracks']!.artUri}', '${icon}car_tracks');
      final library = await handler.getChildren('tab:library');
      expect('${library.first.artUri}', '${icon}car_artists');
      expect('${library[1].artUri}', '${icon}car_albums');
      expect('${library[2].artUri}', '${icon}car_tracks');
      expect(library[2].extras, {browsableHint: 1});
      // Artists/Albums hold letters: plain rows; a letter of artists: tiles.
      expect(library.first.extras, {browsableHint: 1});
      final letters = await handler.getChildren('lib:artists');
      expect(letters.first.extras, {browsableHint: 2});
      final tracks = {for (final m in await handler.getChildren('tab:tracks')) m.id: m};
      expect('${tracks['tracks:recent']!.artUri}', '${icon}car_recently_added');
      expect('${tracks['tracks:top']!.artUri}', '${icon}car_most_played');
      expect('${tracks['tracks:genres']!.artUri}', '${icon}car_genres');
      expect(tracks['az:tracks:A']!.artUri, isNull);
      final recent = await handler.getChildren('tab:recent');
      expect('${recent.first.artUri}', '${icon}car_shuffle'); // Shuffle all
    });

    test("a genre's songs: art, artist headings, album subtitles, list rows", () async {
      final withArt = MarqueeAudioHandler(engine, car,
          // Uri? like the app's own: a Future<Uri> breaks timeout's null fallback.
          carArt: (remote, {required mode}) async =>
              Uri.tryParse('content://art/${remote.hashCode}'));
      final genres = await withArt.getChildren('tracks:genres');
      expect('${genres.first.artUri}', '${icon}car_genres');
      expect(genres.first.extras, {browsableHint: 1, playableHint: 1});
      final indie = await withArt.getChildren('genre:Indie');
      expect(indie.first.id, 'shufflegenre:Indie');
      expect('${indie.first.artUri}', '${icon}car_shuffle');
      expect(indie.first.extras?[groupHint], isNull);
      final songs = indie.skip(1).toList();
      expect(songs, hasLength(24));
      for (final m in songs) {
        expect(m.artUri?.scheme, 'content');
        expect(m.playable, isTrue);
      }
      expect(songs.first.extras?[groupHint], 'Hollow Pine');
      expect(songs.first.displaySubtitle, 'Rooms'); // the album, under the title
      expect(songs.first.artist, 'Hollow Pine'); // what now playing shows
      await withArt.dispose();
    });

    test('a tapped Shuffle row never shows its icon as now-playing art', () async {
      // audio_service would try to download android.resource:// art (an
      // error and a stack trace in the log on every Shuffle tap).
      final arts = <Uri?>[];
      final sub = handler.mediaItem.listen((m) => arts.add(m?.artUri));
      final indie = await handler.getChildren('genre:Indie');
      expect('${indie.first.artUri}', '${icon}car_shuffle');
      await handler.playFromMediaId(indie.first.id);
      await settle();
      expect(arts.where((a) => a?.scheme == 'android.resource'), isEmpty);
      expect((await handler.getMediaItem(indie.first.id))?.artUri, isNull);
      await sub.cancel();
    });

    // A drive's log (2026-11-23): tapping "Blind" by The Qemists on a genre
    // page briefly showed "by Decades of Destruction", its album (the row's
    // second line), until the song itself was published.
    test("a genre song row shows its album but is published with its artist",
        () async {
      final shown = <as_.MediaItem?>[];
      final indie = await handler.getChildren('genre:Indie');
      final row = indie.firstWhere((m) => m.id.startsWith('track:'));
      final album = row.displaySubtitle;
      expect(album, isNotNull); // the album, on the row's second line
      expect(row.displayTitle, row.title); // without it Android ignores the line
      expect(row.artist, isNot(album));
      expect(row.artist, row.extras?[MarqueeAudioHandler.groupHint]); // the heading's artist
      final sub = handler.mediaItem.listen(shown.add);
      await handler.playFromMediaId(row.id);
      await settle();
      await sub.cancel();
      final published = shown.whereType<as_.MediaItem>().toList();
      expect(published, isNotEmpty);
      expect(published.map((m) => m.artist), everyElement(row.artist));
      expect(published.map((m) => m.displaySubtitle), everyElement(isNull));
      expect(published.map((m) => m.displayTitle), everyElement(isNull));
      expect((await handler.getMediaItem(row.id))?.displaySubtitle, isNull);
    });

    test("an '@' in a genre name isn't read as the list a song came from", () async {
      final at = MarqueeAudioHandler(engine,
          CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': 'Hip@Hop'})},
              (_) async => [(await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music)]));
      await at.getChildren('genre:Hip@Hop');
      await at.playFromMediaId('shufflegenre:Hip@Hop');
      await settle();
      expect(at.mediaItem.value?.id, 'shufflegenre:Hip@Hop');
      final rest = at.queue.value.skip(1).map((m) => m.id).toList();
      expect(rest, isNotEmpty);
      expect(rest.every((id) => RegExp(r'^track:[^@]+$').hasMatch(id)), isTrue, reason: '$rest');
      // A song of the genre's page: the rest of its queue keeps the whole list id.
      final song = (await at.getChildren('genre:Hip@Hop'))[3];
      await at.playFromMediaId(song.id);
      await settle();
      expect(at.mediaItem.value?.id, song.id);
      expect(at.queue.value.last.id, endsWith('@genre:Hip@Hop'));
      await at.dispose();
    });

    test("a big genre's Songs letters show songs as plain rows", () async {
      final big = MarqueeAudioHandler(engine,
          CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': 'Indie'}, count: 501)},
              (_) async => [(await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music)]));
      final rows = await big.getChildren('genre:Indie');
      expect(rows.last.id, 'genresongs:Indie');
      expect(rows.last.extras, {browsableHint: 1});
      final letters = await big.getChildren('genresongs:Indie');
      expect(letters.first.extras, {playableHint: 1});
      await big.dispose();
    });

    test('remembered lists keep styles, icons and headings', () async {
      final rows = [
        as_.MediaItem(id: 'tab:recent', title: 'Recent', playable: false,
            artUri: Uri.parse('${icon}car_recent'), extras: const {playableHint: 2}),
        as_.MediaItem(id: 'album:s:1', title: 'A', playable: false,
            artUri: Uri.parse('content://art/1'), extras: const {groupHint: 'Albums'}),
        as_.MediaItem(id: 'track:s:2', title: 'B', playable: true,
            artUri: Uri.parse('file:///private/x.jpg')),
        as_.MediaItem(id: 'track:s:3@genre:Rock', title: 'C', playable: true,
            artist: 'The Qemists', displaySubtitle: 'Decades of Destruction'),
      ];
      final json = MarqueeAudioHandler.rememberJsonForTest({'x': rows}, 'k');
      final back = MarqueeAudioHandler(engine, car, rememberKey: () => 'k')..restore(json);
      final again = await back.getChildren('x');
      expect('${again[0].artUri}', '${icon}car_recent');
      expect(again[0].extras, {playableHint: 2});
      expect('${again[1].artUri}', 'content://art/1');
      expect(again[1].extras, {groupHint: 'Albums'});
      expect(again[2].artUri, isNull); // private files never leave the app
      expect(again[2].extras, isNull);
      expect(again[3].artist, 'The Qemists'); // a genre song: artist and album
      expect(again[3].displaySubtitle, 'Decades of Destruction');
      expect(again[3].displayTitle, 'C');
      expect(again[2].displayTitle, isNull);
      expect(again[2].displaySubtitle, isNull);
      await back.dispose();
    });

    test('a restored list without styles is redrawn once fresh', () async {
      // Saved by the last build: artists of A with no styles.
      final old = (await handler.getChildren('az:artists:A'))
          .map((m) => as_.MediaItem(id: m.id, title: m.title, artist: m.artist,
              playable: m.playable))
          .toList();
      expect(old, isNotEmpty);
      final json = MarqueeAudioHandler.rememberJsonForTest({'az:artists:A': old}, 'k');
      final calls = <String>[];
      final back = MarqueeAudioHandler(engine, car, rememberKey: () => 'k',
          notifyChanged: (id) async => calls.add(id), keepFreshFor: Duration.zero)
        ..restore(json);
      await back.getChildren('az:artists:A');
      await settle();
      await settle();
      expect(calls, contains('az:artists:A'));
      await back.dispose();
    });

    test('a long list is remembered in part (the saved lists stay small)', () {
      final rows = [
        for (var i = 0; i < 300; i++) as_.MediaItem(id: 'track:s:$i', title: 'Song $i', playable: true),
      ];
      final json = MarqueeAudioHandler.rememberJsonForTest({'az:tracks:B': rows}, 'k');
      final back = jsonDecode(json) as Map<String, dynamic>;
      expect(((back['lists'] as Map)['az:tracks:B'] as List), hasLength(100));
    });

    test('car lists are remembered across restarts (answered at once)',
        () async {
      String? saved;
      final first = MarqueeAudioHandler(engine, car,
          remember: (json) async => saved = json,
          rememberAfter: const Duration(milliseconds: 10));
      final albums = await first.getChildren('tab:albums');
      await first.getChildren('root');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(saved, isNotNull);
      await first.dispose();
      // Next start: the server isn't reachable yet, the lists are there.
      final servers = <String, MediaBackend>{'demo': UnreachableDemo()};
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final next = MarqueeAudioHandler(engine,
          CarLibrary(() => servers, (_) async => [music],
              timeout: const Duration(milliseconds: 200)))
        ..restore(saved);
      final again = await next
          .getChildren('tab:albums')
          .timeout(const Duration(milliseconds: 100));
      expect(again.map((m) => m.id), albums.map((m) => m.id));
      expect(again.first.title, albums.first.title);
      await next.dispose();
    });

    test('refreshRoot tells the car the menu changed', () async {
      await handler.refreshRoot();
      expect(notified, ['root']);
    });

    test('refreshAll reloads the root and every tab (servers changed)',
        () async {
      await handler.refreshAll();
      expect(notified, ['root', 'tab:recent', 'tab:playlists', 'tab:library', 'tab:tracks']);
    });
  });

  test("a failed library list isn't kept: the next look asks the server again",
      () async {
    final flaky = LibrariesFailOnceDemo();
    final container = ProviderContainer(overrides: [
      storageProvider.overrideWithValue(await _storage()),
      deviceIsTvProvider.overrideWithValue(false),
      backendsProvider.overrideWithValue({'demo': flaky}),
    ], retry: (_, _) => null);
    addTearDown(container.dispose);
    await expectLater(freshLibraries(container, 'demo'), throwsA(isA<DioException>()));
    final libs = await freshLibraries(container, 'demo');
    expect(libs, isNotEmpty);
    expect(flaky.calls, 2);
  });

  group('CarLog', () {
    test('keeps the newest entries and saves them (after a short pause)',
        () async {
      String? saved;
      final log = CarLog(max: 3, save: (json) async => saved = json,
          saveAfter: const Duration(milliseconds: 20));
      for (var i = 0; i < 5; i++) {
        log.add('event $i');
      }
      expect(log.entries.map((e) => e.message), ['event 2', 'event 3', 'event 4']);
      expect(saved, isNull); // not on every event
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(saved, isNotNull);
      final again = CarLog()..load(saved);
      expect(again.entries.map((e) => e.message), ['event 2', 'event 3', 'event 4']);
      log.clear();
      expect(log.entries, isEmpty);
    });

    test('never keeps tokens or server addresses', () {
      final log = CarLog();
      log.add('failed: http://192.168.1.5:32400/library?X-Plex-Token=abc123&x=1');
      log.add('jf: https://jf.example.com/Items?api_key=zzz');
      log.add('MediaBrowser Token="secret", Client');
      final text = log.toText();
      expect(text, isNot(contains('abc123')));
      expect(text, isNot(contains('192.168.1.5')));
      expect(text, isNot(contains('jf.example.com')));
      expect(text, isNot(contains('zzz')));
      expect(text, isNot(contains('secret')));
      expect(text, contains('failed:'));
    });

    test('what Copy sends: newest first, the last 200', () {
      final log = CarLog();
      for (var i = 0; i < 250; i++) {
        log.add('event $i');
      }
      final lines = log.toShareText().split('\n');
      expect(lines, hasLength(200));
      expect(lines.first, endsWith('event 249'));
      expect(lines.last, endsWith('event 50'));
    });

    testWidgets('the session watch starts and logs what the car sees',
        (tester) async {
      const channel = MethodChannel('app.marquee.marquee/car_watch');
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final log = CarLog();
      await watchCarSession(log);
      expect(calls, ['start']);
      // The native side reports a change.
      await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
              const MethodCall('log', 'state playing for=track:s:1 queue#0=track:s:1')),
          (_) {});
      expect(log.entries.map((e) => e.message), [
        'session watch: starting',
        'car sees state playing for=track:s:1 queue#0=track:s:1',
      ]);
    });

    // audio_service catches every native failure (play state, song info,
    // queue) and only puts it on AudioService.asyncError: unheard, a failed
    // session start left no trace in the car log.
    testWidgets("the music session's own errors reach the car log", (tester) async {
      const channel = MethodChannel('app.marquee.marquee/car_watch');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final errors = StreamController<Object>();
      addTearDown(errors.close);
      final log = CarLog();
      await watchCarSession(log, errors: errors.stream);
      errors.add(PlatformException(
          code: 'android.app.ForegroundServiceStartNotAllowedException: '
              'startForegroundService() not allowed'));
      await tester.pump();
      expect(log.entries.last.message,
          allOf(startsWith('session error: '), contains('ForegroundServiceStartNotAllowed')));
    });

    testWidgets('no session watch (TV, desktop) is fine and logged', (tester) async {
      const channel = MethodChannel('app.marquee.marquee/car_watch');
      final messenger = tester.binding.defaultBinaryMessenger;
      // What a build without the native side answers.
      messenger.setMockMethodCallHandler(
          channel, (call) async => throw MissingPluginException());
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final log = CarLog();
      await watchCarSession(log);
      // Says so, rather than going quiet.
      expect(log.entries.map((e) => e.message),
          ['session watch: starting', contains('session watch unavailable')]);
    });

    // "Hey Google, play … on Marquee" on the phone opens MainActivity with a
    // MEDIA_PLAY_FROM_SEARCH intent; the native side keeps the words until
    // Dart asks ('take') and pushes later ones ('play').
    testWidgets('a voice search from the Assistant reaches the music handler',
        (tester) async {
      const channel = MethodChannel('app.marquee.marquee/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'take') return 'blue hour';
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final heard = <String>[];
      await listenForVoiceSearch((q) async => heard.add(q));
      expect(heard, ['blue hour']);
      // A second request while the app is open.
      await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(const MethodCall('play', 'night ferry')),
          (_) {});
      expect(heard, ['blue hour', 'night ferry']);
    });

    testWidgets('no pending voice search, or no native side, plays nothing',
        (tester) async {
      const channel = MethodChannel('app.marquee.marquee/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      final heard = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      await listenForVoiceSearch((q) async => heard.add(q));
      messenger.setMockMethodCallHandler(
          channel, (call) async => throw MissingPluginException());
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await listenForVoiceSearch((q) async => heard.add(q));
      expect(heard, isEmpty);
    });

    // An engine started by the service (car or system binding after a stop)
    // isn't attached until MainActivity opens: 'take' fails then, and Dart
    // must still play what the native side pushes later.
    testWidgets('voice search still plays after the first ask went unanswered',
        (tester) async {
      const channel = MethodChannel('app.marquee.marquee/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          channel, (call) async => throw MissingPluginException());
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final heard = <String>[];
      await listenForVoiceSearch((q) async {
        heard.add(q);
        if (q == 'boom') throw StateError('search failed');
      });
      ByteData? reply;
      Future<void> push(String q) => messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(MethodCall('play', q)),
          (r) => reply = r);
      await push('copper sky');
      expect(heard, ['copper sky']);
      // Answered, so the native side knows Dart is listening.
      expect(const StandardMethodCodec().decodeEnvelope(reply!), isNull);
      // A failing search is the handler's to log; it never escapes.
      await push('boom');
      expect(heard, ['copper sky', 'boom']);
    });

    test('connection errors keep no host, address or cookie', () {
      final log = CarLog();
      log.add("failed: DioException [connection error]: Failed host lookup: "
          "'192-168-1-5.0123456789abcdef.plex.direct'\nError: SocketException: "
          "Failed host lookup: '192-168-1-5.0123456789abcdef.plex.direct'");
      log.add('SocketException: Connection refused (OS Error: x), address = 203.0.113.9, port = 32400');
      log.add('tried 192.168.1.5:32400 and [2001:db8::1]:32400 and fe80::1ff:fe23:4567:890a');
      log.add('Authorization: Bearer abc.def.ghi; Cookie: connect.sid=s%3Aqqq');
      log.add('SocketException: Connection timed out, host: music.example.org, port: 32400');
      final text = log.toText();
      for (final secret in ['plex.direct', '192-168-1-5', '0123456789abcdef', '203.0.113.9',
          '192.168.1.5', '2001:db8', 'fe80', 'abc.def.ghi', 's%3Aqqq', 'music.example.org']) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      // One line per entry, even for an error spanning several.
      expect(log.entries.every((e) => !e.message.contains('\n')), isTrue);
      expect(text.split('\n'), hasLength(5));
    });

    test('a steady stream of events still saves now and then', () async {
      var saves = 0;
      final log = CarLog(save: (_) async => saves++,
          saveAfter: const Duration(milliseconds: 40),
          saveAtLeastEvery: const Duration(milliseconds: 100));
      for (var i = 0; i < 12; i++) {
        log.add('event $i');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(saves, greaterThan(0)); // not put off forever
      log.dispose(); // flushes what's left
      log.add('after'); // ignored
      expect(log.entries.last.message, 'event 11');
    });

    test('a failing save never breaks anything', () async {
      final log = CarLog(save: (_) async => throw StateError('disk full'),
          saveAfter: const Duration(milliseconds: 5));
      log.add('x');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(log.entries, hasLength(1));
    });

    test("the car's requests and Marquee's answers are logged", () async {
      final log = CarLog();
      final demo = RecordingDemo();
      final player = FakeTrackPlayer();
      final engine = MusicEngine(player: player, backendFor: (_) => demo);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final handler = MarqueeAudioHandler(engine,
          CarLibrary(() => {'demo': demo}, (_) async => [music]), log: log);
      final album = (await handler.getChildren('tab:albums')).first;
      final tracks = songsOf(await handler.getChildren(album.id));
      await handler.playFromMediaId(tracks[1].id);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await handler.pause();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final text = log.toText();
      expect(text, contains('list tab:albums'));
      expect(text, contains('tap ${tracks[1].id}'));
      expect(text, contains('control pause'));
      expect(text, contains('state ready playing'));
      expect(text, contains(tracks[1].id)); // the item it reported
      await handler.dispose();
      await engine.dispose();
    });
  });

  test("the player's start-up cache fill doesn't flicker the track to buffering; a later stall does",
      () async {
    final demo = DemoBackend(demoServer);
    final player = FakeTrackPlayer();
    var clock = DateTime(2027);
    final engine = MusicEngine(
        player: player, backendFor: (_) => demo, now: () => clock);
    final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
    final tracks = await demo.randomTracks(music, limit: 3);
    final seen = <String>[];
    engine.states.listen((s) => seen.add(s.loading ? 'buffering' : 'ready'));
    await engine.playQueue(tracks, 0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    seen.clear();
    // libmpv fills its cache right after the open: nothing to show.
    clock = clock.add(const Duration(milliseconds: 60));
    player.buffer(true);
    player.buffer(false);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(seen, isEmpty);
    expect(player.calls.where((c) => c.startsWith('open')).length, 1);
    // A stall in the middle of the track still shows, and clears.
    clock = clock.add(const Duration(seconds: 30));
    player.buffer(true);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(engine.state.loading, isTrue);
    player.buffer(false);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(engine.state.loading, isFalse);
    expect(seen, ['buffering', 'ready']);
    await engine.dispose();
  });

  test('a tap that finds nothing to play logs why', () async {
    final log = CarLog();
    final demo = AlbumFailsDemo();
    final engine = MusicEngine(player: FakeTrackPlayer(), backendFor: (_) => demo);
    final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
    final handler = MarqueeAudioHandler(engine,
        CarLibrary(() => {'demo': demo}, (_) async => [music]), log: log);
    final album = (await handler.getChildren('tab:albums')).first;
    await handler.playFromMediaId(album.id);
    final line = log.entries.map((e) => e.message).firstWhere((m) => m.contains('nothing to play'));
    expect(line, contains('album gone'));
    // The same through "prepare" (some cars prepare, then play).
    await handler.prepareFromMediaId(album.id);
    expect(log.entries.map((e) => e.message),
        contains('prepare ${album.id} → nothing to play: Bad state: album gone'));
    // A server that's gone has its own reason.
    await handler.playFromMediaId('album:nowhere:1');
    expect(log.entries.last.message, isNot(contains('album gone')));
    expect(log.entries.map((e) => e.message).where((m) => m.contains('nothing to play')).last,
        endsWith('that server is no longer signed in'));
    await handler.dispose();
    await engine.dispose();
  });

  testWidgets('Settings: the car log lists entries and copies them',
      (tester) async {
    final log = CarLog()..add('tap track:demo:a1-1@album:a1');
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await _pump(tester, const Size(390, 844),
        overrides: [carLogProvider.overrideWithValue(log)]);
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Car log'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.text('1 entry'), findsOneWidget);
    await tester.tap(find.text('Car log'));
    await tester.pumpAndSettle();
    expect(find.textContaining('tap track:demo:a1-1@album:a1'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Copy'));
    await tester.pumpAndSettle();
    expect(copied, contains('tap track:demo:a1-1@album:a1'));
    await tester.tap(find.widgetWithText(TextButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(log.entries, isEmpty);
  });

  group('CarLibrary', () {
    late DemoBackend demo;
    late Library music;
    var hidden = false;
    CarLibrary make({bool offlineToo = false}) => CarLibrary(
          () => {'demo': demo, if (offlineToo) 'down': OfflineDemo()},
          (id) async => [
            if (!hidden) Library(serverId: id, id: music.id, title: 'Music',
                kind: LibraryKind.music),
          ],
        );

    setUp(() async {
      hidden = false;
      demo = DemoBackend(demoServer);
      music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
    });

    test('root holds the four tabs; Recent starts with Shuffle all', () async {
      final car = make();
      final root = await car.children('root');
      expect(root.map((n) => n.title), ['Recent', 'Playlists', 'Library', 'Tracks']);
      expect(root.every((n) => n.browsable && !n.playable), isTrue);
      final recent = await car.children(root.first.id);
      expect(recent.first.title, 'Shuffle all');
      expect(recent.first.playable, isTrue);
      expect(recent.skip(1), isNotEmpty);
      // One tap plays a recent album.
      expect(recent.skip(1).every((n) => n.playable), isTrue);
      final (queue, _) = (await car.resolve(recent[1].id))!;
      expect(queue, isNotEmpty);
    });

    test('Albums → album → tracks; a track plays its album from there',
        () async {
      final car = make();
      final albums = await car.children('tab:albums');
      final names = albums.map((n) => n.title).toList();
      expect(names, [...names]..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())));
      final album = albums.first;
      expect(album.browsable, isTrue);
      final tracks = songNodes(await car.children(album.id));
      expect(tracks.length, greaterThan(1));
      expect(tracks.every((t) => t.playable), isTrue);
      final (queue, start) = (await car.resolve(tracks[1].id))!;
      expect(queue.map((t) => t.title), tracks.map((t) => t.title));
      expect(start, 1);
    });

    test('Artists → artist → albums', () async {
      final car = make();
      final artists = await car.children('tab:artists');
      expect(artists, isNotEmpty);
      final rows = await car.children(artists.first.id);
      final albums = rows.where((r) => r.id.startsWith('album:'));
      expect(albums, isNotEmpty);
      expect(albums.every((a) => a.browsable), isTrue);
    });

    test('a huge playlist is read a page at a time and shuffles 200',
        () async {
      final big = SmartListDemo();
      final car = CarLibrary(() => {'demo': big}, (id) async => [
            Library(serverId: id, id: music.id, title: 'Music', kind: LibraryKind.music),
          ]);
      final rows = await car.children('playlist:demo:smart1');
      expect(big.limits, [CarLibrary.listCap]);
      expect(rows.length, lessThanOrEqualTo(CarLibrary.listCap + 1)); // + Shuffle
      final (shuffled, _) = (await car.resolve('shuffle:demo:smart1'))!;
      expect(shuffled.length, lessThanOrEqualTo(CarLibrary.shuffleCap));
      final (fromTrack, at) = (await car.resolve(rows[5].id))!;
      expect(fromTrack[at].id, rows[5].id.split(':')[2].split('@').first);
      expect(big.limits.every((l) => l == CarLibrary.listCap), isTrue);
    });

    test('Playlists uses every music playlist (smart ones too)', () async {
      final smart = SmartListDemo();
      final car = CarLibrary(() => {'demo': smart}, (id) async => [
            Library(serverId: id, id: music.id, title: 'Music', kind: LibraryKind.music),
          ]);
      final lists = await car.children('tab:playlists');
      expect(lists.map((n) => n.title), contains('Smart mix'));
    });

    test('Playlists: a playlist starts with Shuffle, then its tracks', () async {
      final car = make();
      final lists = await car.children('tab:playlists');
      expect(lists, isNotEmpty);
      final inside = await car.children(lists.first.id);
      expect(inside.first.title, 'Shuffle');
      expect(inside.first.playable, isTrue);
    });

    test('Shuffle all plays at most 200 random tracks', () async {
      final (queue, start) = (await make().resolve('shuffle:all'))!;
      expect(queue, isNotEmpty);
      expect(queue.length, lessThanOrEqualTo(200));
      expect(queue.every((t) => t.kind == MediaKind.track), isTrue);
      expect(start, 0);
    });

    test('an offline server never empties a tab or search', () async {
      final car = make(offlineToo: true);
      expect(await car.children('tab:albums'), isNotEmpty);
      expect(await car.children('tab:recent'), hasLength(greaterThan(1)));
      expect(await car.children('tab:playlists'), isNotEmpty);
      final album = (await car.children('tab:albums')).first;
      expect(await car.search(album.title), isNotEmpty);
    });

    test('a slow server is left out after the deadline', () async {
      final car = CarLibrary(
        () => {'demo': demo, 'slow': FlakyDemo(delay: const Duration(seconds: 2))},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        timeout: const Duration(milliseconds: 100),
      );
      final watch = Stopwatch()..start();
      final albums = await car.children('tab:albums');
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(albums, isNotEmpty); // the demo server's
    });

    test('a dropped connection reconnects that server and tries again',
        () async {
      final flaky = FlakyDemo(dropFirst: true);
      final reconnected = <String>[];
      final car = CarLibrary(
        () => {'home': flaky},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async => reconnected.add(id),
      );
      expect(await car.children('tab:albums'), isNotEmpty);
      expect(reconnected, ['home']);
    });

    test('an album with several songs starts with Shuffle', () async {
      final car = make();
      final album = (await car.children('tab:albums')).first;
      final rows = await car.children(album.id);
      final albumId = album.id.split(':').last;
      expect(rows.first.id, 'shufflealbum:demo:$albumId');
      expect(rows.first.title, 'Shuffle');
      expect(rows.first.playable, isTrue);
      expect(rows.skip(1).every((r) => r.id.startsWith('track:')), isTrue);
      expect(rows.length, 9); // Shuffle + 8 songs
    });

    test('a one-song album has no Shuffle', () async {
      final car = CarLibrary(() => {'demo': OneSongDemo()}, (_) async => [music]);
      final album = (await car.children('tab:albums')).first;
      final rows = await car.children(album.id);
      expect(rows.single.id, startsWith('track:'));
    });

    test('an artist with several songs starts with Shuffle', () async {
      final car = make();
      final artist = (await car.children('tab:artists')).first;
      final rows = await car.children(artist.id);
      expect(rows.first.id, 'shuffleartist:demo:${artist.id.substring('artist:demo:'.length)}');
      expect(rows.first.playable, isTrue);
      expect(rows.skip(1).every((r) => r.id.startsWith('album:')), isTrue);
    });

    test('an artist with one one-song album has no Shuffle', () async {
      final car = CarLibrary(() => {'demo': OneSongDemo()}, (_) async => [music]);
      final artist = (await car.children('tab:artists')).first;
      final rows = await car.children(artist.id);
      expect(rows.single.id, startsWith('album:'));
    });

    test("an artist whose song count isn't known shows Shuffle", () async {
      final car = CarLibrary(
          () => {'demo': OneSongDemo(knownCount: false)}, (_) async => [music]);
      final artist = (await car.children('tab:artists')).first;
      final rows = await car.children(artist.id);
      expect(rows.first.id, startsWith('shuffleartist:'));
    });

    test("Shuffle plays the album's or the artist's songs in random order", () async {
      final car = make();
      final album = (await car.children('tab:albums')).first;
      final albumSongs = {
        for (final t in await demo.children(MediaItem(
            serverId: 'demo', id: album.id.split(':').last, kind: MediaKind.album, title: '')))
          t.id
      };
      final (aq, ai) = (await car.resolve('shufflealbum:demo:${album.id.split(':').last}'))!;
      expect(ai, 0);
      expect(aq.map((t) => t.id).toSet(), albumSongs);

      final artist = (await car.children('tab:artists')).first;
      final (full, _) = (await car.resolve(artist.id))!; // plays all, in order
      final (sq, si) = (await car.resolve(
          'shuffleartist:demo:${artist.id.substring('artist:demo:'.length)}'))!;
      expect(si, 0);
      expect(sq.map((t) => t.id).toSet(), full.map((t) => t.id).toSet());
      expect(sq.length, lessThanOrEqualTo(CarLibrary.shuffleCap));
    });

    test('playing an artist plays all their albums', () async {
      final car = make();
      final artist = (await car.children('tab:artists')).first;
      final albums = await car.children(artist.id);
      var expected = 0;
      for (final a in albums.where((r) => r.id.startsWith('album:'))) {
        expected += songNodes(await car.children(a.id)).length;
      }
      final hits = await car.search(artist.title);
      final hit = hits.firstWhere((h) => h.id == artist.id, orElse: () => artist);
      final (queue, _) = (await car.resolve(hit.id))!;
      expect(queue, hasLength(expected));
    });

    test("a server that doesn't answer is re-probed early; the list comes from its new address",
        () async {
      // The car on mobile data with the home address saved: the probe finds
      // the remote address, which answers.
      final servers = <String, MediaBackend>{'home': UnreachableDemo()};
      var probes = 0;
      final car = CarLibrary(
        () => servers,
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async {
          probes++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          servers[id] = demo; // the remote address works
        },
        probeAfter: const Duration(milliseconds: 100),
        timeout: const Duration(seconds: 3),
      );
      final watch = Stopwatch()..start();
      final lists = await Future.wait([
        car.children('tab:albums'),
        car.children('tab:recent'),
      ]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(lists[0], isNotEmpty);
      expect(lists[1].length, greaterThan(1)); // more than Shuffle all
      expect(probes, 1); // one probe shared by both tabs
    });

    test('a library lookup cut off by an address change is tried again',
        () async {
      var calls = 0;
      final car = CarLibrary(
        () => {'demo': demo},
        (id) async {
          // The lookup that was running on the old address fails when its
          // connection is closed; the next one works.
          if (calls++ == 0) {
            throw DioException(requestOptions: RequestOptions(path: '/library/sections'));
          }
          return [Library(serverId: id, id: music.id, title: 'Music', kind: LibraryKind.music)];
        },
      );
      expect(await car.children('tab:albums'), isNotEmpty);
      expect(calls, 2);
    });

    test('a read on a connection that was replaced moves to the current one',
        () async {
      // Two address checks saved in turn: the server object the retry picked
      // up was closed by the second one.
      final servers = <String, MediaBackend>{'home': UnreachableDemo()};
      final car = CarLibrary(
        () => servers,
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          servers[id] = ClosedDemo();
          unawaited(Future<void>.delayed(const Duration(milliseconds: 20),
              () => servers[id] = demo));
        },
        probeAfter: const Duration(milliseconds: 50),
        timeout: const Duration(seconds: 3),
      );
      expect(await car.children('tab:albums'), isNotEmpty);
    });

    test('a read that fails while the address check runs waits for it',
        () async {
      final servers = <String, MediaBackend>{'home': FailsLaterDemo()};
      final car = CarLibrary(
        () => servers,
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async {
          // The check takes longer than the home address takes to fail.
          await Future<void>.delayed(const Duration(milliseconds: 300));
          servers[id] = demo;
        },
        probeAfter: const Duration(milliseconds: 100),
        timeout: const Duration(seconds: 3),
      );
      expect(await car.children('tab:albums'), isNotEmpty);
    });

    // The car started Marquee (opening the root checks every server's
    // address) and the user tapped an album at once: the tap must wait for
    // the check and read at the new address, not the closed old one.
    test('a tap while the address check runs plays from the new address',
        () async {
      final albumId = (await make().children('tab:albums')).first.id;
      final id = albumId.replaceFirst(':demo:', ':home:');
      final closed = ClosedReadsDemo();
      final servers = <String, MediaBackend>{'home': closed};
      final car = CarLibrary(
        () => servers,
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          servers[id] = demo;
        },
        timeout: const Duration(seconds: 3),
      );
      await car.children('root'); // starts the check
      String? why;
      final queue = await car.resolve(id, whyNot: (w) => why = w);
      expect(why, isNull);
      expect(queue!.$1, isNotEmpty);
      expect(closed.calls, 0); // never asked the old address
    });

    test('a tap whose connection was closed reconnects and plays', () async {
      final albumId = (await make().children('tab:albums')).first.id;
      // A track with no list to play from (looked up on its own).
      final trackId = (await make().children(albumId)).first.id.split('@').first;
      for (final tapped in [albumId, trackId]) {
        final closed = ClosedReadsDemo();
        final servers = <String, MediaBackend>{'home': closed};
        final reconnects = <String>[];
        final car = CarLibrary(
          () => servers,
          (id) async => const [],
          reconnect: (id) async {
            reconnects.add(id);
            servers[id] = demo;
          },
          timeout: const Duration(seconds: 3),
        );
        String? why;
        final queue = await car.resolve(tapped.replaceFirst(':demo:', ':home:'),
            whyNot: (w) => why = w);
        expect(why, isNull, reason: tapped);
        expect(queue!.$1, isNotEmpty, reason: tapped);
        expect(reconnects, ['home'], reason: tapped);
        expect(closed.calls, 1, reason: tapped);
      }
    });

    test("an album's list waits for the address check too", () async {
      final albumId = (await make().children('tab:albums')).first.id;
      final closed = ClosedReadsDemo();
      final servers = <String, MediaBackend>{'home': closed};
      final car = CarLibrary(
        () => servers,
        (id) async => const [],
        reconnect: (id) async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          servers[id] = demo;
        },
        timeout: const Duration(seconds: 3),
      );
      await car.children('root');
      expect(await car.children(albumId.replaceFirst(':demo:', ':home:')), isNotEmpty);
      expect(closed.calls, 0); // never asked the old address
    });

    test('with one library chosen, only its server is asked (and checked)',
        () async {
      final other = CountingDemo();
      final checked = <String>[];
      final car = CarLibrary(
        () => {'demo': demo, 'other': other},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        reconnect: (id) async => checked.add(id),
        only: () => 'demo/${music.id}',
      );
      await car.children('root');
      for (final tab in ['tab:recent', 'tab:playlists', 'tab:artists', 'tab:albums']) {
        expect(await car.children(tab), isNotEmpty, reason: tab);
      }
      await car.search('a');
      await car.resolve('shuffle:all');
      await Future<void>.delayed(Duration.zero);
      expect(other.calls, 0);
      expect(checked, ['demo']);
    });

    test('a chosen server that is gone falls back to all', () async {
      final other = CountingDemo();
      final car = CarLibrary(
        () => {'demo': demo, 'other': other},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        only: () => 'removed/${music.id}',
      );
      expect(await car.children('tab:albums'), isNotEmpty);
      expect(other.calls, greaterThan(0));
      // Its server is there but the library was deleted there: still only
      // that server (decided without the network), so the list is empty.
      final deleted = CarLibrary(
        () => {'demo': demo, 'other': other},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        only: () => 'demo/not-a-library',
      );
      other.calls = 0;
      expect(await deleted.children('tab:albums'), isEmpty);
      expect(other.calls, 0);
    });

    test("checking the chosen library never waits on the network", () async {
      // The library list can't be read (bad address): the choice must not
      // hold the tab up on its own.
      final car = CarLibrary(
        () => {'demo': demo},
        (id) => Completer<List<Library>>().future, // never answers
        only: () => 'demo/${music.id}',
        timeout: const Duration(milliseconds: 300),
      );
      final watch = Stopwatch()..start();
      await car.children('tab:playlists');
      await car.search('a');
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('a chosen library the user hid falls back to all', () async {
      final other = CountingDemo();
      final car = CarLibrary(
        () => {'demo': demo, 'other': other},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        only: () => 'demo/${music.id}',
        isHidden: (server, library) => server == 'demo' && library == music.id,
      );
      await car.children('tab:albums');
      expect(other.calls, greaterThan(0));
    });

    test("voice search keeps to the chosen library's music", () async {
      final car = CarLibrary(
        () => {'demo': demo},
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        only: () => 'demo/elsewhere',
      );
      final album = (await make().children('tab:albums')).first;
      // The demo's music sits in another library than the chosen one.
      expect(await car.search(album.title), isEmpty);
    });

    test('a list asked while the address check runs waits for it', () async {
      // The car starts the app: root starts the check, the tabs follow at once.
      final servers = <String, MediaBackend>{'home': UnreachableDemo()};
      final car = CarLibrary(
        () => servers,
        (id) async => [Library(serverId: id, id: music.id, title: 'Music',
            kind: LibraryKind.music)],
        // Like ServersNotifier.revalidate: a Future.wait underneath.
        reconnect: (id) => Future.wait([
          Future<void>.delayed(const Duration(milliseconds: 100), () => servers[id] = demo),
        ]),
        probeAfter: const Duration(seconds: 10), // no help from that here
        timeout: const Duration(seconds: 3),
      );
      await car.children('root');
      final watch = Stopwatch()..start();
      expect(await car.children('tab:albums'), isNotEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('Recently added and Most played ask for 100 tracks', () async {
      final limits = <String, int>{};
      final counting = LimitDemo(limits);
      final car = CarLibrary(() => {'demo': counting}, (id) async => [
            Library(serverId: id, id: music.id, title: 'Music', kind: LibraryKind.music)]);
      await car.children('tracks:recent');
      await car.children('tracks:top');
      expect(limits, {'recent': 100, 'top': 100});
    });

    test('opening the car menu re-checks every server', () async {
      final checked = <String>[];
      final car = CarLibrary(
        () => {'a': demo, 'b': demo},
        (id) async => const [],
        reconnect: (id) async => checked.add(id),
      );
      await car.children('root');
      await Future<void>.delayed(Duration.zero);
      expect(checked, unorderedEquals(['a', 'b']));
    });

    test('Library → Artists / Albums → A–Z letters → items under that letter',
        () async {
      final car = make();
      final lib = await car.children('tab:library');
      expect(lib.map((n) => n.title), ['Artists', 'Albums', 'Tracks']);
      // Tracks: the same # A–Z song folders as the Tracks tab (a tap plays the letter).
      final songLetters = await car.children(lib[2].id);
      expect(songLetters.map((n) => n.id), [for (final l in CarLibrary.letters) 'az:tracks:$l']);
      final t = await car.children('az:tracks:T');
      final (tq, ti) = (await car.resolve(t[2].id))!;
      expect((tq.length, ti), (t.length, 2));
      final letters = await car.children(lib[1].id);
      expect(letters.map((n) => n.title), ['#', for (var c = 65; c <= 90; c++) String.fromCharCode(c)]);
      expect(letters.every((n) => n.browsable), isTrue);
      // Every demo album is under its own letter.
      final albums = await car.children('tab:albums');
      final first = albums.first.title;
      final letter = MediaBackend.underLetter(first, '#') ? '#' : first[0].toUpperCase();
      final under = await car.children(letters.firstWhere((n) => n.title == letter).id);
      expect(under.map((n) => n.title), contains(first));
      expect(under.every((n) => MediaBackend.underLetter(n.title, letter)), isTrue);
      expect(await car.children((await car.children(under.first.id)).first.id),
          isEmpty); // album → tracks (tracks have no children)
      final artistLetters = await car.children(lib[0].id);
      final firstArtist = (await car.children('tab:artists')).first.title;
      final artists = await car.children(artistLetters
          .firstWhere((n) => n.title == firstArtist[0].toUpperCase())
          .id);
      expect(artists, isNotEmpty);
    });

    test('Tracks: Recently added, Most played, Genres, then A–Z; a tap plays that list',
        () async {
      final car = make();
      final tracks = await car.children('tab:tracks');
      expect(tracks.take(3).map((n) => n.title), ['Recently added', 'Most played', 'Genres']);
      expect(tracks[2].id, 'tracks:genres');
      expect(tracks[2].browsable, isTrue);
      expect(tracks.skip(3).map((n) => n.title).first, '#');
      expect(tracks, hasLength(3 + 27));
      final recent = await car.children(tracks[0].id);
      expect(recent, isNotEmpty);
      expect(recent.every((n) => n.playable), isTrue);
      final (queue, at) = (await car.resolve(recent[3].id))!;
      expect(queue.map((t) => t.title), recent.map((n) => n.title));
      expect(at, 3);
      // Demo tracks are "Track 1…": all under T.
      final t = await car.children(tracks.firstWhere((n) => n.title == 'T').id);
      expect(t, isNotEmpty);
      final (tq, ti) = (await car.resolve(t[5].id))!;
      expect(tq[ti].title, t[5].title);
      expect(tq, hasLength(t.length));
    });

    test('Genres lists each name once across libraries, A–Z, case ignored',
        () async {
      final car = CarLibrary(
          () => {
                'a': NamedGenresDemo({'g-indie': 'Rock', 'g-folk': 'folk'}),
                'b': NamedGenresDemo({'g-indie': 'rock', 'g-electronic': 'Electronic'}),
              },
          (id) async => [Library(serverId: id, id: music.id, title: 'Music',
              kind: LibraryKind.music)]);
      final genres = await car.children('tracks:genres');
      expect(genres.map((g) => g.title), ['Electronic', 'folk', 'Rock']);
      expect(genres.every((g) => g.browsable && g.id.startsWith('genre:')), isTrue);
      // Opening "Rock" reads both servers: the 24 demo "indie" songs from each
      // (demo items always say server "demo", so count them).
      final rock = await car.children(genres.last.id);
      expect(songNodes(rock), hasLength(48));
    });

    test('a genre shows Shuffle, then its songs under artist headings', () async {
      final car = make();
      final genres = await car.children('tracks:genres');
      expect(genres.map((g) => g.title), ['Electronic', 'Folk', 'Indie']);
      final indie = await car.children('genre:Indie');
      expect((indie.first.id, indie.first.title), ('shufflegenre:Indie', 'Shuffle Indie'));
      expect(indie.first.group, isNull);
      final songs = indie.skip(1).toList();
      expect(songs, hasLength(24)); // 3 albums × 8
      expect(songs.every((r) => r.playable && r.id.endsWith('@genre:Indie')), isTrue);
      // Artists A–Z ("The" ignored), each one's songs in album and track order,
      // so the titles aren't A–Z and the car keeps Shuffle on top.
      expect({for (final r in songs) r.group}.toList(),
          ['Hollow Pine', 'Mara Quill', 'The Paper Kites Club']);
      expect(songs.take(8).map((r) => r.title), [for (var t = 1; t <= 8; t++) 'Track $t']);
      expect(songs.first.subtitle, 'Rooms');
      // A tap plays the page's songs from there.
      final (queue, at) = (await car.resolve(songs[10].id))!;
      expect(queue.map((t) => t.id), [for (final r in songs) r.id.split(':')[2].split('@').first]);
      expect(at, 10);
    });

    test("a big genre opens to Shuffle and Songs; Songs are # and A–Z by artist", () async {
      final car = CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': 'Indie'}, count: 501)}, (_) async => [music]);
      final page = await car.children('genre:Indie');
      expect(page.map((r) => (r.id, r.title)),
          [('shufflegenre:Indie', 'Shuffle Indie'), ('genresongs:Indie', 'Songs')]);
      expect(page.last.browsableStyle, CarStyle.list);
      final rows = await car.children('genresongs:Indie');
      expect(rows.map((r) => r.title), CarLibrary.letters);
      expect(rows.first.id, 'genreaz:#:Indie');
      expect(rows.every((r) => r.browsable && r.playableStyle == CarStyle.list), isTrue);
    });

    test("a big genre's letter lists its artists' songs (The ignored)", () async {
      final car = CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': 'Indie'}, count: 501)}, (_) async => [music]);
      final p = await car.children('genreaz:P:Indie');
      expect(p, hasLength(8));
      expect(p.every((r) => r.group == 'The Paper Kites Club'), isTrue);
      expect(await car.children('genreaz:T:Indie'), isEmpty);
      // A tap there plays that letter's songs, after a restart too.
      final (queue, at) = (await CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': 'Indie'}, count: 501)}, (_) async => [music])
          .resolve(p[3].id))!;
      expect((queue.length, at), (8, 3));
    });

    test('Shuffle <genre> plays up to 200 random songs of the genre', () async {
      final car = CarLibrary(
          () => {
                'a': NamedGenresDemo({'g-indie': 'Indie'}),
                'b': NamedGenresDemo({'g-indie': 'Indie'}),
              },
          (id) async => [Library(serverId: id, id: music.id, title: 'Music',
              kind: LibraryKind.music)]);
      final (queue, at) = (await car.resolve('shufflegenre:Indie'))!;
      expect(at, 0);
      // 3 indie albums × 8 songs on each of the two servers.
      expect(queue, hasLength(48));
      expect(queue.length, lessThanOrEqualTo(CarLibrary.shuffleCap));
      expect(queue.every((t) => t.parentTitle != null), isTrue);
    });

    test("a genre name with ':' and '/' resolves", () async {
      const name = 'Comedy/Spoken: Live';
      final car = CarLibrary(() => {'demo': NamedGenresDemo({'g-indie': name})},
          (_) async => [music]);
      final genres = await car.children('tracks:genres');
      expect(genres.single.id, 'genre:$name');
      final rows = await car.children(genres.single.id);
      expect(rows.first.id, 'shufflegenre:$name');
      expect(songNodes(rows), hasLength(24));
      expect(await car.resolve('shufflegenre:$name'), isNotNull);
      final (queue, at) = (await car.resolve(rows[5].id))!;
      expect((queue.length, at), (24, 4));
    });

    test('a genre row works after a restart', () async {
      // A fresh library (the car's lists were restored): Genres not read yet.
      final car = make();
      expect(await car.children('genre:Indie'), hasLength(25));
      expect(await car.resolve('shufflegenre:Indie'), isNotNull);
      // A song tapped on the restored list: the list is read again.
      final shown = await make().children('genre:Indie');
      final (queue, at) = (await make().resolve(shown[2].id))!;
      expect((queue.length, at), (24, 1));
      // The day-old Albums row of a restored page lists the songs.
      expect(songNodes(await make().children('genrealbums:Indie')), hasLength(24));
    });

    test('an offline server only leaves out its own genres', () async {
      final car = CarLibrary(
          () => {'up': NamedGenresDemo({'g-indie': 'Indie'}), 'down': OfflineDemo()},
          (id) async => [Library(serverId: id, id: music.id, title: 'Music',
              kind: LibraryKind.music)]);
      final genres = await car.children('tracks:genres');
      expect(genres.map((g) => g.title), ['Indie']);
      expect(songNodes(await car.children('genre:Indie')), hasLength(24));
    });

    test("an artist's Shuffle draws from all their songs, not the first 200", () async {
      final car = CarLibrary(() => {'demo': ManyAlbumsDemo(30)}, (_) async => [music]);
      final artist = (await car.children('tab:artists')).first;
      final (queue, _) = (await car.resolve(
          'shuffleartist:demo:${artist.id.substring('artist:demo:'.length)}'))!;
      expect(queue, hasLength(CarLibrary.shuffleCap));
      // 30 albums × 8 songs: albums 26–30 hold songs 201–240 in album order.
      expect(queue.where((t) => int.parse(t.id.split('-').first.substring(1)) >= 25), isNotEmpty);
    });

    test('a genre leaves out a library hidden after Genres was read', () async {
      var hiddenB = false;
      final car = CarLibrary(
          () => {
                'a': NamedGenresDemo({'g-indie': 'Indie'}),
                'b': NamedGenresDemo({'g-indie': 'Indie'}),
              },
          (id) async => [
                if (!(id == 'b' && hiddenB))
                  Library(serverId: id, id: music.id, title: 'Music', kind: LibraryKind.music),
              ]);
      await car.children('tracks:genres');
      expect(songNodes(await car.children('genre:Indie')), hasLength(48));
      hiddenB = true;
      expect(songNodes(await car.children('genre:Indie')), hasLength(24));
      final (queue, _) = (await car.resolve('shufflegenre:Indie'))!;
      expect(queue, hasLength(24)); // only server a's 3 albums × 8
    });

    test('after a restart a genre opens without counting every genre', () async {
      final demo = NamedGenresDemo(
          {'g-indie': 'Indie', 'g-folk': 'Folk', 'g-electronic': 'Electronic'});
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      expect(await car.children('genre:Indie'), hasLength(25));
      await car.children('genre:Indie');
      expect(demo.counted, ['Indie']); // once, then kept
      // The Genres list itself counts nothing.
      await car.children('tracks:genres');
      expect(demo.counted, ['Indie']);
    });

    test('genre reads running at once are shared', () async {
      final demo = NamedGenresDemo({'g-indie': 'Indie', 'g-folk': 'Folk'});
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      await Future.wait([
        car.children('genre:Indie'),
        car.children('genre:Folk'),
        car.resolve('shufflegenre:Indie'),
        car.children('tracks:genres'),
      ]);
      expect(demo.genreReads, 1);
      // A later Genres list reads them fresh.
      await car.children('tracks:genres');
      expect(demo.genreReads, 2);
    });

    test('a genre read running when the car library changes is dropped', () async {
      final old = NamedGenresDemo({'g-indie': 'Old'});
      var server = old;
      final car = CarLibrary(() => {'demo': server}, (_) async => [music]);
      final running = car.children('tracks:genres');
      // The old server is answering (its read takes 5 ms) when it changes.
      await Future<void>.delayed(const Duration(milliseconds: 1));
      expect(old.genreReads, 1);
      server = NamedGenresDemo({'g-indie': 'New'});
      car.forgetTracks();
      // A genre asked meanwhile is read again under the new scope.
      expect(await car.children('genre:New'), hasLength(25));
      await running;
      // The old read must not have left "Old" behind.
      expect(await car.children('genre:Old'), isEmpty);
    });

    test('artists spelled alike keep their own block of rows', () async {
      final car = CarLibrary(() => {'demo': SpellingsDemo()}, (_) async => [music]);
      final groups = [for (final r in songNodes(await car.children('genre:Indie'))) r.group];
      // Android Auto needs each heading's rows together.
      expect(groups, ['Beatles', 'Beatles', 'The Beatles', 'The Beatles']);
    });

    test("an artist's albums sit under an Albums heading", () async {
      final car = make();
      final artist = (await car.children('tab:artists')).first;
      final rows = await car.children(artist.id);
      expect(rows.first.id, startsWith('shuffleartist:'));
      expect(rows.first.group, isNull);
      expect(rows.skip(1), isNotEmpty);
      expect(rows.skip(1).every((r) => r.group == 'Albums'), isTrue);
    });

    test("a genre whose song count can't be read opens to Songs letters", () async {
      final car = CarLibrary(
          () => {'demo': NamedGenresDemo({'g-indie': 'Indie'}, countFails: true)},
          (_) async => [music]);
      final rows = await car.children('genre:Indie');
      expect(rows.map((r) => r.id), ['shufflegenre:Indie', 'genresongs:Indie']);
      expect((await car.children('genresongs:Indie')).map((r) => r.title), CarLibrary.letters);
    });

    test('a tap on a Tracks list it no longer remembers rebuilds the list',
        () async {
      final shown = await make().children('tracks:recent');
      final fresh = make(); // e.g. the app restarted; the car still shows it
      final (queue, at) = (await fresh.resolve(shown[4].id))!;
      expect(queue.map((t) => t.title), shown.map((n) => n.title));
      expect(at, 4);
    });

    test('a hidden music library is left out', () async {
      hidden = true;
      final car = make();
      expect(await car.children('tab:albums'), isEmpty);
      expect(await car.children('tab:artists'), isEmpty);
    });

    test('search finds an album and plays it', () async {
      final car = make();
      final album = (await car.children('tab:albums')).first;
      final hits = await car.search(album.title);
      final hit = hits.firstWhere((h) => h.title == album.title);
      expect(hit.playable, isTrue);
      final (queue, _) = (await car.resolve(hit.id))!;
      expect(queue, isNotEmpty);
    });
  });

  group('MusicEngine', () {
    late RecordingDemo demo;
    late FakeTrackPlayer player;
    late MusicEngine engine;
    late List<MediaItem> tracks;
    final reconnects = <String>[];
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

    setUp(() async {
      demo = RecordingDemo();
      player = FakeTrackPlayer();
      reconnects.clear();
      engine = MusicEngine(
        player: player,
        backendFor: (_) => demo,
        reconnect: (id) async => reconnects.add(id),
        reportEvery: const Duration(milliseconds: 30),
        // These tests stall the stream right after it starts.
        startGrace: Duration.zero,
      );
      final lib = (await demo.libraries())
          .firstWhere((l) => l.kind == LibraryKind.music);
      tracks = [
        for (final a in await demo.recentlyAdded(lib)) ...await demo.children(a)
      ];
      expect(tracks.length, greaterThan(5));
    });
    tearDown(() => engine.dispose());

    test('starts at once: resolves the chosen track, then only the next',
        () async {
      await engine.playQueue(tracks, 2);
      await settle();
      expect(player.calls.take(2), ['open u:${tracks[2].id}', 'play']);
      expect(demo.resolved, [tracks[2].id, tracks[3].id]);
      expect(engine.state.current?.id, tracks[2].id);
      expect(engine.state.playing, isTrue);
      expect(demo.reports, ['${tracks[2].id} started']);
    });

    test('a finished track reports stopped and the next starts', () async {
      await engine.playQueue(tracks, 0);
      await settle();
      player.finish();
      await settle();
      expect(engine.state.index, 1);
      expect(player.calls, contains('open u:${tracks[1].id}'));
      expect(demo.reports.take(3), [
        '${tracks[0].id} started',
        '${tracks[0].id} stopped',
        '${tracks[1].id} started',
      ]);
      // The prefetched source was used, not resolved again.
      expect(demo.resolved.where((id) => id == tracks[1].id), hasLength(1));
    });

    test('pause and play are reported; playing is reported while it plays',
        () async {
      await engine.playQueue(tracks, 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(demo.reports, contains('${tracks[0].id} playing'));
      engine.pause();
      await settle();
      expect(demo.reports.last, '${tracks[0].id} paused');
      expect(engine.state.playing, isFalse);
      engine.play();
      await settle();
      expect(demo.reports.last, '${tracks[0].id} playing');
    });

    test('a connection error reconnects once and retries the track', () async {
      demo.failNext = 1;
      await engine.playQueue(tracks, 0);
      await settle();
      expect(reconnects, ['demo']);
      expect(player.calls.first, 'open u:${tracks[0].id}');
      expect(engine.state.error, isNull);
    });

    test('a track failing twice is skipped with a message', () async {
      demo.failNext = 2;
      await engine.playQueue(tracks, 0);
      await settle();
      expect(engine.state.index, 1);
      expect(engine.state.error, isNotNull);
      expect(player.calls.first, 'open u:${tracks[1].id}');
    });

    test('previous restarts after 4 s, goes back before', () async {
      await engine.playQueue(tracks, 3);
      await settle();
      player.at(const Duration(seconds: 10));
      engine.previous();
      await settle();
      expect(engine.state.index, 3);
      expect(player.calls.last, 'seek 0');
      player.at(const Duration(seconds: 1));
      engine.previous();
      await settle();
      expect(engine.state.index, 2);
      expect(demo.reports, contains('${tracks[3].id} stopped'));
    });

    test('a dead stream (two errors) is retried once, not skipped', () async {
      await engine.playQueue(tracks, 0);
      await settle();
      // libmpv reports a refused connection twice ("tcp: …", "Failed to open").
      player.fail('tcp: Connection refused');
      player.fail('Failed to open http://…');
      await settle();
      expect(reconnects, ['demo']);
      expect(engine.state.index, 0);
      expect(player.calls.where((c) => c == 'open u:${tracks[0].id}'), hasLength(2));
    });

    test('a stream that drops mid-track picks up where it was', () async {
      await engine.playQueue(tracks, 0);
      await settle();
      player.at(const Duration(seconds: 30));
      player.fail('connection lost');
      await settle();
      expect(player.calls, contains('open u:${tracks[0].id} @30'));
    });

    test('quick skips leave one report timer, for the playing track',
        () async {
      await engine.playQueue(tracks, 0);
      engine.next();
      engine.next();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final playing = demo.reports.where((r) => r.endsWith(' playing'));
      expect(playing, isNotEmpty);
      expect(playing.every((r) => r.startsWith('${engine.state.current!.id} ')),
          isTrue, reason: '${demo.reports}');
    });

    test('while a video holds music, nothing starts it', () async {
      final started = engine.playQueue(tracks, 0);
      engine.holdForVideo(true); // the video opened while the track resolved
      await started;
      await settle();
      expect(player.calls, isNot(contains('play')));
      expect(engine.state.playing, isFalse);
      engine.play(); // e.g. a headset button during the video
      await settle();
      expect(player.calls, isNot(contains('play')));
      engine.holdForVideo(false);
      engine.play();
      await settle();
      expect(player.calls, contains('play'));
    });

    test('no audio focus, no playing', () async {
      var allow = false;
      final e = MusicEngine(
          player: player, backendFor: (_) => demo, beforePlay: () async => allow);
      await e.playQueue(tracks, 0);
      await settle();
      expect(player.calls, isNot(contains('play')));
      expect(e.state.playing, isFalse);
      allow = true;
      e.play();
      await settle();
      expect(player.calls, contains('play'));
      await e.dispose();
    });

    test('loading while a track is looked up, and while the stream buffers',
        () async {
      demo.gate = Completer<void>();
      final started = engine.playQueue(tracks, 0);
      await settle();
      expect(engine.state.loading, isTrue);
      demo.gate!.complete();
      demo.gate = null;
      await started;
      await settle();
      expect(engine.state.loading, isFalse);
      player.buffer(true);
      expect(engine.state.loading, isTrue);
      player.buffer(false);
      expect(engine.state.loading, isFalse);
    });

    test('a spinner showing when the last track ends goes away', () async {
      await engine.playQueue([tracks.last], 0);
      await settle();
      player.buffer(true);
      expect(engine.state.loading, isTrue);
      player.finish();
      await settle();
      expect(engine.state.loading, isFalse);
    });

    test('stop reports stopped and clears the queue', () async {
      await engine.playQueue(tracks, 0);
      await settle();
      await engine.stop();
      expect(demo.reports.last, '${tracks[0].id} stopped');
      expect(engine.state.queue, isEmpty);
    });
  });

  const musicLib = Library(serverId: 'p', id: '7', title: 'Music',
      kind: LibraryKind.music);

  test('Plex music for the car: random tracks and recently played albums',
      () async {
    final asked = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        asked.add('${o.path} $q');
        final meta = switch (q['sort']) {
          'random' => [
              {'ratingKey': 't1', 'type': 'track', 'title': 'One'},
              {'ratingKey': 't2', 'type': 'track', 'title': 'Two'},
            ],
          // Sorted by last play: unplayed albums come last, with no date.
          'lastViewedAt:desc' => [
              {'ratingKey': 'a2', 'type': 'album', 'title': 'Played',
               'lastViewedAt': 1700000000},
              {'ratingKey': 'a9', 'type': 'album', 'title': 'Never'},
            ],
          _ => [
              {'ratingKey': 'a1', 'type': 'album', 'title': 'New'},
              {'ratingKey': 'a2', 'type': 'album', 'title': 'Played'},
            ],
        };
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'MediaContainer': {'Metadata': meta}})),
            statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);

    final random = await plex.randomTracks(musicLib, limit: 50);
    expect(random.map((t) => t.id), ['t1', 't2']);
    expect(asked.last, '/library/sections/7/all {type: 10, sort: random, '
        'X-Plex-Container-Start: 0, X-Plex-Container-Size: 50}');

    asked.clear();
    final recent = await plex.recentMusic(musicLib, limit: 5);
    // Played first, then recently added, each album once.
    expect(recent.map((a) => a.id), ['a2', 'a1']);
    expect(asked.first, '/library/sections/7/all {type: 9, '
        'sort: lastViewedAt:desc, X-Plex-Container-Start: 0, '
        'X-Plex-Container-Size: 5}');
  });

  test('Plex lists every music playlist for the car, smart ones included',
      () async {
    final asked = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        asked.add('${o.path} $q');
        final data = {'MediaContainer': {'Metadata': [
          {'ratingKey': '1', 'type': 'playlist', 'title': 'Road trip',
           'playlistType': 'audio', 'smart': false},
          {'ratingKey': '2', 'type': 'playlist', 'title': '❤️ Tracks',
           'playlistType': 'audio', 'smart': true},
        ]}};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    final lists = await plex.musicPlaylists();
    expect(lists.map((p) => p.title), ['Road trip', '❤️ Tracks']);
    expect(lists.last.smart, isTrue);
    expect(asked.single, '/playlists {playlistType: audio}');

    // A smart playlist can match a whole library: the car asks for a page.
    asked.clear();
    await plex.playlistTracks(lists.last, limit: 500);
    expect(asked.single, '/playlists/2/items '
        '{X-Plex-Container-Start: 0, X-Plex-Container-Size: 500}');
  });

  test('which letter a title is under (car A–Z folders)', () {
    bool under(String t, String l) => MediaBackend.underLetter(t, l);
    expect(under('Blue Hour', 'B'), isTrue);
    expect(under('blue hour', 'B'), isTrue);
    expect(under('The Beatles', 'B'), isTrue); // by its next word
    expect(under('The Beatles', 'T'), isFalse);
    expect(under('The Trooper', 'T'), isTrue);
    expect(under('Thunderstruck', 'T'), isTrue);
    expect(under('2 Live Crew', '#'), isTrue);
    expect(under('[unknown]', '#'), isTrue);
    expect(under('Blue Hour', '#'), isFalse);
    // Accented Latin letters go under their base letter.
    expect(under('Ääripäät', 'A'), isTrue);
    expect(under('Íslensku Tónlistarverðlaunin', 'I'), isTrue);
    expect(under('Ébène', 'E'), isTrue);
    // Punctuation, digits and other scripts under #.
    expect(under('…but home is nowhere', '#'), isTrue);
    expect(under('“President Dead”', '#'), isTrue);
    expect(under('The 1975', '#'), isTrue);
    expect(under('Куйбул', '#'), isTrue);
    expect(under('修羅の花', '#'), isTrue);
  });

  test('Plex A–Z, recently added and most played for the car', () async {
    final asked = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        asked.add(Map.of(o.queryParameters)..remove('X-Plex-Token'));
        final meta = [
          {'ratingKey': '1', 'type': 'track', 'title': 'Baby'},
          {'ratingKey': '2', 'type': 'track', 'title': 'The Bomb'},
          {'ratingKey': '3', 'type': 'track', 'title': 'Hit', 'viewCount': 4},
          {'ratingKey': '4', 'type': 'track', 'title': 'The Trooper'},
        ];
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'MediaContainer': {'Metadata': meta}})),
            statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);

    final b = await plex.musicStartingWith(musicLib, MusicList.tracks, 'B');
    expect(b.map((t) => t.title), ['Baby', 'The Bomb']); // only what's under B
    expect(asked.last, {'type': 10, 'sort': 'titleSort', 'title<': 'B,The B',
        'X-Plex-Container-Start': 0, 'X-Plex-Container-Size': 500});
    await plex.musicStartingWith(musicLib, MusicList.albums, '#', limit: 300);
    expect(asked.last['type'], 9);
    expect(asked.firstWhere((q) => q['type'] == 9)['title<'],
        startsWith('0,The 0,1,The 1,'));
    await plex.musicStartingWith(musicLib, MusicList.artists, 'Q');
    expect(asked.last['type'], 8);

    await plex.recentTracks(musicLib);
    expect(asked.last, {'type': 10, 'sort': 'addedAt:desc',
        'X-Plex-Container-Start': 0, 'X-Plex-Container-Size': 200});
    final top = await plex.topTracks(musicLib);
    expect(asked.last['sort'], 'viewCount:desc');
    expect(top.map((t) => t.title), ['Hit']); // only played ones
  });

  test('Plex A–Z: T pages past "The …" titles; # also reads the end; accents',
      () async {
    final asked = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        asked.add(q);
        List<Map<String, Object>> meta;
        if (q['sort'] == 'titleSort:desc') {
          meta = [
            {'ratingKey': 'j1', 'type': 'album', 'title': '修羅の花'},
            {'ratingKey': 'z1', 'type': 'album', 'title': 'Zombieland'},
          ];
        } else if ('${q['title<']}'.startsWith('T,The T,') && q['X-Plex-Container-Start'] == 0) {
          // A full first page of "The …" titles that belong elsewhere.
          meta = [
            for (var i = 0; i < 500; i++)
              {'ratingKey': 'x$i', 'type': 'track', 'title': 'The Apple $i'},
          ];
        } else if ('${q['title<']}'.startsWith('T,The T,')) {
          meta = [{'ratingKey': 't1', 'type': 'track', 'title': 'Thunderstruck'}];
        } else {
          meta = [{'ratingKey': 's1', 'type': 'album', 'title': '’90s Alt Rock'}];
        }
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'MediaContainer': {'Metadata': meta,
                'totalSize': '${q['title<']}'.startsWith('T,The T,') ? 501 : meta.length}})),
            statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    final t = await plex.musicStartingWith(musicLib, MusicList.tracks, 'T');
    expect(t.map((i) => i.title), ['Thunderstruck']);
    expect(asked.last['X-Plex-Container-Start'], 500); // read on
    asked.clear();
    final hash = await plex.musicStartingWith(musicLib, MusicList.albums, '#');
    expect(hash.map((i) => i.title), containsAll(['’90s Alt Rock', '修羅の花']));
    expect(hash.map((i) => i.title), isNot(contains('Zombieland')));
    expect(asked.first['title<'], contains('…'));
    expect(asked.first['title<'], contains('The 1'));
    asked.clear();
    await plex.musicStartingWith(musicLib, MusicList.albums, 'A');
    expect(asked.single['title<'], contains('Ä'));
    expect(asked.single['title<'], contains('ä'));
  });

  test('Jellyfin A–Z, recently added and most played for the car', () async {
    final asked = <String, Map<String, dynamic>>{};
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = o.queryParameters;
        asked['${o.path} ${q['includeItemTypes'] ?? ''} ${q['sortBy'] ?? ''}'] = q;
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'Items': [
              {'Id': 'x', 'Type': 'Audio', 'Name': 'Baby'}]})),
            statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const lib = Library(serverId: 'j', id: 'L', title: 'Music', kind: LibraryKind.music);
    await jf.musicStartingWith(lib, MusicList.tracks, 'B');
    expect(asked['/Items Audio SortName'], containsPair('nameStartsWith', 'B'));
    expect(asked['/Items Audio SortName'], containsPair('parentId', 'L'));
    await jf.musicStartingWith(lib, MusicList.albums, '#');
    expect(asked['/Items MusicAlbum SortName'], containsPair('nameLessThan', 'A'));
    await jf.musicStartingWith(lib, MusicList.artists, 'C');
    expect(asked['/Artists/AlbumArtists  SortName'], containsPair('nameStartsWith', 'C'));
    await jf.recentTracks(lib);
    expect(asked['/Items Audio DateCreated'], containsPair('sortOrder', 'Descending'));
    await jf.topTracks(lib);
    expect(asked['/Items Audio PlayCount'], containsPair('filters', 'IsPlayed'));
  });

  test('Jellyfin music for the car: random tracks and recently played albums',
      () async {
    final asked = <String, Map<String, dynamic>>{};
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = o.queryParameters;
        final key = o.path == '/Items' ? '/Items ${q['sortBy'] ?? q['ids']}' : o.path;
        asked[key] = q;
        final data = switch (key) {
          '/Items Random' => {'Items': [
              {'Id': 't1', 'Type': 'Audio', 'Name': 'One', 'AlbumId': 'a1'}]},
          // Most recently played tracks: two from album a2, one from a3.
          '/Items DatePlayed' => {'Items': [
              {'Id': 't5', 'Type': 'Audio', 'Name': 'x', 'AlbumId': 'a2'},
              {'Id': 't6', 'Type': 'Audio', 'Name': 'y', 'AlbumId': 'a2'},
              {'Id': 't7', 'Type': 'Audio', 'Name': 'z', 'AlbumId': 'a3'}]},
          '/Items a2,a3' => {'Items': [
              {'Id': 'a3', 'Type': 'MusicAlbum', 'Name': 'Three'},
              {'Id': 'a2', 'Type': 'MusicAlbum', 'Name': 'Two'}]},
          '/Items/Latest' => [
              {'Id': 'a1', 'Type': 'MusicAlbum', 'Name': 'One'},
              {'Id': 'a3', 'Type': 'MusicAlbum', 'Name': 'Three'}],
          _ => {'Items': []},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const lib = Library(serverId: 'j', id: 'L', title: 'Music',
        kind: LibraryKind.music);

    final random = await jf.randomTracks(lib, limit: 30);
    expect(random.single.id, 't1');
    expect(asked['/Items Random'], containsPair('parentId', 'L'));
    expect(asked['/Items Random'], containsPair('includeItemTypes', 'Audio'));
    expect(asked['/Items Random'], containsPair('recursive', true));
    expect(asked['/Items Random'], containsPair('limit', 30));

    final recent = await jf.recentMusic(lib, limit: 5);
    // Albums of the last played tracks in play order, then the latest added.
    expect(recent.map((a) => a.id), ['a2', 'a3', 'a1']);
    expect(asked['/Items DatePlayed'], containsPair('filters', 'IsPlayed'));
    expect(asked['/Items DatePlayed'], containsPair('sortOrder', 'Descending'));
  });

  test('Demo music for the car: random tracks and recently played albums',
      () async {
    final demo = DemoBackend(demoServer);
    final lib = (await demo.libraries())
        .firstWhere((l) => l.kind == LibraryKind.music);
    final random = await demo.randomTracks(lib, limit: 5);
    expect(random, hasLength(5));
    expect(random.every((t) => t.kind == MediaKind.track), isTrue);

    final albums = await demo.recentlyAdded(lib);
    final last = albums.last;
    final track = (await demo.children(last)).first;
    await demo.reportProgress(track,
        const PlaybackSource(url: 'u', method: PlayMethod.directPlay, sessionId: 's'),
        Duration.zero, PlayState.started);
    final recent = await demo.recentMusic(lib);
    expect(recent.first.id, last.id); // just played comes first
    expect(recent.map((a) => a.id).toSet(), hasLength(recent.length));
  });

  test('playlistEntriesOf finds every entry of an item (Plex)', () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final data = o.path == '/playlists/9/items'
            ? {'MediaContainer': {'Metadata': [
                {'ratingKey': '5', 'playlistItemID': 11, 'type': 'movie', 'title': 'A'},
                {'ratingKey': '6', 'playlistItemID': 12, 'type': 'movie', 'title': 'B'},
                {'ratingKey': '5', 'playlistItemID': 13, 'type': 'movie', 'title': 'A'},
              ]}}
            : {'MediaContainer': {}};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'mach'),
        dio: dio);
    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Mine', 'leafCount': 3});
    final movie = plex.parse({'ratingKey': '5', 'type': 'movie', 'title': 'A'});
    final found = await plex.playlistEntriesOf(playlist, movie);
    expect(found.map((e) => e.playlistEntryId), ['11', '13']);
  });

  test('Plex asks only for the item\'s entries in a playlist', () async {
    final asked = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        asked.add('${o.path} $q');
        // Verified on PMS 1.43.5: `id` narrows a playlist's items to that
        // video. An older server might ignore it, so send the whole list.
        final data = {'MediaContainer': {'Metadata': [
          {'ratingKey': '5', 'playlistItemID': 11, 'type': 'movie', 'title': 'A'},
          {'ratingKey': '6', 'playlistItemID': 12, 'type': 'movie', 'title': 'B'},
        ]}};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'mach'),
        dio: dio);
    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Mine', 'leafCount': 2});
    final movie = plex.parse({'ratingKey': '5', 'type': 'movie', 'title': 'A'});
    final found = await plex.playlistEntriesOf(playlist, movie);
    expect(asked.single, '/playlists/9/items {id: 5}');
    expect(found.map((e) => e.playlistEntryId), ['11']); // B filtered out here
  });

  test('Jellyfin reads a playlist\'s entries without images or extras',
      () async {
    Map<String, dynamic>? query;
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.path == '/Playlists/pl/Items') query = o.queryParameters;
        final data = {'Items': [
          {'Id': 'm1', 'Type': 'Movie', 'Name': 'A', 'PlaylistItemId': 'e1'},
          {'Id': 'm2', 'Type': 'Movie', 'Name': 'B', 'PlaylistItemId': 'e2'},
          {'Id': 'm1', 'Type': 'Movie', 'Name': 'A', 'PlaylistItemId': 'e3'},
        ]};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final playlist = jf.parse({'Id': 'pl', 'Type': 'Playlist', 'Name': 'Mine'});
    final movie = jf.parse({'Id': 'm1', 'Type': 'Movie', 'Name': 'A'});
    final found = await jf.playlistEntriesOf(playlist, movie);
    expect(found.map((e) => e.playlistEntryId), ['e1', 'e3']);
    expect(query, {
      'userId': 'u',
      'enableImages': false,
      'enableUserData': false,
    });
  });

  test('playlistEntriesOf on the demo: an item added twice, then removed',
      () async {
    final demo = DemoBackend(demoServer);
    final movie = (await demo.search('Second Violin')).first;
    await demo.createPlaylist('Twice over', movie);
    final p = (await demo.playlists()).firstWhere((p) => p.title == 'Twice over');
    await demo.addToPlaylist(p, movie);
    final found = await demo.playlistEntriesOf(p, movie);
    expect(found, hasLength(2));
    for (final e in found) {
      await demo.removeFromPlaylist(p, e);
    }
    expect(await demo.playlistEntriesOf(p, movie), isEmpty);
  });

  test('Plex removes a playlist entry by its playlistItemID', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.method} ${o.path}');
        final data = o.path == '/playlists/9/items'
            ? {'MediaContainer': {'Metadata': [
                // The same video twice: only the chosen entry may go.
                {'ratingKey': '42', 'playlistItemID': 540, 'type': 'movie', 'title': 'Heat'},
                {'ratingKey': '42', 'playlistItemID': 541, 'type': 'movie', 'title': 'Heat'},
              ]}}
            : {'MediaContainer': {}};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'mach'),
        dio: dio);
    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Mine', 'leafCount': 2});
    expect(await plex.manageActions(playlist),
        {ManageAction.removeFromPlaylist, ManageAction.deletePlaylist});

    final entries = await plex.children(playlist);
    expect(entries.map((e) => e.playlistEntryId), ['540', '541']);
    await plex.removeFromPlaylist(playlist, entries[1]);
    expect(calls.last, 'DELETE /playlists/9/items/541');

    // Smart playlists are filled by a rule; empty ones have nothing to remove.
    final smart = plex.parse({'ratingKey': '8', 'type': 'playlist',
        'title': 'Rule', 'smart': true, 'leafCount': 3});
    expect(smart.smart, isTrue);
    expect(await plex.manageActions(smart), {ManageAction.deletePlaylist});
    final empty = plex.parse(
        {'ratingKey': '7', 'type': 'playlist', 'title': 'Empty', 'leafCount': 0});
    expect(await plex.manageActions(empty), {ManageAction.deletePlaylist});

    // An item that wasn't read from a playlist has no entry to remove.
    final loose = plex.parse({'ratingKey': '42', 'type': 'movie', 'title': 'Heat'});
    await expectLater(plex.removeFromPlaylist(playlist, loose), throwsStateError);
  });

  test('Jellyfin removes a playlist entry by its PlaylistItemId', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.method} ${o.path} ${o.queryParameters}');
        final data = o.path == '/Playlists/p1/Items'
            ? {'Items': [
                {'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie', 'PlaylistItemId': 'e1'},
                {'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie', 'PlaylistItemId': 'e2'},
              ]}
            : <String, dynamic>{};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final playlist = jf.parse(
        {'Id': 'p1', 'Name': 'Mine', 'Type': 'Playlist', 'ChildCount': 2});
    expect(await jf.manageActions(playlist),
        {ManageAction.removeFromPlaylist, ManageAction.deletePlaylist});
    final entries = await jf.children(playlist);
    expect(entries.map((e) => e.playlistEntryId), ['e1', 'e2']);
    await jf.removeFromPlaylist(playlist, entries[1]);
    expect(calls.last, 'DELETE /Playlists/p1/Items {entryIds: e2}');
  });

  test('Plex edit sends sort title, year and genre changes with locks',
      () async {
    final calls = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'PUT') calls.add({'path': o.path, ...o.queryParameters});
        h.resolve(Response(requestOptions: o, data: <String, dynamic>{}, statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    final movie = plex.parse({'ratingKey': '102035', 'type': 'movie',
        'title': 'True Lies', 'year': 1994, 'librarySectionID': 1,
        'Genre': [{'tag': 'Action'}, {'tag': 'Thriller'}, {'tag': 'Comedy'}]});

    await plex.editDetails(movie, title: 'True Lies', summary: '',
        sortTitle: 'Lies, True', year: 1995, genres: ['Action', 'Drama']);
    final q = calls.single;
    expect(q['path'], '/library/sections/1/all');
    expect(q['titleSort.value'], 'Lies, True');
    expect(q['titleSort.locked'], 1);
    expect(q['year.value'], 1995);
    expect(q['year.locked'], 1);
    // The list is set as a whole (Plex replaces it); dropped ones removed.
    expect(q['genre[0].tag.tag'], 'Action');
    expect(q['genre[1].tag.tag'], 'Drama');
    expect(q['genre[].tag.tag-'], 'Thriller,Comedy');
    expect(q['genre.locked'], 1);

    // A case-only fix isn't also "removed" (Plex matches tags ignoring case).
    calls.clear();
    await plex.editDetails(movie, title: 'True Lies', summary: '',
        genres: ['ACTION', 'Thriller', 'Comedy']);
    expect(calls.single['genre[0].tag.tag'], 'ACTION');
    expect(calls.single.containsKey('genre[].tag.tag-'), isFalse);

    // Fields left alone aren't sent (or locked).
    calls.clear();
    await plex.editDetails(movie, title: 'True Lies', summary: '');
    expect(calls.single.keys.where((k) => k.startsWith('genre') ||
        k.startsWith('year') || k.startsWith('titleSort')), isEmpty);
  });

  test('Jellyfin edit sets sort name, year and genres in the whole record',
      () async {
    Object? posted;
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'POST') posted = o.data;
        final data = o.method == 'GET'
            ? {'Id': 'm1', 'Name': 'Heat', 'Overview': 'x', 'Studios': ['S'],
               'Genres': ['Crime'], 'ProductionYear': 1995, 'LockedFields': []}
            : <String, dynamic>{};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final movie = jf.parse({'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie'});
    await jf.editDetails(movie, title: 'Heat', summary: 'x',
        sortTitle: 'Heat (1995)', year: 1996, genres: ['Crime', 'Drama']);
    final dto = posted! as Map;
    expect(dto['ForcedSortName'], 'Heat (1995)');
    expect(dto['ProductionYear'], 1996);
    expect(dto['Genres'], ['Crime', 'Drama']);
    expect(dto['Studios'], ['S']); // the rest of the record is kept
    expect(dto['LockedFields'], containsAll(['Name', 'Overview', 'Genres']));
  });

  Dio fakePlexWithVersions(List<String> deletes,
          {required bool allow, bool refuse = false}) =>
      Dio(BaseOptions(baseUrl: 'http://h'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          if (o.method == 'DELETE') deletes.add(o.path);
          if (o.method == 'DELETE' && refuse) {
            // Slow, then refused: the rows rebuild while it runs.
            Future<void>.delayed(const Duration(milliseconds: 300), () =>
                h.reject(DioException(
                    requestOptions: o,
                    response: Response(requestOptions: o, statusCode: 403))));
            return;
          }
          final data = switch (o.path) {
            '/:/prefs' => {'MediaContainer': {'Setting': [
                {'id': 'allowMediaDeletion', 'value': allow}]}},
            '/library/metadata/42' => {'MediaContainer': {'Metadata': [
                {'ratingKey': '42', 'type': 'movie', 'title': 'Heat',
                 'librarySectionID': 1, 'Media': [
                   {'id': 1, 'videoResolution': '1080', 'width': 1920,
                    'height': 1080, 'Part': [{'id': 11}]},
                   {'id': 2, 'videoResolution': '720', 'width': 1280,
                    'height': 720, 'Part': [{'id': 12}]},
                 ]}]}},
            _ => {'MediaContainer': {}},
          };
          h.resolve(Response(
              requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
        }));

  test('Plex deletes one version only where deletion is allowed', () async {
    final deletes = <String>[];
    PlexBackend plex(bool allow) => PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: fakePlexWithVersions(deletes, allow: allow));
    final on = plex(true);
    final movie = await on.item('42');
    expect(await on.manageActions(movie), contains(ManageAction.deleteVersion));
    expect(on.deletableVersions(movie).map((v) => v.id), ['1', '2']);
    await on.deleteVersion(movie, movie.versions[1]);
    expect(deletes, ['/library/metadata/42/media/2']);

    final off = plex(false);
    expect(await off.manageActions(await off.item('42')),
        isNot(contains(ManageAction.deleteVersion)));
    final single = on.parse({'ratingKey': '7', 'type': 'movie', 'title': 'One',
        'Media': [{'id': 9, 'Part': [{'id': 90}]}]});
    expect(await on.manageActions(single),
        isNot(contains(ManageAction.deleteVersion)));
  });

  test('Jellyfin never offers deleting a single version',
      () async {
    final deletes = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'DELETE') deletes.add(o.path);
        final data = o.path == '/Users/u'
            ? {'Policy': {'IsAdministrator': true, 'EnableContentDeletion': true}}
            : <String, dynamic>{};
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    final movie = jf.parse({'Id': 'm1', 'Name': 'Heat', 'Type': 'Movie',
        'MediaSources': [
          {'Id': 'm1', 'Name': '4K', 'Width': 3840, 'Height': 2160},
          {'Id': 'alt1', 'Name': '1080p', 'Width': 1920, 'Height': 1080},
        ]});
    // Deleting any version item deletes the movie's whole folder on the
    // server (every version), so Jellyfin can't delete just one.
    final actions = await jf.manageActions(movie);
    expect(actions, contains(ManageAction.delete));
    expect(actions, isNot(contains(ManageAction.deleteVersion)));
    expect(jf.deletableVersions(movie), isEmpty);
    expect(deletes, isEmpty);
  });

  test('Jellyfin manage needs an admin and maps its calls', () async {
    var admin = false;
    final calls = <(String, String, Object?)>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add((o.method, o.path, o.data));
        final data = switch (o.path) {
          '/Users/u' => {'Policy': {'IsAdministrator': admin}},
          '/Items/RemoteSearch/Movie' => [
              {'Name': 'Heat', 'ProductionYear': 1995,
               'ProviderIds': {'Tmdb': '949'}, 'ImageUrl': 'https://img/h.jpg',
               'SearchProviderName': 'TheMovieDb'}
            ],
          '/Items/m1/RemoteImages' => {
              'Images': [
                {'Url': 'https://img/a.jpg', 'ThumbnailUrl': 'https://img/a_t.jpg',
                 'ProviderName': 'TheMovieDb', 'Width': 1000, 'Height': 1500}
              ]
            },
          _ => <String, dynamic>{},
        };
        h.resolve(Response(requestOptions: o, statusCode: 200, data: data));
      }));
    JellyfinBackend make() => JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const movie = MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie,
        title: 'Heat');

    expect(await make().manageActions(movie), isEmpty);
    admin = true;
    final jf = make();
    expect(await jf.manageActions(movie), contains(ManageAction.match));

    final m = (await jf.searchMatches(movie, title: 'Heat', year: 1995)).single;
    expect((m.id, m.source), ('tmdb:949', 'TheMovieDb'));
    expect(calls.last.$3, containsPair('ItemId', 'm1'));
    await jf.applyMatch(movie, m);
    expect(calls.last.$2, '/Items/RemoteSearch/Apply/m1');
    expect(calls.last.$3, same(m.raw));

    final art = (await jf.artwork(movie, ArtworkKind.background)).single;
    expect((art.id, art.image.template), ('https://img/a.jpg', 'https://img/a_t.jpg'));
    await jf.setArtwork(movie, ArtworkKind.background, art);
    expect(calls.last.$2, '/Items/m1/RemoteImages/Download');

    await jf.createPlaylist('Friday', movie);
    expect((calls.last.$1, calls.last.$2), ('POST', '/Playlists'));
    expect(calls.last.$3,
        {'Name': 'Friday', 'Ids': ['m1'], 'UserId': 'u', 'MediaType': 'Video'});
  });

  Future<void> openDemoMovie(WidgetTester tester, String title,
      {bool tv = false, List<Override> overrides = const []}) async {
    await _pump(tester, const Size(1440, 900), tv: tv, overrides: overrides);
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(title).first, 300,
        scrollable: find.descendant(
            of: find.byType(LibraryScreen), matching: find.byType(Scrollable)).first);
    await tester.ensureVisible(find.text(title).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(title).first);
    await tester.pumpAndSettle();
  }

  testWidgets('Manage: fix match renames, poster can be changed',
      (tester) async {
    await openDemoMovie(tester, 'Night Ferry');
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    for (final a in ['Refresh metadata', 'Fix match…', 'Change poster…',
        'Change background…']) {
      expect(find.text(a), findsOneWidget);
    }
    await tester.tap(find.text('Fix match…'));
    await tester.pumpAndSettle();
    final title = find.descendant(
        of: find.byType(TextField).first, matching: find.byType(EditableText));
    await tester.enterText(title, 'Harbor');
    // "Search" is also a nav tab on desktop; this is the panel's button.
    await tester.tap(find.ancestor(
        of: find.text('Search'),
        matching: find.byWidgetPredicate((w) => w is FilledButton)));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Harbor Lights ('));
    await tester.pumpAndSettle();
    expect(find.textContaining('Matched to Harbor Lights'), findsOneWidget);
    expect(find.text('Harbor Lights'), findsWidgets);

    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change poster…'));
    await tester.pumpAndSettle();
    final panel = find.ancestor(
        of: find.text('Change poster'),
        matching: find.byType(SingleChildScrollView));
    final choices =
        find.descendant(of: panel.first, matching: find.byType(Pressable));
    expect(choices, findsNWidgets(8));
    await tester.tap(choices.at(3));
    await tester.pumpAndSettle();
    expect(find.text('Poster updated'), findsOneWidget);
    // A match reloads once more after the server has had time to finish.
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('TV: change poster panel focuses a full-size poster', (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change poster…'));
    await tester.pumpAndSettle();
    final panel = find.ancestor(
        of: find.text('Change poster'),
        matching: find.byType(SingleChildScrollView));
    final focus = FocusManager.instance.primaryFocus;
    final panelWidget = tester.widget(panel.first);
    var inPanel = false, inPressable = false;
    focus!.context!.visitAncestorElements((e) {
      if (e.widget is Pressable) inPressable = true;
      if (identical(e.widget, panelWidget)) inPanel = true;
      return !inPanel;
    });
    expect(inPanel && inPressable, isTrue);

    // Each choice is a real 2:3 poster, not a strip: Artwork's aspect only
    // picks the image size, so the panel must give the tile its height.
    final tile = tester.getSize(
        find.descendant(of: panel.first, matching: find.byType(Pressable)).first);
    expect(tile.height, closeTo(tile.width * 3 / 2, 1));
  });

  testWidgets('Edit details changes sort title, year and genres',
      (tester) async {
    await openDemoMovie(tester, 'North of Nowhere');
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit details…'));
    await tester.pumpAndSettle();
    TextField field(String label) => tester.widget<TextField>(find.ancestor(
        of: find.text(label), matching: find.byType(TextField)));
    expect(field('Sort title').controller!.text, '');
    expect(field('Year').controller!.text, '2024');
    expect(field('Genres').controller!.text, 'Comedy, Adventure');

    await tester.enterText(find.widgetWithText(TextField, 'Year'), 'nineteen');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Enter the year as four digits.'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Year'), '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text("The year can't be removed, only changed."), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Year'), '1999');
    await tester.enterText(find.widgetWithText(TextField, 'Genres'), 'Noir,  Drama ,');
    await tester.enterText(find.widgetWithText(TextField, 'Sort title'), 'Nowhere, North of');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Saved changes to North of Nowhere'), findsOneWidget);

    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final saved = (await demo.search('North of Nowhere')).first;
    expect(saved.year, 1999);
    expect(saved.genres, ['Noir', 'Drama']);
    expect(saved.sortTitle, 'Nowhere, North of');
  });

  testWidgets('Add to playlist creates a playlist with the item',
      (tester) async {
    await openDemoMovie(tester, 'Low Sun');
    await tester.tap(find.byTooltip('Playlists'));
    await tester.pumpAndSettle();
    expect(find.text('Friday Night'), findsOneWidget);
    await tester.tap(find.text('New playlist…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'Rainy day');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.text('Added to "Rainy day"'), findsOneWidget);
    // The panel stays open and the new playlist is ticked.
    expect(
        find.descendant(
            of: find.widgetWithText(ListTile, 'Rainy day'),
            matching: find.byIcon(Icons.check_circle_rounded)),
        findsOneWidget);

    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final lists = await container.read(playlistsProvider('demo').future);
    final created = lists.firstWhere((p) => p.title == 'Rainy day');
    final items = await container.read(backendsProvider)['demo']!.children(created);
    expect(items.single.title, 'Low Sun');
  });

  String? focusedTileText() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return null;
    final texts = <String>[];
    void visit(Element e) {
      if (e.widget is Text) texts.add((e.widget as Text).data ?? '');
      e.visitChildren(visit);
    }
    (ctx as Element).visitChildren(visit);
    return texts.join(' | ');
  }

  Finder tick(String playlist) => find.descendant(
      of: find.widgetWithText(ListTile, playlist),
      matching: find.byIcon(Icons.check_circle_rounded));

  testWidgets('Playlists panel removes and re-adds with the remote',
      (tester) async {
    await openDemoMovie(tester, 'Copper Sky', tv: true);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final copper = (await demo.search('Copper Sky')).first;
    await demo.createPlaylist('Keepers', copper);
    await demo.createPlaylist('Elsewhere', (await demo.search('Low Sun')).first);
    // Demo state is shared by every test: leave no extra playlists behind.
    addTearDown(() async {
      for (final p in await demo.playlists()) {
        if (p.title == 'Keepers' || p.title == 'Elsewhere') {
          await demo.deletePlaylist(p);
        }
      }
    });

    await tester.tap(find.byTooltip('Playlists'));
    await tester.pumpAndSettle();
    expect(find.text('Playlists'), findsWidgets);
    expect(focusedTileText(), contains('New playlist…'));
    expect(tick('Keepers'), findsOneWidget);
    expect(tick('Elsewhere'), findsNothing);

    for (var i = 0; i < 20 && !(focusedTileText() ?? '').contains('Keepers'); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(focusedTileText(), contains('Keepers'));

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('Removed from "Keepers"'), findsOneWidget);
    expect(tick('Keepers'), findsNothing);
    // The row's item count follows the change while the panel stays open.
    expect(find.descendant(of: find.widgetWithText(ListTile, 'Keepers'),
        matching: find.text('0 items')), findsOneWidget);
    expect(focusedTileText(), contains('Keepers'));
    final keepers =
        (await demo.playlists()).firstWhere((p) => p.title == 'Keepers');
    expect(await demo.playlistEntriesOf(keepers, copper), isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('Added to "Keepers"'), findsOneWidget);
    expect(tick('Keepers'), findsOneWidget);
    expect(focusedTileText(), contains('Keepers'));
    expect(await demo.playlistEntriesOf(keepers, copper), hasLength(1));
  });

  testWidgets('Playlists panel shows no ticks for a show', (tester) async {
    await _pump(tester, const Size(1440, 900));
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final show = (await demo.search('Kitchen Table'))
        .firstWhere((i) => i.kind == MediaKind.show);
    // Even when the show itself sits in a playlist, "in it" isn't clear-cut.
    await demo.createPlaylist('Show night', show);
    addTearDown(() async {
      for (final p in await demo.playlists()) {
        if (p.title == 'Show night') await demo.deletePlaylist(p);
      }
    });
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('TV Shows').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kitchen Table').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Playlists'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'Show night'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
  });

  testWidgets('Manage panels put the remote on something', (tester) async {
    await openDemoMovie(tester, 'Copper Sky', tv: true);
    String? focusedText() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      final texts = <String>[];
      void visit(Element e) {
        if (e.widget is Text) texts.add((e.widget as Text).data ?? '');
        e.visitChildren(visit);
      }
      (ctx as Element).visitChildren(visit);
      return texts.join(' | ');
    }

    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fix match…'));
    await tester.pumpAndSettle();
    // The search runs on open and the first result takes focus.
    expect(focusedText(), contains('Copper Sky ('));
    // ↑ from the results reaches the Search button, not a trapped field.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(focusedText(), contains('Search'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.context?.widget,
        isA<Focus>()); // inside the title field
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedText(), contains('Search'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Playlists'));
    await tester.pumpAndSettle();
    expect(focusedText(), contains('New playlist…'));
  });

  test('Edit details: Plex sets and locks title and summary', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = Map.of(o.queryParameters)..remove('X-Plex-Token');
        calls.add('${o.method} ${o.path} $q');
        h.resolve(Response(requestOptions: o, statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    final show = plex.parse({'ratingKey': '7', 'type': 'show',
        'title': 'Old', 'librarySectionID': 2});
    await plex.editDetails(show, title: 'New', summary: 'About it');
    expect(calls.single,
        'PUT /library/sections/2/all {type: 2, id: 7, title.value: New, '
        'title.locked: 1, summary.value: About it, summary.locked: 1}');
  });

  test('Edit details: Jellyfin sends the whole record back with locks',
      () async {
    Object? posted;
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'POST') posted = o.data;
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'Id': 'm1', 'Name': 'Old', 'Overview': 'x', 'Genres': ['Drama'],
          'LockedFields': ['Genres'],
        }));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    await jf.editDetails(
        const MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie,
            title: 'Old'),
        title: 'New',
        summary: 'Better');
    expect(posted, {
      'Id': 'm1', 'Name': 'New', 'Overview': 'Better', 'Genres': ['Drama'],
      'LockedFields': ['Genres', 'Name', 'Overview'],
    });
  });

  testWidgets('Edit details changes the title and summary', (tester) async {
    await openDemoMovie(tester, 'Field Notes');
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit details…'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'Field Notes (Director\'s Cut)');
    await tester.enterText(fields.at(1), 'A longer, stranger cut.');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Saved changes to Field Notes (Director\'s Cut)'),
        findsOneWidget);
    expect(find.text('Field Notes (Director\'s Cut)'), findsWidgets);
    expect(find.text('A longer, stranger cut.'), findsOneWidget);
  });

  testWidgets('Edit panel: remote ↑/↓ leave fields, but not mid-summary',
      (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit details…'));
    await tester.pumpAndSettle();
    final title = tester.widget<TextField>(find.byType(TextField).at(0));
    final summary = tester.widget<TextField>(find.byType(TextField).at(1));
    bool inField(TextField f) =>
        FocusManager.instance.primaryFocus == f.focusNode ||
        FocusManager.instance.primaryFocus?.context
                ?.findAncestorWidgetOfExactType<TextField>() ==
            f;
    expect(inField(title), isTrue); // opens on the title

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inField(summary), isTrue);
    summary.controller!
      ..text = 'line one\nline two'
      ..selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    // Caret on the first line: ↓ stays in the summary.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inField(summary), isTrue);
    // From the last line ↓ leaves for the buttons.
    summary.controller!.selection =
        const TextSelection.collapsed(offset: 'line one\nline two'.length);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inField(summary), isFalse);
    expect(inField(title), isFalse);
  });

  testWidgets(
      'Edit panel: remote ↓/↑ move through sort title, year, genres and reach '
      'the buttons (TV)', (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit details…'));
    await tester.pumpAndSettle();

    // A movie is "full": 0 Title, 1 Summary, 2 Sort title, 3 Year, 4 Genres.
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(5));

    int? fieldFocused() {
      final tf = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<TextField>();
      if (tf == null) return null;
      for (var i = 0; i < 5; i++) {
        if (tester.widget<TextField>(fields.at(i)) == tf) return i;
      }
      return null;
    }

    bool onButton(String label) {
      final ctx = FocusManager.instance.primaryFocus?.context;
      return ctx != null &&
          find
              .descendant(
                  of: find.byWidget(ctx.widget), matching: find.text(label))
              .evaluate()
              .isNotEmpty;
    }

    // Start on Sort title (a single-line field, like Year and Genres).
    await tester.tap(fields.at(2));
    await tester.pumpAndSettle();
    expect(fieldFocused(), 2);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(fieldFocused(), 3, reason: 'Sort title ↓ → Year');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(fieldFocused(), 4, reason: 'Year ↓ → Genres');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(fieldFocused(), isNull, reason: 'Genres ↓ leaves the fields');
    expect(onButton('Save') || onButton('Cancel'), isTrue,
        reason: 'Genres ↓ → a button');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(fieldFocused(), 4, reason: 'buttons ↑ → Genres');
  });

  testWidgets(
      'Edit details: one phone form fills every field, and an empty value '
      'clears it (TV)', (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit details…'));
    await tester.pumpAndSettle();

    final saved = startPhoneInput;
    addTearDown(() => startPhoneInput = saved);
    // 5 fields keyed '0'..'4'; genres ('4') cleared.
    startPhoneInput = ({required fields}) async => FakePhoneInput(
        'http://x/Y',
        Future.value(const {
          '0': 'New Title',
          '1': 'New summary',
          '2': 'Sort X',
          '3': '1999',
          '4': '',
        }),
        () {});

    await tester.tap(find.text('Type on your phone'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextField, 'New Title'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Sort X'), findsOneWidget);
    expect(find.widgetWithText(TextField, '1999'), findsOneWidget);
    // Genres (the 5th field) is cleared by the empty value.
    final genres = tester.widget<TextField>(find.byType(TextField).at(4));
    expect(genres.controller!.text, isEmpty);
  });

  testWidgets('Fix match: phone form fills title and year, then searches (TV)',
      (tester) async {
    final rec = _RecordingMatchDemo();
    await openDemoMovie(tester, 'Blue Hour', tv: true, overrides: [
      backendsProvider.overrideWithValue({'demo': rec}),
    ]);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fix match…'));
    await tester.pumpAndSettle();

    final saved = startPhoneInput;
    addTearDown(() => startPhoneInput = saved);
    startPhoneInput = ({required fields}) async => FakePhoneInput(
        'http://x/Y', Future.value(const {'0': 'Heat', '1': '1995'}), () {});

    await tester.tap(find.text('Type on your phone'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextField, 'Heat'), findsOneWidget);
    expect(find.widgetWithText(TextField, '1995'), findsOneWidget);
    // The auto-search ran against the newly-written values, not stale ones.
    expect(rec.lastSearch, ('Heat', 1995));
  });

  test('Manage: subtitle search offered for movies and episodes, not shows',
      () async {
    final demo = DemoBackend(demoServer);
    final movies = await demo.libraryItems(const Library(
        serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies));
    expect(await demo.manageActions(movies.items.first),
        contains(ManageAction.subtitles));

    final shows = await demo.libraryItems(const Library(
        serverId: 'demo', id: 'shows', title: 'TV Shows', kind: LibraryKind.shows));
    final show = shows.items.first;
    expect(await demo.manageActions(show),
        isNot(contains(ManageAction.subtitles)));
    final season = (await demo.children(show)).first;
    final episode = (await demo.children(season)).first;
    expect(await demo.manageActions(episode),
        contains(ManageAction.subtitles));
  });

  testWidgets(
      'Manage: Search subtitles downloads and confirms (TV), cancel does not',
      (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Search subtitles…'));
    await tester.pumpAndSettle();
    expect(find.text('Search subtitles'), findsOneWidget); // panel open

    // Close without downloading: no confirmation.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Added'), findsNothing);

    // Reopen and download the first result → confirmation.
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Search subtitles…'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Added'), findsOneWidget);
  });

  test('Upload poster: Plex sends raw bytes or a link', () async {
    final reqs = <RequestOptions>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        reqs.add(o);
        h.resolve(Response(requestOptions: o, statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: dio);
    const movie = MediaItem(serverId: 'p', id: '42', kind: MediaKind.movie,
        title: 'Heat');
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    await plex.uploadArtwork(movie, ArtworkKind.poster,
        bytes: bytes, mimeType: 'image/png');
    expect((reqs.last.method, reqs.last.path),
        ('POST', '/library/metadata/42/posters'));
    expect(reqs.last.contentType, 'image/png');
    expect(reqs.last.headers[Headers.contentLengthHeader], 4);
    expect(await (reqs.last.data as Stream<List<int>>).expand((c) => c).toList(),
        [1, 2, 3, 4]);

    await plex.uploadArtwork(movie, ArtworkKind.background,
        url: 'https://img/x.jpg');
    expect((reqs.last.path, reqs.last.queryParameters['url']),
        ('/library/metadata/42/arts', 'https://img/x.jpg'));
  });

  test('Upload poster: Jellyfin sends base64 or a link', () async {
    final reqs = <RequestOptions>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        reqs.add(o);
        h.resolve(Response(requestOptions: o, statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const movie = MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie,
        title: 'Heat');
    await jf.uploadArtwork(movie, ArtworkKind.poster,
        bytes: Uint8List.fromList([9, 8, 7]), mimeType: 'image/jpeg');
    expect(reqs.last.path, '/Items/m1/Images/Primary');
    expect(reqs.last.data, base64Encode([9, 8, 7]));
    expect(reqs.last.contentType, 'image/jpeg');

    await jf.uploadArtwork(movie, ArtworkKind.poster, url: 'https://img/p.jpg');
    expect(reqs.last.path, '/Items/m1/RemoteImages/Download');
    expect(reqs.last.queryParameters,
        {'type': 'Primary', 'imageUrl': 'https://img/p.jpg'});
  });

  testWidgets('Upload poster from a file or a link', (tester) async {
    final original = pickImageFile;
    addTearDown(() => pickImageFile = original);
    pickImageFile = () async =>
        (bytes: Uint8List.fromList(List.filled(64, 1)), name: 'mine.png');

    await openDemoMovie(tester, 'Saltwater Kings');
    Future<void> openUpload() async {
      await tester.tap(find.byTooltip('Manage'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upload poster…'));
      await tester.pumpAndSettle();
    }

    await openUpload();
    expect(find.text('Use this link'), findsOneWidget);
    await tester.tap(find.text('Choose an image…'));
    await tester.pumpAndSettle();
    expect(find.text('mine.png'), findsOneWidget);
    await tester.tap(find.text('Upload'));
    await tester.pumpAndSettle();
    expect(find.text('Poster uploaded'), findsOneWidget);

    await openUpload();
    final link = find.ancestor(
        of: find.text('Use this link'),
        matching: find.byWidgetPredicate((w) => w is FilledButton));
    expect(tester.widget<FilledButton>(link).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'not a link');
    await tester.pump();
    expect(tester.widget<FilledButton>(link).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'https://example.com/p.jpg');
    await tester.pump();
    await tester.tap(link);
    await tester.pumpAndSettle();
    expect(find.text('Poster uploaded'), findsOneWidget);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final movie = (await container
            .read(backendsProvider)['demo']!
            .search('Saltwater Kings'))
        .first;
    expect(movie.poster!.template, 'https://example.com/p.jpg');
  });

  testWidgets('Upload background from a link', (tester) async {
    await openDemoMovie(tester, 'Paper Lanterns');
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload background…'));
    await tester.pumpAndSettle();
    expect(find.text('Upload background'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'https://example.com/bg.jpg');
    await tester.pump();
    await tester.tap(find.text('Use this link'));
    await tester.pumpAndSettle();
    expect(find.text('Background uploaded'), findsOneWidget);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final movie = (await container
            .read(backendsProvider)['demo']!
            .search('Paper Lanterns'))
        .first;
    expect(movie.backdrop!.template, 'https://example.com/bg.jpg');
    expect(movie.poster!.template, isNot('https://example.com/bg.jpg'));
  });

  testWidgets('Upload panel on a TV: starts on Choose, falls back to a link',
      (tester) async {
    final original = pickImageFile;
    addTearDown(() => pickImageFile = original);
    pickImageFile = () async => throw Exception('No activity for intent');

    await openDemoMovie(tester, 'A Quiet Orbit', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload poster…'));
    await tester.pumpAndSettle();
    // Enter alone reaches the picker: the panel opened on "Choose an image…".
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('This device has no file browser. Use an image link instead.'),
        findsOneWidget);
  });

  test('Delete: Plex offers it only when the server allows deletion',
      () async {
    for (final allowed in [false, true]) {
      final calls = <String>[];
      final dio = Dio(BaseOptions(baseUrl: 'http://h'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          calls.add('${o.method} ${o.path}');
          if (o.method == 'DELETE' && !allowed) {
            return h.reject(DioException(
                requestOptions: o,
                response: Response(requestOptions: o, statusCode: 403)));
          }
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {
            'MediaContainer': {
              'Setting': [
                {'id': 'allowMediaDeletion', 'value': allowed},
              ]
            }
          }));
        }));
      final plex = PlexBackend(
          const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
              baseUrl: 'http://h', token: 't'),
          dio: dio);
      const movie = MediaItem(serverId: 'p', id: '42',
          kind: MediaKind.movie, title: 'Heat');
      expect((await plex.manageActions(movie)).contains(ManageAction.delete),
          allowed);
      if (allowed) {
        await plex.deleteItem(movie);
        expect(calls.last, 'DELETE /library/metadata/42');
      } else {
        await expectLater(plex.deleteItem(movie),
            throwsA(isA<BackendException>().having(
                (e) => e.message, 'message', contains('allow media deletion'))));
      }
    }
  });

  test('Delete: Jellyfin needs content deletion as well as admin', () async {
    var policy = <String, Object>{'IsAdministrator': true};
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.method} ${o.path}');
        h.resolve(Response(
            requestOptions: o, statusCode: 200, data: {'Policy': policy}));
      }));
    JellyfinBackend make() => JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const show = MediaItem(serverId: 'j', id: 's1', kind: MediaKind.show,
        title: 'Lost');
    expect(await make().manageActions(show), isNot(contains(ManageAction.delete)));
    policy = {'IsAdministrator': true, 'EnableContentDeletion': true};
    final jf = make();
    expect(await jf.manageActions(show), contains(ManageAction.delete));
    await jf.deleteItem(show);
    expect(calls.last, 'DELETE /Items/s1');
  });

  testWidgets('Delete asks first, then removes the movie everywhere',
      (tester) async {
    await openDemoMovie(tester, 'Ember & Ash');
    Future<void> openDelete() async {
      await tester.tap(find.byTooltip('Manage'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete…'));
      await tester.pumpAndSettle();
    }

    await openDelete();
    expect(find.text('Delete Ember & Ash?'), findsOneWidget);
    expect(find.textContaining("permanently deletes this movie's files"),
        findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Manage'), findsOneWidget); // still on the page

    await openDelete();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Deleted Ember & Ash'), findsOneWidget);
    // Back on the library grid (scrolled to where the movie was), which
    // reloaded without it.
    expect(find.byType(LibraryScreen), findsOneWidget);
    expect(find.text('Ember & Ash'), findsNothing);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(
        await container.read(backendsProvider)['demo']!.search('Ember'),
        isEmpty);
  });

  testWidgets('Delete dialog on a TV: OK on the default button cancels',
      (tester) async {
    await openDemoMovie(tester, 'Blue Hour', tv: true);
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete…'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Delete Blue Hour?'), findsNothing);
    expect(find.byTooltip('Manage'), findsOneWidget);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(
        await container.read(backendsProvider)['demo']!.search('Blue Hour'),
        isNotEmpty);
  });

  test('Delete playlist: offered to any user, with the right request',
      () async {
    final calls = <String>[];
    Dio fake(String base) => Dio(BaseOptions(baseUrl: base))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.method} ${o.path}');
        // Not an admin, and Plex doesn't allow media deletion.
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'Policy': {'IsAdministrator': false},
          'MediaContainer': {
            'Setting': [
              {'id': 'allowMediaDeletion', 'value': false}
            ]
          },
        }));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: fake('http://h'));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: fake('http://jf'));
    const plexList = MediaItem(serverId: 'p', id: '9',
        kind: MediaKind.playlist, title: 'Mine');
    const jfList = MediaItem(serverId: 'j', id: 'pl1',
        kind: MediaKind.playlist, title: 'Mine');

    // Item count unknown is not empty, so removing is offered too.
    const both = {ManageAction.removeFromPlaylist, ManageAction.deletePlaylist};
    expect(await plex.manageActions(plexList), both);
    expect(await jf.manageActions(jfList), both);
    await plex.deletePlaylist(plexList);
    expect(calls.last, 'DELETE /playlists/9');
    await jf.deletePlaylist(jfList);
    expect(calls.last, 'DELETE /Items/pl1');
  });

  testWidgets('a playlist can be deleted from its page', (tester) async {
    await _pump(tester, const Size(1440, 900));
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final movie = (await demo.search('Wild Meridian')).first;
    await demo.createPlaylist('Road trip', movie);
    container.invalidate(playlistsProvider);

    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Road trip'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    // On a playlist, only the playlist itself can be managed.
    expect(find.text('Remove from playlist…'), findsOneWidget);
    expect(find.text('Delete playlist…'), findsOneWidget);
    expect(find.text('Delete…'), findsNothing);
    expect(find.text('Refresh metadata'), findsNothing);
    await tester.tap(find.text('Delete playlist…'));
    await tester.pumpAndSettle();
    expect(find.text('Delete the playlist "Road trip"?'), findsOneWidget);
    expect(find.textContaining('stays in your libraries'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(find.text('Deleted Road trip'), findsOneWidget);
    expect(find.text('Road trip'), findsNothing); // gone from Libraries
    expect(find.text('Friday Night'), findsOneWidget); // others untouched
    expect(await demo.search('Wild Meridian'), isNotEmpty); // media kept
  });

  testWidgets('TV: remove from playlist takes out the focused video',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final orbit = (await demo.search('A Quiet Orbit')).first;
    final copper = (await demo.search('Copper Sky')).first;
    final blue = (await demo.search('Blue Hour')).first;
    await demo.createPlaylist('Cleanup', orbit);
    final cleanup = (await demo.playlists()).firstWhere((p) => p.title == 'Cleanup');
    await demo.addToPlaylist(cleanup, copper);
    await demo.addToPlaylist(cleanup, blue);
    container.invalidate(playlistsProvider);

    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    // Late on the TV page: bring it on screen before tapping.
    await tester.ensureVisible(find.text('Cleanup'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cleanup'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from playlist…'));
    await tester.pumpAndSettle();

    final rows = find.byWidgetPredicate((w) =>
        w is Pressable &&
        (w.focusNode?.debugLabel?.startsWith('playlist entry') ?? false));
    String focusedTitle() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      for (var i = 0; i < rows.evaluate().length; i++) {
        final row = tester.element(rows.at(i));
        var inRow = identical(ctx, row);
        ctx?.visitAncestorElements((e) => !(inRow = inRow || identical(e, row)));
        if (inRow) {
          return tester.widget<Text>(find.descendant(
                  of: rows.at(i), matching: find.byType(Text)).first).data!;
        }
      }
      return 'focus outside the rows';
    }

    expect(rows, findsNWidgets(3));
    expect(focusedTitle(), 'A Quiet Orbit');

    // OK on the middle one removes it at once (no confirmation); the panel
    // stays open and focus takes the video that moved up into its place.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusedTitle(), 'Copper Sky');
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('Removed Copper Sky'), findsOneWidget);
    expect(rows, findsNWidgets(2));
    expect(focusedTitle(), 'Blue Hour');

    // Removing the last row moves focus back to the one before it.
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusedTitle(), 'A Quiet Orbit');
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('This playlist is empty.'), findsOneWidget);

    // The page behind updates; the media itself stays.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Copper Sky'), findsNothing);
    expect(find.text('Blue Hour'), findsNothing);
    expect(await demo.search('Copper Sky'), isNotEmpty);
  });

  testWidgets('TV: remove from a long playlist builds only the rows on screen',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    tester.view.devicePixelRatio = 2; // real TV density: ~6 rows fit
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final demo = container.read(backendsProvider)['demo']!;
    final movies = await demo.libraryItems(
        const Library(serverId: 'demo', id: 'movies', title: 'Movies',
            kind: LibraryKind.movies),
        start: 0, limit: 20);
    await demo.createPlaylist('Marathon', movies.items.first);
    final marathon =
        (await demo.playlists()).firstWhere((p) => p.title == 'Marathon');
    for (var n = 1; n < 40; n++) {
      await demo.addToPlaylist(marathon, movies.items[n % movies.items.length]);
    }
    container.invalidate(playlistsProvider);

    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Marathon'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Marathon'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from playlist…'));
    await tester.pumpAndSettle();

    final rows = find.byWidgetPredicate((w) =>
        w is Pressable &&
        (w.focusNode?.debugLabel?.startsWith('playlist entry') ?? false));
    expect(rows, findsWidgets);
    // Only what's on screen (plus a little ahead) is built, so a long
    // playlist doesn't start every thumbnail at once.
    expect(rows.evaluate().length, lessThan(20));

    String? focusedEntry() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      String? id;
      ctx?.visitAncestorElements((e) {
        if (e.widget is Pressable && e.widget.key is ValueKey<String>) {
          id = (e.widget.key! as ValueKey<String>).value;
          return false;
        }
        return true;
      });
      return id;
    }

    expect(focusedEntry(), '0');
    // The remote still reaches rows far down the list.
    for (var n = 0; n < 25; n++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(focusedEntry(), '25');
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusedEntry(), '26');
  });

  testWidgets('phone: a panel\'s message shows on the sheet, not behind it',
      (tester) async {
    await _pump(tester, const Size(390, 844));
    await tester.tap(find.text('Libraries').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A Quiet Orbit').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Playlists'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);

    Finder onSheet(String text) => find.descendant(
        of: find.byType(BottomSheet), matching: find.text(text));
    await tester.tap(find.widgetWithText(ListTile, 'Friday Night'));
    await tester.pumpAndSettle();
    expect(onSheet('Added to "Friday Night"'), findsOneWidget);
    // Put the sample playlist back as it was.
    await tester.tap(find.widgetWithText(ListTile, 'Friday Night'));
    await tester.pumpAndSettle();
    expect(onSheet('Removed from "Friday Night"'), findsOneWidget);
  });

  testWidgets('remove from playlist lays out as a phone bottom sheet',
      (tester) async {
    await _pump(tester, const Size(390, 844));
    await tester.tap(find.text('Libraries').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Friday Night'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Friday Night'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from playlist…'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byWidgetPredicate((w) =>
        w is Pressable &&
        (w.focusNode?.debugLabel?.startsWith('playlist entry') ?? false)),
        findsWidgets);
  });

  testWidgets('TV: a refused removal keeps the row, its focus and says why',
      (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'DELETE') {
          // A real server takes a moment: the rows rebuild while it runs.
          Future<void>.delayed(const Duration(milliseconds: 300), () =>
              h.reject(DioException(
                  requestOptions: o,
                  response: Response(requestOptions: o, statusCode: 403))));
          return;
        }
        final data = switch (o.path) {
          '/playlists/9' => {'MediaContainer': {'Metadata': [
              {'ratingKey': '9', 'type': 'playlist', 'title': 'Shared',
               'leafCount': 2}]}},
          '/playlists/9/items' => {'MediaContainer': {'Metadata': [
              {'ratingKey': '1', 'playlistItemID': 10, 'type': 'movie', 'title': 'Heat'},
              {'ratingKey': '2', 'playlistItemID': 11, 'type': 'movie', 'title': 'Ronin'},
            ]}},
          _ => {'MediaContainer': {}},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'm'),
        dio: dio);
    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Shared', 'leafCount': 2});
    final storage = await _storage(demo: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'p': plex}),
      ],
      retry: (_, _) => null,
      child: MaterialApp(
        home: Scaffold(body: Center(child: ManageButton(item: playlist))),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from playlist…'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();

    // Told why, in a snackbar that shows however far the list is scrolled.
    expect(find.descendant(of: find.byType(SnackBar),
        matching: find.textContaining('Only its owner can')), findsOneWidget);
    final rows = find.byWidgetPredicate((w) =>
        w is Pressable &&
        (w.focusNode?.debugLabel?.startsWith('playlist entry') ?? false));
    expect(rows, findsNWidgets(2));
    // The remote is still on the row it pressed.
    final ctx = FocusManager.instance.primaryFocus?.context;
    final ronin = tester.element(rows.at(1));
    var onRow = identical(ctx, ronin);
    ctx?.visitAncestorElements((e) => !(onRow = onRow || identical(e, ronin)));
    expect(onRow, isTrue, reason: 'focus: ${FocusManager.instance.primaryFocus}');
  });

  testWidgets('TV: closing the remove panel mid-request still says why',
      (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        if (o.method == 'DELETE') {
          Future<void>.delayed(const Duration(milliseconds: 300), () =>
              h.reject(DioException(
                  requestOptions: o,
                  response: Response(requestOptions: o, statusCode: 403))));
          return;
        }
        final data = switch (o.path) {
          '/playlists/9' => {'MediaContainer': {'Metadata': [
              {'ratingKey': '9', 'type': 'playlist', 'title': 'Shared',
               'leafCount': 1}]}},
          '/playlists/9/items' => {'MediaContainer': {'Metadata': [
              {'ratingKey': '1', 'playlistItemID': 10, 'type': 'movie', 'title': 'Heat'},
            ]}},
          _ => {'MediaContainer': {}},
        };
        h.resolve(Response(
            requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't', machineId: 'm'),
        dio: dio);
    final playlist = plex.parse(
        {'ratingKey': '9', 'type': 'playlist', 'title': 'Shared', 'leafCount': 1});
    final storage = await _storage(demo: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'p': plex}),
      ],
      retry: (_, _) => null,
      child: MaterialApp(
        home: Scaffold(body: Center(child: ManageButton(item: playlist))),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from playlist…'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select); // Heat, focused
    await tester.pump();
    // Back before the server answers.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Heat'), findsNothing); // the panel is gone
    await tester.pump(const Duration(milliseconds: 400)); // the refusal arrives
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.descendant(of: find.byType(SnackBar),
        matching: find.textContaining('Only its owner can')), findsOneWidget);
  });

  testWidgets('TV: delete a version asks first, Cancel focused', (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final deletes = <String>[];
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: fakePlexWithVersions(deletes, allow: true));
    // Real time: Dio's own timers never fire in the test's fake clock.
    final movie = (await tester.runAsync(() => plex.item('42')))!;
    final storage = await _storage(demo: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'p': plex}),
      ],
      retry: (_, _) => null,
      child: MaterialApp(
        home: Scaffold(body: Center(child: ManageButton(item: movie))),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Delete a version…'));
    await tester.tap(find.text('Delete a version…'));
    await tester.pumpAndSettle();

    expect(find.text('Delete a version'), findsOneWidget);
    final rows = find.descendant(
        of: find.ancestor(
            of: find.text('Delete a version'),
            matching: find.byType(SingleChildScrollView)).first,
        matching: find.byType(ListTile));
    expect(rows, findsNWidgets(2));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();

    // A stray OK on the confirmation cancels: Cancel has focus.
    expect(find.text('Delete the 720p version of Heat?'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(deletes, isEmpty);
    expect(find.text('Delete the 720p version of Heat?'), findsNothing);

    await tester.tap(rows.at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(deletes, ['/library/metadata/42/media/2']);
    expect(find.text('Deleted the 720p version'), findsOneWidget);
    expect(find.text('Delete a version'), findsNothing); // panel closed
  });

  testWidgets('TV: a refused version delete keeps the remote on its row',
      (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final deletes = <String>[];
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P',
            baseUrl: 'http://h', token: 't'),
        dio: fakePlexWithVersions(deletes, allow: true, refuse: true));
    final movie = (await tester.runAsync(() => plex.item('42')))!;
    final storage = await _storage(demo: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'p': plex}),
      ],
      retry: (_, _) => null,
      child: MaterialApp(
        home: Scaffold(body: Center(child: ManageButton(item: movie))),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Manage'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Delete a version…'));
    await tester.tap(find.text('Delete a version…'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select); // first version
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(deletes, ['/library/metadata/42/media/1']);
    expect(find.textContaining('must allow media deletion'), findsOneWidget);
    final rows = find.descendant(
        of: find.ancestor(
            of: find.text('Delete a version'),
            matching: find.byType(SingleChildScrollView)).first,
        matching: find.byType(ListTile));
    final ctx = FocusManager.instance.primaryFocus?.context;
    final first = tester.element(rows.at(0));
    var onRow = identical(ctx, first);
    ctx?.visitAncestorElements((e) => !(onRow = onRow || identical(e, first)));
    expect(onRow, isTrue, reason: 'focus: ${FocusManager.instance.primaryFocus}');
  });

  test('phone input session takes one answer, then stops', () async {
    final session = await PhoneInputSession.start(
        host: InternetAddress.loopbackIPv4,
        fields: const [
          PhoneFieldSpec(
              key: 'v', label: 'Password', type: PhoneFieldType.password)
        ]);
    expect(session.url, matches(RegExp(r'^http://127\.0\.0\.1:\d+/[A-Z2-9]{6}$')));
    // flutter_test stubs HttpClient (every request → 400); use a real one.
    final client =
        HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttp());
    addTearDown(() => client.close(force: true));
    Future<(int, String)> get(String url) async {
      final r = await (await client.getUrl(Uri.parse(url))).close();
      return (r.statusCode, await r.transform(utf8.decoder).join());
    }

    final (code, page) = await get(session.url);
    expect(code, 200);
    expect(page, contains('Password'));
    expect(page, contains('type="password"')); // dots on the phone too
    expect((await get('${Uri.parse(session.url).origin}/WRONG2')).$1, 404);

    final post = await client.postUrl(Uri.parse(session.url));
    post.headers.contentType = ContentType(
        'application', 'x-www-form-urlencoded', charset: 'utf-8');
    post.write('v=${Uri.encodeQueryComponent('p@ss wörd')}');
    final res = await post.close();
    expect(res.statusCode, 200);
    await res.drain<void>();
    expect(await session.values, {'v': 'p@ss wörd'});
    // One answer only: the TV stops listening.
    // (a refused or dropped connection, depending on timing).
    await expectLater(get(session.url), throwsA(isA<IOException>()));
  });

  test('phone input: any case, current text, line breaks, size limit',
      () async {
    final client =
        HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttp());
    addTearDown(() => client.close(force: true));
    Future<(int, String)> get(String url) async {
      final r = await (await client.getUrl(Uri.parse(url))).close();
      return (r.statusCode, await r.transform(utf8.decoder).join());
    }
    Future<int> post(String url, String body) async {
      final req = await client.postUrl(Uri.parse(url));
      req.headers.contentType = ContentType(
          'application', 'x-www-form-urlencoded', charset: 'utf-8');
      req.write(body);
      final res = await req.close();
      await res.drain<void>();
      return res.statusCode;
    }

    final s = await PhoneInputSession.start(
        host: InternetAddress.loopbackIPv4,
        fields: const [
          PhoneFieldSpec(
              key: 'v',
              label: 'Summary',
              type: PhoneFieldType.multiline,
              initial: 'Old <b>text</b>')
        ]);
    // Phones type lowercase in the address bar.
    final (code, page) = await get(s.url.toLowerCase());
    expect(code, 200);
    // The phone starts from the field's text (escaped), so one typo is one fix.
    expect(page, contains('Old &lt;b&gt;text'));
    expect(page, isNot(contains('<b>')));
    // Too big: refused, session still waiting.
    expect(await post(s.url, 'v=${'x' * (70 * 1024)}'), 413);
    expect(await post(s.url, 'v=${Uri.encodeQueryComponent('one\r\ntwo')}'), 200);
    expect(await s.values, {'v': 'one\ntwo'}); // browsers send textarea breaks as CRLF

    // Passwords never go back to the phone.
    final p = await PhoneInputSession.start(
        host: InternetAddress.loopbackIPv4,
        fields: const [
          PhoneFieldSpec(
              key: 'v',
              label: 'Password',
              type: PhoneFieldType.password,
              initial: 'secret')
        ]);
    expect((await get(p.url)).$2, isNot(contains('secret')));
    await p.close();
  });

  test('phone input: one page, several fields, one send', () async {
    final client =
        HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttp());
    addTearDown(() => client.close(force: true));
    Future<(int, String)> get(String url) async {
      final r = await (await client.getUrl(Uri.parse(url))).close();
      return (r.statusCode, await r.transform(utf8.decoder).join());
    }

    Future<int> post(String url, String body) async {
      final req = await client.postUrl(Uri.parse(url));
      req.headers.contentType = ContentType(
          'application', 'x-www-form-urlencoded', charset: 'utf-8');
      req.write(body);
      final res = await req.close();
      await res.drain<void>();
      return res.statusCode;
    }

    final s = await PhoneInputSession.start(
        host: InternetAddress.loopbackIPv4,
        fields: const [
          PhoneFieldSpec(key: 'title', label: 'Title', initial: 'Old'),
          PhoneFieldSpec(
              key: 'summary',
              label: 'Summary',
              type: PhoneFieldType.multiline,
              initial: 'a'),
          PhoneFieldSpec(
              key: 'secret',
              label: 'Password',
              type: PhoneFieldType.password,
              initial: 'sshh'),
        ]);
    final (code, page) = await get(s.url);
    expect(code, 200);
    expect(page, contains('name="title"'));
    expect(page, contains('name="summary"'));
    expect(page, contains('<textarea name="summary"')); // multiline
    expect(page, contains('type="password"'));
    expect(page, isNot(contains('sshh'))); // password never pre-filled
    expect(page, contains('Old')); // text field pre-filled
    expect(
        await post(
            s.url,
            'title=${Uri.encodeQueryComponent('New')}'
                '&summary=${Uri.encodeQueryComponent('one\r\ntwo')}'
                '&secret=${Uri.encodeQueryComponent('pw')}'),
        200);
    // CRLF→LF on the multiline value.
    expect(await s.values, {'title': 'New', 'summary': 'one\ntwo', 'secret': 'pw'});
  });

  test('phone input prefers the Wi-Fi or Ethernet address', () {
    final picked = PhoneInputSession.pickHomeAddress([
      ('tun0', '100.101.1.2'), ('p2p0', '192.168.49.1'),
      ('eth9', '169.254.3.4'), ('wlan0', '192.168.1.50'),
    ]);
    expect(picked, '192.168.1.50');
    expect(PhoneInputSession.pickHomeAddress([('tun0', '100.101.1.2')]),
        '100.101.1.2'); // still better than nothing
    expect(PhoneInputSession.pickHomeAddress([('wlan0', '8.8.8.8')]), isNull);
  });

  testWidgets('TV: Right from the rail still lands in the search field',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    await tester.tap(find.text('Search').first);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Type on your phone'), findsOneWidget);
    // Put focus on the rail's Search item, then press Right.
    final rail = find.ancestor(
        of: find.text('Search').first, matching: find.byType(Focus)).first;
    Focus.of(tester.element(rail)).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    // The field's own focus node, not the 📱 button beside it.
    final focused = FocusManager.instance.primaryFocus?.context?.widget;
    expect(focused is Focus ? focused.debugLabel : focused, 'EditableText');
  });

  testWidgets('TV: a text field can be typed on the phone', (tester) async {
    final value = Completer<Map<String, String>>();
    var closed = false;
    final saved = startPhoneInput;
    addTearDown(() => startPhoneInput = saved);
    String? asked;
    startPhoneInput = ({required fields}) async {
      asked = fields.single.label;
      return FakePhoneInput('http://192.168.1.50:41234/K7QXPM', value.future,
          () => closed = true);
    };

    await _pump(tester, const Size(1920, 1080), tv: true, demo: false);
    await tester.tap(find.text('Connect Jellyfin'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Type on your phone').first);
    // The dialog's "waiting" spinner never settles: pump a fixed time.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(asked, 'Server address');
    expect(find.text('http://192.168.1.50:41234/K7QXPM'), findsOneWidget);
    // Scan instead of typing: the QR code holds the same address.
    expect(tester.widget<QrImageView>(find.byType(QrImageView)).semanticsLabel,
        'http://192.168.1.50:41234/K7QXPM');

    value.complete({'v': 'nas:8096'});
    await tester.pumpAndSettle();
    expect(find.text('http://192.168.1.50:41234/K7QXPM'), findsNothing);
    expect(find.widgetWithText(TextField, 'nas:8096'), findsOneWidget);
    expect(closed, isTrue);
  });

  testWidgets('TV: phoneTypeButton ignores an empty answer', (tester) async {
    final saved = startPhoneInput;
    addTearDown(() => startPhoneInput = saved);
    startPhoneInput = ({required fields}) async =>
        FakePhoneInput('http://x/Y', Future.value(const {'v': ''}), () {});

    await _pump(tester, const Size(1920, 1080), tv: true, demo: false);
    await tester.tap(find.text('Connect Jellyfin'));
    await tester.pumpAndSettle();
    final field = find.byType(TextField).first;
    await tester.enterText(field, 'keepme');
    await tester.tap(find.byTooltip('Type on your phone').first);
    await tester.pumpAndSettle();
    // An empty phone answer leaves the field unchanged (no regression).
    expect(find.widgetWithText(TextField, 'keepme'), findsOneWidget);
  });

  testWidgets('TV: the remote reaches the phone button and leaves the field',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true, demo: false);
    await tester.tap(find.text('Connect Jellyfin'));
    await tester.pumpAndSettle();
    String? tip() => FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<Tooltip>()
        ?.message;
    bool inField() {
      final w = FocusManager.instance.primaryFocus?.context?.widget;
      return w is Focus && w.debugLabel == 'EditableText';
    }

    expect(inField(), isTrue); // the address field starts focused
    await tester.enterText(find.byType(TextField), 'nas');
    // Right inside the text moves the caret; at its end it reaches 📱.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(tip(), 'Type on your phone');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(inField(), isTrue);
    // Down leaves a one-line field for what's below it.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(inField(), isFalse);
    expect(tip(), isNot('Type on your phone'));
  });

  testWidgets('phones have no type-on-phone button', (tester) async {
    await _pump(tester, const Size(390, 844), demo: false);
    await tester.tap(find.text('Connect Jellyfin'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Type on your phone'), findsNothing);
  });

  test('LibraryQuery equality includes filters', () {
    const a = LibraryQuery(filters: {'genre': [FilterValue('6', 'Action')]});
    const b = LibraryQuery(filters: {'genre': [FilterValue('6', 'Action!')]});
    expect(a, b); // values compare by id
    expect(a.hashCode, b.hashCode);
    expect(a == const LibraryQuery(), isFalse);
    expect(a.filterCount, 1);
    expect(a.copyWith(filters: const {}).filterCount, 0);
  });

  test('Plex lists filter categories and applies them combined', () async {
    final calls = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add('${o.path} ${o.queryParameters}');
        final data = switch (o.path) {
          '/library/sections/1/filters' => {'MediaContainer': {'Directory': [
              {'filter': 'genre', 'filterType': 'string', 'key': '/library/sections/1/genre', 'title': 'Genre'},
              {'filter': 'unwatched', 'filterType': 'boolean', 'key': '/library/sections/1/unwatched', 'title': 'Unwatched'},
              {'filter': 'hdr', 'filterType': 'boolean', 'key': '/library/sections/1/hdr', 'title': 'HDR'},
              {'filter': 'audioLanguage', 'filterType': 'string', 'key': '/library/sections/1/audioLanguage', 'title': 'Audio Language'},
              {'filter': 'actor', 'filterType': 'string', 'key': '/library/sections/1/actor', 'title': 'Actor'},
              {'filter': 'decade', 'filterType': 'integer', 'key': '/library/sections/1/decade', 'title': 'Decade'},
            ]}},
          '/library/sections/7/filters' => {'MediaContainer': {'Directory': [
              {'filter': 'year', 'filterType': 'integer', 'key': '/library/sections/7/year?type=9', 'title': 'Year'},
              {'filter': 'network', 'filterType': 'string', 'key': '/library/sections/7/network?type=9', 'title': 'Network'},
            ]}},
          '/library/sections/1/genre' => {'MediaContainer': {'Directory': [
              {'key': '6', 'title': 'Action'}, {'key': '203', 'title': 'Thriller'}]}},
          _ => {'MediaContainer': {'totalSize': 0, 'Metadata': []}},
        };
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'),
        dio: dio);
    const lib = Library(serverId: 'p', id: '1', title: 'Movies', kind: LibraryKind.movies);

    final cats = await plex.filterCategories(lib);
    // Yes/no filters (Unwatched has its own switch) are left out; the
    // everyday ones come first, the technical ones under "More".
    expect(cats.map((c) => c.id), ['genre', 'decade', 'actor', 'audioLanguage']);
    expect(cats.firstWhere((c) => c.id == 'actor').searchable, isTrue);
    expect(cats.firstWhere((c) => c.id == 'audioLanguage').more, isTrue);
    expect(cats.firstWhere((c) => c.id == 'genre').more, isFalse);

    final genres = await plex.filterValues(lib, cats.first);
    expect(genres.map((v) => (v.id, v.title)), [('6', 'Action'), ('203', 'Thriller')]);

    await plex.libraryItems(lib, query: const LibraryQuery(unwatchedOnly: true, filters: {
      'genre': [FilterValue('6', 'Action'), FilterValue('203', 'Thriller')],
      'decade': [FilterValue('1990', '1990s')],
    }));
    final q = calls.last;
    expect(q, contains('genre: 6,203')); // or within
    expect(q, contains('decade: 1990')); // and across
    expect(q, contains('unwatched: 1'));

    // Categories are asked for the grid's own type (albums = 9: a music
    // library's plain /filters lists artist filters), and a category's own
    // query (`?type=9`) is kept when listing its values.
    const music = Library(serverId: 'p', id: '7', title: 'Music', kind: LibraryKind.music);
    final musicCats = await plex.filterCategories(music);
    expect(calls.last, contains('type: 9'));
    expect(musicCats.map((c) => c.id), ['year', 'network']);
    final uris = <Uri>[];
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (o, h) {
      uris.add(o.uri);
      h.next(o);
    }));
    await plex.filterValues(music, musicCats.first);
    expect(uris.last.path, '/library/sections/7/year');
    expect(uris.last.queryParameters['type'], '9');
    // The Artists view isn't filtered.
    await plex.libraryItems(music, query: const LibraryQuery(
        view: LibraryView.artists, filters: {'year': [FilterValue('1990', '1990')]}));
    expect(uris.last.queryParameters.containsKey('year'), isFalse);
  });

  test("Plex lists a music library's songs", () async {
    final uris = <Uri>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        uris.add(o.uri);
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode({
          'MediaContainer': {'totalSize': 1, 'Directory': [], 'Metadata': [
            {'ratingKey': '9', 'type': 'track', 'title': 'Song'}]}})), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'),
        dio: dio);
    const music = Library(serverId: 'p', id: '7', title: 'Music', kind: LibraryKind.music);
    final page = await plex.libraryItems(music, query: const LibraryQuery(
        view: LibraryView.tracks, sort: SortField.plays, descending: true,
        filters: {'genre': [FilterValue('36814', 'Pop/Rock')]}));
    expect(page.items.single.kind, MediaKind.track);
    expect(uris.last.queryParameters, allOf(containsPair('type', '10'),
        // Ties (most songs share a play count) by title, then id: pages
        // stay stable between requests.
        containsPair('sort', 'viewCount:desc,titleSort,id'), containsPair('genre', '36814')));
    await plex.filterCategories(music, view: LibraryView.tracks);
    expect(uris.last.path, '/library/sections/7/filters');
    expect(uris.last.queryParameters['type'], '10');
  });

  test("Jellyfin lists a music library's songs", () async {
    final calls = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add({'path': o.path, ...o.queryParameters});
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'Items': [], 'TotalRecordCount': 0})), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const music = Library(serverId: 'j', id: 'M', title: 'Music', kind: LibraryKind.music);
    await jf.libraryItems(music, query: const LibraryQuery(
        view: LibraryView.tracks, sort: SortField.plays, descending: true,
        filters: {'genre': [FilterValue('g1', 'Rock')]}));
    expect(calls.last, allOf(containsPair('path', '/Items'), containsPair('includeItemTypes', 'Audio'),
        containsPair('recursive', true), containsPair('sortBy', 'PlayCount,SortName'),
        containsPair('sortOrder', 'Descending'), containsPair('genreIds', 'g1')));
    final cats = await jf.filterCategories(music, view: LibraryView.tracks);
    expect(cats.map((c) => c.id), ['genre', 'year']);
  });

  test('Plex counts what sorts before a letter, in the same list', () async {
    final uris = <Uri>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        uris.add(o.uri);
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode({
          'MediaContainer': {'totalSize': 42, 'size': 0}})), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'),
        dio: dio);
    const music = Library(serverId: 'p', id: '7', title: 'Music', kind: LibraryKind.music);
    expect(await plex.countBefore(music, 'R',
        query: const LibraryQuery(view: LibraryView.artists)), 42);
    expect(uris.last.path, '/library/sections/7/all');
    expect(uris.last.queryParameters, allOf(containsPair('type', '8'),
        containsPair('titleSort<<', 'R'), containsPair('X-Plex-Container-Size', '0')));
    await plex.countBefore(music, 'R', query: const LibraryQuery(
        view: LibraryView.tracks, filters: {'genre': [FilterValue('6', 'Rock')]}));
    expect(uris.last.queryParameters, allOf(containsPair('type', '10'),
        containsPair('genre', '6'), containsPair('titleSort<<', 'R')));
    // Album counts are off on real servers; the rest are exact.
    expect(plex.exactCounts(music, const LibraryQuery()), isFalse);
    expect(plex.exactCounts(music, const LibraryQuery(view: LibraryView.artists)), isTrue);
    expect(plex.exactCounts(music, const LibraryQuery(view: LibraryView.tracks)), isTrue);
    // Movies and shows weren't checked on a real server: never dimmed up front.
    const movies = Library(serverId: 'p', id: '1', title: 'Movies', kind: LibraryKind.movies);
    expect(plex.exactCounts(movies, const LibraryQuery()), isFalse);
    // Inexact counts: every letter is offered, nothing asked.
    uris.clear();
    expect(await plex.lettersPresent(music, query: const LibraryQuery(), total: 3000),
        letterKeys.toSet());
    expect(uris, isEmpty);
  });

  test('Jellyfin counts what sorts before a letter, in the same list', () async {
    final calls = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add({'path': o.path, ...o.queryParameters});
        h.resolve(Response(requestOptions: o,
            data: jsonDecode(jsonEncode({'Items': [], 'TotalRecordCount': 17})), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const music = Library(serverId: 'j', id: 'M', title: 'Music', kind: LibraryKind.music);
    expect(await jf.countBefore(music, 'R', query: const LibraryQuery(
        view: LibraryView.tracks, filters: {'genre': [FilterValue('g1', 'Rock')]})), 17);
    expect(calls.last, allOf(containsPair('path', '/Items'), containsPair('includeItemTypes', 'Audio'),
        containsPair('nameLessThan', 'R'), containsPair('limit', 0), containsPair('genreIds', 'g1')));
    await jf.countBefore(music, 'R', query: const LibraryQuery(view: LibraryView.artists));
    expect(calls.last, allOf(containsPair('path', '/Artists/AlbumArtists'),
        containsPair('nameLessThan', 'R')));
    // Not checked on a real Jellyfin yet (case of SortName vs the letter):
    // nothing dimmed up front.
    expect(jf.exactCounts(music, const LibraryQuery()), isFalse);
  });

  test('Demo lists songs and sorts by plays', () async {
    final demo = DemoBackend(demoServer);
    final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
    final all = await demo.libraryItems(music, limit: 500,
        query: const LibraryQuery(view: LibraryView.tracks));
    expect(all.items, isNotEmpty);
    expect(all.items.every((t) => t.kind == MediaKind.track), isTrue);
    expect(all.total, all.items.length);
    final titles = all.items.map((t) => t.title).toList();
    expect(titles, [...titles]..sort());
    await demo.setPlayed(all.items.last, true);
    final top = await demo.libraryItems(music,
        query: const LibraryQuery(view: LibraryView.tracks, sort: SortField.plays, descending: true));
    expect(top.items.first.id, all.items.last.id);
  });

  // The car's Genres: artist genres (verified on the user's PMS 2026-11-20:
  // 21 clean artist genres vs 190 album ones), albums/songs by artist.genre.
  test('Plex genre reads use artist genres', () async {
    final uris = <Uri>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        uris.add(o.uri);
        final q = o.queryParameters;
        final data = switch (o.path) {
          '/library/sections/7/genre' => {'MediaContainer': {'Directory': [
              {'key': '35408', 'title': 'blues'}, {'key': '36814', 'title': 'Pop/Rock'}]}},
          _ when '${q['X-Plex-Container-Size']}' == '0' => {'MediaContainer': {'size': 0, 'totalSize': 9}},
          _ => {'MediaContainer': {'totalSize': 3, 'Metadata': [
              {'ratingKey': '1', 'type': 'track', 'title': 'Crossroads', 'grandparentTitle': 'Bessie Smith'},
              {'ratingKey': '2', 'type': 'track', 'title': 'Soul Man', 'grandparentTitle': 'The Blues Brothers'},
              {'ratingKey': '3', 'type': 'track', 'title': 'Badge', 'grandparentTitle': 'Cream'},
            ]}},
        };
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'),
        dio: dio);
    const music = Library(serverId: 'p', id: '7', title: 'Music', kind: LibraryKind.music);

    final genres = await plex.musicGenres(music);
    expect(genres.map((g) => (g.id, g.title)), [('35408', 'blues'), ('36814', 'Pop/Rock')]);
    expect(uris.last.path, '/library/sections/7/genre');
    expect(uris.last.queryParameters['type'], '8');

    const blues = FilterValue('35408', 'blues');
    expect(await plex.genreTrackCount(music, blues), 9);
    expect(uris.last.queryParameters,
        allOf(containsPair('type', '10'), containsPair('artist.genre', '35408'),
            containsPair('X-Plex-Container-Size', '0')));

    final songs = await plex.genreSongs(music, blues);
    expect(songs.map((a) => a.title), ['Crossroads', 'Soul Man', 'Badge']);
    expect(uris.last.queryParameters,
        allOf(containsPair('type', '10'), containsPair('artist.genre', '35408'),
            containsPair('sort', 'artist.titleSort'), containsPair('X-Plex-Container-Size', '500')));

    // An artist letter: the A–Z rules on the artist ("The Blues Brothers"
    // under B), same filter; verified on the user's PMS 2026-11-21.
    final underB = await plex.genreSongs(music, blues, artistLetter: 'B');
    expect(underB.map((a) => a.title), ['Crossroads', 'Soul Man']);
    expect(uris.last.queryParameters,
        allOf(containsPair('type', '10'), containsPair('artist.genre', '35408'),
            containsPair('sort', 'artist.titleSort'), isNot(contains('title<'))));
    expect(uris.last.queryParameters['artist.title<'], startsWith('B,The B'));

    await plex.genreTracks(music, blues);
    expect(uris.last.queryParameters,
        allOf(containsPair('type', '10'), containsPair('artist.genre', '35408'),
            containsPair('sort', 'random'), containsPair('X-Plex-Container-Size', '200')));
  });

  test('Plex genre ids from older servers\' keys', () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        h.resolve(Response(requestOptions: o, statusCode: 200, data: jsonDecode(jsonEncode(
            {'MediaContainer': {'Directory': [
              {'key': '35408', 'title': 'Blues'},
              {'key': '/library/sections/7/all?genre=36814', 'title': 'Pop/Rock'},
              {'key': '/library/sections/7/all?type=8&artist.genre=4', 'title': 'Jazz'},
              {'key': '/library/sections/7/genre/12', 'title': 'Folk'},
              {'key': '', 'title': 'Empty'},
            ]}}))));
      }));
    final plex = PlexBackend(
        const ServerConfig(id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'),
        dio: dio);
    const music = Library(serverId: 'p', id: '7', title: 'Music', kind: LibraryKind.music);
    final genres = await plex.musicGenres(music);
    expect(genres.map((g) => (g.id, g.title)),
        [('35408', 'Blues'), ('36814', 'Pop/Rock'), ('4', 'Jazz'), ('12', 'Folk')]);
  });

  test('Jellyfin genre reads', () async {
    final calls = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add({'path': o.path, ...o.queryParameters});
        final data = switch (o.path) {
          '/MusicGenres' => {'Items': [{'Id': 'g1', 'Name': 'Jazz'}, {'Id': 'g2', 'Name': 'Rock'}]},
          _ => {'Items': [], 'TotalRecordCount': 42},
        };
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const music = Library(serverId: 'j', id: 'M', title: 'Music', kind: LibraryKind.music);
    final genres = await jf.musicGenres(music);
    expect(genres.map((g) => (g.id, g.title)), [('g1', 'Jazz'), ('g2', 'Rock')]);
    expect(calls.last['parentId'], 'M');

    const jazz = FilterValue('g1', 'Jazz');
    expect(await jf.genreTrackCount(music, jazz), 42);
    expect(calls.last, allOf(containsPair('path', '/Items'), containsPair('includeItemTypes', 'Audio'),
        containsPair('genreIds', 'g1'), containsPair('recursive', true), containsPair('limit', 0)));

    await jf.genreSongs(music, jazz);
    expect(calls.last, allOf(containsPair('includeItemTypes', 'Audio'), containsPair('genreIds', 'g1'),
        containsPair('sortBy', 'AlbumArtist,Album,ParentIndexNumber,IndexNumber'),
        containsPair('limit', 500)));
    // A letter reads page by page and keeps that letter's artists.
    await jf.genreSongs(music, jazz, artistLetter: 'B');
    expect(calls.last, allOf(containsPair('limit', 1000), containsPair('startIndex', 0)));

    await jf.genreTracks(music, jazz);
    expect(calls.last, allOf(containsPair('includeItemTypes', 'Audio'), containsPair('genreIds', 'g1'),
        containsPair('sortBy', 'Random'), containsPair('limit', 200)));
  });

  test("Jellyfin: a big genre's late artist letter isn't cut off", () async {
    // 3,000 songs by artist: 2,500 by Abba, then 500 by Zappa.
    final songs = [
      for (var i = 0; i < 3000; i++)
        {'Id': 's$i', 'Name': 'Song $i', 'Type': 'Audio', 'AlbumArtist': i < 2500 ? 'Abba' : 'Zappa'},
    ];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        final q = o.queryParameters;
        final start = asInt(q['startIndex']) ?? 0;
        final limit = asInt(q['limit']) ?? songs.length;
        h.resolve(Response(requestOptions: o, statusCode: 200, data: jsonDecode(jsonEncode({
          'Items': songs.skip(start).take(limit).toList(),
          'TotalRecordCount': songs.length,
        }))));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const music = Library(serverId: 'j', id: 'M', title: 'Music', kind: LibraryKind.music);
    final z = await jf.genreSongs(music, const FilterValue('g', 'Rock'), artistLetter: 'Z');
    expect(z, hasLength(500));
    expect(z.every((t) => t.grandparentTitle == 'Zappa'), isTrue);
  });

  test('Demo has music genres', () async {
    final demo = DemoBackend(demoServer);
    final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
    final genres = await demo.musicGenres(music);
    expect(genres, isNotEmpty);
    final seen = <String>{};
    for (final g in genres) {
      final songs = await demo.genreSongs(music, g);
      expect(songs, isNotEmpty, reason: g.title);
      expect(await demo.genreTrackCount(music, g), songs.length);
      // Each song in exactly one demo genre.
      for (final t in songs) {
        expect(seen.add(t.id), isTrue, reason: t.title);
      }
      final shuffled = await demo.genreTracks(music, g);
      expect(shuffled.map((t) => t.id).toSet(), songs.map((t) => t.id).toSet());
    }
    // Letters: songs of artists under 'M' only (Mara Quill).
    final indie = genres.firstWhere((g) => g.title == 'Indie');
    final m = await demo.genreSongs(music, indie, artistLetter: 'M');
    expect(m, hasLength(8));
    expect(m.every((t) => t.grandparentTitle == 'Mara Quill'), isTrue);
    expect(await demo.genreSongs(music, indie, artistLetter: 'P'), hasLength(8)); // The Paper…
  });

  test('Jellyfin applies filters with or within, and across', () async {
    final calls = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        calls.add({'path': o.path, ...o.queryParameters});
        final data = switch (o.path) {
          '/Genres' => {'Items': [{'Id': 'g1', 'Name': 'Crime'}, {'Id': 'g2', 'Name': 'Drama'}]},
          '/Items/Filters' => {'Years': [1995, 1990], 'OfficialRatings': ['PG', 'R']},
          '/Persons' => {'Items': [{'Id': 'p1', 'Name': 'Al Pacino'}]},
          _ => {'Items': [], 'TotalRecordCount': 0},
        };
        h.resolve(Response(requestOptions: o, data: jsonDecode(jsonEncode(data)), statusCode: 200));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const lib = Library(serverId: 'j', id: 'L1', title: 'Movies', kind: LibraryKind.movies);
    final cats = await jf.filterCategories(lib);
    expect(cats.map((c) => c.id), ['genre', 'year', 'rating', 'studio', 'person']);
    final genres = await jf.filterValues(lib, cats[0]);
    expect(genres.map((v) => v.title), ['Crime', 'Drama']);
    expect(calls.last['parentId'], 'L1');
    final years = await jf.filterValues(lib, cats[1]);
    expect(years.map((v) => v.id), ['1995', '1990']);
    final people = await jf.filterValues(lib, cats[4], search: 'pac');
    expect(people.single.title, 'Al Pacino');
    expect(calls.last['searchTerm'], 'pac');

    await jf.libraryItems(lib, query: const LibraryQuery(filters: {
      'genre': [FilterValue('g1', 'Crime'), FilterValue('g2', 'Drama')],
      'year': [FilterValue('1995', '1995')],
      'rating': [FilterValue('R', 'R'), FilterValue('PG', 'PG')],
      'person': [FilterValue('p1', 'Al Pacino')],
    }));
    final q = calls.last;
    // Id lists are comma-separated (a '|' makes Jellyfin drop the filter);
    // only ratings use '|'.
    expect(q['genreIds'], 'g1,g2');
    expect(q['years'], '1995');
    expect(q['officialRatings'], 'R|PG');
    expect(q['personIds'], 'p1');

    // The Artists view of a music library isn't filtered.
    const music = Library(serverId: 'j', id: 'M', title: 'Music', kind: LibraryKind.music);
    await jf.libraryItems(music, query: const LibraryQuery(
        view: LibraryView.artists, filters: {'genre': [FilterValue('g1', 'Rock')]}));
    expect(calls.last.containsKey('genreIds'), isFalse);
  });

  test('demo filters by genre and year', () async {
    final demo = DemoBackend(demoServer);
    const lib = Library(serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies);
    final cats = await demo.filterCategories(lib);
    expect(cats.map((c) => c.title), ['Genre', 'Year']);
    final genres = await demo.filterValues(lib, cats[0]);
    expect(genres.map((v) => v.title), containsAll(['Comedy', 'Drama']));
    final page = await demo.libraryItems(lib, query: const LibraryQuery(filters: {
      'genre': [FilterValue('Comedy', 'Comedy'), FilterValue('Drama', 'Drama')],
      'year': [FilterValue('2023', '2023')],
    }));
    // By sort title, as servers do: "The Cartographer" sorts as "Cartographer".
    expect(page.items.map((i) => i.title), ['The Cartographer', 'Static Bloom']);
  });

  testWidgets('TV: filter the All grid by two genres and a year, then remove',
      (tester) async {
    await _pump(tester, const Size(1920, 1080), tv: true);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    bool shown(String title) => find.text(title).evaluate().isNotEmpty;

    // As with the remote: focus Filter, then OK.
    Focus.of(tester.element(find.text('Filter'))).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    // The panel opens on its first category, focused for the remote.
    final focused = FocusManager.instance.primaryFocus?.context;
    expect(focused?.findAncestorWidgetOfExactType<ListTile>(), isNotNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.select); // Genre
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Comedy'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Drama'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape); // back to categories
    await tester.pumpAndSettle();
    expect(find.text('Comedy, Drama'), findsOneWidget); // what's ticked
    await tester.tap(find.widgetWithText(ListTile, 'Year'));
    await tester.pumpAndSettle();
    String? focusedRow() => FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<ListTile>()
        ?.title
        .toString();
    // Years run newest first; walk down to 2023 with the remote and tick
    // it: the row stays where it is and keeps focus.
    final years = (await DemoBackend(demoServer).filterValues(
            const Library(serverId: 'demo', id: 'movies', title: 'Movies',
                kind: LibraryKind.movies),
            const FilterCategory('year', 'Year')))
        .map((v) => v.title)
        .toList();
    for (var i = 0; i < years.indexOf('2023'); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(focusedRow(), contains('"2023"'));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(focusedRow(), contains('"2023"'));
    // …and stays in place: Up reaches the year that was above it.
    final above = years[years.indexOf('2023') - 1];
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(focusedRow(), contains('"$above"'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape); // close the panel
    await tester.pumpAndSettle();

    expect(find.text('Filter (3)'), findsOneWidget);
    for (final chip in ['Comedy', 'Drama', '2023']) {
      expect(find.widgetWithText(InputChip, chip), findsOneWidget);
    }
    // (Comedy or Drama) and 2023.
    expect(shown('Static Bloom'), isTrue);
    expect(shown('The Cartographer'), isTrue);
    expect(shown('The Long Tide'), isFalse);

    // The chip's own focus sits inside it: look up from its label.
    Focus.of(tester.element(find.descendant(
            of: find.widgetWithText(InputChip, 'Drama'),
            matching: find.text('Drama'))))
        .requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, 'Drama'), findsNothing);
    // The remote lands on Filter, not on the first movie.
    expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<ActionChip>(),
        isNotNull);
    expect(shown('Static Bloom'), isFalse);
    expect(shown('The Cartographer'), isTrue);

    await tester.tap(find.text('Clear all'));
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNothing);
    expect(find.text('Filter'), findsOneWidget);
  });

  testWidgets('TV: a searchable category focuses its search and searches locally',
      (tester) async {
    final demo = _CountingDemo(demoServer);
    Artwork.network = false;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final storage = await _storage();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        storageProvider.overrideWithValue(storage),
        deviceIsTvProvider.overrideWithValue(true),
        backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': demo}),
      ],
      retry: (_, _) => null,
      child: const MarqueeApp(),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    Focus.of(tester.element(find.text('Filter'))).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select); // Genre (searchable here)
    await tester.pumpAndSettle();
    final w = FocusManager.instance.primaryFocus?.context?.widget;
    expect(w is Focus && w.debugLabel == 'EditableText', isTrue,
        reason: 'the search box takes focus');
    await tester.enterText(find.byType(TextField).last, 'com');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'Comedy'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Drama'), findsNothing);
    expect(demo.valueCalls, 1); // one full list, searched in the app
  });

  testWidgets('filters that match nothing say so and can be cleared',
      (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Libraries').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Movies').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Filter'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Genre'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Sci-Fi'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back').last); // the panel's, not the page's
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Year'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '2023'));
    await tester.pumpAndSettle();
    // Back steps out of the category, then closes the panel.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Nothing matches these filters'), findsOneWidget);
    // Tapping the "Clear all" chip doesn't reach its onPressed in this test
    // harness (the chip row lives inside a wrapped sliver), so activate it
    // directly instead — the same path the remote's Select takes on TV.
    final clearAll = tester.widget(find.byType(TextButton).first) as TextButton;
    clearAll.onPressed!();
    await tester.pumpAndSettle();
    expect(find.text('Nothing matches these filters'), findsNothing);
  });

  test('library sort and filters survive a restart; removing a server forgets them',
      () async {
    final store = MemoryStore();
    final a = AppStorage(store);
    await a.load();
    const q = LibraryQuery(sort: SortField.added, descending: true, unwatchedOnly: true,
        filters: {'genre': [FilterValue('6', 'Action')], 'decade': [FilterValue('1990', '1990s')]});
    await a.saveSettings(const AppSettings(libraryQueries: {'p/1': q}));
    final b = AppStorage(store);
    await b.load();
    final back = b.settings.libraryQueries['p/1']!;
    expect(back, q);
    expect(back.filters['genre']!.single.title, 'Action'); // chips keep names
    expect(b.settings.copyWith(trueBlack: true).libraryQueries, hasLength(1));

    await b.saveServers(const [ServerConfig(id: 'p', kind: ServerKind.plex,
        name: 'P', baseUrl: 'http://127.0.0.1:9', token: 't')]);
    final container = ProviderContainer(
        overrides: [storageProvider.overrideWithValue(b)], retry: (_, _) => null);
    addTearDown(container.dispose);
    await container.read(serversProvider.notifier).remove('p');
    expect(container.read(settingsProvider).libraryQueries, isEmpty);
  });

  test('saving a library filter leaves the Seerr client alone', () async {
    final storage = await _storage();
    await storage.saveSettings(
        const AppSettings(seerrUrl: 'http://seerr', seerrApiKey: 'k'));
    final container = ProviderContainer(
        overrides: [storageProvider.overrideWithValue(storage)],
        retry: (_, _) => null);
    addTearDown(container.dispose);
    final sub = container.listen(seerrProvider, (_, _) {});
    addTearDown(sub.close);
    final before = container.read(seerrProvider);
    expect(before, isNotNull);
    container.read(settingsProvider.notifier).change((s) => s.copyWith(
        libraryQueries: {'demo/movies': const LibraryQuery(unwatchedOnly: true)}));
    // A filter tick must not rebuild Seerr (and refetch Explore behind you).
    expect(identical(container.read(seerrProvider), before), isTrue);
    container.read(settingsProvider.notifier)
        .change((s) => s.copyWith(seerrApiKey: 'other'));
    expect(identical(container.read(seerrProvider), before), isFalse);
  });

  test('a damaged saved library filter is skipped, not fatal', () {
    final s = AppSettings.fromJson({
      'libraryQueries': {
        'p/1': {'sort': 'added', 'filters': 'oops'},
        'p/2': 'oops',
        'p/3': {'filters': {'genre': [{'id': '6', 'title': 'Action'}]}},
      },
    }, const {});
    expect(s.libraryQueries.keys, ['p/1', 'p/3']);
    expect(s.libraryQueries['p/1']!.sort, SortField.added);
    expect(s.libraryQueries['p/3']!.filterCount, 1);
  });

  testWidgets('a library keeps its filters after the app restarts',
      (tester) async {
    Artwork.network = false;
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = await _storage();
    Future<void> launch() async {
      await tester.pumpWidget(const SizedBox()); // the old app goes away
      await tester.pumpWidget(ProviderScope(
        overrides: [
          storageProvider.overrideWithValue(storage),
          deviceIsTvProvider.overrideWithValue(false),
        ],
        retry: (_, _) => null,
        child: const MarqueeApp(),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Libraries').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Movies').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
      await tester.pumpAndSettle();
    }

    await launch();
    await tester.tap(find.text('Filter'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Genre'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Comedy'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Filter (1)'), findsOneWidget);

    await launch(); // "restart"
    expect(find.text('Filter (1)'), findsOneWidget);
    expect(find.widgetWithText(InputChip, 'Comedy'), findsOneWidget);
  });

  test('home or away is decided from the server address', () {
    for (final home in [
      'http://192.168.1.20:32400', 'http://10.0.0.5:8096',
      'https://172.20.1.2:8920', 'http://localhost:8096', 'http://nas:8096',
      'http://media.local:8096', 'http://100.101.1.2:32400',
      'https://192-168-1-10.abc123def.plex.direct:32400',
      'http://[fd00::1]:8096',
    ]) {
      expect(isLocalAddress(home), isTrue, reason: home);
    }
    for (final away in [
      'https://jellyfin.example.com', 'http://203.0.113.9:32400',
      'https://203-0-113-9.abc123def.plex.direct:32400',
      'https://172.32.0.1', 'http://[2001:db8::1]:8096',
    ]) {
      expect(isLocalAddress(away), isFalse, reason: away);
    }
  });

  test('home/away quality: old saves apply one choice to both', () {
    final old = AppSettings.fromJson({'maxBitrateKbps': 8000}, const {});
    expect((old.maxBitrateKbps, old.remoteMaxBitrateKbps), (8000, 8000));
    final both = AppSettings.fromJson(
        {'maxBitrateKbps': null, 'remoteMaxBitrateKbps': 4000}, const {});
    expect(both.maxBitrateFor(local: true), isNull);
    expect(both.maxBitrateFor(local: false), 4000);
    final round = AppSettings.fromJson(
        const AppSettings(remoteMaxBitrateKbps: 2000).toJson(), const {});
    expect((round.maxBitrateKbps, round.remoteMaxBitrateKbps), (null, 2000));
  });

  test('Plex treats the quality as a maximum', () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) =>
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {'MediaContainer': {}}))));
    final plex = PlexBackend(const ServerConfig(id: 'p', kind: ServerKind.plex,
        name: 'P', baseUrl: 'http://h', token: 't'), dio: dio);
    final movie = plex.parse({
      'ratingKey': '42', 'type': 'movie', 'title': 'Heat',
      'Media': [
        {'id': 1, 'bitrate': 6000, 'Part': [
          {'id': 5, 'key': '/library/parts/5/file.mkv',
           'Stream': [{'id': 9, 'streamType': 1, 'codec': 'h264'}]}
        ]}
      ],
    });
    Future<PlaybackSource> play(PlaybackRequest r) => plex.playback(movie, r);

    final fits = await play(const PlaybackRequest(maxBitrateKbps: 8000));
    expect(fits.method, PlayMethod.directPlay);
    final tooBig = await play(const PlaybackRequest(maxBitrateKbps: 4000));
    expect(tooBig.method, PlayMethod.transcode);
    expect(Uri.parse(tooBig.url).queryParameters['maxVideoBitrate'], '4000');
    final forced = await play(const PlaybackRequest(forceTranscode: true));
    expect(forced.method, PlayMethod.transcode);
    expect(Uri.parse(forced.url).queryParameters['maxVideoBitrate'], '20000');
    plex.dispose();
  });

  test('Jellyfin keeps direct play allowed under a maximum', () async {
    final bodies = <Map<String, dynamic>>[];
    var serverSaysDirect = true;
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        bodies.add(o.data as Map<String, dynamic>);
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'PlaySessionId': 's',
          'MediaSources': [
            {'Id': 'm1', 'SupportsDirectPlay': serverSaysDirect,
             'SupportsDirectStream': false,
             'TranscodingUrl': '/videos/m1/master.m3u8?x=1'}
          ],
        }));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const movie = MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie,
        title: 'Heat');

    final under = await jf.playback(movie, const PlaybackRequest(maxBitrateKbps: 8000));
    expect(bodies.last['EnableDirectPlay'], isTrue);
    expect(bodies.last['MaxStreamingBitrate'], 8000000);
    expect(under.method, PlayMethod.directPlay);

    serverSaysDirect = false; // file is over the limit
    final over = await jf.playback(movie, const PlaybackRequest(maxBitrateKbps: 2000));
    expect(over.method, PlayMethod.transcode);
    expect(over.url, 'http://jf/videos/m1/master.m3u8?x=1');

    serverSaysDirect = true;
    final forced = await jf.playback(movie, const PlaybackRequest(forceTranscode: true));
    expect(bodies.last['EnableDirectPlay'], isFalse);
    expect(bodies.last['MaxStreamingBitrate'], 20000000);
    expect(forced.method, PlayMethod.transcode);
  });

  testWidgets('away-from-home quality is its own setting', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Maximum quality away from home'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('720p · 4 Mbps').last);
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    final s = container.read(settingsProvider);
    expect((s.maxBitrateKbps, s.remoteMaxBitrateKbps), (null, 4000));
    expect(find.text('Original (no limit)'), findsOneWidget); // home unchanged
  });

  test('HD only: Plex converts HDR and 4K to 1080p, leaves HD alone',
      () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://h'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) =>
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {'MediaContainer': {}}))));
    final plex = PlexBackend(const ServerConfig(id: 'p', kind: ServerKind.plex,
        name: 'P', baseUrl: 'http://h', token: 't'), dio: dio);
    MediaItem movie(String id, {required int w, required int h,
            bool dv = false, int kbps = 15000}) =>
        plex.parse({
          'ratingKey': id, 'type': 'movie', 'title': id,
          'Media': [
            {'id': 1, 'bitrate': kbps, 'width': w, 'height': h, 'Part': [
              {'id': 5, 'key': '/library/parts/5/file.mkv', 'Stream': [
                {'id': 9, 'streamType': 1, 'codec': 'hevc',
                 'DOVIPresent': dv, if (!dv && w > 1920) 'colorTrc': 'smpte2084'}
              ]}
            ]}
          ],
        });
    const hdOnly = PlaybackRequest(sdrOnly: true);
    Map<String, String> q(PlaybackSource s) => Uri.parse(s.url).queryParameters;

    final hd = await plex.playback(movie('hd', w: 1920, h: 1080), hdOnly);
    expect(hd.method, PlayMethod.directPlay);

    final dvHd = await plex.playback(movie('dv', w: 1920, h: 1080, dv: true), hdOnly);
    expect(dvHd.method, PlayMethod.transcode);
    expect(q(dvHd)['videoResolution'], '1920x1080');

    final uhd = await plex.playback(
        movie('uhd', w: 3840, h: 2160, kbps: 60000),
        const PlaybackRequest(sdrOnly: true, maxBitrateKbps: 40000));
    expect(uhd.method, PlayMethod.transcode);
    expect((q(uhd)['videoResolution'], q(uhd)['maxVideoBitrate']),
        ('1920x1080', '20000'));

    // With HDR allowed, the same 4K file plays untouched under no limit.
    final allowed = await plex.playback(
        movie('uhd2', w: 3840, h: 2160, kbps: 60000), const PlaybackRequest());
    expect(allowed.method, PlayMethod.directPlay);
    plex.dispose();
  });

  test('HD only: Jellyfin profile limits direct play to SDR 1080p', () async {
    final bodies = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        bodies.add(o.data as Map<String, dynamic>);
        h.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'MediaSources': [
            {'Id': 'm1', 'SupportsDirectPlay': true}
          ],
        }));
      }));
    final jf = JellyfinBackend(
        const ServerConfig(id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio);
    const movie = MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie,
        title: 'Heat');
    List<dynamic> codecProfiles() =>
        (bodies.last['DeviceProfile'] as Map)['CodecProfiles'] as List;

    await jf.playback(movie, const PlaybackRequest());
    expect(codecProfiles(), isEmpty);
    await jf.playback(movie, const PlaybackRequest(sdrOnly: true));
    final conditions = (codecProfiles().single as Map)['Conditions'] as List;
    expect(
        conditions.map((c) => '${c['Property']} ${c['Condition']} ${c['Value']}'),
        ['VideoRangeType EqualsAny SDR', 'Width LessThanEqual 1920',
         'Height LessThanEqual 1080']);
  });

  test('HD only: demo 4K converts; setting saves and defaults on', () async {
    expect(const AppSettings().allowHdr, isTrue);
    expect(AppSettings.fromJson(const {}, const {}).allowHdr, isTrue);
    final off = AppSettings.fromJson(
        const AppSettings(allowHdr: false).toJson(), const {});
    expect(off.allowHdr, isFalse);

    final demo = DemoBackend(demoServer);
    final uhd = (await demo.search('The Long Tide')).first; // a 4K title
    final full = await demo.item(uhd.id);
    expect(full.versions.first.beyondHd, isTrue);
    expect((await demo.playback(full, const PlaybackRequest())).method,
        PlayMethod.directPlay);
    expect(
        (await demo.playback(full, const PlaybackRequest(sdrOnly: true)))
            .method,
        PlayMethod.transcode);
  });

  testWidgets('Play HDR and 4K can be turned off in Settings', (tester) async {
    await _pump(tester, const Size(1440, 900));
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Play HDR and 4K'), 200,
        scrollable: find.byType(Scrollable).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Play HDR and 4K'));
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
    expect(container.read(settingsProvider).allowHdr, isFalse);
  });

  test('backend errors reach the user verbatim', () {
    expect(friendlyError(const BackendException('That PIN wasn\'t right.')),
        'That PIN wasn\'t right.');
  });

  group('Player subtitle & transcode bugs', () {
    test('Plex transcode calls decision before start.m3u8 and ignores 404 on stop', () async {
      final paths = <String>[];
      final dio = Dio(BaseOptions(baseUrl: 'http://plex'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          paths.add('${o.method} ${o.path}');
          if (o.path == '/video/:/transcode/universal/stop') {
            return h.reject(DioException(
              requestOptions: o,
              response: Response(requestOptions: o, statusCode: 404),
              type: DioExceptionType.badResponse,
            ));
          }
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {'MediaContainer': {}}));
        }));
      final plex = PlexBackend(
        const ServerConfig(
            id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://plex', token: 'tok'),
        dio: dio,
      );
      final movie = plex.parse({
        'ratingKey': '18574',
        'type': 'movie',
        'title': 'Mortal Kombat',
        'Media': [
          {
            'id': 82056,
            'bitrate': 2827,
            'Part': [
              {
                'id': 82170,
                'key': '/library/parts/82170/file.mp4',
                'Stream': [
                  {'id': 203035, 'streamType': 1, 'codec': 'h264'},
                  {'id': 203040, 'streamType': 2, 'codec': 'aac', 'selected': true},
                ],
              }
            ],
          }
        ],
      });

      final src = await plex.playback(movie, const PlaybackRequest(maxBitrateKbps: 1500));
      expect(src.method, PlayMethod.transcode);
      expect(paths, contains('GET /video/:/transcode/universal/decision'));

      // Stopping a session PMS already whacked on timeline(stopped) returns 404:
      // reportProgress must not throw.
      await plex.reportProgress(movie, src, const Duration(minutes: 5), PlayState.stopped);
    });

    testWidgets('selecting Off on a transcoded movie with no subtitles does not reload',
        (tester) async {
      final vp = FakeVideoPlayer();
      final tracker = _TrackingDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': tracker}),
      ]);
      final container = ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      container
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(maxBitrateKbps: 1500));

      final movies = await tracker.libraryItems(
          const Library(serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 90));
      await tester.pump();

      expect(vp.opens.length, 1);

      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      // Off is already selected and autofocused; pressing Select must just close
      // the panel and keep the current stream playing.
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(vp.opens.length, 1);
      expect(find.text('Can\'t play this'), findsNothing);
    });

    testWidgets('reloading a stream stops the previous session first', (tester) async {
      final vp = FakeVideoPlayer();
      final tracker = _TrackingDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': tracker}),
      ]);
      final movies = await tracker.libraryItems(
          const Library(serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 90));
      await tester.pump();

      tracker.events.clear();
      await tester.tap(find.byTooltip('Quality and playback'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('720p · 4 Mbps'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // The previous session must be stopped BEFORE playback() opens the next.
      expect(tracker.events, ['report:stopped', 'playback', 'report:started']);
    });

    testWidgets('mpv stream errors never leak raw URLs or tokens on screen',
        (tester) async {
      final vp = FakeVideoPlayer(autoStart: false);
      final tracker = _TrackingDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': tracker}),
      ]);
      final container = ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      container
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(maxBitrateKbps: 1500));

      final movies = await tracker.libraryItems(
          const Library(serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      vp.emitError('Failed to open https://192-168-1-5.abc.plex.direct:32400'
          '/video/:/transcode/universal/start.m3u8?path=%2Flibrary%2Fmetadata%2F18574'
          '&X-Plex-Token=SUPER_SECRET_TOKEN.');
      // A transcode gets a longer start window before it's called failed; wait
      // past it so the error dialog shows and we can check what it reveals.
      await tester.pump(const Duration(seconds: 46));

      expect(find.text('Can\'t play this'), findsOneWidget);
      expect(find.textContaining('SUPER_SECRET_TOKEN'), findsNothing);
      expect(find.textContaining('start.m3u8'), findsNothing);
    });
  });

  group('Subtitle search', () {
    test('Plex searches with ISO 639-1, sorts matches, and polls async download',
        () async {
      final calls = <(String, String, Map<String, dynamic>)>[];
      var metadataPolls = 0;
      final dio = Dio(BaseOptions(baseUrl: 'http://plex'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          calls.add((o.method, o.path, Map<String, dynamic>.of(o.queryParameters)));
          if (o.method == 'GET' && o.path == '/library/metadata/18574/subtitles') {
            if (o.queryParameters['language'] == 'ja') {
              return h.resolve(Response(
                requestOptions: o,
                statusCode: 200,
                data: jsonDecode(jsonEncode({
                  'MediaContainer': {'size': 0}
                })),
              ));
            }
            return h.resolve(Response(
              requestOptions: o,
              statusCode: 200,
              data: jsonDecode(jsonEncode({
                'MediaContainer': {
                  'size': 3,
                  'Stream': [
                    {
                      'id': 216472,
                      'key': '/library/streams/216472',
                      'streamType': 3,
                      'codec': 'srt',
                      'language': 'English',
                      'languageCode': 'eng',
                      'providerTitle': 'OpenSubtitles',
                      'score': '259',
                      'title': 'Low score release',
                    },
                    {
                      'id': 216476,
                      'key': '/library/streams/216476',
                      'streamType': 3,
                      'codec': 'srt',
                      'language': 'English',
                      'languageCode': 'eng',
                      'providerTitle': 'OpenSubtitles',
                      'score': '829678',
                      'title': 'High score release',
                      'hearingImpaired': true,
                    },
                    {
                      'id': 216477,
                      'key': '/library/streams/216477',
                      'streamType': 3,
                      'codec': 'srt',
                      'language': 'English',
                      'languageCode': 'eng',
                      'providerTitle': 'OpenSubtitles',
                      'score': '500',
                      'perfectMatch': true,
                      'title': 'Hash match release',
                    },
                  ],
                },
              })),
            ));
          }
          if (o.method == 'PUT' && o.path == '/library/metadata/18574/subtitles') {
            return h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
          }
          if (o.method == 'GET' && o.path == '/library/metadata/18574') {
            metadataPolls++;
            return h.resolve(Response(
              requestOptions: o,
              statusCode: 200,
              data: jsonDecode(jsonEncode({
                'MediaContainer': {
                  'Metadata': [
                    {
                      'ratingKey': '18574',
                      'type': 'movie',
                      'title': 'Mortal Kombat',
                      'Media': [
                        {
                          'id': 82056,
                          'Part': [
                            {
                              'id': 82170,
                              'key': '/library/parts/82170/file.mp4',
                              'Stream': [
                                {'id': 203035, 'streamType': 1, 'codec': 'h264'},
                                // Appears on the second poll once PMS finishes fetching it.
                                if (metadataPolls >= 2)
                                  {
                                    'id': 216477,
                                    'key': '/library/streams/216477',
                                    'streamType': 3,
                                    'codec': 'srt',
                                    'languageTag': 'eng',
                                    'displayTitle': 'English (SRT External)',
                                  },
                              ],
                            }
                          ],
                        }
                      ],
                    }
                  ],
                },
              })),
            ));
          }
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
        }));

      final plex = PlexBackend(
        const ServerConfig(
            id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://plex', token: 'tok'),
        dio: dio,
        subtitlePollDelay: Duration.zero,
      );
      const movie = MediaItem(
          serverId: 'p', id: '18574', kind: MediaKind.movie, title: 'Mortal Kombat');

      expect(plex.canSearchSubtitles(movie), isTrue);

      final empty = await plex.searchSubtitles(movie, language: 'jpn', versionId: '82056');
      expect(empty, isEmpty);
      expect(calls.last.$3['language'], 'ja');

      final found = await plex.searchSubtitles(movie, language: 'eng', versionId: '82056');
      expect(calls.last.$3['language'], 'en'); // PMS 500s on 'eng'
      expect(calls.last.$3['mediaItemID'], '82056');
      expect(found.map((s) => s.title).toList(), [
        'Hash match release',
        'High score release',
        'Low score release',
      ]);
      expect(found[1].hearingImpaired, isTrue);

      final stream = await plex.downloadSubtitle(movie, found.first, versionId: '82056');
      expect(metadataPolls, 2);
      expect(stream, isNotNull);
      expect(stream!.id, '216477');
      expect(stream.url, 'http://plex/library/streams/216477?X-Plex-Token=tok');

      final put = calls.firstWhere((c) => c.$1 == 'PUT');
      expect(put.$3, {
        'key': '/library/streams/216477',
        'codec': 'srt',
        'language': 'eng',
        'hearingImpaired': 0,
        'forced': 0,
        'providerTitle': 'OpenSubtitles',
        'mediaItemID': '82056',
        'transient': 0,
      });
    });

    test(
        'Plex refreshes transient subtitles wiped by subtitleStreamID=0 and recovers if selecting a vanished subtitle returns 400',
        () async {
      var transientAlive = true;
      final partPuts = <Map<String, dynamic>>[];
      final dio = Dio(BaseOptions(baseUrl: 'http://plex'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          if (o.method == 'GET' && o.path == '/library/metadata/18574') {
            return h.resolve(Response(
              requestOptions: o,
              statusCode: 200,
              data: jsonDecode(jsonEncode({
                'MediaContainer': {
                  'Metadata': [
                    {
                      'ratingKey': '18574',
                      'type': 'movie',
                      'title': 'Mortal Kombat',
                      'Media': [
                        {
                          'id': 82056,
                          'bitrate': 2827,
                          'width': 1920,
                          'height': 1080,
                          'Part': [
                            {
                              'id': 82170,
                              'key': '/library/parts/82170/file.mkv',
                              'Stream': [
                                {'id': 203039, 'streamType': 1, 'codec': 'h264'},
                                {
                                  'id': 203040,
                                  'streamType': 2,
                                  'codec': 'aac',
                                  'languageCode': 'eng',
                                  'displayTitle': 'English (AAC)',
                                  'selected': true,
                                },
                                if (transientAlive)
                                  {
                                    'id': 216911,
                                    'key': '/library/streams/216911',
                                    'streamType': 3,
                                    'codec': 'srt',
                                    'languageCode': 'eng',
                                    'displayTitle': 'English',
                                    'selected': true,
                                    'transient': '1',
                                  },
                              ],
                            }
                          ],
                        }
                      ],
                    }
                  ],
                },
              })),
            ));
          }
          if (o.method == 'PUT' && o.path == '/library/parts/82170') {
            partPuts.add(Map<String, dynamic>.from(o.queryParameters));
            final subId = '${o.queryParameters['subtitleStreamID'] ?? ''}';
            if (subId == '0') {
              // PMS immediately deletes transient=1 subtitles when cleared.
              transientAlive = false;
              return h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
            }
            if (subId == '216911' && !transientAlive) {
              return h.reject(DioException(
                requestOptions: o,
                response: Response(requestOptions: o, statusCode: 400, data: 'Bad Request'),
                type: DioExceptionType.badResponse,
              ));
            }
            return h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
          }
          return h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
        }));

      final plex = PlexBackend(
        const ServerConfig(
            id: 'p',
            kind: ServerKind.plex,
            name: 'P',
            baseUrl: 'http://plex',
            token: 'tok'),
        dio: dio,
      );

      // 1. Relaunch sequence: item() reads transient stream 216911, then
      //    playback(subtitleStreamId: '') sends subtitleStreamID=0, causing PMS
      //    to delete 216911. The returned PlaybackSource must NOT still list
      //    deleted stream 216911!
      final loaded = await plex.item('18574', kind: MediaKind.movie);
      expect(loaded.versions.single.subtitles.map((s) => s.id), ['216911']);

      final afterOff = await plex.playback(
        loaded,
        const PlaybackRequest(maxBitrateKbps: 1500, subtitleStreamId: ''),
      );
      expect(afterOff.subtitleStreams, isEmpty);

      // 2. Even if a client still held a stale reference to 216911 and asked
      //    for subtitleStreamId: '216911' after it vanished (400 from PMS),
      //    playback() recovers cleanly instead of throwing 400.
      partPuts.clear();
      final recovered = await plex.playback(
        loaded,
        const PlaybackRequest(
          maxBitrateKbps: 1500,
          audioStreamId: '203040',
          subtitleStreamId: '216911',
        ),
      );
      expect(recovered.method, PlayMethod.transcode);
      expect(recovered.subtitleStreams, isEmpty);
      expect(partPuts.first['subtitleStreamID'], '216911');
      expect(partPuts.last['subtitleStreamID'], 0);
      expect(partPuts.last['audioStreamID'], '203040');
    });

    test('Jellyfin searches RemoteSearch/Subtitles and downloads RemoteSubtitles',
        () async {
      final calls = <String>[];
      var downloaded = false;
      final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          calls.add('${o.method} ${o.path}');
          if (o.path == '/Items/m1/RemoteSearch/Subtitles/spa') {
            return h.resolve(Response(
              requestOptions: o,
              statusCode: 200,
              data: jsonDecode(jsonEncode([
                {
                  'Id': 'sub-a',
                  'Name': 'Movie.2024.WEB',
                  'Format': 'srt',
                  'ProviderName': 'OpenSubtitles',
                  'ThreeLetterISOLanguageName': 'spa',
                  'DownloadCount': 120,
                },
                {
                  'Id': 'sub-b',
                  'Name': 'Movie.2024.BluRay',
                  'Format': 'srt',
                  'ProviderName': 'OpenSubtitles',
                  'ThreeLetterISOLanguageName': 'spa',
                  'IsHashMatch': true,
                  'DownloadCount': 40,
                },
              ])),
            ));
          }
          if (o.method == 'POST' && o.path == '/Items/m1/RemoteSubtitles/sub-b') {
            downloaded = true;
            return h.resolve(Response(requestOptions: o, statusCode: 204));
          }
          if (o.method == 'GET' && o.path == '/Items/m1') {
            return h.resolve(Response(
              requestOptions: o,
              statusCode: 200,
              data: jsonDecode(jsonEncode({
                'Id': 'm1',
                'Type': 'Movie',
                'Name': 'Heat',
                'MediaSources': [
                  {
                    'Id': 'm1',
                    'MediaStreams': [
                      if (downloaded)
                        {
                          'Index': 3,
                          'Type': 'Subtitle',
                          'Codec': 'srt',
                          'Language': 'spa',
                          'DisplayTitle': 'Spanish (SRT)',
                          'IsExternal': true,
                          'IsTextSubtitleStream': true,
                        }
                    ],
                  }
                ],
              })),
            ));
          }
          h.resolve(Response(requestOptions: o, statusCode: 200, data: {}));
        }));

      final jf = JellyfinBackend(
        const ServerConfig(
            id: 'j', kind: ServerKind.jellyfin, name: 'J',
            baseUrl: 'http://jf', token: 't', userId: 'u'),
        dio: dio,
      );
      const movie = MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie, title: 'Heat');

      expect(jf.canSearchSubtitles(movie), isTrue);
      final list = await jf.searchSubtitles(movie, language: 'spa');
      expect(list.map((c) => c.id).toList(), ['sub-b', 'sub-a']);

      final attached = await jf.downloadSubtitle(movie, list.first);
      expect(calls, contains('POST /Items/m1/RemoteSubtitles/sub-b'));
      expect(attached, isNotNull);
      expect(attached!.url, 'http://jf/Videos/m1/m1/Subtitles/3/Stream.srt');
    });

    testWidgets(
        'TV D-pad: pauses during subtitle search, returns gracefully when none found, and can switch language to download',
        (tester) async {
      final vp = FakeVideoPlayer();
      final tracker = _TrackingDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': tracker}),
      ]);
      final container = ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      // Japanese returns 0 results in DemoBackend.
      container
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(subtitleLanguage: 'jpn'));

      final movies = await tracker.libraryItems(
          const Library(serverId: 'demo', id: 'movies', title: 'Movies', kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items[2]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 95));
      await tester.pump();

      // Open Audio and subtitles → arrow down from Off to Search for subtitles… → OK.
      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      expect(find.text('No subtitles on this video'), findsOneWidget);
      expect(find.text('Search for subtitles…'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      // Player paused while searching; empty state focuses "Back to movie".
      expect(vp.calls, contains('pause'));
      expect(find.text('No subtitles found for Japanese'), findsOneWidget);
      expect(find.text('Back to movie'), findsOneWidget);

      // Pressing OK on "Back to movie" closes the panel and resumes the movie
      // cleanly with no reload and no error.
      vp.calls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('Search subtitles'), findsNothing);
      expect(vp.calls, contains('play'));
      expect(vp.opens.length, 1);
      expect(find.text('Can\'t play this'), findsNothing);

      // Open search again, switch language to English via SelectMenu, and
      // download the first subtitle with the remote.
      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Search for subtitles…'));
      await tester.pumpAndSettle();
      expect(find.text('No subtitles found for Japanese'), findsOneWidget);

      await tester.tap(find.text('Japanese'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('English').last);
      await tester.pumpAndSettle();

      expect(find.textContaining('BluRay'), findsOneWidget);
      // First result is autofocused: Select downloads it, applies the external
      // subtitle track, and resumes playback.
      vp.calls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(find.text('Search subtitles'), findsNothing);
      expect(
        vp.calls.any((c) => c.startsWith('sub:https://demo.invalid/subtitles/')),
        isTrue,
      );
      expect(vp.calls, contains('play'));
      await tester.pump(const Duration(seconds: 2)); // let flash timer finish
    });

    for (final (name, size) in [
      ('phone', const Size(390, 844)),
      ('desktop', const Size(1440, 900)),
    ]) {
      testWidgets(
          '$name: transcode download reloads stream and download failure stays in panel',
          (tester) async {
        final vp = FakeVideoPlayer();
        final failing = _FailingDownloadDemo();
        await _pump(tester, size, overrides: [
          videoPlayerFactoryProvider.overrideWithValue(() => vp),
          backendsProvider.overrideWithValue({'demo': failing}),
        ]);
        final container =
            ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
        container
            .read(settingsProvider.notifier)
            .change((s) => s.copyWith(maxBitrateKbps: 1500));

        final movies = await failing.libraryItems(const Library(
            serverId: 'demo',
            id: 'movies',
            title: 'Movies',
            kind: LibraryKind.movies));
        playItem(tester.element(find.byType(HomeScreen)), movies.items[3]);
        for (var i = 0; i < 5 && vp.opens.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(vp.opens, hasLength(1));
        vp.emitStarted(const Duration(minutes: 100));
        await tester.pump();

        await tester.tap(find.byTooltip('Audio and subtitles'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Search for subtitles…'));
        await tester.pumpAndSettle();

        // First attempt fails: panel stays open and shows the error snackbar.
        await tester.tap(find.textContaining('BluRay'));
        await tester.pumpAndSettle();
        expect(find.text('OpenSubtitles is temporarily unavailable.'),
            findsOneWidget);
        expect(find.text('Search subtitles'), findsOneWidget);

        // Second attempt succeeds: reloads the transcode stream with the new subtitle.
        failing.shouldFail = false;
        await tester.tap(find.textContaining('BluRay'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        vp.emitStarted(const Duration(minutes: 100));
        expect(failing.lastSubtitleId, isNotEmpty);
        await tester.pump(const Duration(seconds: 2));
      });
    }

    test('Jellyfin downloadSubtitle returns null when no new stream was attached',
        () async {
      final dio = Dio(BaseOptions(baseUrl: 'http://jf'))
        ..interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
          if (o.method == 'POST') {
            return h.resolve(Response(requestOptions: o, statusCode: 204));
          }
          return h.resolve(Response(
            requestOptions: o,
            statusCode: 200,
            data: jsonDecode(jsonEncode({
              'Id': 'm1',
              'Type': 'Movie',
              'Name': 'Heat',
              'MediaSources': [
                {
                  'Id': 'm1',
                  'MediaStreams': [
                    {
                      'Index': 2,
                      'Type': 'Subtitle',
                      'Codec': 'srt',
                      'Language': 'fra',
                      'DisplayTitle': 'French (SRT)',
                    }
                  ],
                }
              ],
            })),
          ));
        }));
      final jf = JellyfinBackend(
        const ServerConfig(
            id: 'j',
            kind: ServerKind.jellyfin,
            name: 'J',
            baseUrl: 'http://jf',
            token: 't',
            userId: 'u'),
        dio: dio,
      );
      // Unpopulated MediaItem (like from a list): must still snapshot existing
      // streams first and not return the pre-existing French track as "new".
      const bare =
          MediaItem(serverId: 'j', id: 'm1', kind: MediaKind.movie, title: 'Heat');
      const cand = SubtitleCandidate(
          id: 'sub-en', title: 'Heat.en', languageCode: 'eng');
      expect(await jf.downloadSubtitle(bare, cand), isNull);
      expect(iso639_1('fre'), 'fr');
      expect(iso639_1('ger'), 'de');
    });

    testWidgets(
        'burned-in transcode subtitles are not double-loaded in mpv, and panel timer + TV Back in SelectMenu behave cleanly',
        (tester) async {
      final vp = FakeVideoPlayer();
      final burned = _BurnedTranscodeDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': burned}),
      ]);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      container.read(settingsProvider.notifier).change(
          (s) => s.copyWith(maxBitrateKbps: 1500, subtitleLanguage: 'eng'));

      final movies = await burned.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(
        const Duration(minutes: 90),
        tracks: const Tracks(audio: [AudioTrack('1', 'English', 'eng')]),
      );
      await tester.pump();

      // Server burned the subtitle into the video stream: libmpv must NOT also
      // load the sidecar URL via sub-add.
      expect(vp.calls.where((c) => c.startsWith('sub:http')), isEmpty);

      // Open Audio and subtitles → Search for subtitles…; even if playing
      // emits true asynchronously, controls must NOT auto-hide after 5s while
      // SubtitleSearchPanel is open.
      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Search for subtitles…'));
      await tester.pumpAndSettle();
      vp.emitPlaying(true);
      await tester.pump(const Duration(seconds: 5));
      expect(find.byTooltip('Audio and subtitles', skipOffstage: false),
          findsOneWidget);
      final openerExcluded = tester
          .widgetList<ExcludeFocus>(find.ancestor(
            of: find.byTooltip('Audio and subtitles'),
            matching: find.byType(ExcludeFocus),
          ))
          .any((e) => e.excluding);
      expect(openerExcluded, isFalse);

      // Open the language SelectMenu with D-pad keys, then press Back: only
      // the dropdown closes, keeping SubtitleSearchPanel open!
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('Spanish'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Spanish'), findsNothing);
      expect(find.text('Search subtitles'), findsOneWidget);
    });

    testWidgets(
        'selecting a vanished transcode subtitle resets to Off with a notice and keeps playing',
        (tester) async {
      final vp = FakeVideoPlayer();
      final vanishing = _VanishingSubTranscodeDemo();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': vanishing}),
      ]);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      container
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(maxBitrateKbps: 1500));

      final movies = await vanishing.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 110));
      await tester.pump();

      // Stream vanishes on the server while the player still had it cached.
      vanishing.subGone = true;
      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      expect(find.text('English'), findsOneWidget);

      await tester.tap(find.text('English'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 110));
      await tester.pump();

      // No 400 / "Can't play this" screen: flashes notice and drops the dead track.
      expect(find.text('Can\'t play this'), findsNothing);
      expect(find.text('That subtitle is no longer available'), findsOneWidget);

      await tester.tap(find.byTooltip('Audio and subtitles'));
      await tester.pumpAndSettle();
      expect(find.text('No subtitles on this video'), findsOneWidget);
      expect(find.text('English'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
    });
  });

  group('Up next card on TV', () {
    // The card appears 25 s before the end; the remote must reach both of its
    // buttons and step between them, whether the controls are showing or not.
    Future<(FakeVideoPlayer, bool Function(String))> openEnding(
        WidgetTester tester) async {
      final vp = FakeVideoPlayer();
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
      ]);
      final demo = DemoBackend(demoServer);
      final shows = await demo.libraryItems(const Library(
          serverId: 'demo',
          id: 'shows',
          title: 'TV Shows',
          kind: LibraryKind.shows));
      final seasons = await demo.children(shows.items.first);
      final eps = await demo.children(seasons.first);
      playItem(tester.element(find.byType(HomeScreen)), eps.first, queue: eps);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 20));
      await tester.pump(const Duration(milliseconds: 300)); // next + markers
      // Position reports are ignored until the stream has opened.
      for (var i = 0; i < 30 && find.text('Play now').evaluate().isEmpty; i++) {
        vp.emitPosition(const Duration(minutes: 19, seconds: 40));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Play now'), findsOneWidget);
      // The 4 s auto-hide: the card stays, the controls go.
      await tester.pump(const Duration(seconds: 5));
      bool on(String label) => Focus.of(tester.element(find.text(label)))
          .hasPrimaryFocus;
      return (vp, on);
    }

    testWidgets('controls hidden: Up reaches Play now, Right reaches Dismiss',
        (tester) async {
      final (_, on) = await openEnding(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 300));
      expect(on('Play now'), isTrue, reason: 'Up from hidden controls');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      expect(on('Dismiss'), isTrue, reason: 'Right to Dismiss');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 300));
      expect(on('Play now'), isTrue, reason: 'Left back to Play now');
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('controls showing: Up from the scrubber reaches the card',
        (tester) async {
      final (_, on) = await openEnding(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown); // show controls
      await tester.pump(const Duration(milliseconds: 300));
      bool onScrubber() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<SeekBar>() !=
          null;
      for (var i = 0; i < 4 && !onScrubber(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(onScrubber(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 300));
      expect(on('Play now'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      expect(on('Dismiss'), isTrue, reason: 'Right steps to Dismiss');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Play now'), findsNothing, reason: 'OK dismisses');
      await tester.pump(const Duration(seconds: 6));
    });
  });

  testWidgets(
      'moving on to the next video stops the old one only once its stream is replaced, and nothing for it follows',
      (tester) async {
    final vp = FakeVideoPlayer();
    final demo = _ReportOrderDemo(() => vp.opens.length);
    await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
      videoPlayerFactoryProvider.overrideWithValue(() => vp),
      backendsProvider.overrideWithValue(<String, MediaBackend>{'demo': demo}),
    ]);
    final shows = await demo.libraryItems(const Library(
        serverId: 'demo',
        id: 'shows',
        title: 'TV Shows',
        kind: LibraryKind.shows));
    final seasons = await demo.children(shows.items.first);
    final eps = await demo.children(seasons.first);
    playItem(tester.element(find.byType(HomeScreen)), eps.first, queue: eps);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    vp.emitStarted(const Duration(minutes: 20));
    await tester.pump(const Duration(milliseconds: 300));
    for (var i = 0; i < 30 && find.text('Play now').evaluate().isEmpty; i++) {
      vp.emitPosition(const Duration(minutes: 19, seconds: 40));
      await tester.pump(const Duration(milliseconds: 100));
    }
    // The stream reaches its end (paused), then the next one starts.
    vp.emitPlaying(false);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaTrackNext);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    vp.emitStarted(const Duration(minutes: 20));
    await tester.pump(const Duration(milliseconds: 300));

    final old = demo.reports.where((r) => r.startsWith('${eps.first.id} '));
    expect(old.last, '${eps.first.id} stopped @2',
        reason: 'stopped last, after the second stream opened: ${demo.reports}');
    expect(demo.reports.where((r) => r.contains(' stopped ')).length, 1);
    expect(
        demo.reports.indexOf('${eps.first.id} stopped @2') <
            demo.reports.indexWhere((r) => r.startsWith('${eps[1].id} started')),
        isTrue,
        reason: '${demo.reports}');
    await tester.pump(const Duration(seconds: 6));
  });

  group('TV overlay and error popup buttons', () {
    testWidgets(
        'TV: player error overlay focuses Try again, keeps focus past hide timer, and D-pad clicks Try again and Back',
        (tester) async {
      final vp = FakeVideoPlayer();
      final flaky = _FlakyPlaybackDemo()..failPlayback = false;
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': flaky}),
      ]);

      final movies = await flaky.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 90));
      await tester.pump();

      // Let the 4 s player controls auto-hide timer expire so _controls == false,
      // then trigger a reload that fails with a server error overlay.
      await tester.pump(const Duration(seconds: 5));
      flaky.failPlayback = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.tap(find.byTooltip('Quality and playback'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('480p · 1.5 Mbps'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Can\'t play this'), findsOneWidget);

      String? focusedButtonText() {
        final ctx = FocusManager.instance.primaryFocus?.context;
        if (ctx == null) return null;
        Text? label;
        void findText(Element e) {
          if (e.widget is Text) {
            label ??= e.widget as Text;
            return;
          }
          e.visitChildren(findText);
        }

        (ctx as Element).visitChildren(findText);
        return label?.data;
      }

      // Try again must immediately hold primary focus, and the 4 s hide timer
      // must NOT steal focus onto _rootFocus.
      expect(focusedButtonText(), 'Try again');
      await tester.pump(const Duration(seconds: 5));
      expect(focusedButtonText(), 'Try again');
      // The buttons share one row, so Left/Right reach them.
      final row = tester.getRect(find.text('Try again')).center.dy;
      expect(tester.getRect(find.text('Back')).center.dy, closeTo(row, 2));

      // Right moves along the buttons and Left comes back (the player's
      // skip back/forward must not swallow the arrows).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focusedButtonText(), isIn(['Try transcoding', 'Back']));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(focusedButtonText(), 'Try again');

      // Pressing OK (Select) on Try again retries playback and recovers when
      // the server succeeds.
      flaky.failPlayback = false;
      final opensBefore = vp.opens.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      vp.emitStarted(const Duration(minutes: 90));
      await tester.pump();
      expect(find.text('Can\'t play this'), findsNothing);
      expect(vp.opens.length, opensBefore + 1);

      // Fail once more; Right until Back, then OK closes the player.
      flaky.failPlayback = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.tap(find.byTooltip('Quality and playback'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Original'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Can\'t play this'), findsOneWidget);
      expect(focusedButtonText(), 'Try again');
      for (var i = 0; i < 3 && focusedButtonText() != 'Back'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
      }
      expect(focusedButtonText(), 'Back');

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byType(PlayerScreen), findsNothing);
    });

    testWidgets(
        'player: a slow transcode is not declared failed too early, and a '
        'premature error dialog clears itself once playback starts',
        (tester) async {
      final vp = FakeVideoPlayer();
      await _pump(tester, const Size(1280, 720), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
      ]);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(MarqueeApp)));
      // A low cap forces a transcode (demo movies are 9500 kbps).
      container
          .read(settingsProvider.notifier)
          .change((s) => s.copyWith(maxBitrateKbps: 1500));

      final demo = DemoBackend(demoServer);
      final movies = await demo.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // The transcode hasn't produced a duration yet, and mpv reports a stall.
      vp.emitError('Failed to open u:${movies.items.first.id}');

      // Past the old 6 s window: a transcode gets far longer to start, so the
      // dialog must NOT appear yet (it's still loading, not failed).
      await tester.pump(const Duration(seconds: 7));
      expect(find.text('Can\'t play this'), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);

      // If the transcode takes even longer than the window, the dialog does
      // eventually show...
      await tester.pump(const Duration(seconds: 45));
      expect(find.text('Can\'t play this'), findsOneWidget);

      // ...but the moment real playback starts behind it, it clears itself —
      // no button press needed.
      vp.emitStarted(const Duration(minutes: 4));
      await tester.pump();
      expect(find.text('Can\'t play this'), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);
      // Focus must not be stranded on the removed error buttons (TV).
      expect(FocusManager.instance.primaryFocus?.debugLabel,
          isNot(contains('error:')));
    });

    // The label of the focused control, or null when primary focus is parked
    // on a scope/root node with no text under it (a dead remote).
    String? focusedLabel() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) return null;
      Text? label;
      void findText(Element e) {
        if (label != null) return;
        if (e.widget is Text) {
          label = e.widget as Text;
          return;
        }
        e.visitChildren(findText);
      }

      (ctx as Element).visitChildren(findText);
      return label?.data;
    }

    Future<void> pumpDialogHost(
      WidgetTester tester, {
      required bool autofocusCancel,
      required FocusNode backgroundFocus,
      required void Function(String) onResult,
      required void Function() onBackground,
    }) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // AppLayout above MaterialApp, as in the real app (app.dart builder):
      // dialog routes are descendants of it, so FocusTrap can read the TV
      // flag from inside a dialog.
      await tester.pumpWidget(AppLayout(
        width: 1920,
        tv: true,
        child: MaterialApp(
          home: Builder(builder: (context) {
            return Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FilledButton(
                      focusNode: backgroundFocus,
                      onPressed: onBackground,
                      child: const Text('background'),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: () async {
                        final r = await showDialog<String>(
                          context: context,
                          builder: (dialog) => FocusTrap(
                            child: AlertDialog(
                              title: const Text('A modal error'),
                              content: const Text('Something failed.'),
                              actions: [
                                TextButton(
                                  autofocus: autofocusCancel,
                                  onPressed: () =>
                                      Navigator.pop(dialog, 'cancel'),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () =>
                                      Navigator.pop(dialog, 'ok'),
                                  child: const Text('OK'),
                                ),
                              ],
                            ),
                          ),
                        );
                        if (r != null) onResult(r);
                      },
                      child: const Text('open'),
                    ),
                  ],
                ),
              ),
            );
          }),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets(
        'TV: FocusTrap seeds focus in a dialog whose buttons have no autofocus, so OK clicks',
        (tester) async {
      final backgroundFocus = FocusNode(debugLabel: 'background');
      addTearDown(backgroundFocus.dispose);
      String? result;
      await pumpDialogHost(
        tester,
        autofocusCancel: false,
        backgroundFocus: backgroundFocus,
        onResult: (r) => result = r,
        onBackground: () {},
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('A modal error'), findsOneWidget);
      // No autofocus anywhere in the dialog: the trap must put the remote on
      // a button, not leave it parked on a scope where OK does nothing.
      expect(focusedLabel(), 'Cancel');

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(result, 'cancel');
      expect(find.text('A modal error'), findsNothing);
    });

    testWidgets(
        'TV: FocusTrap pulls focus back when a background page steals it, so the dialog buttons stay clickable',
        (tester) async {
      final backgroundFocus = FocusNode(debugLabel: 'background');
      addTearDown(backgroundFocus.dispose);
      String? result;
      var backgroundPresses = 0;
      await pumpDialogHost(
        tester,
        autofocusCancel: true,
        backgroundFocus: backgroundFocus,
        onResult: (r) => result = r,
        onBackground: () => backgroundPresses++,
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(focusedLabel(), 'Cancel');

      // A page behind the modal comes alive and takes focus (late-loading
      // shelf/grid requesting focus over the open dialog).
      backgroundFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(focusedLabel(), 'Cancel');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(focusedLabel(), 'OK');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(focusedLabel(), 'Cancel');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(result, 'cancel');
      expect(backgroundPresses, 0);
      expect(find.text('A modal error'), findsNothing);
    });

    testWidgets(
        'TV at real density (960 logical px): player error buttons cycle with every arrow and Enter clicks',
        (tester) async {
      final vp = FakeVideoPlayer();
      final flaky = _FlakyPlaybackDemo()..failPlayback = true;
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        videoPlayerFactoryProvider.overrideWithValue(() => vp),
        backendsProvider.overrideWithValue({'demo': flaky}),
      ]);
      // A 1080p TV at 2x density is 960x540 logical px, not 1920x1080.
      tester.view.devicePixelRatio = 2;
      await tester.pumpAndSettle();

      final movies = await flaky.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      playItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Can\'t play this'), findsOneWidget);
      expect(focusedLabel(), 'Try again');
      // One row at TV size, so left/right (and up/down cycling) reach them.
      final row = tester.getRect(find.text('Try again')).center.dy;
      expect(tester.getRect(find.text('Back')).center.dy, closeTo(row, 2));

      Future<void> key(LogicalKeyboardKey k) async {
        await tester.sendKeyEvent(k);
        await tester.pump();
      }

      await key(LogicalKeyboardKey.arrowRight);
      expect(focusedLabel(), 'Try transcoding');
      await key(LogicalKeyboardKey.arrowRight);
      expect(focusedLabel(), 'Back');
      await key(LogicalKeyboardKey.arrowLeft);
      expect(focusedLabel(), 'Try transcoding');
      await key(LogicalKeyboardKey.arrowUp);
      expect(focusedLabel(), 'Try again');
      await key(LogicalKeyboardKey.arrowDown);
      expect(focusedLabel(), 'Try transcoding');
      await key(LogicalKeyboardKey.arrowDown);
      expect(focusedLabel(), 'Back');

      // Some remotes send Enter for the centre button, not Select.
      await key(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(PlayerScreen), findsNothing);
    });

    testWidgets(
        'TV: MessageView.error focuses Try again for remote OK, and dialog TextButtons show a white focus ring',
        (tester) async {
      final flaky = _FlakyItemDemo()..failItem = true;
      await _pump(tester, const Size(1920, 1080), tv: true, overrides: [
        backendsProvider.overrideWithValue({'demo': flaky}),
      ]);

      final movies = await flaky.libraryItems(const Library(
          serverId: 'demo',
          id: 'movies',
          title: 'Movies',
          kind: LibraryKind.movies));
      openItem(tester.element(find.byType(HomeScreen)), movies.items.first);
      await tester.pumpAndSettle();

      expect(find.text('Something went wrong'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);

      // Try again has primary focus right away so pressing OK retries and loads.
      flaky.failItem = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('Something went wrong'), findsNothing);
      expect(find.text(movies.items.first.title), findsWidgets);

      // TextButtons in dialogs carry a visible white focus border on TV.
      final side = Theme.of(tester.element(find.byType(Scaffold).first))
          .textButtonTheme
          .style
          ?.side
          ?.resolve({WidgetState.focused});
      expect(side?.color, Colors.white);
      expect(side?.width, greaterThanOrEqualTo(2));
    });
  });

  // From the user's drive log, 2026-12-31.
  group('after a drive', () {
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

    Future<(MusicEngine, FakeTrackPlayer, RecordingDemo, List<MediaItem>)> atTheEnd() async {
      final demo = RecordingDemo();
      final player = FakeTrackPlayer();
      final engine = MusicEngine(player: player, backendFor: (_) => demo);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      final tracks = (await car.resolve('shuffle:all'))!.$1.take(2).toList();
      await engine.playQueue(tracks, 1);
      player.finish();
      await settle();
      player.calls.clear();
      demo.reports.clear();
      return (engine, player, demo, tracks);
    }

    // The player restarts a finished song on play, but the engine had dropped
    // it: the car showed "paused", with no Pause button, over playing music.
    test('play after the queue ends starts the last song again, and shows it', () async {
      final (engine, player, demo, tracks) = await atTheEnd();
      expect(engine.state.playing, isFalse);
      engine.play();
      await settle();
      expect(player.calls, containsAllInOrder(['open u:${tracks[1].id}', 'play']));
      expect(engine.state.playing, isTrue);
      expect(demo.reports, isNotEmpty);
      engine.pause();
      expect(engine.state.playing, isFalse);
      await engine.dispose();
    });

    test('a seek after the queue ends is where play starts', () async {
      final (engine, player, _, tracks) = await atTheEnd();
      engine.seek(const Duration(seconds: 30));
      player.calls.clear();
      engine.play();
      await settle();
      // With the open: a seek right after it is lost while the file loads.
      expect(player.calls, containsAllInOrder(['open u:${tracks[1].id} @30', 'play']));
      expect(engine.state.position, const Duration(seconds: 30));
      await engine.dispose();
    });

    test('a late position report after the end is not taken for a seek', () async {
      final (engine, player, _, tracks) = await atTheEnd();
      player.at(engine.state.duration - const Duration(milliseconds: 200));
      engine.play();
      await settle();
      expect(player.calls, contains('open u:${tracks[1].id}'));
      expect(player.calls.where((c) => c.startsWith('seek')), isEmpty);
      await engine.dispose();
    });

    test('the retry of a failed restart keeps the sought place', () async {
      final (engine, player, demo, tracks) = await atTheEnd();
      engine.seek(const Duration(seconds: 30));
      demo.failNext = 1;
      engine.play();
      await settle();
      expect(player.calls, contains('open u:${tracks[1].id} @30'));
      await engine.dispose();
    });

    // A car or headset may send play again while the restart is loading: the
    // player still holds the finished song and would sound it.
    test('a second play while the restart loads is not sent to the player', () async {
      final (engine, player, demo, _) = await atTheEnd();
      demo.gate = Completer<void>();
      engine.play();
      engine.play();
      await settle();
      expect(player.calls, isNot(contains('play')));
      demo.gate!.complete();
      await settle();
      expect(player.calls.where((c) => c == 'play'), hasLength(1));
      await engine.dispose();
    });

    test('play after the queue ends does nothing while a video holds music', () async {
      final (engine, player, _, _) = await atTheEnd();
      engine.holdForVideo(true);
      player.calls.clear();
      engine.play();
      await settle();
      expect(player.calls, isEmpty);
      await engine.dispose();
    });

    // audio_service sends each song update on its own new thread, so a
    // no-art one could land after the art one and stick ("Shallow").
    test('the song is sent to the car once more after its art', () async {
      final demo = RecordingDemo();
      final engine = MusicEngine(player: FakeTrackPlayer(), backendFor: (_) => demo);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final handler = MarqueeAudioHandler(
          engine, CarLibrary(() => {'demo': demo}, (_) async => [music]),
          carArt: (remote, {required mode}) async => Uri.parse('content://art/a.jpg'),
          resendAfter: const Duration(milliseconds: 500));
      final sent = <as_.MediaItem>[];
      final sub = handler.mediaItem.listen((m) {
        if (m != null) sent.add(m);
      });
      await handler.playFromMediaId('shuffle:all');
      await settle();
      final before = sent.length;
      expect(sent.last.artUri, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(sent, hasLength(before + 1)); // once, not over and over
      expect(sent.last.artUri, Uri.parse('content://art/a.jpg'));
      expect(sent.last.id, sent[before - 1].id);
      await sub.cancel();
      await handler.dispose();
      await engine.dispose();
    });

    // A gapless change blanked the car's artwork and filled it in a moment
    // later, because the next song's art wasn't fetched until it became the
    // playing one. It is now fetched ahead of time, so the next song is sent
    // with its art from the first update, never without it.
    test('the next song shows its art at once on a gapless change', () async {
      final demo = RecordingDemo();
      final player = FakeTrackPlayer();
      final engine = MusicEngine(player: player, backendFor: (_) => demo);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      final handler = MarqueeAudioHandler(engine, car,
          carArt: (remote, {required mode}) async => Uri.parse('content://art/a.jpg'),
          resendAfter: const Duration(milliseconds: 500));
      final tracks = (await car.resolve('shuffle:all'))!.$1.take(2).toList();
      await engine.playQueue(tracks, 0);
      await settle(); // the first song's art, and the next song's ahead of it

      final sent = <as_.MediaItem?>[];
      final sub = handler.mediaItem.listen(sent.add);
      player.finish(); // gapless: the next song becomes the playing one
      await settle();

      final second = sent.where((m) => m?.id.endsWith(':${tracks[1].id}') ?? false);
      expect(second, isNotEmpty);
      // Never sent without art: that blank is the flicker.
      expect(second.every((m) => m!.artUri != null), isTrue,
          reason: 'the next song was published without art at least once');
      await sub.cancel();
      await handler.dispose();
      await engine.dispose();
    });

    // Three pauses on the drive had no cause in the log.
    test('a pause from the system or the app screen says so in the car log', () async {
      final log = CarLog();
      final player = FakeTrackPlayer();
      final demo = RecordingDemo();
      final engine = MusicEngine(player: player, backendFor: (_) => demo);
      final noisy = StreamController<void>(sync: true);
      final interruptions = StreamController<AudioInterruptionEvent>(sync: true);
      watchAudioFocus(engine,
          noisy: noisy.stream, interruptions: interruptions.stream, log: log);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      await engine.playQueue((await car.resolve('shuffle:all'))!.$1, 0);
      interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.pause));
      expect(engine.state.playing, isFalse);
      interruptions.add(AudioInterruptionEvent(false, AudioInterruptionType.pause));
      await settle();
      expect(engine.state.playing, isTrue);
      noisy.add(null);
      expect(engine.state.playing, isFalse);
      interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.duck));
      expect(log.entries.map((e) => e.message), [
        'audio focus lost (pause) while playing',
        'audio focus back (pause): resuming',
        'audio output lost (unplugged or disconnected) while playing',
        'audio focus lost (duck) while paused',
      ]);

      final container = ProviderContainer(overrides: [
        musicEngineProvider.overrideWithValue(engine),
        carLogProvider.overrideWithValue(log),
        tvProvider.overrideWithValue(false),
      ]);
      log.clear();
      container.read(musicProvider.notifier).toggle(); // play
      await settle();
      container.read(musicProvider.notifier).toggle(); // pause
      expect(log.entries.map((e) => e.message), ['app play', 'app pause']);
      container.dispose();
      await noisy.close();
      await interruptions.close();
      await engine.dispose();
    });

    // On the drive every pause was a transient loss ("pause") immediately
    // followed by a permanent one ("unknown") while already paused; the
    // second must not cancel the resume the first set up.
    test('resumes after a transient loss even when a permanent loss follows', () async {
      final log = CarLog();
      final player = FakeTrackPlayer();
      final demo = RecordingDemo();
      final engine = MusicEngine(player: player, backendFor: (_) => demo);
      final interruptions = StreamController<AudioInterruptionEvent>(sync: true);
      watchAudioFocus(engine, interruptions: interruptions.stream, log: log);
      final music = (await demo.libraries()).firstWhere((l) => l.kind == LibraryKind.music);
      final car = CarLibrary(() => {'demo': demo}, (_) async => [music]);
      await engine.playQueue((await car.resolve('shuffle:all'))!.$1, 0);
      expect(engine.state.playing, isTrue);

      // A navigation prompt or a call: transient loss, then the permanent
      // loss the system sends right after (seen on every pause in the log).
      interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.pause));
      interruptions.add(AudioInterruptionEvent(true, AudioInterruptionType.unknown));
      expect(engine.state.playing, isFalse);

      // The prompt ends: music must come back.
      interruptions.add(AudioInterruptionEvent(false, AudioInterruptionType.pause));
      await settle();
      expect(engine.state.playing, isTrue);

      expect(log.entries.map((e) => e.message), [
        'audio focus lost (pause) while playing',
        'audio focus lost (unknown) while paused',
        'audio focus back (pause): resuming',
      ]);
      await interruptions.close();
      await engine.dispose();
    });
  });
}

/// The plain dart:io client, bypassing flutter_test's stub.
class _RealHttp extends HttpOverrides {}

/// Demo with a searchable Genre category, counting value lookups.
class _CountingDemo extends DemoBackend {
  _CountingDemo(super.config);
  int valueCalls = 0;

  @override
  Future<List<FilterCategory>> filterCategories(Library library,
          {LibraryView view = LibraryView.items}) async => const [
        FilterCategory('genre', 'Genre', searchable: true),
        FilterCategory('year', 'Year'),
      ];

  @override
  Future<List<FilterValue>> filterValues(Library library, FilterCategory category,
      {String? search}) {
    valueCalls++;
    return super.filterValues(library, category, search: search);
  }
}


/// A music library with 150 albums, paged like a real server.
class ManyAlbumsLibraryDemo extends DemoBackend {
  ManyAlbumsLibraryDemo() : super(demoServer);
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    if (library.kind != LibraryKind.music) {
      return super.libraryItems(library, start: start, limit: limit, query: query);
    }
    final all = [
      for (var i = 0; i < 150; i++)
        MediaItem(serverId: 'demo', id: 'pa$i', kind: query.view == LibraryView.artists
            ? MediaKind.artist : MediaKind.album, title: 'Album ${i.toString().padLeft(3, '0')}',
            parentTitle: 'Artist $i'),
    ];
    return Paged(all.skip(start).take(limit).toList(), all.length);
  }
}


/// A music library whose songs include one with no album, artist or length.
class BareSongDemo extends DemoBackend {
  BareSongDemo() : super(demoServer);
  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    if (query.view != LibraryView.tracks) {
      return super.libraryItems(library, start: start, limit: limit, query: query);
    }
    return const Paged([
      MediaItem(serverId: 'demo', id: 'bare', kind: MediaKind.track, title: 'Bare Song'),
    ], 1);
  }
}


/// Its random-songs read fails (Shuffle on an unreachable server).
class ShuffleFailsDemo extends DemoBackend {
  ShuffleFailsDemo() : super(demoServer);
  @override
  Future<List<MediaItem>> randomTracks(Library library, {int limit = 200}) async =>
      throw const BackendException('Server unreachable');
}

/// A store that never talks to RevenueCat (its platform channel would hang a
/// widget test).
class FakeProStore implements ProStore {
  FakeProStore({this.available = true, this.status = const ProStatus(available: true)});
  final bool available;
  ProStatus status;
  ProOutcome paywallOutcome = ProOutcome.cancelled;
  bool failStatus = false;
  ProStatus? afterPaywall;
  ProStatus? afterRestore;
  final calls = <String>[];
  void Function(ProStatus)? _listener;

  /// Holds start() until completed (a slow store at app start).
  Completer<void>? startGate;

  @override
  Future<bool> start() async {
    await startGate?.future;
    return available;
  }
  @override
  Future<ProStatus> currentStatus() async {
    if (failStatus) throw const ProException('offline');
    return status;
  }
  @override
  void onChange(void Function(ProStatus) listener) => _listener = listener;
  void push(ProStatus s) => _listener?.call(status = s);
  @override
  Future<ProOutcome> showPaywall() async {
    calls.add('paywall');
    if (afterPaywall != null) push(afterPaywall!);
    return paywallOutcome;
  }

  @override
  Future<ProStatus> restore() async {
    calls.add('restore');
    if (afterRestore != null) status = afterRestore!;
    return status;
  }

  @override
  Future<void> manage() async => calls.add('manage');
}

/// Its stream lookups wait until [release] (a track still loading).
class SlowPlaybackDemo extends DemoBackend {
  SlowPlaybackDemo() : super(demoServer);
  final _gate = Completer<void>();
  void release() {
    if (!_gate.isCompleted) _gate.complete();
  }

  @override
  Future<PlaybackSource> playback(MediaItem item, PlaybackRequest request) async {
    await _gate.future;
    return super.playback(item, request);
  }
}

/// A music library big enough to page: 600 albums and 600 songs (4 titled
/// with digits first, then A–Z), recording every page asked for.
class BigMusicDemo extends DemoBackend {
  BigMusicDemo({this.exact = true, this.countError = 0, this.noQ = false})
      : super(demoServer);
  final bool exact;
  final int countError;

  /// No albums or songs under Q.
  final bool noQ;

  /// Holds every count until completed.
  Completer<void>? countGate;

  /// Holds every page until completed (a jump in flight).
  Completer<void>? pageGate;

  /// Holds one letter's counts until completed.
  final letterGates = <String, Completer<void>>{};

  /// Counting the letters fails.
  bool lettersFail = false;
  int countCalls = 0;

  @override
  Future<Map<String, int>?> letterCounts(Library library,
      {required LibraryQuery query}) {
    if (lettersFail) throw const BackendException('Server unreachable');
    return super.letterCounts(library, query: query);
  }
  final calls = <(LibraryView, int, int)>[];
  Object? failPagesFrom;

  static String titleAt(int i) => i < 4
      ? '${1990 + i} Mix'
      : '${letterKeys[1 + (i - 4) * 26 ~/ 596]} Album ${i.toString().padLeft(3, '0')}';

  late final albums = [
    for (var i = 0; i < 600; i++)
      MediaItem(serverId: demoServer.id, id: 'ba$i', kind: MediaKind.album,
          title: titleAt(i), grandparentTitle: 'Artist'),
  ];
  late final songs = [
    for (var i = 0; i < 600; i++)
      MediaItem(serverId: demoServer.id, id: 'bs$i', kind: MediaKind.track,
          title: titleAt(i).replaceFirst('Album', 'Song'),
          grandparentTitle: 'Artist', parentTitle: 'Album',
          genres: i.isEven ? const ['Rock'] : const ['Jazz']),
  ];

  @override
  Future<Paged> libraryItems(Library library,
      {int start = 0, int limit = 60, LibraryQuery query = const LibraryQuery()}) async {
    if (library.kind != LibraryKind.music || query.view == LibraryView.artists) {
      return super.libraryItems(library, start: start, limit: limit, query: query);
    }
    calls.add((query.view, start, limit));
    await pageGate?.future;
    if (failPagesFrom != null && start >= (failPagesFrom as int)) {
      throw const BackendException('Server unreachable');
    }
    var list = query.view == LibraryView.tracks ? songs : albums;
    if (noQ) list = list.where((i) => !i.title.startsWith('Q ')).toList();
    final genres = {...?query.filters['genre']?.map((v) => v.id)};
    if (genres.isNotEmpty) list = list.where((i) => i.genres.any(genres.contains)).toList();
    return Paged(list.skip(start).take(limit).toList(), list.length);
  }

  @override
  Future<List<FilterCategory>> filterCategories(Library library,
          {LibraryView view = LibraryView.items}) async =>
      const [FilterCategory('genre', 'Genre')];

  @override
  Future<List<FilterValue>> filterValues(Library library, FilterCategory category,
          {String? search}) async =>
      const [FilterValue('Rock', 'Rock'), FilterValue('Jazz', 'Jazz')];

  @override
  bool exactCounts(Library library, LibraryQuery query) => exact;

  @override
  Future<int?> countBefore(Library library, String letter,
      {LibraryQuery query = const LibraryQuery()}) async {
    countCalls++;
    await countGate?.future;
    await letterGates[letter]?.future;
    final n = await super.countBefore(library, letter, query: query);
    return n == null ? null : (n + countError).clamp(0, 600);
  }

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async =>
      [...albums, ...songs].where((i) => i.id == id).firstOrNull ??
      await super.item(id, kind: kind);

  @override
  Future<List<MediaItem>> children(MediaItem parent) async =>
      parent.id.startsWith('ba') ? const [] : super.children(parent);
}

class FakeVideoPlayer implements VideoPlayer {
  FakeVideoPlayer({this.autoStart = true});
  final bool autoStart;

  final opens = <String>[];
  final calls = <String>[];
  SubtitleTrack currentSubtitle = SubtitleTrack.no();
  AudioTrack currentAudio = AudioTrack.auto();

  final _position = StreamController<Duration>.broadcast(sync: true);
  final _buffer = StreamController<Duration>.broadcast(sync: true);
  final _duration = StreamController<Duration>.broadcast(sync: true);
  final _playing = StreamController<bool>.broadcast(sync: true);
  final _buffering = StreamController<bool>.broadcast(sync: true);
  final _volume = StreamController<double>.broadcast(sync: true);
  final _tracks = StreamController<Tracks>.broadcast(sync: true);
  final _track = StreamController<Track>.broadcast(sync: true);
  final _completed = StreamController<bool>.broadcast(sync: true);
  final _error = StreamController<String>.broadcast(sync: true);

  @override
  Stream<Duration> get position => _position.stream;
  @override
  Stream<Duration> get buffer => _buffer.stream;
  @override
  Stream<Duration> get duration => _duration.stream;
  @override
  Stream<bool> get playing => _playing.stream;
  @override
  Stream<bool> get buffering => _buffering.stream;
  @override
  Stream<double> get volume => _volume.stream;
  @override
  Stream<Tracks> get tracks => _tracks.stream;
  @override
  Stream<Track> get track => _track.stream;
  @override
  Stream<bool> get completed => _completed.stream;
  @override
  Stream<String> get error => _error.stream;

  void emitStarted(Duration d, {Tracks? tracks}) {
    _duration.add(d);
    _buffering.add(false);
    _playing.add(true);
    if (tracks != null) _tracks.add(tracks);
  }

  void emitPlaying(bool v) => _playing.add(v);
  void emitPosition(Duration d) => _position.add(d);

  void emitError(String msg) => _error.add(msg);

  @override
  Future<void> open(String url,
      {Map<String, String>? headers, Duration? start}) async {
    opens.add(url);
    calls.add('open');
    if (autoStart) {
      _playing.add(true);
      _buffering.add(false);
    }
  }

  @override
  Future<void> play() async {
    calls.add('play');
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    _playing.add(false);
  }

  @override
  Future<void> playOrPause() async => calls.add('playOrPause');
  @override
  Future<void> seek(Duration to) async {
    calls.add('seek:${to.inSeconds}');
    _position.add(to);
  }

  @override
  Future<void> setRate(double rate) async => calls.add('rate:$rate');
  @override
  Future<void> setVolume(double volume) async => _volume.add(volume);
  @override
  Future<void> setAudioTrack(AudioTrack t) async {
    calls.add('audio:${t.id}');
    currentAudio = t;
    _track.add(Track(audio: currentAudio, subtitle: currentSubtitle));
  }

  @override
  Future<void> setSubtitleTrack(SubtitleTrack t) async {
    calls.add('sub:${t.id}');
    currentSubtitle = t;
    _track.add(Track(audio: currentAudio, subtitle: currentSubtitle));
  }

  @override
  Widget buildVideo(BoxFit fit) => const ColoredBox(color: Colors.black);

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    await Future.wait([
      _position.close(),
      _buffer.close(),
      _duration.close(),
      _playing.close(),
      _buffering.close(),
      _volume.close(),
      _tracks.close(),
      _track.close(),
      _completed.close(),
      _error.close(),
    ]);
  }
}

class _TrackingDemo extends DemoBackend {
  _TrackingDemo() : super(demoServer);
  final events = <String>[];

  @override
  Future<PlaybackSource> playback(MediaItem item, PlaybackRequest request) {
    events.add('playback');
    return super.playback(item, request);
  }

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) {
    events.add('report:${state.name}');
    return super.reportProgress(item, source, position, state);
  }
}

/// Notes each progress report with how many streams the player had opened
/// by then, to check the order the server hears things in.
class _ReportOrderDemo extends DemoBackend {
  _ReportOrderDemo(this.opened) : super(demoServer);
  final int Function() opened;
  final reports = <String>[];

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) async {
    reports.add('${item.id} ${state.name} @${opened()}');
  }
}

class _FailingDownloadDemo extends DemoBackend {
  _FailingDownloadDemo() : super(demoServer);
  bool shouldFail = true;
  String? lastSubtitleId;

  @override
  Future<PlaybackSource> playback(MediaItem item, PlaybackRequest request) {
    lastSubtitleId = request.subtitleStreamId;
    return super.playback(item, request);
  }

  @override
  Future<MediaStreamInfo?> downloadSubtitle(
    MediaItem item,
    SubtitleCandidate subtitle, {
    String? versionId,
  }) async {
    if (shouldFail) {
      throw const BackendException('OpenSubtitles is temporarily unavailable.');
    }
    return super.downloadSubtitle(item, subtitle, versionId: versionId);
  }
}

class _BurnedTranscodeDemo extends DemoBackend {
  _BurnedTranscodeDemo() : super(demoServer);

  static const _sub = MediaStreamInfo(
    id: 'burned-1',
    type: StreamType.subtitle,
    title: 'English',
    language: 'eng',
    isExternal: true,
    url: 'http://plex.invalid/library/streams/burned-1?X-Plex-Token=tok',
  );

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    final base = await super.item(id, kind: kind);
    final v = base.versions.first;
    return MediaItem(
      serverId: base.serverId,
      id: base.id,
      kind: base.kind,
      title: base.title,
      versions: [
        MediaVersion(
          id: v.id,
          bitrateKbps: 9500,
          streams: const [_sub],
        ),
      ],
    );
  }

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    final base = await super.playback(item, request);
    return PlaybackSource(
      url: base.url,
      method: PlayMethod.transcode,
      sessionId: base.sessionId,
      version: base.version,
      subtitleStreams: const [_sub],
      burnsSubtitles: true,
    );
  }
}

class _VanishingSubTranscodeDemo extends DemoBackend {
  _VanishingSubTranscodeDemo() : super(demoServer);
  bool subGone = false;

  static const _sub = MediaStreamInfo(
    id: 'gone-1',
    type: StreamType.subtitle,
    title: 'English',
    language: 'eng',
    isExternal: true,
    url: 'http://plex.invalid/library/streams/gone-1?X-Plex-Token=tok',
  );

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    final base = await super.item(id, kind: kind);
    final v = base.versions.first;
    return MediaItem(
      serverId: base.serverId,
      id: base.id,
      kind: base.kind,
      title: base.title,
      versions: [
        MediaVersion(
          id: v.id,
          bitrateKbps: 9500,
          streams: subGone ? const [] : const [_sub],
        ),
      ],
    );
  }

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    final base = await super.playback(item, request);
    final subs = subGone ? const <MediaStreamInfo>[] : const [_sub];
    return PlaybackSource(
      url: base.url,
      method: PlayMethod.transcode,
      sessionId: base.sessionId,
      version: MediaVersion(
        id: base.version?.id ?? 'v1',
        bitrateKbps: 9500,
        streams: subs,
      ),
      subtitleStreams: subs,
      burnsSubtitles: true,
    );
  }
}

class _RecordingMatchDemo extends DemoBackend {
  _RecordingMatchDemo() : super(demoServer);
  (String, int?)? lastSearch;

  @override
  Future<List<MatchCandidate>> searchMatches(MediaItem item,
      {required String title, int? year}) async {
    lastSearch = (title, year);
    return super.searchMatches(item, title: title, year: year);
  }
}

class _FlakyPlaybackDemo extends DemoBackend {
  _FlakyPlaybackDemo() : super(demoServer);
  bool failPlayback = false;

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    if (failPlayback) {
      throw const BackendException('The server answered with an error (400).');
    }
    return super.playback(item, request);
  }
}

class _FlakyItemDemo extends DemoBackend {
  _FlakyItemDemo() : super(demoServer);
  bool failItem = false;

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    if (failItem) {
      throw const BackendException('Server temporarily unreachable.');
    }
    return super.item(id, kind: kind);
  }
}
