import 'dart:typed_data';

import 'backend.dart';
import 'models.dart';

/// An offline-generated library so the app can be explored without a server.
/// Artwork comes from picsum.photos; playback uses public test streams.
class DemoBackend extends MediaBackend {
  DemoBackend(this.config) {
    if (_movies.isEmpty) _build();
  }

  @override
  final ServerConfig config;

  static const demoId = 'demo';
  static const _video = 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8';
  static const _audio =
      'https://www.soundhelix.com/examples/mp3/SoundHelix-Song-1.mp3';

  static final _movies = <MediaItem>[];
  static final _shows = <MediaItem>[];
  static final _seasons = <String, List<MediaItem>>{};
  static final _episodes = <String, List<MediaItem>>{};
  static final _albums = <MediaItem>[];
  static final _tracks = <String, List<MediaItem>>{};
  static final _progress = <String, Duration>{};
  static final _played = <String>{};

  /// Album id → when one of its tracks last started (the car's Recent tab).
  static final _albumPlayed = <String, DateTime>{};
  static final _favorites = <String>{'m2', 's1'};

  // What Manage and playlists changed, kept for the life of the app.
  static final _titles = <String, String>{};
  static final _deleted = <String>{};
  static final _overviews = <String, String>{};
  static final _sortTitles = <String, String>{};
  static final _years = <String, int>{};
  static final _genreEdits = <String, List<String>>{};
  static final _posters = <String, ImageRef>{};
  static final _backdrops = <String, ImageRef>{};
  static final _userPlaylists = <MediaItem>[];
  static final _playlistAdds = <String, List<MediaItem>>{};

  /// Entries taken out of a playlist: playlist id → entry ids.
  static final _playlistRemoved = <String, Set<String>>{};
  static final _downloadedSubtitles = <String, List<MediaStreamInfo>>{};

  /// Clears in-memory downloaded subtitles (used between widget tests).
  static void resetSubtitles() => _downloadedSubtitles.clear();

  static ImageRef _pic(String seed) =>
      ImageRef('https://picsum.photos/seed/marquee-$seed/{w}/{h}');

  static const _movieTitles = [
    'The Long Tide', 'Paper Lanterns', 'North of Nowhere', 'Static Bloom',
    'A Quiet Orbit', 'Saltwater Kings', 'The Glass Orchard', 'Night Ferry',
    'Low Sun', 'Harbor Lights', 'Thirteen Winters', 'Copper Sky',
    'The Cartographer', 'Small Hours', 'Wild Meridian', 'Second Violin',
    'Ember & Ash', 'The Last Arcade', 'Blue Hour', 'Field Notes',
  ];
  static const _showTitles = [
    'Signal Fire', 'The Understory', 'Kitchen Table', 'Outer Banks Radio',
    'Lowlands', 'Tin Roof', 'Parallel Lines', 'The Lighthouse Keepers',
  ];
  static const _albumTitles = [
    ('Slow Weather', 'Mara Quill'), ('Night Bus Home', 'The Paper Kites Club'),
    ('Tidal', 'Osei'), ('Rooms', 'Hollow Pine'),
    ('Neon Garden', 'Vela'), ('First Light', 'Anders & June'),
  ];
  static const _genres = ['Drama', 'Sci-Fi', 'Comedy', 'Thriller', 'Adventure'];
  static const _blurb =
      'A demo title. Connect a Plex or Jellyfin server in Settings to see '
      'your own library here, with artwork, progress and playback.';

