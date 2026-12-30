import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import 'backend.dart';
import 'models.dart';
import 'playlist_backup.dart';

// ---------------------------------------------------------------------------
// plex.tv account: PIN sign-in and server discovery
// ---------------------------------------------------------------------------

class PlexPin {
  const PlexPin(this.id, this.code, {required this.strong});
  final int id;
  final String code;
  final bool strong;

  /// Page the user signs in on (phones/desktops open it in a browser).
  String get authUrl => 'https://app.plex.tv/auth#?'
      'clientID=${Uri.encodeQueryComponent(ClientInfo.clientId)}'
      '&code=$code'
      '&context%5Bdevice%5D%5Bproduct%5D=${ClientInfo.product}';
}

class PlexResource {
  const PlexResource({
    required this.name,
    required this.machineId,
    required this.accessToken,
    required this.connections,
    required this.owned,
  });
  final String name;
  final String machineId;
  final String accessToken;
  final bool owned;

  /// Ordered: local, then remote, then relay.
  final List<String> connections;
}

class PlexHomeUser {
  const PlexHomeUser({
    required this.uuid,
    required this.name,
    this.thumb,
    this.admin = false,
    this.restricted = false,
    this.guest = false,
    this.protected = false,
  });

  final String uuid;
  final String name;
  final String? thumb;
  final bool admin;
  final bool restricted;
  final bool guest;
  final bool protected;

  String get subtitle {
    if (admin) return 'Admin';
    if (guest) return 'Guest';
    if (restricted) return 'Managed profile';
    return 'Home user';
  }

  static PlexHomeUser parse(Map<String, dynamic> m) {
    final name = [m['title'], m['friendlyName'], m['username']]
        .whereType<String>()
        .map((s) => s.trim())
        .firstWhere((s) => s.isNotEmpty, orElse: () => 'Plex user');
    final thumb = m['thumb'] as String?;
    return PlexHomeUser(
      uuid: '${m['uuid'] ?? m['id'] ?? ''}',
      name: name,
      thumb: (thumb == null || thumb.isEmpty) ? null : thumb,
      admin: asBool(m['admin']),
      restricted: asBool(m['restricted']),
      guest: asBool(m['guest']),
      protected: asBool(m['protected']),
    );
  }
}

class PlexAccount {
  static Dio _tv([String? token]) => Dio(BaseOptions(
        baseUrl: 'https://plex.tv/api/v2',
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        headers: {
          ...ClientInfo.plexHeaders,
          'X-Plex-Token': ?token,
        },
      ));

  /// [strong] pins are long codes carried in a URL. Non-strong pins are the
  /// four character codes typed in at plex.tv/link, which is what a TV wants.
  static Future<PlexPin> createPin({required bool strong}) async {
    final r = await _tv().post<Map<String, dynamic>>('/pins',
        queryParameters: {'strong': strong});
    return PlexPin(asInt(r.data!['id'])!, r.data!['code'] as String,
        strong: strong);
  }

  /// Returns the account token once the user has approved the pin.
  static Future<String?> checkPin(PlexPin pin) async {
    final r = await _tv().get<Map<String, dynamic>>('/pins/${pin.id}');
    final t = r.data?['authToken'] as String?;
    return (t == null || t.isEmpty) ? null : t;
  }

  static Future<PlexHomeUser> currentUser(String token) async {
    final r = await _tv(token).get<Map<String, dynamic>>('/user');
    return PlexHomeUser.parse(r.data ?? const {});
  }

  static Future<String> userName(String token) async =>
      (await currentUser(token)).name;

  /// Lists all users in the Plex Home. Falls back to the signed-in account
  /// if the account is not in a Plex Home.
  static Future<List<PlexHomeUser>> homeUsers(String token) async {
    try {
      final r = await _tv(token).get<Map<String, dynamic>>('/home/users');
      final raw = (r.data?['users'] as List?) ?? const [];
      final users = [
        for (final u in raw.whereType<Map<String, dynamic>>())
          PlexHomeUser.parse(u),
      ];
      if (users.isNotEmpty) return users;
    } catch (_) {
      // Fall back to /user below if /home/users is unavailable.
    }
    return [await currentUser(token)];
  }

  /// Exchanges a Plex Home account token for a specific Home user's token.
  static Future<String> switchHomeUser(
    String homeToken,
    String uuid, {
    String? pin,
  }) async {
    try {
      final r = await _tv(homeToken).post<Map<String, dynamic>>(
        '/home/users/$uuid/switch',
        queryParameters: {
          if (pin != null && pin.isNotEmpty) 'pin': pin,
        },
      );
      final token = r.data?['authToken'] as String?;
      if (token == null || token.isEmpty) {
        throw const BackendException('Plex did not return a profile token.');
      }
      return token;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403 || code == 422) {
        // Only blame the PIN when one was sent; otherwise the account token
        // itself was refused (revoked or expired).
        throw BackendException(pin != null && pin.isNotEmpty
            ? 'That PIN wasn\'t right.'
            : 'Plex refused this sign-in. Remove the server in Settings and '
                'sign in again.');
      }
      rethrow;
    }
  }

  static Future<List<PlexResource>> servers(String token) async {
    final r = await _tv(token).get<List<dynamic>>('/resources',
        queryParameters: {
          'includeHttps': 1,
          'includeRelay': 1,
          'includeIPv6': 1
        });
    final out = <PlexResource>[];
    for (final raw in r.data ?? const []) {
      final d = raw as Map<String, dynamic>;
      if (!('${d['provides']}'.split(',').contains('server'))) continue;
      final conns = ((d['connections'] as List?) ?? const [])
          .cast<Map<String, dynamic>>()
          .toList()
        ..sort((a, b) => _rank(a).compareTo(_rank(b)));
      out.add(PlexResource(
        name: d['name'] as String? ?? 'Plex server',
        machineId: d['clientIdentifier'] as String? ?? '',
        accessToken: d['accessToken'] as String? ?? token,
        owned: asBool(d['owned']),
        connections: [for (final c in conns) c['uri'] as String],
      ));
    }
    return out;
  }

  static int _rank(Map<String, dynamic> c) =>
      asBool(c['relay']) ? 2 : (asBool(c['local']) ? 0 : 1);

  /// Probes every address at once and returns the best one that answers.
  static Future<String?> bestConnection(
      List<String> uris, String token) async {
    if (uris.isEmpty) return null;
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 4),
      receiveTimeout: const Duration(seconds: 4),
      headers: {...ClientInfo.plexHeaders, 'X-Plex-Token': token},
    ));
    final ok = await Future.wait(uris.map((u) async {
      try {
        await dio.get<dynamic>('$u/identity');
        return true;
      } catch (_) {
        return false;
      }
    }));
    dio.close();
    for (var i = 0; i < uris.length; i++) {
      if (ok[i]) return uris[i];
    }
    return null;
  }
}

// ---------------------------------------------------------------------------
// Plex Media Server
// ---------------------------------------------------------------------------

/// A playlist as listed, before its items are read.
typedef PlaylistHead = ({
  String id,
  String title,
  PlaylistType type,
  bool smart,
  int count,
});

/// Items are sent this many at a time: the keys travel in the URL.
const _playlistBatch = 100;

/// A write failed after the playlist [id] was already created.
class PlaylistWriteError implements Exception {
  const PlaylistWriteError(this.id, this.cause);
  final String id;
  final Object cause;
}