  void _build() {
    final now = DateTime.now();
    for (var i = 0; i < _movieTitles.length; i++) {
      final uhd = i % 3 == 0;
      _movies.add(MediaItem(
        serverId: serverId,
        id: 'm$i',
        kind: MediaKind.movie,
        title: _movieTitles[i],
        overview: _blurb,
        tagline: i.isEven ? 'Every story starts somewhere.' : null,
        year: 2026 - i % 9,
        duration: Duration(minutes: 92 + (i * 7) % 50),
        contentRating: const ['PG', 'PG-13', 'R'][i % 3],
        rating: 6.1 + (i * 37 % 30) / 10,
        genres: [_genres[i % 5], _genres[(i + 2) % 5]],
        poster: _pic('mp$i'),
        thumb: _pic('mb$i'),
        backdrop: _pic('mb$i'),
        addedAt: now.subtract(Duration(days: i * 3)),
        people: [
          for (var p = 0; p < 6; p++)
            Person(name: 'Cast Member ${p + 1}', role: 'Character ${p + 1}'),
        ],
        chapters: [
          for (var c = 0; c < 6; c++)
            Chapter(title: 'Chapter ${c + 1}', start: Duration(minutes: c * 2)),
        ],
        versions: [
          MediaVersion(
            id: 'm$i-v',
            container: 'mkv',
            videoCodec: uhd ? 'hevc' : 'h264',
            audioCodec: 'eac3',
            width: uhd ? 3840 : 1920,
            height: uhd ? 2160 : 1080,
            bitrateKbps: uhd ? 42000 : 9500,
            audioChannels: uhd ? 8 : 6,
            hdr: uhd ? (i % 6 == 0 ? 'DV' : 'HDR10') : null,
          ),
        ],
        externalIds: const {},
      ));
    }
    _progress['m1'] = const Duration(minutes: 34);
    _progress['m4'] = const Duration(minutes: 71);
    _played.addAll(['m7', 'm9']);

    for (var s = 0; s < _showTitles.length; s++) {
      final showId = 's$s';
      final seasons = <MediaItem>[];
      for (var n = 1; n <= 2 + s % 2; n++) {
        final seasonId = '$showId-$n';
        seasons.add(MediaItem(
          serverId: serverId,
          id: seasonId,
          kind: MediaKind.season,
          title: 'Season $n',
          index: n,
          parentId: showId,
          parentTitle: _showTitles[s],
          grandparentTitle: _showTitles[s],
          poster: _pic('sp$s-$n'),
          backdrop: _pic('sb$s'),
          childCount: 6,
          unplayedCount: 6,
        ));
        _episodes[seasonId] = [
          for (var e = 1; e <= 6; e++)
            MediaItem(
              serverId: serverId,
              id: '$seasonId-$e',
              kind: MediaKind.episode,
              title: 'Episode $e',
              overview: _blurb,
              index: e,
              parentIndex: n,
              parentId: seasonId,
              grandparentId: showId,
              parentTitle: 'Season $n',
              grandparentTitle: _showTitles[s],
              duration: Duration(minutes: 42 + e),
              poster: _pic('sp$s'),
              thumb: _pic('se$s-$n-$e'),
              backdrop: _pic('sb$s'),
              markers: const [
                Marker(
                    type: MarkerType.intro,
                    start: Duration(seconds: 20),
                    end: Duration(seconds: 50)),
              ],
              versions: const [
                MediaVersion(
                    id: 'v',
                    videoCodec: 'h264',
                    width: 1920,
                    height: 1080,
                    bitrateKbps: 6000,
                    audioChannels: 6),
              ],
            ),
        ];
      }
      _seasons[showId] = seasons;
      _shows.add(MediaItem(
        serverId: serverId,
        id: showId,
        kind: MediaKind.show,
        title: _showTitles[s],
        overview: _blurb,
        year: 2020 + s % 6,
        contentRating: 'TV-14',
        rating: 7.0 + s % 3 * 0.7,
        genres: [_genres[(s + 1) % 5]],
        poster: _pic('sp$s'),
        thumb: _pic('sb$s'),
        backdrop: _pic('sb$s'),
        childCount: seasons.length,
        unplayedCount: seasons.length * 6,
        addedAt: now.subtract(Duration(days: s * 4 + 1)),
      ));
    }
    _progress['s0-1-3'] = const Duration(minutes: 12);
    _played.addAll(['s0-1-1', 's0-1-2', 's2-1-1']);

    for (var a = 0; a < _albumTitles.length; a++) {
      final (title, artist) = _albumTitles[a];
      final id = 'a$a';
      _albums.add(MediaItem(
        serverId: serverId,
        id: id,
        kind: MediaKind.album,
        title: title,
        parentTitle: artist,
        year: 2019 + a,
        poster: _pic('al$a'),
        childCount: 8,
        addedAt: now.subtract(Duration(days: a * 6)),
      ));
      _tracks[id] = [
        for (var t = 1; t <= 8; t++)
          MediaItem(
            serverId: serverId,
            id: '$id-$t',
            kind: MediaKind.track,
            title: 'Track $t',
            index: t,
            parentId: id,
            parentTitle: title,
            grandparentTitle: artist,
            duration: Duration(minutes: 3, seconds: t * 7),
            poster: _pic('al$a'),
          ),
      ];
    }
  }

  MediaItem _live(MediaItem i) {
    var unplayed = i.unplayedCount;
    var played = _played.contains(i.id);
    if (i.kind == MediaKind.season) {
      final eps = _episodes[i.id] ?? const [];
      unplayed = eps.where((e) => !_played.contains(e.id)).length;
      played = unplayed == 0;
    } else if (i.kind == MediaKind.show) {
      final eps = (_seasons[i.id] ?? const [])
          .expand((s) => _episodes[s.id] ?? const <MediaItem>[]);
      unplayed = eps.where((e) => !_played.contains(e.id)).length;
      played = unplayed == 0;
    }
    return MediaItem(
      serverId: i.serverId,
      id: i.id,
      kind: i.kind,
      title: _titles[i.id] ?? i.title,
      overview: _overviews[i.id] ?? i.overview,
      tagline: i.tagline,
      year: _years[i.id] ?? i.year,
      duration: i.duration,
      viewOffset: _progress[i.id] ?? Duration.zero,
      played: played,
      unplayedCount: unplayed,
      childCount: i.childCount,
      poster: _posters[i.id] ?? i.poster,
      thumb: i.thumb,
      backdrop: _backdrops[i.id] ?? i.backdrop,
      parentId: i.parentId,
      grandparentId: i.grandparentId,
      parentTitle: i.parentTitle,
      grandparentTitle: i.grandparentTitle,
      index: i.index,
      parentIndex: i.parentIndex,
      contentRating: i.contentRating,
      rating: i.rating,
      genres: _genreEdits[i.id] ?? i.genres,
      people: i.people,
      addedAt: i.addedAt,
      versions: _versionsOf(i),
      chapters: i.chapters,
      markers: i.markers,
      isFavorite: _favorites.contains(i.id),
      libraryId: switch (i.kind) {
        MediaKind.movie => 'movies',
        MediaKind.show || MediaKind.season || MediaKind.episode => 'shows',
        MediaKind.artist || MediaKind.album || MediaKind.track => 'music',
        _ => null,
      },
      playlistEntryId: i.playlistEntryId,
      sortTitle: _sortTitles[i.id] ?? i.sortTitle,
      sortName: _sortNameOf(i.title, _sortTitles[i.id] ?? i.sortTitle),
    );
  }

  /// What a server sorts by: the sort title, else the title without a
  /// leading "The " (as Plex's own titleSort does).
  static String? _sortNameOf(String title, String? sortTitle) {
    if (sortTitle != null && sortTitle.trim().isNotEmpty) return sortTitle;
    final t = title.trimLeft();
    return t.length > 4 && t.toUpperCase().startsWith('THE ') ? t.substring(4) : null;
  }

  bool _gone(MediaItem i) =>
      _deleted.contains(i.id) ||
      _deleted.contains(i.parentId) ||
      _deleted.contains(i.grandparentId);

  List<MediaItem> _liveAll(Iterable<MediaItem> l) =>
      l.where((i) => !_gone(i)).map(_live).toList();

  Iterable<MediaItem> get _allEpisodes => _episodes.values.expand((e) => e);
  Iterable<MediaItem> get _everything => [
        ..._movies,
        ..._shows,
        ..._seasons.values.expand((e) => e),
        ..._allEpisodes,
        ..._albums,
        ..._tracks.values.expand((e) => e),
      ];

  static const _collection = MediaItem(
      serverId: demoId,
      id: 'c0',
      kind: MediaKind.collection,
      title: 'Staff Picks',
      childCount: 6);
  static const _playlist = MediaItem(
      serverId: demoId,
      id: 'p0',
      kind: MediaKind.playlist,
      title: 'Friday Night',
      childCount: 5);

  @override
  Future<List<Library>> libraries() async => [
        Library(
            serverId: serverId,
            id: 'movies',
            title: 'Movies',
            kind: LibraryKind.movies,
            art: _pic('mb2')),
        Library(
            serverId: serverId,
            id: 'shows',
            title: 'TV Shows',
            kind: LibraryKind.shows,
            art: _pic('sb1')),
        Library(
            serverId: serverId,
            id: 'music',
            title: 'Music',
            kind: LibraryKind.music,
            art: _pic('al1')),
      ];

  @override
  Future<List<MediaItem>> continueWatching() async => _liveAll(_everything
      .where((i) => _progress.containsKey(i.id) && !_played.contains(i.id)));

  @override
  Future<List<MediaItem>> nextUp() async {
    final out = <MediaItem>[];
    for (final show in _shows) {
      final eps = (_seasons[show.id] ?? const [])
          .expand((s) => _episodes[s.id] ?? const <MediaItem>[])
          .toList();
      final watched = eps.lastIndexWhere((e) => _played.contains(e.id));
      if (watched >= 0 &&
          watched + 1 < eps.length &&
          !_progress.containsKey(eps[watched + 1].id)) {
        out.add(eps[watched + 1]);
      }
    }
    return _liveAll(out);
  }