class PlexBackend extends MediaBackend {
  PlexBackend(
    this.config, {
    Dio? dio,
    this.subtitlePollDelay = const Duration(milliseconds: 750),
  }) : _dio = dio ??
            Dio(BaseOptions(
              baseUrl: config.baseUrl,
              connectTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 25),
              headers: {
                ...ClientInfo.plexHeaders,
                'X-Plex-Token': config.token,
              },
            ));

  @override
  final ServerConfig config;
  final Dio _dio;
  final Duration subtitlePollDelay;
  Dio? _discoverDio;

  String get _base => config.baseUrl;
  String get _token => config.token;

  Future<Map<String, dynamic>> _get(String path,
      [Map<String, dynamic>? query]) async {
    final r = await _dio.get<Map<String, dynamic>>(path,
        queryParameters: query);
    return (r.data?['MediaContainer'] as Map<String, dynamic>?) ?? const {};
  }

  List<MediaItem> _items(Map<String, dynamic> c) => [
        for (final m in (c['Metadata'] as List?) ?? const [])
          parse(m as Map<String, dynamic>),
      ];

  ImageRef? _img(Object? path) {
    if (path is! String || path.isEmpty) return null;
    if (path.startsWith('http')) return ImageRef(path);
    return ImageRef('$_base/photo/:/transcode?width={w}&height={h}'
        '&minSize=1&upscale=1&url=${Uri.encodeQueryComponent(path)}'
        '&X-Plex-Token=$_token');
  }

  static MediaKind _kind(String? type) => switch (type) {
        'movie' => MediaKind.movie,
        'show' => MediaKind.show,
        'season' => MediaKind.season,
        'episode' => MediaKind.episode,
        'artist' => MediaKind.artist,
        'album' => MediaKind.album,
        'track' => MediaKind.track,
        'collection' => MediaKind.collection,
        'playlist' => MediaKind.playlist,
        'clip' => MediaKind.video,
        _ => MediaKind.unknown,
      };

  MediaItem parse(Map<String, dynamic> m) {
    final ratingKey = m['ratingKey']?.toString();
    if (ratingKey == null) {
      // Folder rows only carry a browse path.
      return MediaItem(
        serverId: serverId,
        id: '${m['key']}',
        kind: MediaKind.folder,
        title: '${m['title'] ?? 'Folder'}',
      );
    }
    final kind = _kind(m['type'] as String?);
    final leaf = asInt(m['leafCount']);
    final viewedLeaf = asInt(m['viewedLeafCount']) ?? 0;
    final isLeaf = kind.isPlayable;
    final ids = <String, String>{};
    final guid = m['guid'] as String?;
    if (guid != null && guid.startsWith('plex://')) ids['plex'] = guid;
    for (final g in (m['Guid'] as List?) ?? const []) {
      final id = '${(g as Map)['id']}';
      final sep = id.indexOf('://');
      if (sep > 0) ids[id.substring(0, sep)] = id.substring(sep + 3);
    }

    ImageRef? poster, thumb;
    switch (kind) {
      case MediaKind.episode:
        poster = _img(m['grandparentThumb'] ?? m['parentThumb'] ?? m['thumb']);
        thumb = _img(m['thumb'] ?? m['art']);
      case MediaKind.track:
        poster = _img(m['thumb'] ?? m['parentThumb'] ?? m['grandparentThumb']);
      case MediaKind.playlist:
        poster = _img(m['composite'] ?? m['thumb']);
      default:
        poster = _img(m['thumb'] ?? m['parentThumb']);
        thumb = _img(m['art']);
    }

    DateTime? ts(Object? v) {
      final s = asInt(v);
      return s == null ? null : DateTime.fromMillisecondsSinceEpoch(s * 1000);
    }

    final rating = asDouble(m['audienceRating']) ?? asDouble(m['rating']);
    return MediaItem(
      serverId: serverId,
      id: ratingKey,
      kind: kind,
      title: '${m['title'] ?? ''}',
      overview: m['summary'] as String?,
      tagline: m['tagline'] as String?,
      year: asInt(m['year']) ?? asInt(m['parentYear']),
      duration: asInt(m['duration']) == null
          ? null
          : Duration(milliseconds: asInt(m['duration'])!),
      viewOffset: Duration(milliseconds: asInt(m['viewOffset']) ?? 0),
      played: isLeaf
          ? (asInt(m['viewCount']) ?? 0) > 0
          : (leaf != null && leaf > 0 && viewedLeaf >= leaf),
      unplayedCount: leaf == null ? null : (leaf - viewedLeaf),
      childCount: asInt(m['childCount']) ?? leaf,
      playlistEntryId: m['playlistItemID']?.toString(),
      sortTitle: m['titleSort'] as String?,
      sortName: m['titleSort'] as String?,
      smart: asBool(m['smart']),
      poster: poster,
      thumb: thumb,
      backdrop: _img(m['art'] ?? m['grandparentArt']),
      parentId: m['parentRatingKey']?.toString(),
      grandparentId: m['grandparentRatingKey']?.toString(),
      parentTitle: m['parentTitle'] as String?,
      grandparentTitle: m['grandparentTitle'] as String?,
      index: asInt(m['index']),
      parentIndex: asInt(m['parentIndex']),
      contentRating: m['contentRating'] as String?,
      rating: rating,
      genres: [
        for (final g in (m['Genre'] as List?) ?? const [])
          '${(g as Map)['tag']}'
      ],
      people: [
        for (final d in (m['Director'] as List?) ?? const [])
          Person(name: '${(d as Map)['tag']}', role: 'Director'),
        for (final r in (m['Role'] as List?) ?? const [])
          Person(
            name: '${(r as Map)['tag']}',
            role: r['role'] as String?,
            image: _img(r['thumb']),
          ),
      ],
      studio: m['studio'] as String?,
      addedAt: ts(m['addedAt']),
      lastViewedAt: ts(m['lastViewedAt']),
      versions: [
        for (final media in (m['Media'] as List?) ?? const [])
          _version(media as Map<String, dynamic>),
      ],
      chapters: [
        for (final c in (m['Chapter'] as List?) ?? const [])
          Chapter(
            title: ((c as Map)['tag'] as String?)?.isNotEmpty == true
                ? c['tag'] as String
                : 'Chapter ${asInt(c['index']) ?? ''}',
            start: Duration(milliseconds: asInt(c['startTimeOffset']) ?? 0),
            thumb: _img(c['thumb']),
          ),
      ],
      markers: [
        for (final k in (m['Marker'] as List?) ?? const [])
          if ((k as Map)['type'] == 'intro' || k['type'] == 'credits')
            Marker(
              type: k['type'] == 'intro'
                  ? MarkerType.intro
                  : MarkerType.credits,
              start: Duration(milliseconds: asInt(k['startTimeOffset']) ?? 0),
              end: Duration(milliseconds: asInt(k['endTimeOffset']) ?? 0),
            ),
      ],
      externalIds: ids,
      libraryId: m['librarySectionID']?.toString(),
    );
  }

  MediaVersion _version(Map<String, dynamic> media) {
    final parts = (media['Part'] as List?) ?? const [];
    final part =
        parts.isEmpty ? const <String, dynamic>{} : parts.first as Map;
    String? hdr;
    final streams = <MediaStreamInfo>[];
    for (final raw in (part['Stream'] as List?) ?? const []) {
      final s = raw as Map;
      final type = switch (asInt(s['streamType'])) {
        1 => StreamType.video,
        2 => StreamType.audio,
        3 => StreamType.subtitle,
        _ => null,
      };
      if (type == null) continue;
      if (type == StreamType.video) {
        if (asBool(s['DOVIPresent'])) {
          hdr = 'DV';
        } else if (s['colorTrc'] == 'smpte2084') {
          hdr = 'HDR10';
        } else if (s['colorTrc'] == 'arib-std-b67') {
          hdr = 'HLG';
        }
      }
      final key = s['key'] as String?;
      streams.add(MediaStreamInfo(
        id: '${s['id']}',
        type: type,
        title:
            '${s['extendedDisplayTitle'] ?? s['displayTitle'] ?? s['title'] ?? s['codec'] ?? 'Track'}',
        codec: s['codec'] as String?,
        language: (s['languageTag'] ?? s['languageCode']) as String?,
        isDefault: asBool(s['default']),
        isForced: asBool(s['forced']),
        isExternal: key != null,
        isTransient: asBool(s['transient']),
        selected: asBool(s['selected']),
        channels: asInt(s['channels']),
        url: key == null ? null : '$_base$key?X-Plex-Token=$_token',
      ));
    }
    var width = asInt(media['width']), height = asInt(media['height']);
    if (width == null && height == null) {
      // List responses often only carry the label.
      (width, height) = switch ('${media['videoResolution']}'.toLowerCase()) {
        '4k' => (3840, 2160),
        '1080' => (1920, 1080),
        '720' => (1280, 720),
        'sd' || '480' || '576' => (720, 480),
        _ => (null, null),
      };
    }
    return MediaVersion(
      id: '${media['id']}',
      partId: part['id']?.toString(),
      partKey: part['key'] as String?,
      container: media['container'] as String?,
      videoCodec: media['videoCodec'] as String?,
      audioCodec: media['audioCodec'] as String?,
      width: width,
      height: height,
      bitrateKbps: asInt(media['bitrate']),
      audioChannels: asInt(media['audioChannels']),
      hdr: hdr,
      streams: streams,
      name: media['editionTitle'] as String?,
    );
  }

  // -- browsing -------------------------------------------------------------

  @override
  Future<List<Library>> libraries() async {
    final c = await _get('/library/sections');
    final out = <Library>[];
    for (final raw in (c['Directory'] as List?) ?? const []) {
      final d = raw as Map<String, dynamic>;
      final kind = switch (d['type']) {
        'movie' => LibraryKind.movies,
        'show' => LibraryKind.shows,
        'artist' => LibraryKind.music,
        _ => null, // photos are out of scope
      };
      if (kind == null) continue;
      out.add(Library(
        serverId: serverId,
        id: '${d['key']}',
        title: '${d['title']}',
        kind: kind,
        art: _img(d['art'] ?? d['composite']),
      ));
    }
    return out;
  }

  @override
  Future<List<MediaItem>> continueWatching() async {
    try {
      return _items(
          await _get('/hubs/continueWatching/items', {'count': 24}));
    } on DioException {
      return _items(await _get('/library/onDeck'));
    }
  }

  @override
  Future<List<MediaItem>> nextUp() async => const [];

  @override
  Future<List<MediaItem>> recentlyAdded(Library library,
      {int limit = 20}) async {
    final type = _typeFor(library.kind, LibraryView.albums);
    final c = await _get('/library/sections/${library.id}/all', {
      'type': type,
      'sort': library.kind == LibraryKind.shows
          ? 'episode.addedAt:desc'
          : 'addedAt:desc',
      'X-Plex-Container-Start': 0,
      'X-Plex-Container-Size': limit,
    });
    return _items(c);
  }

  static int _musicType(MusicList kind) => switch (kind) {
        MusicList.artists => 8,
        MusicList.albums => 9,
        MusicList.tracks => 10,
      };

  /// What titles in the '#' folder start with: digits, ASCII and common
  /// typographic punctuation, and "The" + a digit ("The 1975").
  static final _hashStarts = [
    for (var d = 0; d < 10; d++) ...['$d', 'The $d'],
    ...'#[("\'.!&*/-_@\$+?:;=~<>{}^|`'.split(''),
    ...'…“”‘’「『«»„¡¿–—'.split(''),
  ];

  /// `title<` is Plex's "begins with" (verified on PMS 1.43.5: exact, while
  /// its firstCharacter counts and offsets disagree with the sort for tracks
  /// and albums). Values are or-ed: "B,The B" plus accented forms (it
  /// doesn't fold accents). Then [MediaBackend.underLetter] keeps exactly
  /// what belongs, reading on while a page was all "The …" titles for other
  /// letters (T matches every "The"). '#' also reads the end of the sort,
  /// where Plex puts titles in other scripts (日本語, Кириллица).
  @override
  Future<List<MediaItem>> musicStartingWith(
          Library library, MusicList kind, String letter,
          {int limit = 500}) =>
      _startingWith(library, kind, letter, limit);

  /// [musicStartingWith] with [extra] filters (a genre's A–Z folders).
  ///
  /// [byArtist]: songs whose *artist* is under [letter] (`artist.title<=`,
  /// verified on the user's PMS 2026-11-21: "The Bangles" among B's songs).
  Future<List<MediaItem>> _startingWith(
      Library library, MusicList kind, String letter, int limit,
      {Map<String, dynamic> extra = const {}, bool byArtist = false}) async {
    final field = byArtist ? 'artist.title' : 'title';
    final sort = byArtist ? 'artist.titleSort' : 'titleSort';
    String nameOf(MediaItem i) => byArtist ? i.grandparentTitle ?? '' : i.title;
    final starts = letter == '#'
        ? _hashStarts
        : [letter, 'The $letter', ...MediaBackend.accentsOf(letter)];
    final path = '/library/sections/${library.id}/all';
    final kept = <MediaItem>[];
    final seen = <String>{};
    void keep(Iterable<MediaItem> items) {
      for (final i in items) {
        if (kept.length < limit &&
            MediaBackend.underLetter(nameOf(i), letter) &&
            seen.add(i.id)) {
          kept.add(i);
        }
      }
    }

    for (var start = 0, page = 0; page < 4 && kept.length < limit; page++) {
      final c = await _get(path, {
        'type': _musicType(kind),
        'sort': sort,
        '$field<': starts.join(','),
        ...extra,
        'X-Plex-Container-Start': start,
        'X-Plex-Container-Size': limit,
      });
      final items = _items(c);
      keep(items);
      start += items.length;
      if (items.length < limit || start >= (asInt(c['totalSize']) ?? 0)) break;
    }
    if (letter == '#' && kept.length < limit) {
      keep(_items(await _get(path, {
        'type': _musicType(kind),
        'sort': '$sort:desc',
        ...extra,
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': 100,
      })));
    }
    return kept;
  }

  // -- genres (car: Tracks → Genres) ------------------------------------------
  // Artist genres: on the user's PMS (2026-11-20) 21 clean ones vs 190 messy
  // album genres; albums and songs filter across levels with artist.genre.

  @override
  Future<List<FilterValue>> musicGenres(Library library) async {
    final c = await _get('/library/sections/${library.id}/genre', {'type': 8});
    return [
      for (final d in (c['Directory'] as List? ?? const []).cast<Map<String, dynamic>>())
        if (_tagId('${d['key'] ?? ''}') case final id? when d['title'] != null)
          FilterValue(id, '${d['title']}'),
    ];
  }

  /// A tag's id from its directory `key`: the bare id (PMS 1.43), a link
  /// whose query holds it (`…/all?genre=36814`, older servers) or a path
  /// ending in it.
  static String? _tagId(String key) {
    final uri = Uri.tryParse(key);
    if (uri == null || key.isEmpty) return null;
    for (final e in uri.queryParameters.entries) {
      if ((e.key == 'genre' || e.key.endsWith('.genre')) && e.value.isNotEmpty) {
        return e.value;
      }
    }
    final last = uri.pathSegments.where((p) => p.isNotEmpty).lastOrNull;
    return last == null || last == 'all' ? null : last;
  }

  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) async =>
      asInt((await _get('/library/sections/${library.id}/all', {
        'type': 10,
        'artist.genre': genre.id,
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': 0,
      }))['totalSize']) ??
      0;

  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
          {String? artistLetter, int limit = 500}) async =>
      artistLetter != null
          ? _startingWith(library, MusicList.tracks, artistLetter, limit,
              extra: {'artist.genre': genre.id}, byArtist: true)
          : _items(await _get('/library/sections/${library.id}/all', {
              'type': 10,
              'artist.genre': genre.id,
              'sort': 'artist.titleSort',
              'X-Plex-Container-Start': 0,
              'X-Plex-Container-Size': limit,
            }));

  @override
  Future<List<MediaItem>> genreTracks(Library library, FilterValue genre,
          {int limit = 200}) async =>
      _items(await _get('/library/sections/${library.id}/all', {
        'type': 10,
        'artist.genre': genre.id,
        'sort': 'random',
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': limit,
      }));

  @override
  Future<List<MediaItem>> recentTracks(Library library, {int limit = 200}) async =>
      _items(await _get('/library/sections/${library.id}/all', {
        'type': 10,
        'sort': 'addedAt:desc',
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': limit,
      }));

  @override
  Future<List<MediaItem>> topTracks(Library library, {int limit = 200}) async => [
        for (final t in _items(await _get('/library/sections/${library.id}/all', {
          'type': 10,
          'sort': 'viewCount:desc',
          'X-Plex-Container-Start': 0,
          'X-Plex-Container-Size': limit,
        })))
          if (t.played) t
      ];

  @override
  Future<List<MediaItem>> randomTracks(Library library,
          {int limit = 200}) async =>
      _items(await _get('/library/sections/${library.id}/all', {
        'type': 10,
        'sort': 'random',
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': limit,
      }));

  /// Albums by last play (verified on PMS 1.43.5: unplayed ones sort last
  /// with no `lastViewedAt`, so they're dropped here), then recently added.
  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) async {
    final played = _items(await _get('/library/sections/${library.id}/all', {
      'type': 9,
      'sort': 'lastViewedAt:desc',
      'X-Plex-Container-Start': 0,
      'X-Plex-Container-Size': limit,
    })).where((a) => a.lastViewedAt != null).toList();
    if (played.length >= limit) return played;
    return MediaBackend.mergeUnique(
        played, await recentlyAdded(library, limit: limit), limit);
  }

  static int _typeFor(LibraryKind kind, LibraryView view) => switch (kind) {
        LibraryKind.movies => 1,
        LibraryKind.shows => 2,
        LibraryKind.music => switch (view) {
            LibraryView.artists => 8,
            LibraryView.tracks => 10,
            _ => 9,
          },
        LibraryKind.other => 1,
      };

  /// What picks out [query]'s list in [library] (type, Unwatched,
  /// filters), shared by a page and a count so both see the same list.
  Map<String, dynamic> _listParams(Library library, LibraryQuery query) => {
        'type': _typeFor(library.kind, query.view),
        'includeCollections': 0,
        if (query.unwatchedOnly)
          library.kind == LibraryKind.shows ? 'unwatchedLeaves' : 'unwatched': 1,
        // `genre=6,203`: either genre; separate keys must all match. Only
        // the main grid is filtered (not a music library's Artists view).
        if (query.view == LibraryView.items || query.view == LibraryView.tracks)
          for (final e in query.filters.entries)
            if (e.value.isNotEmpty) e.key: e.value.map((v) => v.id).join(','),
      };

  @override
  Future<Paged> libraryItems(
    Library library, {
    int start = 0,
    int limit = 60,
    LibraryQuery query = const LibraryQuery(),
  }) async {
    final sort = switch (query.sort) {
      SortField.title => 'titleSort',
      SortField.added => 'addedAt',
      SortField.released => 'originallyAvailableAt',
      SortField.rating => 'audienceRating',
      SortField.plays => 'viewCount',
    };
    final c = await _get('/library/sections/${library.id}/all', {
      ..._listParams(library, query),
      // Ties keep pages stable: most songs share a play count (by title),
      // and equal keys generally fall back to the item id (verified on
      // PMS 1.43), so adjacent pages can't swap or drop boundary items
      // between requests.
      'sort': '$sort${query.descending ? ':desc' : ''}'
          '${query.sort == SortField.plays ? ',titleSort' : ''},id',
      'X-Plex-Container-Start': start,
      'X-Plex-Container-Size': limit,
    });
    final items = _items(c);
    return Paged(
        items, asInt(c['totalSize']) ?? asInt(c['size']) ?? items.length);
  }

  /// `titleSort<<X` ("sorts before X") with no items, just the count.
  @override
  Future<int?> countBefore(Library library, String letter,
      {LibraryQuery query = const LibraryQuery()}) async {
    final c = await _get('/library/sections/${library.id}/all', {
      ..._listParams(library, query),
      'titleSort<<': letter,
      'X-Plex-Container-Start': 0,
      'X-Plex-Container-Size': 0,
    });
    return asInt(c['totalSize']);
  }

  /// Verified on the owner's PMS (2026-12-04): artist and song counts are
  /// exact, album counts aren't (B said 272 while item 272 was still
  /// "Axis"). Movies and shows weren't checked: like albums, they never dim
  /// a letter up front (a dimmed letter that exists can't be reached).
  @override
  bool exactCounts(Library library, LibraryQuery query) =>
      library.kind == LibraryKind.music &&
      (query.view == LibraryView.artists || query.view == LibraryView.tracks);

  /// Shown first, in this order; the rest of the library's filters go
  /// under "More".
  static const _everydayFilters = [
    'genre', 'decade', 'year', 'collection', 'actor', 'director', 'studio',
    'network', 'contentRating', 'resolution', 'style', 'mood', 'label',
  ];
  static const _searchableFilters = {'actor', 'director', 'writer', 'producer'};

  @override
  Future<List<FilterCategory>> filterCategories(Library library,
      {LibraryView view = LibraryView.items}) async {
    // For the view's own type: a music library's plain /filters lists
    // artist filters, but the grid shows albums (type 9), Tracks songs (10).
    final c = await _get('/library/sections/${library.id}/filters',
        {'type': _typeFor(library.kind, view)});
    final cats = [
      for (final d in ((c['Directory'] as List?) ?? const []).whereType<Map>())
        // Yes/no filters have no value list (Unwatched has its own switch).
        if (d['filterType'] != 'boolean' && d['filter'] != null)
          FilterCategory(
            '${d['filter']}',
            '${d['title'] ?? d['filter']}',
            searchable: _searchableFilters.contains(d['filter']),
            more: !_everydayFilters.contains(d['filter']),
            path: d['key'] as String?,
          ),
    ];
    int rank(FilterCategory f) {
      final i = _everydayFilters.indexOf(f.id);
      return i < 0 ? _everydayFilters.length : i;
    }
    // Stable: the server's order within each group.
    final indexed = cats.indexed.toList()
      ..sort((a, b) {
        final r = rank(a.$2).compareTo(rank(b.$2));
        return r != 0 ? r : a.$1.compareTo(b.$1);
      });
    return [for (final (_, f) in indexed) f];
  }

  @override
  Future<List<FilterValue>> filterValues(
      Library library, FilterCategory category,
      {String? search}) async {
    final c = await _get(
        category.path ?? '/library/sections/${library.id}/${category.id}');
    final all = [
      for (final d in ((c['Directory'] as List?) ?? const []).whereType<Map>())
        if (d['key'] != null) FilterValue('${d['key']}', '${d['title'] ?? d['key']}'),
    ];
    final q = search?.trim().toLowerCase() ?? '';
    return q.isEmpty
        ? all
        : all.where((v) => v.title.toLowerCase().contains(q)).toList();
  }

  @override
  Future<List<MediaItem>> collections(Library? library) async {
    final libs = library != null ? [library] : await libraries();
    final out = <MediaItem>[];
    for (final l in libs) {
      try {
        out.addAll(_items(await _get('/library/sections/${l.id}/collections')));
      } on DioException {
        // A library without collection support.
      }
    }
    return out;
  }

  @override
  Future<List<MediaItem>> playlists() async =>
      visiblePlaylists(_items(await _get('/playlists'))
          .where((p) => p.kind == MediaKind.playlist)
          .toList());

  @override
  Future<List<MediaItem>> folders(Library library) async =>
      _items(await _get('/library/sections/${library.id}/folder'));

  @override
  Future<List<MediaItem>> children(MediaItem parent) async {
    final path = switch (parent.kind) {
      MediaKind.collection => '/library/collections/${parent.id}/children',
      MediaKind.playlist => '/playlists/${parent.id}/items',
      MediaKind.folder => parent.id,
      _ => '/library/metadata/${parent.id}/children',
    };
    final list = _items(await _get(path));
    return parent.kind == MediaKind.show || parent.kind == MediaKind.season
        ? inSeriesOrder(list)
        : list;
  }

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    if (kind == MediaKind.folder) {
      return MediaItem(
          serverId: serverId, id: id, kind: MediaKind.folder, title: 'Folder');
    }
    final c = kind == MediaKind.playlist
        ? await _get('/playlists/$id')
        : await _get('/library/metadata/$id',
            {'includeChapters': 1, 'includeMarkers': 1});
    final list = _items(c);
    if (list.isEmpty) throw StateError('Item not found');
    return list.first;
  }

  @override
  Future<List<MediaItem>> similar(MediaItem item) async {
    try {
      final c = await _get('/hubs/metadata/${item.id}/related', {'count': 12});
      final seen = <String>{item.id};
      final out = <MediaItem>[];
      for (final h in (c['Hub'] as List?) ?? const []) {
        for (final i in _items(h as Map<String, dynamic>)) {
          if (i.kind != MediaKind.folder && seen.add(i.id)) out.add(i);
        }
      }
      return out.take(24).toList();
    } on DioException {
      return const [];
    }
  }

  @override
  Future<List<Shelf>> discover() async {
    final c = await _get('/hubs', {
      'count': 16,
      'excludeContinueWatching': 1,
      'includeLibraryPlaylists': 0,
    });
    final out = <Shelf>[];
    for (final raw in (c['Hub'] as List?) ?? const []) {
      final h = raw as Map<String, dynamic>;
      final items =
          _items(h).where((i) => i.kind != MediaKind.folder).toList();
      if (items.isEmpty) continue;
      final id = '${h['hubIdentifier']}';
      if (id.contains('ondeck') || id.contains('continue')) continue;
      out.add(Shelf('${h['title']}', items));
    }
    return out;
  }

  /// The library's own hubs, as on the Recommended tab of Plex's apps.
  @override
  Future<List<Shelf>> recommended(Library library) async {
    final c = await _get('/hubs/sections/${library.id}', {
      'count': 16,
      'includeLibraryPlaylists': 0,
      'includeStations': 0,
      'includeRecentChannels': 0,
    });
    final out = <Shelf>[];
    for (final raw in (c['Hub'] as List?) ?? const []) {
      final h = raw as Map<String, dynamic>;
      final items = _items(h)
          .where((i) => i.kind != MediaKind.folder && i.kind != MediaKind.unknown)
          .toList();
      if (items.isEmpty) continue;
      final id = '${h['hubIdentifier']}';
      out.add(Shelf(
        '${h['title']}',
        items,
        landscape: id.contains('inprogress') ||
            id.contains('ondeck') ||
            id.contains('continue'),
      ));
    }
    return out;
  }

  @override
  Future<List<MediaItem>> search(String query) async {
    final c = await _get('/hubs/search',
        {'query': query, 'limit': 24, 'includeCollections': 1});
    final out = <MediaItem>[];
    for (final h in (c['Hub'] as List?) ?? const []) {
      out.addAll(_items(h as Map<String, dynamic>).where((i) =>
          i.kind != MediaKind.folder && i.kind != MediaKind.unknown));
    }
    return out;
  }

  @override
  Future<MediaItem?> nextEpisode(MediaItem episode) async {
    final show = episode.grandparentId;
    if (episode.kind != MediaKind.episode || show == null) return null;
    final all =
        inSeriesOrder(_items(await _get('/library/metadata/$show/allLeaves')));
    final i = all.indexWhere((e) => e.id == episode.id);
    return (i < 0 || i + 1 >= all.length) ? null : all[i + 1];
  }

  @override
  Future<List<Marker>> markers(MediaItem item) async {
    if (item.markers.isNotEmpty) return item.markers;
    return (await this.item(item.id)).markers;
  }

  // -- playback -------------------------------------------------------------

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    final full = item.versions.any((v) => v.partKey != null && v.streams.isNotEmpty)
        ? item
        : await this.item(item.id);
    if (full.versions.isEmpty) throw StateError('Nothing playable here');
    final mediaIndex = request.versionId == null
        ? 0
        : full.versions
            .indexWhere((v) => v.id == request.versionId)
            .clamp(0, full.versions.length - 1);
    final v = full.versions[mediaIndex];
    final session = const Uuid().v4();

    // The limit is a maximum: a file that already fits plays untouched.
    final cap = request.maxBitrateKbps;
    final fits = (cap == null ||
            (v.bitrateKbps != null && v.bitrateKbps! <= cap)) &&
        // HD only: HDR, Dolby Vision and 4K get converted to 1080p SDR.
        !(request.sdrOnly && v.beyondHd);
    if (item.kind.isAudio || (fits && !request.forceTranscode)) {
      return PlaybackSource(
        url: '$_base${v.partKey}?X-Plex-Token=$_token',
        method: PlayMethod.directPlay,
        sessionId: session,
        version: v,
        audioStreams: v.audio,
        subtitleStreams: v.subtitles,
      );
    }

    // The transcoder reads its audio/subtitle choice from the part.
    var activeV = v;
    MediaVersion pickRefreshed(MediaItem refreshed) =>
        refreshed.versions
            .where((ver) => ver.id == activeV.id)
            .firstOrNull ??
        (mediaIndex < refreshed.versions.length
            ? refreshed.versions[mediaIndex]
            : activeV);
    if (activeV.partId != null &&
        (request.audioStreamId != null || request.subtitleStreamId != null)) {
      try {
        await _dio.put<dynamic>('/library/parts/${activeV.partId}',
            queryParameters: {
              'audioStreamID': ?request.audioStreamId,
              if (request.subtitleStreamId != null)
                'subtitleStreamID': request.subtitleStreamId!.isEmpty
                    ? 0
                    : request.subtitleStreamId,
              'allParts': 1,
            });
        // Clearing subtitles deletes any `transient="1"` stream on PMS;
        // refresh the part so the player never offers a vanished stream ID.
        if (request.subtitleStreamId == '' &&
            activeV.subtitles.any((s) => s.isTransient)) {
          try {
            activeV = pickRefreshed(await this.item(item.id));
          } catch (_) {}
        }
      } on DioException catch (e) {
        final missingSub = e.response?.statusCode == 400 &&
            (request.subtitleStreamId?.isNotEmpty ?? false);
        if (!missingSub) rethrow;
        try {
          activeV = pickRefreshed(await this.item(item.id));
        } catch (_) {}
        if (activeV.streams.any((s) => s.id == request.subtitleStreamId)) {
          activeV = MediaVersion(
            id: activeV.id,
            partId: activeV.partId,
            partKey: activeV.partKey,
            container: activeV.container,
            videoCodec: activeV.videoCodec,
            audioCodec: activeV.audioCodec,
            width: activeV.width,
            height: activeV.height,
            bitrateKbps: activeV.bitrateKbps,
            audioChannels: activeV.audioChannels,
            hdr: activeV.hdr,
            streams: [
              for (final s in activeV.streams)
                if (s.id != request.subtitleStreamId) s,
            ],
            name: activeV.name,
          );
        }
        if (activeV.partId != null) {
          final validAudio = request.audioStreamId != null &&
                  activeV.audio.any((a) => a.id == request.audioStreamId)
              ? request.audioStreamId
              : null;
          await _dio.put<dynamic>('/library/parts/${activeV.partId}',
              queryParameters: {
                'audioStreamID': ?validAudio,
                'subtitleStreamID': 0,
                'allParts': 1,
              });
        }
      }
    }
    final kbps = request.sdrOnly && (cap == null || cap > 20000)
        ? 20000
        : (cap ?? 20000);
    final res = request.sdrOnly && kbps >= 8000
        ? '1920x1080'
        : kbps >= 30000
        ? '3840x2160'
        : kbps >= 8000
            ? '1920x1080'
            : kbps >= 2000
                ? '1280x720'
                : kbps >= 1000
                    ? '854x480'
                    : '640x360';
    final q = <String, String>{
      'path': '/library/metadata/${item.id}',
      'mediaIndex': '$mediaIndex',
      'partIndex': '0',
      'protocol': 'hls',
      'fastSeek': '1',
      'directPlay': '0',
      'directStream': '0',
      'directStreamAudio': '1',
      'videoQuality': '100',
      'maxVideoBitrate': '$kbps',
      'videoResolution': res,
      'subtitles': 'burn',
      'subtitleSize': '100',
      'audioBoost': '100',
      'mediaBufferSize': '102400',
      'hasMDE': '1',
      'location': 'wan',
      'session': session,
      'X-Plex-Session-Identifier': session,
      'X-Plex-Client-Profile-Extra':
          'add-transcode-target(type=videoProfile&context=streaming&protocol=hls'
              '&container=mpegts&videoCodec=h264&audioCodec=aac,ac3,mp3)',
      ...ClientInfo.plexHeaders,
      'X-Plex-Token': _token,
    }..remove('Accept');
    // Register the transcode decision first: without it, PMS denies a second
    // start.m3u8 (400 "session lacking decision") when switching tracks or
    // quality mid-playback.
    await _dio.get<dynamic>('/video/:/transcode/universal/decision',
        queryParameters: q);
    return PlaybackSource(
      url: Uri.parse('$_base/video/:/transcode/universal/start.m3u8')
          .replace(queryParameters: q)
          .toString(),
      method: PlayMethod.transcode,
      sessionId: session,
      version: activeV,
      audioStreams: activeV.audio,
      subtitleStreams: activeV.subtitles,
      burnsSubtitles: true,
    );
  }

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) async {
    await _dio.get<dynamic>('/:/timeline', queryParameters: {
      'ratingKey': item.id,
      'key': '/library/metadata/${item.id}',
      'state': state == PlayState.started ? 'playing' : state.name,
      'time': position.inMilliseconds,
      'duration': item.duration?.inMilliseconds ?? 0,
      'X-Plex-Session-Identifier': source.sessionId,
    });
    if (state == PlayState.stopped && source.method == PlayMethod.transcode) {
      try {
        await _dio.get<dynamic>('/video/:/transcode/universal/stop',
            queryParameters: {'session': source.sessionId});
      } on DioException catch (e) {
        // timeline(state=stopped) already whacks the session on PMS 1.43, so
        // /stop often answers 404 right after.
        if (e.response?.statusCode != 404) rethrow;
      }
    }
  }

  @override
  Future<void> setPlayed(MediaItem item, bool played) =>
      _dio.get<dynamic>(played ? '/:/scrobble' : '/:/unscrobble',
          queryParameters: {
            'identifier': 'com.plexapp.plugins.library',
            'key': item.id,
          });

  // -- on-demand subtitles --------------------------------------------------

  @override
  bool canSearchSubtitles(MediaItem item) =>
      !item.external &&
      (item.kind == MediaKind.movie || item.kind == MediaKind.episode);

  @override
  Future<List<SubtitleCandidate>> searchSubtitles(
    MediaItem item, {
    required String language,
    String? versionId,
    String? title,
  }) async {
    final Map<String, dynamic> c;
    try {
      c = await _get('/library/metadata/${item.id}/subtitles', {
        'language': iso639_1(language),
        'hearingImpaired': 0,
        'forced': 0,
        'mediaItemID': ?versionId,
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
      });
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Plex refused subtitle search for this account.');
      }
      rethrow;
    }
    final out = <SubtitleCandidate>[
      for (final raw in (c['Stream'] as List?) ?? const [])
        if (raw is Map && raw['key'] is String)
          SubtitleCandidate(
            id: raw['key'] as String,
            title: '${raw['title'] ?? raw['displayTitle'] ?? 'Subtitles'}',
            languageCode:
                '${raw['languageCode'] ?? raw['languageTag'] ?? language}',
            language: raw['language'] as String?,
            codec: (raw['codec'] ?? raw['format']) as String?,
            provider: raw['providerTitle'] as String?,
            hearingImpaired: asBool(raw['hearingImpaired']),
            forced: asBool(raw['forced']),
            perfectMatch: asBool(raw['perfectMatch']),
            score: asDouble(raw['score']),
          ),
    ];
    out.sort((a, b) {
      final pm = (b.perfectMatch ? 1 : 0).compareTo(a.perfectMatch ? 1 : 0);
      if (pm != 0) return pm;
      return (b.score ?? 0).compareTo(a.score ?? 0);
    });
    return out;
  }

  @override
  Future<MediaStreamInfo?> downloadSubtitle(
    MediaItem item,
    SubtitleCandidate subtitle, {
    String? versionId,
  }) async {
    MediaVersion? pickVersion(MediaItem it) =>
        it.versions.where((v) => v.id == versionId).firstOrNull ??
        it.versions.firstOrNull;
    var baseline = item;
    if (pickVersion(baseline)?.streams.isEmpty ?? true) {
      try {
        baseline = await this.item(item.id, kind: item.kind);
      } catch (_) {}
    }
    final beforeIds = {
      for (final s
          in pickVersion(baseline)?.subtitles ?? const <MediaStreamInfo>[])
        s.id,
    };
    try {
      await _dio.put<dynamic>(
        '/library/metadata/${item.id}/subtitles',
        queryParameters: {
          'key': subtitle.id,
          'codec': ?subtitle.codec,
          'language': subtitle.languageCode,
          'hearingImpaired': subtitle.hearingImpaired ? 1 : 0,
          'forced': subtitle.forced ? 1 : 0,
          'providerTitle': ?subtitle.provider,
          'mediaItemID': ?versionId,
          'transient': 0,
        },
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Plex refused to download subtitles for this account.');
      }
      rethrow;
    }
    // PMS downloads on-demand subtitles asynchronously; poll the item until
    // the new stream appears on the part (matching Plex Web's behaviour).
    for (var attempt = 0; attempt < 24; attempt++) {
      if (attempt > 0 && subtitlePollDelay > Duration.zero) {
        await Future<void>.delayed(subtitlePollDelay);
      }
      final fresh = await this.item(item.id, kind: item.kind);
      final subs = pickVersion(fresh)?.subtitles ?? const [];
      final byKey = subs
          .where((s) => (s.url ?? '').contains('${subtitle.id}?'))
          .firstOrNull;
      if (byKey != null) return byKey;
      final added = subs.where((s) => !beforeIds.contains(s.id)).firstOrNull;
      if (added != null) return added;
    }
    throw const BackendException(
        'Plex didn\'t finish downloading that subtitle in time.');
  }

  // -- managing items -------------------------------------------------------

  /// Maps the server refusing (managed profiles, shared users) to a message.
  Future<T> _manage<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only the server owner can manage items on this Plex server.');
      }
      rethrow;
    }
  }

  Future<bool>? _deletionAllowed;

  /// Plex refuses deletes unless the owner turned on Settings → Library →
  /// "Allow media deletion". Read it once; unreadable (not the owner) = no.
  Future<bool> _canDelete() => _deletionAllowed ??= () async {
        try {
          final c = await _get('/:/prefs');
          final pref = ((c['Setting'] as List?) ?? const [])
              .whereType<Map>()
              .where((s) => s['id'] == 'allowMediaDeletion')
              .firstOrNull;
          return asBool(pref?['value']);
        } on DioException {
          return false;
        }
      }();

  @override
  Future<Set<ManageAction>> manageActions(MediaItem item) async {
    if (item.external) return const {};
    if (item.kind == MediaKind.playlist) return MediaBackend.playlistActions(item);
    final actions = _manageActionsFor(item.kind);
    // Subtitle search mirrors the player: offered whenever the server can do
    // it, independent of delete/ownership rights.
    final subs = canSearchSubtitles(item)
        ? const {ManageAction.subtitles}
        : const <ManageAction>{};
    if (actions.isEmpty || !await _canDelete()) return {...actions, ...subs};
    return {
      ...actions,
      ...subs,
      ManageAction.delete,
      if (deletableVersions(item).isNotEmpty) ManageAction.deleteVersion,
    };
  }

  static Set<ManageAction> _manageActionsFor(MediaKind kind) {
    return switch (kind) {
      MediaKind.movie || MediaKind.show => ManageAction.values.toSet()
        ..remove(ManageAction.delete)
        ..remove(ManageAction.deleteVersion)
        ..remove(ManageAction.removeFromPlaylist)
        ..remove(ManageAction.deletePlaylist),
      MediaKind.season => const {
          ManageAction.edit,
          ManageAction.refresh,
          ManageAction.analyze,
          ManageAction.poster,
          ManageAction.upload,
          ManageAction.background,
          ManageAction.uploadBackground,
        },
      MediaKind.episode => const {
          ManageAction.edit,
          ManageAction.refresh,
          ManageAction.analyze,
        },
      _ => const {},
    };
  }

  @override
  Future<void> editDetails(MediaItem item,
      {required String title,
      required String summary,
      String? sortTitle,
      int? year,
      List<String>? genres}) {
    // Genres are tags. `genre[n].tag.tag` sets the whole list (as Plex's
    // editor and python-plexapi send it), and the dropped ones are removed.
    // Plex matches tags ignoring case, so a case-only fix isn't "dropped".
    final kept = {...?genres?.map((g) => g.toLowerCase())};
    final removed = genres == null
        ? null
        : item.genres.where((g) => !kept.contains(g.toLowerCase())).toList();
    final type = switch (item.kind) {
      MediaKind.movie => 1,
      MediaKind.show => 2,
      MediaKind.season => 3,
      MediaKind.episode => 4,
      _ => null,
    };
    // The same request Plex's editor makes: values plus locks.
    return _manage(() => _dio.put<dynamic>(
          item.libraryId != null
              ? '/library/sections/${item.libraryId}/all'
              : '/library/metadata/${item.id}',
          queryParameters: {
            'type': ?type,
            'id': item.id,
            'title.value': title,
            'title.locked': 1,
            'summary.value': summary,
            'summary.locked': 1,
            if (sortTitle != null) ...{
              'titleSort.value': sortTitle,
              'titleSort.locked': 1,
            },
            if (year != null) ...{'year.value': year, 'year.locked': 1},
            if (genres != null) ...{
              for (final (n, g) in genres.indexed) 'genre[$n].tag.tag': g,
              if (removed!.isNotEmpty) 'genre[].tag.tag-': removed.join(','),
              'genre.locked': 1,
            },
          },
        ));
  }

  @override
  Future<void> removeFromPlaylist(MediaItem playlist, MediaItem entry) async {
    final entryId = MediaBackend.entryIdOf(entry);
    try {
      await _dio.delete<dynamic>('/playlists/${playlist.id}/items/$entryId');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Plex refused to change this playlist. Only its owner can.');
      }
      rethrow;
    }
  }

  @override
  Future<void> deletePlaylist(MediaItem playlist) async {
    try {
      await _dio.delete<dynamic>('/playlists/${playlist.id}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Plex refused to delete this playlist. Only its owner can.');
      }
      rethrow;
    }
  }

  @override
  Future<void> deleteItem(MediaItem item) async {
    try {
      await _dio.delete<dynamic>('/library/metadata/${item.id}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException('Plex refused to delete this. The server '
            'owner must allow media deletion in Settings → Library.');
      }
      rethrow;
    }
  }

  @override
  Future<void> deleteVersion(MediaItem item, MediaVersion version) async {
    try {
      await _dio
          .delete<dynamic>('/library/metadata/${item.id}/media/${version.id}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException('Plex refused to delete this. The server '
            'owner must allow media deletion in Settings → Library.');
      }
      rethrow;
    }
  }

  @override
  Future<void> refreshMetadata(MediaItem item) => _manage(
      () => _dio.put<dynamic>('/library/metadata/${item.id}/refresh'));

  @override
  Future<void> analyze(MediaItem item) => _manage(
      () => _dio.put<dynamic>('/library/metadata/${item.id}/analyze'));

  @override
  Future<void> unmatch(MediaItem item) => _manage(
      () => _dio.put<dynamic>('/library/metadata/${item.id}/unmatch'));

  Map<String, ({String? agent, String? language})>? _sections;

  /// The metadata agent and language a library uses; match searches need them.
  Future<({String? agent, String? language})> _sectionInfo(
      String? libraryId) async {
    _sections ??= {
      for (final raw in ((await _get('/library/sections'))['Directory']
              as List?) ??
          const [])
        '${(raw as Map)['key']}': (
          agent: raw['agent'] as String?,
          language: raw['language'] as String?,
        ),
    };
    return _sections![libraryId] ?? (agent: null, language: null);
  }

  @override
  Future<List<MatchCandidate>> searchMatches(MediaItem item,
      {required String title, int? year}) async {
    final section = await _sectionInfo(item.libraryId);
    final c = await _manage(() => _get('/library/metadata/${item.id}/matches', {
          'manual': 1,
          'title': title,
          'year': ?year,
          'agent': ?section.agent,
          'language': ?section.language,
        }));
    return [
      for (final raw in (c['SearchResult'] as List?) ?? const [])
        if ((raw as Map)['guid'] != null)
          MatchCandidate(
            id: '${raw['guid']}',
            title: '${raw['name'] ?? raw['title'] ?? ''}',
            year: asInt(raw['year']),
            score: asInt(raw['score']),
            image: _img(raw['thumb']),
            overview: raw['summary'] as String?,
            source: _agentName('${raw['guid']}'),
          ),
    ];
  }

  static String? _agentName(String guid) {
    final scheme = guid.split('://').first;
    return switch (scheme) {
      'plex' => 'Plex',
      'com.plexapp.agents.imdb' => 'IMDb',
      'com.plexapp.agents.themoviedb' || 'tmdb' => 'TMDB',
      'com.plexapp.agents.thetvdb' || 'tvdb' => 'TheTVDB',
      _ => null,
    };
  }

  @override
  Future<void> applyMatch(MediaItem item, MatchCandidate match) => _manage(
      () => _dio.put<dynamic>('/library/metadata/${item.id}/match',
              queryParameters: {
                'guid': match.id,
                'name': match.title,
                'year': ?match.year,
              }));

  static String _artPath(ArtworkKind kind) =>
      kind == ArtworkKind.poster ? 'poster' : 'art';

  @override
  Future<List<ArtworkOption>> artwork(MediaItem item, ArtworkKind kind) async {
    final c = await _manage(
        () => _get('/library/metadata/${item.id}/${_artPath(kind)}s'));
    return [
      for (final raw in (c['Metadata'] as List?) ?? const [])
        if (_img((raw as Map)['thumb'] ?? raw['key']) case final image?)
          ArtworkOption(
            // Plex selects by the option's ratingKey (a URL or upload path).
            id: '${raw['ratingKey'] ?? raw['key']}',
            image: image,
            selected: asBool(raw['selected']),
            source: raw['provider'] as String?,
          ),
    ];
  }

  @override
  Future<void> setArtwork(
          MediaItem item, ArtworkKind kind, ArtworkOption option) =>
      _manage(() => _dio.put<dynamic>(
          '/library/metadata/${item.id}/${_artPath(kind)}',
          queryParameters: {'url': option.id}));

  /// Plex stores the upload and selects it.
  @override
  Future<void> uploadArtwork(MediaItem item, ArtworkKind kind,
      {Uint8List? bytes, String? mimeType, String? url}) {
    final path = '/library/metadata/${item.id}/${_artPath(kind)}s';
    if (url != null) {
      return _manage(
          () => _dio.post<dynamic>(path, queryParameters: {'url': url}));
    }
    final data = bytes ?? Uint8List(0);
    return _manage(() => _dio.post<dynamic>(
          path,
          // Sent as the raw body, not encoded.
          data: Stream.value(data),
          options: Options(
            contentType: mimeType ?? 'image/jpeg',
            headers: {Headers.contentLengthHeader: data.length},
          ),
        ));
  }

  // -- playlists ------------------------------------------------------------

  static String? _playlistType(MediaItem item) => item.kind.isMusic
      ? 'audio'
      : (item.kind.isVideo ||
              item.kind == MediaKind.show ||
              item.kind == MediaKind.season)
          ? 'video'
          : null;

  String? _machineId;

  Future<String> machineIdentifier() async =>
      _machineId ??= config.machineId?.isNotEmpty == true
          ? config.machineId!
          : '${(await _get('/identity'))['machineIdentifier']}';

  /// Plex addresses items by `server://<machine id>/…` URIs; several ids are
  /// comma-separated.
  Future<String> _keysUri(Iterable<String> ids) async {
    for (final id in ids) {
      if (!isRatingKey(id)) throw ArgumentError.value(id, 'id', 'not a Plex id');
    }
    return 'server://${await machineIdentifier()}/com.plexapp.plugins.library'
        '/library/metadata/${ids.join(',')}';
  }

  Future<String> _itemUri(MediaItem item) => _keysUri([item.id]);

  @override
  bool canAddToPlaylist(MediaItem item) =>
      !item.external && _playlistType(item) != null;

  @override
  Future<List<MediaItem>> playlistsFor(MediaItem item) async {
    final c = await _get('/playlists',
        {'playlistType': ?_playlistType(item), 'smart': 0});
    return visiblePlaylists(
        _items(c).where((p) => p.kind == MediaKind.playlist).toList());
  }

  /// `id` narrows a playlist's items to that video (verified on PMS 1.43.5:
  /// ~1.8 KB instead of the whole list). The id check stays in case a server
  /// ignores the filter.
  @override
  Future<List<MediaItem>> playlistEntriesOf(
          MediaItem playlist, MediaItem item) async =>
      [
        for (final e in _items(await _get(
            '/playlists/${playlist.id}/items', {'id': item.id})))
          if (e.id == item.id) e
      ];

  @override
  Future<List<MediaItem>> playlistTracks(MediaItem playlist, {int? limit}) async =>
      _items(await _get('/playlists/${playlist.id}/items', {
        if (limit != null) ...{
          'X-Plex-Container-Start': 0,
          'X-Plex-Container-Size': limit,
        },
      }));

  /// Smart ones too ("❤️ Tracks", rules): Plex fills their items when read.
  @override
  Future<List<MediaItem>> musicPlaylists() async => visiblePlaylists(
      _items(await _get('/playlists', {'playlistType': 'audio'}))
          .where((p) => p.kind == MediaKind.playlist)
          .toList());

  @override
  Future<void> addToPlaylist(MediaItem playlist, MediaItem item) async {
    await _dio.put<dynamic>('/playlists/${playlist.id}/items',
        queryParameters: {'uri': await _itemUri(item)});
  }

  @override
  Future<void> createPlaylist(String title, MediaItem item) async {
    await _dio.post<dynamic>('/playlists', queryParameters: {
      'type': ?_playlistType(item),
      'title': title,
      'smart': 0,
      'uri': await _itemUri(item),
    });
  }

  // -- whole playlists (copy, backup, restore) -------------------------------

  static List<Map<String, dynamic>> _raw(Map<String, dynamic> c) =>
      ((c['Metadata'] as List?) ?? const []).cast<Map<String, dynamic>>();

  static List<BackupItem> _backupItems(Map<String, dynamic> c) =>
      [for (final m in _raw(c)) BackupItem.fromPlex(m)];

  /// Every audio and video playlist, hidden libraries included: a backup of
  /// "all" must not silently miss some.
  Future<List<PlaylistHead>> allPlaylists() async => [
        for (final m in _raw(await _get('/playlists')))
          if (m['playlistType'] == 'audio' || m['playlistType'] == 'video')
            (
              id: '${m['ratingKey']}',
              title: '${m['title'] ?? ''}',
              type: PlaylistType.values.byName('${m['playlistType']}'),
              smart: asBool(m['smart']),
              count: asInt(m['leafCount']) ?? 0,
            )
      ];

  Future<BackupPlaylist> readPlaylist(PlaylistHead head) async {
    String? content;
    if (head.smart) {
      final info = _raw(await _get('/playlists/${head.id}'));
      content = info.isEmpty ? null : info.first['content'] as String?;
    }
    return BackupPlaylist(
      title: head.title,
      type: head.type,
      smart: head.smart,
      smartContent: content,
      items: _backupItems(
          await _get('/playlists/${head.id}/items', {'includeGuids': 1})),
    );
  }

  /// The items among [keys] this profile can see; Plex leaves the others out.
  Future<List<BackupItem>> itemsByKeys(List<String> keys) async {
    final out = <BackupItem>[];
    final safe = keys.where(isRatingKey).toList();
    for (var i = 0; i < safe.length; i += _playlistBatch) {
      final batch = safe.skip(i).take(_playlistBatch);
      try {
        out.addAll(_backupItems(await _get(
            '/library/metadata/${batch.join(',')}', {'includeGuids': 1})));
      } on DioException catch (e) {
        // 404: none of this batch is here for us.
        if (e.response?.statusCode != 404) rethrow;
      }
    }
    return out;
  }

  Future<List<BackupItem>> itemsByGuid(String guid) async => _backupItems(
      await _get('/library/all', {'guid': guid, 'includeGuids': 1}));

  /// Plex matches titles by substring, so the exact ones are picked here.
  Future<List<BackupItem>> itemsByTitle(String title, String type) async {
    final number = const {
      'movie': 1,
      'show': 2,
      'episode': 4,
      'track': 10,
    }[type];
    final found = _backupItems(await _get('/library/all',
        {'type': ?number, 'title': title, 'includeGuids': 1}));
    final wanted = title.toLowerCase();
    return [
      for (final i in found)
        if (i.type == type && i.title.toLowerCase() == wanted) i
    ];
  }

  /// Creates a playlist of [keys] (not empty), in order. Returns its id.
  Future<String> createPlaylistFromKeys(
      String title, PlaylistType type, List<String> keys) async {
    final id = await _createPlaylist(
        title, type, false, await _keysUri(keys.take(_playlistBatch)));
    try {
      for (var i = _playlistBatch; i < keys.length; i += _playlistBatch) {
        await _dio.put<dynamic>('/playlists/$id/items', queryParameters: {
          'uri': await _keysUri(keys.skip(i).take(_playlistBatch)),
        });
      }
    } catch (e) {
      throw PlaylistWriteError(id, e);
    }
    return id;
  }

  Future<String> createSmartPlaylist(
          String title, PlaylistType type, String content) =>
      _createPlaylist(title, type, true, content);

  Future<String> _createPlaylist(
      String title, PlaylistType type, bool smart, String uri) async {
    final r = await _dio.post<Map<String, dynamic>>('/playlists',
        queryParameters: {
          'type': type.name,
          'title': title,
          'smart': smart ? 1 : 0,
          'uri': uri,
        });
    final made = _raw(
        (r.data?['MediaContainer'] as Map<String, dynamic>?) ?? const {});
    if (made.isEmpty) {
      throw const BackendException('Plex did not create the playlist.');
    }
    return '${made.first['ratingKey']}';
  }

  Future<void> deletePlaylistById(String id) async {
    await _dio.delete<dynamic>('/playlists/$id');
  }

  // -- library scans --------------------------------------------------------

  @override
  bool get canScanLibraries => true;

  @override
  Future<void> scanLibrary(Library? library) async {
    try {
      await _dio.get<dynamic>(
          '/library/sections/${library?.id ?? 'all'}/refresh');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only the server owner can scan libraries on this Plex server.');
      }
      rethrow;
    }
  }

  // -- watchlist (lives on plex.tv, not on the server) ------------------------

  Dio get _discover => _discoverDio ??= Dio(BaseOptions(
        baseUrl: 'https://discover.provider.plex.tv',
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 20),
        headers: {
          ...ClientInfo.plexHeaders,
          'X-Plex-Token': config.accountToken,
        },
      ));

  @override
  bool get supportsWatchlist => (config.accountToken ?? '').isNotEmpty;

  @override
  String get watchlistName => 'Plex Watchlist';

  @override
  Future<List<MediaItem>> watchlist() async {
    if (!supportsWatchlist) return const [];
    final r = await _discover.get<Map<String, dynamic>>(
        '/library/sections/watchlist/all',
        queryParameters: {
          'includeCollections': 1,
          'includeExternalMedia': 1,
          'sort': 'watchlistedAt:desc',
          'X-Plex-Container-Start': 0,
          'X-Plex-Container-Size': 100,
        });
    final c = (r.data?['MediaContainer'] as Map<String, dynamic>?) ?? const {};
    return [
      for (final raw in (c['Metadata'] as List?) ?? const [])
        _watchlistItem(raw as Map<String, dynamic>),
    ];
  }

  MediaItem _watchlistItem(Map<String, dynamic> m) => MediaItem(
        serverId: serverId,
        id: 'watchlist:${m['ratingKey']}',
        kind: _kind(m['type'] as String?),
        title: '${m['title'] ?? ''}',
        year: asInt(m['year']),
        poster: _img(m['thumb']),
        backdrop: _img(m['art']),
        external: true,
      );

  String? _discoverKey(MediaItem item) {
    if (item.id.startsWith('watchlist:')) return item.id.substring(10);
    final guid = item.externalIds['plex'];
    return guid?.split('/').last;
  }

  @override
  Future<bool> isWatchlisted(MediaItem item) async {
    final key = _discoverKey(item);
    if (!supportsWatchlist || key == null) return false;
    try {
      final r = await _discover
          .get<Map<String, dynamic>>('/library/metadata/$key/userState');
      final states = (r.data?['MediaContainer']?['UserState'] as List?) ?? [];
      return states.isNotEmpty &&
          (states.first as Map)['watchlistedAt'] != null;
    } on DioException {
      return false;
    }
  }

  @override
  Future<void> setWatchlisted(MediaItem item, bool value) async {
    final key = _discoverKey(item);
    if (key == null) {
      throw StateError('This title has no Plex match to watchlist');
    }
    await _discover.put<dynamic>(
        value ? '/actions/addToWatchlist' : '/actions/removeFromWatchlist',
        queryParameters: {'ratingKey': key});
  }

  @override
  void dispose() {
    _dio.close();
    _discoverDio?.close();
  }
}