  List<MediaItem> _of(Library l) => switch (l.kind) {
        LibraryKind.movies => _movies,
        LibraryKind.shows => _shows,
        _ => _albums,
      };

  @override
  Future<List<MediaItem>> recentlyAdded(Library library,
          {int limit = 20}) async =>
      _liveAll(_of(library).take(limit));

  /// One artist per album artist; an artist's id is `ar:<name>`.
  List<MediaItem> _artists() {
    final byName = <String, MediaItem>{};
    for (final a in _albums) {
      final name = a.parentTitle;
      if (name == null) continue;
      byName[name] ??= MediaItem(
          serverId: serverId,
          id: 'ar:$name',
          kind: MediaKind.artist,
          title: name,
          sortName: _sortNameOf(name, null),
          poster: a.poster);
    }
    return byName.values.toList();
  }

  List<MediaItem> get _allTracks => [
        for (final a in _albums) ...?_tracks[a.id],
      ];

  @override
  Future<List<MediaItem>> musicStartingWith(
      Library library, MusicList kind, String letter,
      {int limit = 500}) async {
    if (library.kind != LibraryKind.music) return const [];
    final all = switch (kind) {
      MusicList.artists => _artists(),
      MusicList.albums => _albums,
      MusicList.tracks => _allTracks,
    };
    return _liveAll([
      for (final i in all)
        if (MediaBackend.underLetter(i.title, letter)) i
    ]..sort((a, b) => a.title.compareTo(b.title)))
        .take(limit)
        .toList();
  }

  /// The demo's music genres: album index → genre (each album in one).
  static const _musicGenres = {
    'g-indie': ('Indie', [0, 1, 3]),
    'g-electronic': ('Electronic', [2, 4]),
    'g-folk': ('Folk', [5]),
  };

  List<MediaItem> _albumsOf(FilterValue genre) => [
        for (final i in _musicGenres[genre.id]?.$2 ?? const <int>[])
          if (i < _albums.length) _albums[i],
      ];

  @override
  Future<List<FilterValue>> musicGenres(Library library) async =>
      library.kind != LibraryKind.music
          ? const []
          : [for (final e in _musicGenres.entries) FilterValue(e.key, e.value.$1)];

  List<MediaItem> _songsOf(FilterValue genre) =>
      [for (final a in _albumsOf(genre)) ...?_tracks[a.id]];

  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) async =>
      library.kind != LibraryKind.music ? 0 : _songsOf(genre).length;

  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
      {String? artistLetter, int limit = 500}) async {
    if (library.kind != LibraryKind.music) return const [];
    return _liveAll([
      for (final t in _songsOf(genre))
        if (artistLetter == null ||
            MediaBackend.underLetter(t.grandparentTitle ?? '', artistLetter))
          t
    ].take(limit));
  }

  @override
  Future<List<MediaItem>> genreTracks(Library library, FilterValue genre,
      {int limit = 200}) async {
    if (library.kind != LibraryKind.music) return const [];
    final all = [for (final a in _albumsOf(genre)) ...?_tracks[a.id]]..shuffle();
    return _liveAll(all.take(limit));
  }

  @override
  Future<List<MediaItem>> recentTracks(Library library, {int limit = 200}) async =>
      library.kind != LibraryKind.music
          ? const []
          : _liveAll(_allTracks.take(limit));

  @override
  Future<List<MediaItem>> topTracks(Library library, {int limit = 200}) async =>
      library.kind != LibraryKind.music
          ? const []
          : _liveAll(_allTracks.where((t) => _played.contains(t.id)).take(limit));

  @override
  Future<List<MediaItem>> randomTracks(Library library,
      {int limit = 200}) async {
    if (library.kind != LibraryKind.music) return const [];
    final all = [
      for (final a in _albums) ...?_tracks[a.id],
    ]..shuffle();
    return _liveAll(all.take(limit));
  }

  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) async {
    final played = _albums.where((a) => _albumPlayed.containsKey(a.id)).toList()
      ..sort((a, b) => _albumPlayed[b.id]!.compareTo(_albumPlayed[a.id]!));
    return MediaBackend.mergeUnique(_liveAll(played),
        await recentlyAdded(library, limit: limit), limit);
  }

  @override
  Future<Paged> libraryItems(
    Library library, {
    int start = 0,
    int limit = 60,
    LibraryQuery query = const LibraryQuery(),
  }) async {
    // A music library's Artists view lists who made its albums (unfiltered).
    if (library.kind == LibraryKind.music && query.view == LibraryView.artists) {
      final artists = _artists()
        ..sort((a, b) => _sortKey(a).compareTo(_sortKey(b)));
      return Paged(artists.skip(start).take(limit).toList(), artists.length);
    }
    var list = library.kind == LibraryKind.music && query.view == LibraryView.tracks
        ? _liveAll(_allTracks)
        : _liveAll(_of(library));
    if (query.unwatchedOnly) list = list.where((i) => !i.played).toList();
    final genres = {...?query.filters['genre']?.map((v) => v.id)};
    final years = {...?query.filters['year']?.map((v) => v.id)};
    if (genres.isNotEmpty) {
      list = list.where((i) => i.genres.any(genres.contains)).toList();
    }
    if (years.isNotEmpty) {
      list = list.where((i) => years.contains('${i.year}')).toList();
    }
    int cmp(MediaItem a, MediaItem b) => switch (query.sort) {
          SortField.title => _sortKey(a).compareTo(_sortKey(b)),
          SortField.added => (a.addedAt ?? DateTime(0))
              .compareTo(b.addedAt ?? DateTime(0)),
          SortField.released => (a.year ?? 0).compareTo(b.year ?? 0),
          SortField.rating => (a.rating ?? 0).compareTo(b.rating ?? 0),
          // Played songs count as one play each in the demo.
          SortField.plays => (a.played ? 1 : 0).compareTo(b.played ? 1 : 0),
        };
    list.sort(query.descending ? (a, b) => cmp(b, a) : cmp);
    return Paged(list.skip(start).take(limit).toList(), list.length);
  }

  /// What a server sorts titles by: the sort title, else the title minus
  /// "The ", ignoring case.
  static String _sortKey(MediaItem i) =>
      (i.sortName ?? _sortNameOf(i.title, i.sortTitle) ?? i.title)
          .trimLeft()
          .toUpperCase();

  @override
  Future<int?> countBefore(Library library, String letter,
      {LibraryQuery query = const LibraryQuery()}) async {
    final all = await libraryItems(library,
        limit: 1 << 30, query: query.copyWith(sort: SortField.title, descending: false));
    return all.items.where((i) => _sortKey(i).compareTo(letter) < 0).length;
  }

  @override
  Future<List<FilterCategory>> filterCategories(Library library,
          {LibraryView view = LibraryView.items}) async =>
      // Demo songs carry no genres or years of their own.
      view == LibraryView.tracks
          ? const []
          : const [FilterCategory('genre', 'Genre'), FilterCategory('year', 'Year')];

  @override
  Future<List<FilterValue>> filterValues(
      Library library, FilterCategory category,
      {String? search}) async {
    final items = _liveAll(_of(library));
    final values = category.id == 'genre'
        ? ({for (final i in items) ...i.genres}.toList()..sort())
        : ({for (final i in items) if (i.year != null) '${i.year}'}.toList()
          ..sort((a, b) => b.compareTo(a)));
    return [for (final v in values) FilterValue(v, v)];
  }

  @override
  Future<List<MediaItem>> collections(Library? library) async =>
      library == null || library.kind == LibraryKind.movies
          ? [_collection]
          : const [];

  @override
  Future<List<MediaItem>> playlists() async => visiblePlaylists([
        _playlist,
        ..._userPlaylists,
      ].where((p) => !_deleted.contains(p.id)).map(_withCount).toList());

  MediaItem _withCount(MediaItem p) => MediaItem(
      serverId: p.serverId,
      id: p.id,
      kind: MediaKind.playlist,
      title: p.title,
      childCount: _entries(p.id).length);

  /// A playlist's entries. Each entry id is its position in the playlist as
  /// built (sample items, then adds), so removing one never renumbers the
  /// others and the same item can appear twice.
  List<MediaItem> _entries(String playlistId) {
    final removed = _playlistRemoved[playlistId] ?? const {};
    final all = [
      if (playlistId == _playlist.id) ...[
        ..._movies.skip(8).take(3),
        ..._allEpisodes.take(2),
      ],
      ...?_playlistAdds[playlistId],
    ];
    return [
      for (final (n, i) in all.indexed)
        if (!removed.contains('$n') && !_gone(i))
          _live(i).copyWith(playlistEntryId: '$n'),
    ];
  }

  @override
  Future<List<MediaItem>> folders(Library library) async => [
        MediaItem(
            serverId: serverId,
            id: 'f-${library.id}',
            kind: MediaKind.folder,
            title: '${library.title} (A–M)'),
      ];

  @override
  Future<List<MediaItem>> children(MediaItem parent) async =>
      _liveAll(switch (parent.kind) {
        MediaKind.show => _seasons[parent.id] ?? const [],
        MediaKind.season => _episodes[parent.id] ?? const [],
        MediaKind.album => _tracks[parent.id] ?? const [],
        MediaKind.artist => _albums.where((a) => 'ar:${a.parentTitle}' == parent.id),
        MediaKind.collection => _movies.take(6),
        MediaKind.playlist => _entries(parent.id),
        MediaKind.folder => parent.id == 'f-shows'
            ? _shows.take(4)
            : parent.id == 'f-music'
                ? _albums.take(3)
                : _movies.take(10),
        _ => const <MediaItem>[],
      });

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    if (id == _collection.id) return _collection;
    if (_deleted.contains(id)) throw StateError('That item was deleted');
    if (id == _playlist.id) return _withCount(_playlist);
    for (final p in _userPlaylists) {
      if (p.id == id) return _withCount(p);
    }
    if (id.startsWith('f-')) {
      return MediaItem(
          serverId: serverId, id: id, kind: MediaKind.folder, title: 'Folder');
    }
    final found = _everything.where((i) => i.id == id && !_gone(i));
    if (found.isEmpty) throw StateError('That item was deleted');
    return _live(found.first);
  }

  @override
  Future<List<MediaItem>> similar(MediaItem item) async => _liveAll(
      (item.kind == MediaKind.show ? _shows : _movies)
          .where((i) => i.id != item.id)
          .take(10));

  @override
  Future<List<Shelf>> discover() async => [
        Shelf('Top rated movies',
            _liveAll([..._movies]..sort((a, b) => b.rating!.compareTo(a.rating!)))),
        Shelf('Shows you might like', _liveAll(_shows.reversed)),
      ];

  @override
  Future<List<Shelf>> recommended(Library library) async {
    final shows = library.kind == LibraryKind.shows;
    final pool = _liveAll(_of(library));
    final inProgress = _liveAll(_everything.where((i) =>
        _progress.containsKey(i.id) &&
        !_played.contains(i.id) &&
        (shows ? i.kind == MediaKind.episode : i.kind == MediaKind.movie)));
    final genre = _genres[1];
    return [
      Shelf('Continue watching', inProgress, landscape: true),
      if (shows) Shelf('Next up', await nextUp(), landscape: true),
      Shelf('Recently added', pool.take(12).toList()),
      Shelf(shows ? 'Top rated shows' : 'Top rated movies',
          [...pool]..sort((a, b) => (b.rating ?? 0).compareTo(a.rating ?? 0))),
      if (!shows)
        Shelf('More $genre',
            pool.where((i) => i.genres.contains(genre)).toList()),
    ].where((s) => s.items.isNotEmpty).toList();
  }

  // -- Manage (works on the sample library so it can be explored) -----------

  @override
  Future<Set<ManageAction>> manageActions(MediaItem item) async {
    if (item.kind == MediaKind.playlist) return MediaBackend.playlistActions(item);
    final actions = switch (item.kind) {
      MediaKind.movie || MediaKind.show => const {
          ManageAction.edit,
          ManageAction.refresh,
          ManageAction.match,
          ManageAction.poster,
          ManageAction.upload,
          ManageAction.background,
          ManageAction.uploadBackground,
        },
      MediaKind.season => const {
          ManageAction.edit,
          ManageAction.refresh,
          ManageAction.poster,
        },
      MediaKind.episode => const {ManageAction.edit, ManageAction.refresh},
      _ => const <ManageAction>{},
    };
    // The sample library lets you try deleting (in memory only).
    final managed = actions.isEmpty ? actions : {...actions, ManageAction.delete};
    return canSearchSubtitles(item)
        ? {...managed, ManageAction.subtitles}
        : managed;
  }

  @override
  Future<void> deleteItem(MediaItem item) async {
    _deleted.add(item.id);
  }

  @override
  Future<void> deletePlaylist(MediaItem playlist) async {
    _deleted.add(playlist.id);
  }

  @override
  Future<void> removeFromPlaylist(MediaItem playlist, MediaItem entry) async {
    (_playlistRemoved[playlist.id] ??= {}).add(MediaBackend.entryIdOf(entry));
  }

  @override
  Future<void> editDetails(MediaItem item,
      {required String title,
      required String summary,
      String? sortTitle,
      int? year,
      List<String>? genres}) async {
    _titles[item.id] = title;
    _overviews[item.id] = summary;
    if (sortTitle != null) _sortTitles[item.id] = sortTitle;
    if (year != null) _years[item.id] = year;
    if (genres != null) _genreEdits[item.id] = genres;
  }

  @override
  Future<List<MatchCandidate>> searchMatches(MediaItem item,
      {required String title, int? year}) async {
    final pool = item.kind == MediaKind.show ? _shows : _movies;
    final words = title.toLowerCase().split(' ').where((w) => w.length > 2);
    final hits = pool.where((i) =>
        words.any((w) => i.title.toLowerCase().contains(w)));
    return [
      for (final (n, i) in (hits.isEmpty ? pool.take(6) : hits).indexed)
        MatchCandidate(
          id: 'demo://${i.id}',
          title: i.title,
          year: i.year,
          score: 100 - n * 7,
          image: i.poster,
          source: 'Demo',
          overview: i.overview,
        ),
    ];
  }

  @override
  Future<void> applyMatch(MediaItem item, MatchCandidate match) async {
    _titles[item.id] = match.title;
    if (match.image != null) _posters[item.id] = match.image!;
  }

  @override
  Future<List<ArtworkOption>> artwork(MediaItem item, ArtworkKind kind) async {
    final current =
        (kind == ArtworkKind.poster ? _posters : _backdrops)[item.id];
    return [
      for (var n = 0; n < 8; n++)
        if (_pic('${kind.name}-${item.id}-$n') case final image)
          ArtworkOption(
            id: image.template,
            image: image,
            selected: current == null
                ? n == 0
                : current.template == image.template,
            source: 'Demo',
          ),
    ];
  }

  @override
  Future<void> setArtwork(
      MediaItem item, ArtworkKind kind, ArtworkOption option) async {
    (kind == ArtworkKind.poster ? _posters : _backdrops)[item.id] = option.image;
  }

  /// The demo has nowhere to store a file, so an upload shows a fresh
  /// sample image instead; a link is used as-is.
  @override
  Future<void> uploadArtwork(MediaItem item, ArtworkKind kind,
      {Uint8List? bytes, String? mimeType, String? url}) async {
    (kind == ArtworkKind.poster ? _posters : _backdrops)[item.id] = url != null
        ? ImageRef(url)
        : _pic('upload-${item.id}-${bytes?.length ?? 0}');
  }

  // -- playlists ------------------------------------------------------------

  @override
  bool canAddToPlaylist(MediaItem item) =>
      item.kind.isPlayable ||
      item.kind == MediaKind.show ||
      item.kind == MediaKind.season ||
      item.kind == MediaKind.album;

  @override
  Future<List<MediaItem>> playlistsFor(MediaItem item) => playlists();

  @override
  Future<void> addToPlaylist(MediaItem playlist, MediaItem item) async {
    (_playlistAdds[playlist.id] ??= []).add(item);
  }

  @override
  Future<void> createPlaylist(String title, MediaItem item) async {
    final p = MediaItem(
        serverId: serverId,
        id: 'up${_userPlaylists.length + 1}',
        kind: MediaKind.playlist,
        title: title);
    _userPlaylists.add(p);
    await addToPlaylist(p, item);
  }

  @override
  Future<List<MediaItem>> search(String query) async {
    final q = query.toLowerCase();
    return _liveAll([..._movies, ..._shows, ..._albums].where((i) =>
        i.title.toLowerCase().contains(q) ||
        (i.parentTitle ?? '').toLowerCase().contains(q)));
  }

  @override
  Future<MediaItem?> nextEpisode(MediaItem episode) async {
    final eps = (_seasons[episode.grandparentId] ?? const [])
        .expand((s) => _episodes[s.id] ?? const <MediaItem>[])
        .toList();
    final i = eps.indexWhere((e) => e.id == episode.id);
    return (i < 0 || i + 1 >= eps.length) ? null : _live(eps[i + 1]);
  }

  @override
  Future<List<Marker>> markers(MediaItem item) async => item.markers;

  List<MediaVersion> _versionsOf(MediaItem i) {
    final added = _downloadedSubtitles[i.id];
    if (added == null || added.isEmpty) return i.versions;
    if (i.versions.isEmpty) {
      return [MediaVersion(id: '${i.id}-v', streams: added)];
    }
    final first = i.versions.first;
    return [
      MediaVersion(
        id: first.id,
        partId: first.partId,
        partKey: first.partKey,
        container: first.container,
        videoCodec: first.videoCodec,
        audioCodec: first.audioCodec,
        width: first.width,
        height: first.height,
        bitrateKbps: first.bitrateKbps,
        audioChannels: first.audioChannels,
        hdr: first.hdr,
        streams: [...first.streams, ...added],
        name: first.name,
      ),
      ...i.versions.skip(1),
    ];
  }

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    final live = _live(item);
    final v = live.versions.firstOrNull;
    final cap = request.maxBitrateKbps;
    final fits = (cap == null ||
            (v?.bitrateKbps != null && v!.bitrateKbps! <= cap)) &&
        !(request.sdrOnly && (v?.beyondHd ?? false));
    return PlaybackSource(
      url: item.kind.isAudio ? _audio : _video,
      method: request.forceTranscode || !fits
          ? PlayMethod.transcode
          : PlayMethod.directPlay,
      sessionId: 'demo',
      version: v,
      audioStreams: v?.audio ?? const [],
      subtitleStreams: v?.subtitles ?? const [],
    );
  }

  @override
  bool canSearchSubtitles(MediaItem item) =>
      item.kind == MediaKind.movie || item.kind == MediaKind.episode;

  @override
  Future<List<SubtitleCandidate>> searchSubtitles(
    MediaItem item, {
    required String language,
    String? versionId,
    String? title,
  }) async {
    // Japanese is left empty in the demo so "no subtitles found" is testable.
    if (language == 'jpn') return const [];
    final langName = languageLabel(language);
    return [
      SubtitleCandidate(
        id: 'demo-sub-${item.id}-$language-1',
        title: '${item.title} ($langName · BluRay)',
        languageCode: language,
        language: langName,
        codec: 'srt',
        provider: 'OpenSubtitles',
        perfectMatch: true,
        score: 98,
      ),
      SubtitleCandidate(
        id: 'demo-sub-${item.id}-$language-2',
        title: '${item.title} ($langName · SDH)',
        languageCode: language,
        language: langName,
        codec: 'srt',
        provider: 'OpenSubtitles',
        hearingImpaired: true,
        score: 84,
      ),
    ];
  }

  @override
  Future<MediaStreamInfo?> downloadSubtitle(
    MediaItem item,
    SubtitleCandidate subtitle, {
    String? versionId,
  }) async {
    final list = _downloadedSubtitles.putIfAbsent(item.id, () => []);
    final existing = list.where((s) => s.id == subtitle.id).firstOrNull;
    if (existing != null) return existing;
    final stream = MediaStreamInfo(
      id: subtitle.id,
      type: StreamType.subtitle,
      title: subtitle.language ?? languageLabel(subtitle.languageCode),
      codec: subtitle.codec ?? 'srt',
      language: subtitle.languageCode,
      isExternal: true,
      url: 'https://demo.invalid/subtitles/${subtitle.id}.srt',
    );
    list.add(stream);
    return stream;
  }

  /// The sample library is always "at home".
  @override
  bool get isLocal => true;

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) async {
    if (item.kind == MediaKind.track &&
        state == PlayState.started &&
        item.parentId != null) {
      _albumPlayed[item.parentId!] = DateTime.now();
    }
    final total = item.duration ?? Duration.zero;
    if (total > Duration.zero && position.inSeconds > total.inSeconds * 0.9) {
      _played.add(item.id);
      _progress.remove(item.id);
    } else if (position > const Duration(seconds: 10)) {
      _progress[item.id] = position;
    }
  }

  @override
  Future<void> setPlayed(MediaItem item, bool played) async {
    final ids = switch (item.kind) {
      MediaKind.show => (_seasons[item.id] ?? const <MediaItem>[])
          .expand((s) => _episodes[s.id] ?? const <MediaItem>[])
          .map((e) => e.id),
      MediaKind.season =>
        (_episodes[item.id] ?? const <MediaItem>[]).map((e) => e.id),
      _ => [item.id],
    };
    for (final id in ids) {
      played ? _played.add(id) : _played.remove(id);
      _progress.remove(id);
    }
  }

  @override
  bool get supportsWatchlist => true;

  @override
  String get watchlistName => 'Watchlist';

  @override
  Future<List<MediaItem>> watchlist() async =>
      _liveAll(_everything.where((i) => _favorites.contains(i.id)));

  @override
  Future<bool> isWatchlisted(MediaItem item) async =>
      _favorites.contains(item.id);

  @override
  Future<void> setWatchlisted(MediaItem item, bool value) async =>
      value ? _favorites.add(item.id) : _favorites.remove(item.id);
}
