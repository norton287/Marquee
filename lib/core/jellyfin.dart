import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'backend.dart';
import 'models.dart';

// ---------------------------------------------------------------------------
// Sign-in helpers
// ---------------------------------------------------------------------------

class JellyfinLogin {
  const JellyfinLogin({
    required this.baseUrl,
    required this.serverName,
    required this.serverId,
    required this.token,
    required this.userId,
    required this.userName,
  });
  final String baseUrl;
  final String serverName;
  final String serverId;
  final String token;
  final String userId;
  final String userName;
}

class JellyfinServerInfo {
  const JellyfinServerInfo(this.baseUrl, this.name, this.id, this.version);
  final String baseUrl;
  final String name;
  final String id;
  final String version;
}

class JellyfinAuth {
  static Dio _dio(String base) => Dio(BaseOptions(
        baseUrl: base,
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 15),
        headers: {
          'Authorization': ClientInfo.jellyfinAuth(),
          'Accept': 'application/json',
        },
      ));

  /// Accepts whatever the user typed ("nas", "nas:8096", "https://jf.me/")
  /// and finds the address that answers.
  static Future<JellyfinServerInfo> locate(String input) async {
    var raw = input.trim();
    while (raw.endsWith('/')) {
      raw = raw.substring(0, raw.length - 1);
    }
    if (raw.isEmpty) throw const FormatException('Enter a server address');
    final candidates = <String>[];
    if (raw.contains('://')) {
      candidates.add(raw);
    } else {
      final hasPort = RegExp(r':\d+$').hasMatch(raw);
      candidates.addAll([
        'https://$raw',
        'http://$raw',
        if (!hasPort) 'http://$raw:8096',
        if (!hasPort) 'https://$raw:8920',
      ]);
    }
    Object? lastError;
    for (final base in candidates) {
      try {
        final r = await _dio(base)
            .get<Map<String, dynamic>>('/System/Info/Public');
        final d = r.data;
        if (d != null && d['Id'] != null) {
          return JellyfinServerInfo(base, '${d['ServerName'] ?? 'Jellyfin'}',
              '${d['Id']}', '${d['Version'] ?? ''}');
        }
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError(
        'No Jellyfin server answered at "$raw"${lastError is DioException ? ' (${lastError.type.name})' : ''}');
  }

  static JellyfinLogin _login(
      JellyfinServerInfo s, Map<String, dynamic> d) =>
      JellyfinLogin(
        baseUrl: s.baseUrl,
        serverName: s.name,
        serverId: s.id,
        token: d['AccessToken'] as String,
        userId: '${(d['User'] as Map)['Id']}',
        userName: '${(d['User'] as Map)['Name']}',
      );

  static Future<JellyfinLogin> byPassword(
      JellyfinServerInfo s, String user, String password) async {
    final r = await _dio(s.baseUrl).post<Map<String, dynamic>>(
        '/Users/AuthenticateByName',
        data: {'Username': user, 'Pw': password});
    return _login(s, r.data!);
  }

  static Future<bool> quickConnectEnabled(JellyfinServerInfo s) async {
    try {
      final r = await _dio(s.baseUrl).get<dynamic>('/QuickConnect/Enabled');
      return asBool(r.data);
    } catch (_) {
      return false;
    }
  }

  /// Returns (secret, code). Show the code; the user approves it from any
  /// signed-in Jellyfin client.
  static Future<(String, String)> quickConnectStart(
      JellyfinServerInfo s) async {
    final r = await _dio(s.baseUrl)
        .post<Map<String, dynamic>>('/QuickConnect/Initiate');
    return ('${r.data!['Secret']}', '${r.data!['Code']}');
  }

  static Future<JellyfinLogin?> quickConnectPoll(
      JellyfinServerInfo s, String secret) async {
    final dio = _dio(s.baseUrl);
    final state = await dio.get<Map<String, dynamic>>('/QuickConnect/Connect',
        queryParameters: {'secret': secret});
    if (!asBool(state.data?['Authenticated'])) return null;
    final r = await dio.post<Map<String, dynamic>>(
        '/Users/AuthenticateWithQuickConnect',
        data: {'Secret': secret});
    return _login(s, r.data!);
  }
}

// ---------------------------------------------------------------------------
// Jellyfin server (10.9 or newer)
// ---------------------------------------------------------------------------

class JellyfinBackend extends MediaBackend {
  JellyfinBackend(this.config, {Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              baseUrl: config.baseUrl,
              connectTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 25),
              headers: {
                'Authorization': ClientInfo.jellyfinAuth(config.token),
                'Accept': 'application/json',
              },
            ));

  @override
  final ServerConfig config;
  final Dio _dio;

  String get _base => config.baseUrl;
  String get _uid => config.userId ?? '';
  Map<String, String> get _authHeaders =>
      {'Authorization': ClientInfo.jellyfinAuth(config.token)};

  static const _listFields =
      'PrimaryImageAspectRatio,ChildCount,ProviderIds,Width,Height,DateCreated,'
      'SortName';
  static const _detailFields =
      'Overview,Genres,People,Chapters,MediaSources,MediaStreams,ProviderIds,'
      'ChildCount,Taglines,Studios,DateCreated,Width,Height';

  Future<List<MediaItem>> _list(String path,
      [Map<String, dynamic>? query]) async {
    final r = await _dio.get<dynamic>(path, queryParameters: {
      'userId': _uid,
      'fields': _listFields,
      'enableImageTypes': 'Primary,Backdrop,Thumb',
      'imageTypeLimit': 1,
      ...?query,
    });
    return _parseList(r.data);
  }

  List<MediaItem> _parseList(Object? data) {
    final list = data is Map ? (data['Items'] as List? ?? const []) : data;
    return [
      for (final m in (list as List?) ?? const [])
        parse(m as Map<String, dynamic>)
    ];
  }

  ImageRef _img(String itemId, String type, String? tag, {int? index}) =>
      ImageRef('$_base/Items/$itemId/Images/$type${index != null ? '/$index' : ''}'
          '?fillWidth={w}&quality=90${tag != null ? '&tag=$tag' : ''}');

  static MediaKind _kind(String? type) => switch (type) {
        'Movie' => MediaKind.movie,
        'Series' => MediaKind.show,
        'Season' => MediaKind.season,
        'Episode' => MediaKind.episode,
        'MusicArtist' => MediaKind.artist,
        'MusicAlbum' => MediaKind.album,
        'Audio' => MediaKind.track,
        'BoxSet' => MediaKind.collection,
        'Playlist' => MediaKind.playlist,
        'Video' || 'MusicVideo' || 'Trailer' => MediaKind.video,
        'Folder' ||
        'CollectionFolder' ||
        'UserView' ||
        'AggregateFolder' ||
        'PhotoAlbum' =>
          MediaKind.folder,
        _ => MediaKind.unknown,
      };

  static Duration _ticks(Object? v) =>
      Duration(microseconds: (asInt(v) ?? 0) ~/ 10);

  MediaItem parse(Map<String, dynamic> m) {
    final id = '${m['Id']}';
    var kind = _kind(m['Type'] as String?);
    if (kind == MediaKind.unknown && asBool(m['IsFolder'])) {
      kind = MediaKind.folder;
    }
    final tags = (m['ImageTags'] as Map?) ?? const {};
    final user = (m['UserData'] as Map?) ?? const {};
    final backdrops = (m['BackdropImageTags'] as List?) ?? const [];
    final parentBackdrops = (m['ParentBackdropImageTags'] as List?) ?? const [];
    final seriesId = m['SeriesId'] as String?;
    final albumId = m['AlbumId'] as String?;

    ImageRef? own(String type) =>
        tags[type] != null ? _img(id, type, '${tags[type]}') : null;

    ImageRef? poster, thumb;
    switch (kind) {
      case MediaKind.episode:
        poster = seriesId != null
            ? _img(seriesId, 'Primary', m['SeriesPrimaryImageTag'] as String?)
            : own('Primary');
        thumb = own('Primary');
      case MediaKind.season:
        poster = own('Primary') ??
            (seriesId != null
                ? _img(seriesId, 'Primary',
                    m['SeriesPrimaryImageTag'] as String?)
                : null);
      case MediaKind.track:
        poster = own('Primary') ??
            (albumId != null && m['AlbumPrimaryImageTag'] != null
                ? _img(albumId, 'Primary', '${m['AlbumPrimaryImageTag']}')
                : null);
      default:
        poster = own('Primary');
        thumb = own('Thumb') ??
            (backdrops.isNotEmpty
                ? _img(id, 'Backdrop', '${backdrops.first}', index: 0)
                : null);
    }
    ImageRef? backdrop;
    if (backdrops.isNotEmpty) {
      backdrop = _img(id, 'Backdrop', '${backdrops.first}', index: 0);
    } else if (m['ParentBackdropItemId'] != null &&
        parentBackdrops.isNotEmpty) {
      backdrop = _img('${m['ParentBackdropItemId']}', 'Backdrop',
          '${parentBackdrops.first}',
          index: 0);
    }

    final chapters = <Chapter>[];
    final rawChapters = (m['Chapters'] as List?) ?? const [];
    for (var i = 0; i < rawChapters.length; i++) {
      final c = rawChapters[i] as Map;
      chapters.add(Chapter(
        title: '${c['Name'] ?? 'Chapter ${i + 1}'}',
        start: _ticks(c['StartPositionTicks']),
        thumb: c['ImageTag'] != null
            ? _img(id, 'Chapter', '${c['ImageTag']}', index: i)
            : null,
      ));
    }

    final provider = (m['ProviderIds'] as Map?) ?? const {};
    final artists = (m['Artists'] as List?)?.join(', ');
    final isSeasonOrEpisode =
        kind == MediaKind.season || kind == MediaKind.episode;
    final sources = (m['MediaSources'] as List?) ?? const [];

    return MediaItem(
      serverId: serverId,
      id: id,
      kind: kind,
      title: '${m['Name'] ?? ''}',
      overview: m['Overview'] as String?,
      tagline: ((m['Taglines'] as List?) ?? const []).isNotEmpty
          ? '${(m['Taglines'] as List).first}'
          : null,
      year: asInt(m['ProductionYear']),
      duration: m['RunTimeTicks'] != null ? _ticks(m['RunTimeTicks']) : null,
      viewOffset: _ticks(user['PlaybackPositionTicks']),
      played: asBool(user['Played']),
      unplayedCount: asInt(user['UnplayedItemCount']),
      childCount: asInt(m['ChildCount']) ?? asInt(m['RecursiveItemCount']),
      playlistEntryId: m['PlaylistItemId'] as String?,
      sortTitle: m['ForcedSortName'] as String?,
      sortName: m['SortName'] as String?,
      poster: poster,
      thumb: thumb,
      backdrop: backdrop,
      parentId: switch (kind) {
        MediaKind.episode => m['SeasonId'] as String?,
        MediaKind.season => seriesId,
        MediaKind.track => albumId,
        _ => m['ParentId'] as String?,
      },
      grandparentId: kind == MediaKind.episode ? seriesId : null,
      parentTitle: switch (kind) {
        MediaKind.episode => m['SeasonName'] as String?,
        MediaKind.season => m['SeriesName'] as String?,
        MediaKind.track => m['Album'] as String?,
        MediaKind.album => (m['AlbumArtist'] as String?) ?? artists,
        _ => null,
      },
      grandparentTitle: isSeasonOrEpisode
          ? m['SeriesName'] as String?
          : (kind == MediaKind.track
              ? ((m['AlbumArtist'] as String?) ?? artists)
              : null),
      index: asInt(m['IndexNumber']),
      parentIndex: asInt(m['ParentIndexNumber']),
      contentRating: m['OfficialRating'] as String?,
      rating: asDouble(m['CommunityRating']),
      genres: ((m['Genres'] as List?) ?? const []).cast<String>(),
      people: [
        for (final p in ((m['People'] as List?) ?? const []).take(24))
          Person(
            name: '${(p as Map)['Name']}',
            role: (p['Role'] as String?)?.isNotEmpty == true
                ? p['Role'] as String
                : p['Type'] as String?,
            image: p['PrimaryImageTag'] != null
                ? _img('${p['Id']}', 'Primary', '${p['PrimaryImageTag']}')
                : null,
          ),
      ],
      studio: ((m['Studios'] as List?) ?? const []).isNotEmpty
          ? '${((m['Studios'] as List).first as Map)['Name']}'
          : null,
      addedAt: DateTime.tryParse('${m['DateCreated']}'),
      lastViewedAt: DateTime.tryParse('${user['LastPlayedDate']}'),
      versions: sources.isNotEmpty
          ? [for (final s in sources) _version(s as Map<String, dynamic>)]
          : (asInt(m['Width']) != null
              ? [
                  MediaVersion(
                      id: id,
                      width: asInt(m['Width']),
                      height: asInt(m['Height']))
                ]
              : const []),
      chapters: chapters,
      isFavorite: asBool(user['IsFavorite']),
      externalIds: {
        if (provider['Tmdb'] != null) 'tmdb': '${provider['Tmdb']}',
        if (provider['Imdb'] != null) 'imdb': '${provider['Imdb']}',
        if (provider['Tvdb'] != null) 'tvdb': '${provider['Tvdb']}',
      },
    );
  }

  MediaVersion _version(Map<String, dynamic> s) {
    final itemId = '${s['Id']}';
    final streams = <MediaStreamInfo>[];
    int? width, height, channels;
    String? vCodec, aCodec, hdr;
    for (final raw in (s['MediaStreams'] as List?) ?? const []) {
      final st = raw as Map;
      final type = switch (st['Type']) {
        'Video' => StreamType.video,
        'Audio' => StreamType.audio,
        'Subtitle' => StreamType.subtitle,
        _ => null,
      };
      if (type == null) continue;
      if (type == StreamType.video && vCodec == null) {
        vCodec = st['Codec'] as String?;
        width = asInt(st['Width']);
        height = asInt(st['Height']);
        final range = '${st['VideoRangeType'] ?? st['VideoRange'] ?? ''}';
        hdr = range.startsWith('DOVI')
            ? 'DV'
            : switch (range) {
                'HDR10' || 'HDR' => 'HDR10',
                'HDR10Plus' => 'HDR10+',
                'HLG' => 'HLG',
                _ => null,
              };
      }
      if (type == StreamType.audio && (aCodec == null || asBool(st['IsDefault']))) {
        aCodec = st['Codec'] as String?;
        channels = asInt(st['Channels']);
      }
      String? url;
      if (type == StreamType.subtitle) {
        final delivery = st['DeliveryUrl'] as String?;
        if (delivery != null && st['DeliveryMethod'] == 'External') {
          url = delivery.startsWith('http') ? delivery : '$_base$delivery';
        } else if (asBool(st['IsExternal']) &&
            asBool(st['IsTextSubtitleStream'])) {
          url = '$_base/Videos/$itemId/$itemId/Subtitles/${st['Index']}/Stream.srt';
        }
      }
      streams.add(MediaStreamInfo(
        id: '${st['Index']}',
        type: type,
        title: '${st['DisplayTitle'] ?? st['Title'] ?? st['Codec'] ?? 'Track'}',
        codec: st['Codec'] as String?,
        language: st['Language'] as String?,
        isDefault: asBool(st['IsDefault']),
        isForced: asBool(st['IsForced']),
        isExternal: asBool(st['IsExternal']),
        channels: asInt(st['Channels']),
        url: url,
      ));
    }
    final bitrate = asInt(s['Bitrate']);
    return MediaVersion(
      id: itemId,
      container: s['Container'] as String?,
      videoCodec: vCodec,
      audioCodec: aCodec,
      width: width,
      height: height,
      bitrateKbps: bitrate == null ? null : bitrate ~/ 1000,
      audioChannels: channels,
      hdr: hdr,
      streams: streams,
      name: (s['Name'] as String?),
    );
  }

  // -- browsing -------------------------------------------------------------

  @override
  Future<List<Library>> libraries() async {
    final r = await _dio.get<Map<String, dynamic>>('/UserViews',
        queryParameters: {'userId': _uid});
    final out = <Library>[];
    for (final raw in (r.data?['Items'] as List?) ?? const []) {
      final v = raw as Map<String, dynamic>;
      final type = v['CollectionType'] as String?;
      // Collections and playlists get their own sections in the app.
      if (const {'boxsets', 'playlists', 'livetv', 'books', 'photos'}
          .contains(type)) {
        continue;
      }
      final tags = (v['ImageTags'] as Map?) ?? const {};
      out.add(Library(
        serverId: serverId,
        id: '${v['Id']}',
        title: '${v['Name']}',
        kind: switch (type) {
          'movies' => LibraryKind.movies,
          'tvshows' => LibraryKind.shows,
          'music' => LibraryKind.music,
          _ => LibraryKind.other,
        },
        art: tags['Primary'] != null
            ? _img('${v['Id']}', 'Primary', '${tags['Primary']}')
            : null,
      ));
    }
    return out;
  }

  Future<List<Library>>? _libraries;

  /// Jellyfin items don't say which library they came from, so when the user
  /// hides any, a query runs once per visible library ([where] narrows which)
  /// with `parentId` set. With nothing hidden it runs once, unscoped.
  Future<List<MediaItem>> _scoped(
    Future<List<MediaItem>> Function(String? parentId) fetch, {
    bool Function(Library l)? where,
  }) async {
    if (hiddenLibraries.isEmpty) return fetch(null);
    final libs = (await (_libraries ??= libraries()))
        .where((l) => !hiddenLibraries.contains(l.id) && (where?.call(l) ?? true));
    final lists = await Future.wait(libs.map((l) => fetch(l.id)));
    return lists.expand((l) => l).toList();
  }

  /// Drops [items] that live in a hidden library. Used where a query can't be
  /// scoped by library ("More like this", collection contents): one request
  /// per hidden library asks which of these ids are inside it. If that check
  /// fails the items are kept, so a row never goes blank.
  Future<List<MediaItem>> _dropHidden(List<MediaItem> items) async {
    if (hiddenLibraries.isEmpty || items.isEmpty) return items;
    // Batches of 100 ids keep each URL well under server/proxy limits
    // (~8 KB); a big collection would otherwise fail and show everything.
    final all = items.map((i) => i.id).toSet().toList();
    final batches = [
      for (var n = 0; n < all.length; n += 100)
        all.sublist(n, n + 100 > all.length ? all.length : n + 100).join(','),
    ];
    final hidden = <String>{};
    await Future.wait([
      for (final lib in hiddenLibraries)
        for (final ids in batches)
          _dio.get<Map<String, dynamic>>('/Items', queryParameters: {
            'userId': _uid,
            'ids': ids,
            'parentId': lib,
            'recursive': true,
            'enableImages': false,
            'enableUserData': false,
          }).then((r) {
            for (final i in (r.data?['Items'] as List?) ?? const []) {
              hidden.add('${(i as Map)['Id']}');
            }
          }, onError: (_) {}), // a failed batch keeps its items
    ]);
    return items.where((i) => !hidden.contains(i.id)).toList();
  }

  @visibleForTesting
  Future<List<MediaItem>> dropHiddenForTest(List<MediaItem> items) =>
      _dropHidden(items);

  /// Jellyfin items don't carry a library, so to find a playlist's library we
  /// read its first item and ask each hidden library "is this id inside you?"
  /// (same `parentId=<lib>` trick as [_dropHidden]). Returns the hidden
  /// library's id if it owns the first item; null means visible or unknown
  /// (a failed probe keeps the playlist visible).
  @override
  Future<String?> playlistLibraryId(MediaItem playlist) async {
    if (hiddenLibraries.isEmpty) return null;
    final List<MediaItem> first;
    try {
      first = await _list('/Playlists/${playlist.id}/Items',
          {'limit': 1, 'enableImages': false, 'enableUserData': false});
    } catch (_) {
      return null;
    }
    if (first.isEmpty) return null;
    final firstId = first.first.id;
    for (final lib in hiddenLibraries) {
      try {
        final r = await _dio.get<Map<String, dynamic>>('/Items',
            queryParameters: {
              'userId': _uid,
              'ids': firstId,
              'parentId': lib,
              'recursive': true,
              'enableImages': false,
              'enableUserData': false,
            });
        if (((r.data?['Items'] as List?) ?? const []).isNotEmpty) return lib;
      } catch (_) {}
    }
    return null;
  }

  static bool _hasVideo(Library l) => l.kind != LibraryKind.music;
  static bool _hasShows(Library l) =>
      l.kind == LibraryKind.shows || l.kind == LibraryKind.other;

  @override
  Future<List<MediaItem>> continueWatching() async {
    final items = await _scoped(
        (parent) => _list('/UserItems/Resume', {
              'mediaTypes': 'Video',
              'limit': 24,
              'enableUserData': true,
              'parentId': ?parent,
            }),
        where: _hasVideo);
    if (hiddenLibraries.isNotEmpty) {
      final epoch = DateTime(0);
      items.sort((a, b) =>
          (b.lastViewedAt ?? epoch).compareTo(a.lastViewedAt ?? epoch));
    }
    return items.take(24).toList();
  }

  @override
  Future<List<MediaItem>> nextUp() => _scoped(
      (parent) => _list('/Shows/NextUp', {
            'limit': 24,
            'enableResumable': false,
            'enableRewatching': false,
            'parentId': ?parent,
          }),
      where: _hasShows);

  @override
  Future<List<MediaItem>> recentlyAdded(Library library, {int limit = 20}) =>
      _list('/Items/Latest', {'parentId': library.id, 'limit': limit});

  /// Jellyfin matches `nameStartsWith` against the sort name ("The" already
  /// dropped); '#' = everything sorting before 'A'.
  @override
  Future<List<MediaItem>> musicStartingWith(
      Library library, MusicList kind, String letter,
      {int limit = 500}) async {
    final query = <String, dynamic>{
      'parentId': library.id,
      'sortBy': 'SortName',
      'limit': limit,
      if (letter == '#') 'nameLessThan': 'A' else 'nameStartsWith': letter,
    };
    return switch (kind) {
      MusicList.artists => _list('/Artists/AlbumArtists', query),
      MusicList.albums => _list('/Items',
          {...query, 'includeItemTypes': 'MusicAlbum', 'recursive': true}),
      MusicList.tracks => _list('/Items',
          {...query, 'includeItemTypes': 'Audio', 'recursive': true}),
    };
  }

  // -- genres (car: Tracks → Genres) ------------------------------------------
  // Jellyfin's music genres come from albums and songs (not artists as on
  // Plex); untested against a real server.

  Map<String, dynamic> _genreScope(Library library, FilterValue genre, String type) => {
        'parentId': library.id,
        'recursive': true,
        'includeItemTypes': type,
        'genreIds': genre.id,
      };

  @override
  Future<List<FilterValue>> musicGenres(Library library) async {
    final r = await _dio.get<Map<String, dynamic>>('/MusicGenres', queryParameters: {
      'userId': _uid,
      'parentId': library.id,
      'sortBy': 'SortName',
    });
    return [
      for (final i in ((r.data?['Items'] as List?) ?? const []).whereType<Map>())
        FilterValue('${i['Id']}', '${i['Name']}'),
    ];
  }

  @override
  Future<int> genreTrackCount(Library library, FilterValue genre) async {
    final r = await _dio.get<Map<String, dynamic>>('/Items', queryParameters: {
      'userId': _uid,
      ..._genreScope(library, genre, 'Audio'),
      'limit': 0,
    });
    return asInt(r.data?['TotalRecordCount']) ?? 0;
  }

  /// No artist-name filter for songs: a letter reads the genre's songs by
  /// artist a page at a time (up to 10,000) and keeps that letter's. Every
  /// page is read: the server's artist order doesn't ignore "The".
  @override
  Future<List<MediaItem>> genreSongs(Library library, FilterValue genre,
      {String? artistLetter, int limit = 500}) async {
    const sort = 'AlbumArtist,Album,ParentIndexNumber,IndexNumber';
    if (artistLetter == null) {
      return _list('/Items', {..._genreScope(library, genre, 'Audio'), 'sortBy': sort, 'limit': limit});
    }
    const page = 1000;
    final kept = <MediaItem>[];
    for (var start = 0; start < 10000 && kept.length < limit; start += page) {
      final songs = await _list('/Items', {
        ..._genreScope(library, genre, 'Audio'),
        'sortBy': sort,
        'startIndex': start,
        'limit': page,
      });
      kept.addAll([
        for (final t in songs)
          if (MediaBackend.underLetter(t.grandparentTitle ?? '', artistLetter)) t
      ]);
      if (songs.length < page) break;
    }
    return kept.take(limit).toList();
  }

  @override
  Future<List<MediaItem>> genreTracks(Library library, FilterValue genre,
          {int limit = 200}) =>
      _list('/Items', {
        ..._genreScope(library, genre, 'Audio'),
        'sortBy': 'Random',
        'limit': limit,
      });

  @override
  Future<List<MediaItem>> recentTracks(Library library, {int limit = 200}) =>
      _list('/Items', {
        'parentId': library.id,
        'includeItemTypes': 'Audio',
        'recursive': true,
        'sortBy': 'DateCreated',
        'sortOrder': 'Descending',
        'limit': limit,
      });

  @override
  Future<List<MediaItem>> topTracks(Library library, {int limit = 200}) =>
      _list('/Items', {
        'parentId': library.id,
        'includeItemTypes': 'Audio',
        'recursive': true,
        'filters': 'IsPlayed',
        'sortBy': 'PlayCount',
        'sortOrder': 'Descending',
        'limit': limit,
      });

  @override
  Future<List<MediaItem>> randomTracks(Library library, {int limit = 200}) =>
      _list('/Items', {
        'parentId': library.id,
        'includeItemTypes': 'Audio',
        'recursive': true,
        'sortBy': 'Random',
        'limit': limit,
      });

  /// Jellyfin keeps play dates on tracks, not albums: the albums of the last
  /// played tracks in play order, then the latest added.
  @override
  Future<List<MediaItem>> recentMusic(Library library, {int limit = 20}) async {
    final tracks = await _list('/Items', {
      'parentId': library.id,
      'includeItemTypes': 'Audio',
      'recursive': true,
      'filters': 'IsPlayed',
      'sortBy': 'DatePlayed',
      'sortOrder': 'Descending',
      'limit': limit * 4,
    });
    final order = <String>{
      for (final t in tracks) ?t.parentId,
    }.take(limit).toList();
    var played = <MediaItem>[];
    if (order.isNotEmpty) {
      final byId = {
        for (final a in await _list('/Items', {'ids': order.join(',')})) a.id: a
      };
      played = [for (final id in order) ?byId[id]];
    }
    if (played.length >= limit) return played;
    return MediaBackend.mergeUnique(
        played, await recentlyAdded(library, limit: limit), limit);
  }

  /// Where [query]'s list in [library] lives and what picks it out (types,
  /// Unwatched, filters), shared by a page and a count.
  (String, Map<String, dynamic>) _listRequest(Library library, LibraryQuery query) {
    final params = <String, dynamic>{
      'userId': _uid,
      'parentId': library.id,
      if (query.unwatchedOnly) 'filters': 'IsUnplayed',
      // Ids in one list are alternatives; different lists must all match.
      // Comma-separated: Jellyfin drops an id list joined with '|' (it
      // only splits on ','); official ratings are the '|'-separated one.
      // The Artists view isn't filtered (filters belong to the main grid).
      if (query.view == LibraryView.items || query.view == LibraryView.tracks)
        for (final e in query.filters.entries)
          if (e.value.isNotEmpty && _filterParams[e.key] != null)
            _filterParams[e.key]!: e.value
                .map((v) => v.id)
                .join(e.key == 'rating' ? '|' : ','),
    };
    if (library.kind == LibraryKind.music &&
        query.view == LibraryView.artists) {
      return ('/Artists/AlbumArtists', params);
    }
    final types = switch (library.kind) {
      LibraryKind.movies => 'Movie',
      LibraryKind.shows => 'Series',
      LibraryKind.music =>
        query.view == LibraryView.tracks ? 'Audio' : 'MusicAlbum',
      LibraryKind.other => null,
    };
    return ('/Items', {
      ...params,
      'includeItemTypes': ?types,
      'recursive': types != null,
    });
  }

  @override
  Future<Paged> libraryItems(
    Library library, {
    int start = 0,
    int limit = 60,
    LibraryQuery query = const LibraryQuery(),
  }) async {
    final sortBy = switch (query.sort) {
      SortField.title => 'SortName',
      SortField.added => 'DateCreated,SortName',
      SortField.released => 'PremiereDate,SortName',
      SortField.rating => 'CommunityRating,SortName',
      SortField.plays => 'PlayCount,SortName',
    };
    final (path, params) = _listRequest(library, query);
    final r = await _dio.get<Map<String, dynamic>>(path, queryParameters: {
      ...params,
      'startIndex': start,
      'limit': limit,
      'sortBy': sortBy,
      'sortOrder': query.descending ? 'Descending' : 'Ascending',
      'fields': _listFields,
      'enableImageTypes': 'Primary,Backdrop,Thumb',
      'imageTypeLimit': 1,
    });
    final items = _parseList(r.data);
    return Paged(items, asInt(r.data?['TotalRecordCount']) ?? items.length);
  }

  /// Not checked on a real server yet (SortName is lower case; the letter
  /// is a capital): counts only guide the search, nothing dims up front.
  @override
  bool exactCounts(Library library, LibraryQuery query) => false;

  /// `nameLessThan=X` (by sort name) with no items, just the count.
  @override
  Future<int?> countBefore(Library library, String letter,
      {LibraryQuery query = const LibraryQuery()}) async {
    final (path, params) = _listRequest(library, query);
    final r = await _dio.get<Map<String, dynamic>>(path, queryParameters: {
      ...params,
      'nameLessThan': letter,
      'startIndex': 0,
      'limit': 0,
    });
    return asInt(r.data?['TotalRecordCount']);
  }

  static const _filterParams = {
    'genre': 'genreIds',
    'year': 'years',
    'rating': 'officialRatings',
    'studio': 'studioIds',
    'person': 'personIds',
  };

  @override
  Future<List<FilterCategory>> filterCategories(Library library,
          {LibraryView view = LibraryView.items}) async =>
      library.kind == LibraryKind.music
          ? const [FilterCategory('genre', 'Genre'), FilterCategory('year', 'Year')]
          : const [
              FilterCategory('genre', 'Genre'),
              FilterCategory('year', 'Year'),
              FilterCategory('rating', 'Content rating'),
              FilterCategory('studio', 'Studio'),
              FilterCategory('person', 'People', searchable: true),
            ];

  @override
  Future<List<FilterValue>> filterValues(
      Library library, FilterCategory category,
      {String? search}) async {
    List<FilterValue> named(Map<String, dynamic>? data) => [
          for (final i in ((data?['Items'] as List?) ?? const []).whereType<Map>())
            FilterValue('${i['Id']}', '${i['Name']}'),
        ];
    final scope = {'userId': _uid, 'parentId': library.id};
    switch (category.id) {
      case 'genre' || 'studio':
        final r = await _dio.get<Map<String, dynamic>>(
            category.id == 'genre' ? '/Genres' : '/Studios',
            queryParameters: {...scope, 'sortBy': 'SortName'});
        return named(r.data);
      case 'year' || 'rating':
        final r = await _dio.get<Map<String, dynamic>>('/Items/Filters',
            queryParameters: scope);
        final list = (r.data?[category.id == 'year' ? 'Years' : 'OfficialRatings']
                as List?) ??
            const [];
        return [for (final v in list) FilterValue('$v', '$v')];
      case 'person':
        // Not listed per library and possibly thousands: search only.
        final q = search?.trim() ?? '';
        if (q.isEmpty) return const [];
        final r = await _dio.get<Map<String, dynamic>>('/Persons',
            queryParameters: {'userId': _uid, 'searchTerm': q, 'limit': 50});
        return named(r.data);
    }
    return const [];
  }

  @override
  Future<List<MediaItem>> collections(Library? library) => _list('/Items', {
        'includeItemTypes': 'BoxSet',
        'recursive': true,
        'sortBy': 'SortName',
      });

  @override
  Future<List<MediaItem>> playlists() async => visiblePlaylists(
      await _list('/Items', {
        'includeItemTypes': 'Playlist',
        'recursive': true,
        'sortBy': 'SortName',
      }));

  @override
  Future<List<MediaItem>> folders(Library library) => _list('/Items',
      {'parentId': library.id, 'sortBy': 'IsFolder,SortName'});

  @override
  Future<List<MediaItem>> children(MediaItem parent) => switch (parent.kind) {
        MediaKind.show =>
          _list('/Shows/${parent.id}/Seasons').then(inSeriesOrder),
        MediaKind.season => _list(
            '/Shows/${parent.parentId ?? parent.id}/Episodes',
            {'seasonId': parent.id, 'fields': '$_listFields,Overview'})
            .then(inSeriesOrder),
        MediaKind.artist => _list('/Items', {
            'albumArtistIds': parent.id,
            'includeItemTypes': 'MusicAlbum',
            'recursive': true,
            'sortBy': 'PremiereDate,SortName',
            'sortOrder': 'Descending',
          }),
        MediaKind.album => _list('/Items',
            {'parentId': parent.id, 'sortBy': 'ParentIndexNumber,IndexNumber'}),
        MediaKind.playlist => _list('/Playlists/${parent.id}/Items'),
        MediaKind.folder => _list('/Items',
            {'parentId': parent.id, 'sortBy': 'IsFolder,SortName'}),
        // A collection can hold items from any library, hidden ones too.
        MediaKind.collection => _list('/Items',
                {'parentId': parent.id, 'sortBy': 'SortName'})
            .then(_dropHidden),
        _ => _list('/Items', {'parentId': parent.id, 'sortBy': 'SortName'}),
      };

  @override
  Future<MediaItem> item(String id, {MediaKind? kind}) async {
    final r = await _dio.get<Map<String, dynamic>>('/Items/$id',
        queryParameters: {'userId': _uid, 'fields': _detailFields});
    return parse(r.data!);
  }

  @override
  Future<List<MediaItem>> similar(MediaItem item) async {
    try {
      return await _dropHidden(
          await _list('/Items/${item.id}/Similar', {'limit': 16}));
    } on DioException {
      return const [];
    }
  }

  @override
  Future<List<Shelf>> discover() async {
    final out = <Shelf>[];
    try {
      final all = await (_libraries ??= libraries());
      final movieLibs = all.where((l) => l.kind == LibraryKind.movies);
      final visibleMovieLibs =
          movieLibs.where((l) => !hiddenLibraries.contains(l.id)).toList();
      // Unscoped when nothing relevant is hidden; otherwise one call per
      // visible movie library.
      final parents = visibleMovieLibs.length == movieLibs.length
          ? <String?>[null]
          : [for (final l in visibleMovieLibs) l.id];
      final lists = await Future.wait(
          parents.map((p) => _movieRecommendations(p, categories: 6)));
      out.addAll(lists.expand((l) => l));
    } on DioException {
      // Recommendations are optional.
    }
    // Suggestions can't be scoped to a library, so they're left out while a
    // shows library is hidden.
    final hidesShows = hiddenLibraries.isNotEmpty &&
        (await (_libraries ??= libraries()))
            .any((l) => _hasShows(l) && hiddenLibraries.contains(l.id));
    if (!hidesShows) {
      try {
        final shows = await _list('/Items/Suggestions',
            {'type': 'Series', 'mediaType': 'Video', 'limit': 16});
        if (shows.isNotEmpty) out.add(Shelf('Shows you might like', shows));
      } on DioException {
        // Optional too.
      }
    }
    return out;
  }

  /// "Because you watched …" style rows, optionally for one library.
  Future<List<Shelf>> _movieRecommendations(String? parentId,
      {required int categories}) async {
    final r = await _dio.get<List<dynamic>>('/Movies/Recommendations',
        queryParameters: {
          'userId': _uid,
          'categoryLimit': categories,
          'itemLimit': 16,
          'fields': _listFields,
          'parentId': ?parentId,
        });
    return [
      for (final raw in r.data ?? const [])
        if (_parseList((raw as Map)['Items']) case final items
            when items.isNotEmpty)
          Shelf(
            switch (raw['RecommendationType']) {
              'SimilarToRecentlyPlayed' =>
                'Because you watched ${raw['BaselineItemName']}',
              'SimilarToLikedItem' =>
                'Because you liked ${raw['BaselineItemName']}',
              'HasDirectorFromRecentlyPlayed' ||
              'HasLikedDirector' =>
                'Directed by ${raw['BaselineItemName']}',
              'HasActorFromRecentlyPlayed' ||
              'HasLikedActor' =>
                'Starring ${raw['BaselineItemName']}',
              _ => 'Recommended',
            },
            items,
          ),
    ];
  }

  @override
  Future<List<Shelf>> recommended(Library library) async {
    final shows = library.kind == LibraryKind.shows;
    final id = library.id;
    // Each row is optional: one failing (an older server, a plugin missing)
    // must not blank the tab.
    Future<List<MediaItem>> row(Future<List<MediaItem>> f) async {
      try {
        return await f;
      } on DioException {
        return const [];
      }
    }

    final results = await Future.wait([
      row(_list('/UserItems/Resume', {
        'parentId': id,
        'mediaTypes': 'Video',
        'limit': 16,
        'enableUserData': true,
      })),
      if (shows)
        row(_list('/Shows/NextUp', {
          'parentId': id,
          'limit': 16,
          'enableResumable': false,
          'enableRewatching': false,
        })),
      row(_list('/Items/Latest', {'parentId': id, 'limit': 16})),
      row(_list('/Items', {
        'parentId': id,
        'recursive': true,
        'includeItemTypes': shows ? 'Series' : 'Movie',
        'filters': 'IsUnplayed',
        'sortBy': 'CommunityRating,SortName',
        'sortOrder': 'Descending',
        'limit': 16,
      })),
    ]);
    var i = 0;
    final out = <Shelf>[
      Shelf('Continue watching', results[i++], landscape: true),
      if (shows) Shelf('Next up', results[i++], landscape: true),
      Shelf('Recently added', results[i++]),
      Shelf(shows ? 'Top rated shows' : 'Top rated movies', results[i++]),
    ];
    if (library.kind == LibraryKind.movies) {
      try {
        // After "Recently added", like Jellyfin's own Suggestions tab.
        out.insertAll(3, await _movieRecommendations(id, categories: 4));
      } on DioException {
        // Recommendations are optional.
      }
    }
    return out.where((s) => s.items.isNotEmpty).toList();
  }

  @override
  Future<List<MediaItem>> search(String query) => _scoped((parent) =>
      _list('/Items', {
        'searchTerm': query,
        'recursive': true,
        'limit': 60,
        'includeItemTypes':
            'Movie,Series,Episode,MusicArtist,MusicAlbum,Audio,BoxSet,Playlist',
        'parentId': ?parent,
      }));

  @override
  Future<MediaItem?> nextEpisode(MediaItem episode) async {
    final series = episode.grandparentId;
    if (episode.kind != MediaKind.episode || series == null) return null;
    // The whole series in season/episode order, whatever the show's own
    // display order is: `startItemId` follows that order, which can be reversed.
    final list = inSeriesOrder(await _list('/Shows/$series/Episodes'));
    final i = list.indexWhere((e) => e.id == episode.id);
    return (i < 0 || i + 1 >= list.length) ? null : list[i + 1];
  }

  @override
  Future<List<Marker>> markers(MediaItem item) async {
    // Media segments arrived in 10.10 (intro/outro detection plugins feed it).
    try {
      final r = await _dio.get<Map<String, dynamic>>(
          '/MediaSegments/${item.id}',
          queryParameters: {
            'includeSegmentTypes': ['Intro', 'Outro']
          });
      return [
        for (final raw in (r.data?['Items'] as List?) ?? const [])
          Marker(
            type: (raw as Map)['Type'] == 'Intro'
                ? MarkerType.intro
                : MarkerType.credits,
            start: _ticks(raw['StartTicks']),
            end: _ticks(raw['EndTicks']),
          ),
      ];
    } on DioException {
      return const [];
    }
  }

  // -- playback -------------------------------------------------------------

  /// libmpv plays practically everything, so the profile asks for direct play
  /// of any container and only describes what to transcode *to*.
  Map<String, dynamic> _deviceProfile(int maxBitrate, {bool sdrOnly = false}) => {
        'Name': ClientInfo.product,
        'MaxStreamingBitrate': maxBitrate,
        'MaxStaticBitrate': maxBitrate,
        'MusicStreamingTranscodingBitrate': 320000,
        'DirectPlayProfiles': [
          {'Type': 'Video'},
          {'Type': 'Audio'},
        ],
        'TranscodingProfiles': [
          {
            'Type': 'Video',
            'Container': 'ts',
            'Protocol': 'hls',
            'VideoCodec': 'h264',
            'AudioCodec': 'aac,ac3,mp3',
            'Context': 'Streaming',
            'MaxAudioChannels': '6',
            'MinSegments': 1,
            'BreakOnNonKeyFrames': true,
          },
          {
            'Type': 'Audio',
            'Container': 'mp3',
            'AudioCodec': 'mp3',
            'Protocol': 'http',
            'Context': 'Streaming',
          },
        ],
        'SubtitleProfiles': [
          for (final f in ['srt', 'subrip', 'ass', 'ssa', 'vtt'])
            {'Format': f, 'Method': 'External'},
          for (final f in [
            'srt', 'subrip', 'ass', 'ssa', 'vtt', 'pgssub', 'pgs',
            'dvdsub', 'dvbsub', 'mov_text',
          ])
            {'Format': f, 'Method': 'Embed'},
        ],
        // HD only: the server won't direct play HDR / Dolby Vision or
        // anything over 1080p, and converts it to 1080p SDR instead.
        'CodecProfiles': [
          if (sdrOnly)
            {
              'Type': 'Video',
              'Conditions': [
                {
                  'Condition': 'EqualsAny',
                  'Property': 'VideoRangeType',
                  'Value': 'SDR',
                  'IsRequired': false,
                },
                {
                  'Condition': 'LessThanEqual',
                  'Property': 'Width',
                  'Value': '1920',
                  'IsRequired': false,
                },
                {
                  'Condition': 'LessThanEqual',
                  'Property': 'Height',
                  'Value': '1080',
                  'IsRequired': false,
                },
              ],
            },
        ],
        'ContainerProfiles': <dynamic>[],
      };

  @override
  Future<PlaybackSource> playback(
      MediaItem item, PlaybackRequest request) async {
    if (item.kind.isAudio) {
      return PlaybackSource(
        url: '$_base/Audio/${item.id}/stream?static=true',
        headers: _authHeaders,
        method: PlayMethod.directPlay,
        sessionId: const Uuid().v4(),
        mediaSourceId: item.id,
      );
    }
    // The limit is a maximum: the server only direct plays files under it
    // (MaxStreamingBitrate / MaxStaticBitrate), so direct play stays allowed
    // unless a transcode is forced.
    final force = request.forceTranscode;
    final cap = request.maxBitrateKbps ?? (force ? 20000 : null);
    final maxBitrate = cap == null ? 400000000 : cap * 1000;
    final r = await _dio.post<Map<String, dynamic>>(
      '/Items/${item.id}/PlaybackInfo',
      queryParameters: {'userId': _uid},
      data: {
        'UserId': _uid,
        'DeviceProfile': _deviceProfile(maxBitrate, sdrOnly: request.sdrOnly),
        'MaxStreamingBitrate': maxBitrate,
        'MediaSourceId': ?request.versionId,
        if (request.audioStreamId != null)
          'AudioStreamIndex': int.tryParse(request.audioStreamId!),
        if (request.subtitleStreamId != null)
          'SubtitleStreamIndex': request.subtitleStreamId!.isEmpty
              ? -1
              : int.tryParse(request.subtitleStreamId!),
        'EnableDirectPlay': !force,
        'EnableDirectStream': !force,
        'EnableTranscoding': true,
        'AllowVideoStreamCopy': !force,
        'AllowAudioStreamCopy': true,
        'AutoOpenLiveStream': true,
      },
    );
    final sources = (r.data?['MediaSources'] as List?) ?? const [];
    if (sources.isEmpty) {
      throw StateError('${r.data?['ErrorCode'] ?? 'The server offered no playable source'}');
    }
    final src = sources.first as Map<String, dynamic>;
    final version = _version(src);
    final session = '${r.data?['PlaySessionId'] ?? const Uuid().v4()}';
    final transcodeUrl = src['TranscodingUrl'] as String?;

    final String url;
    final PlayMethod method;
    if (!force && asBool(src['SupportsDirectPlay'])) {
      url = '$_base/Videos/${item.id}/stream?static=true'
          '&mediaSourceId=${src['Id']}'
          '&deviceId=${Uri.encodeQueryComponent(ClientInfo.clientId)}'
          '&playSessionId=$session';
      method = PlayMethod.directPlay;
    } else if (transcodeUrl != null) {
      url = '$_base$transcodeUrl';
      method = !force && asBool(src['SupportsDirectStream'])
          ? PlayMethod.directStream
          : PlayMethod.transcode;
    } else {
      throw StateError('The server could not prepare this file for playback');
    }
    return PlaybackSource(
      url: url,
      headers: _authHeaders,
      method: method,
      sessionId: session,
      version: version,
      mediaSourceId: '${src['Id']}',
      audioStreams: version.audio,
      subtitleStreams: version.subtitles,
    );
  }

  @override
  Future<void> reportProgress(MediaItem item, PlaybackSource source,
      Duration position, PlayState state) async {
    final body = {
      'ItemId': item.id,
      'MediaSourceId': source.mediaSourceId ?? item.id,
      'PlaySessionId': source.sessionId,
      'PositionTicks': position.inMicroseconds * 10,
      'IsPaused': state == PlayState.paused,
      'CanSeek': true,
      'PlayMethod': switch (source.method) {
        PlayMethod.directPlay => 'DirectPlay',
        PlayMethod.directStream => 'DirectStream',
        PlayMethod.transcode => 'Transcode',
      },
    };
    final path = switch (state) {
      PlayState.started => '/Sessions/Playing',
      PlayState.stopped => '/Sessions/Playing/Stopped',
      _ => '/Sessions/Playing/Progress',
    };
    await _dio.post<dynamic>(path, data: body);
  }

  @override
  Future<void> setPlayed(MediaItem item, bool played) => played
      ? _dio.post<dynamic>('/UserPlayedItems/${item.id}',
          queryParameters: {'userId': _uid})
      : _dio.delete<dynamic>('/UserPlayedItems/${item.id}',
          queryParameters: {'userId': _uid});

  // -- remote subtitles -----------------------------------------------------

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
    final Response<List<dynamic>> r;
    try {
      r = await _dio.get<List<dynamic>>(
        '/Items/${item.id}/RemoteSearch/Subtitles/$language',
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only a Jellyfin user with subtitle permission can search subtitles.');
      }
      rethrow;
    }
    final out = <SubtitleCandidate>[
      for (final raw in r.data ?? const [])
        if (raw is Map && raw['Id'] != null)
          SubtitleCandidate(
            id: '${raw['Id']}',
            title: '${raw['Name'] ?? 'Subtitles'}',
            languageCode: '${raw['ThreeLetterISOLanguageName'] ?? language}',
            codec: raw['Format'] as String?,
            provider: raw['ProviderName'] as String?,
            hearingImpaired: asBool(raw['HearingImpaired']),
            forced: asBool(raw['Forced']),
            perfectMatch: asBool(raw['IsHashMatch']),
            score: asDouble(raw['DownloadCount'] ?? raw['CommunityRating']),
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
      await _dio.post<dynamic>(
          '/Items/${item.id}/RemoteSubtitles/${Uri.encodeComponent(subtitle.id)}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only a Jellyfin user with subtitle permission can download subtitles.');
      }
      rethrow;
    }
    final fresh = await this.item(item.id, kind: item.kind);
    final subs = pickVersion(fresh)?.subtitles ?? const [];
    return subs.where((s) => !beforeIds.contains(s.id)).firstOrNull;
  }

  // -- favorites stand in for a watchlist -----------------------------------

  @override
  bool get supportsWatchlist => true;

  @override
  String get watchlistName => 'Favorites';

  @override
  Future<List<MediaItem>> watchlist() => _scoped((parent) => _list('/Items', {
        'filters': 'IsFavorite',
        'recursive': true,
        'includeItemTypes': 'Movie,Series,Episode,MusicAlbum',
        'sortBy': 'DateCreated',
        'sortOrder': 'Descending',
        'limit': 200,
        'parentId': ?parent,
      }));

  // -- managing items (administrators) --------------------------------------

  Future<Map<dynamic, dynamic>>? _policy;

  /// The user's permissions, asked once per backend: manage actions need an
  /// administrator, deleting needs content deletion on top.
  Future<Map<dynamic, dynamic>> _userPolicy() => _policy ??= () async {
        try {
          final r = await _dio.get<Map<String, dynamic>>('/Users/$_uid');
          return (r.data?['Policy'] as Map?) ?? const {};
        } on DioException {
          return const {};
        }
      }();

  Future<bool> _admin() async =>
      asBool((await _userPolicy())['IsAdministrator']);

  Future<bool> _canDelete() async {
    final p = await _userPolicy();
    return asBool(p['EnableContentDeletion']) ||
        ((p['EnableContentDeletionFromFolders'] as List?) ?? const [])
            .isNotEmpty;
  }

  Future<T> _manage<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only a Jellyfin administrator can manage items.');
      }
      rethrow;
    }
  }

  @override
  Future<Set<ManageAction>> manageActions(MediaItem item) async {
    // A user's own playlists are theirs to delete; no admin needed.
    if (item.kind == MediaKind.playlist) return MediaBackend.playlistActions(item);
    if (!await _admin()) return const {};
    final actions = _manageActionsFor(item.kind);
    // Subtitle search is admin-gated on Jellyfin like the rest of its Manage
    // menu (the server needs elevated rights to download subtitles).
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
          ManageAction.upload,
        },
      MediaKind.episode => const {ManageAction.edit, ManageAction.refresh},
      _ => const {},
    };
  }

  /// Never on Jellyfin: deleting any version's item deletes the movie's
  /// whole folder on the server (`GetDeletePaths` → containing folder), so
  /// every version would go. jellyfin-web doesn't offer it either.
  @override
  List<MediaVersion> deletableVersions(MediaItem item) => const [];

  @override
  Future<void> removeFromPlaylist(MediaItem playlist, MediaItem entry) async {
    final entryId = MediaBackend.entryIdOf(entry);
    try {
      await _dio.delete<dynamic>('/Playlists/${playlist.id}/Items',
          queryParameters: {'entryIds': entryId});
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Jellyfin refused to change this playlist. Only its owner can.');
      }
      rethrow;
    }
  }

  @override
  Future<void> deletePlaylist(MediaItem playlist) async {
    try {
      await _dio.delete<dynamic>('/Items/${playlist.id}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Jellyfin refused to delete this playlist. Only its owner can.');
      }
      rethrow;
    }
  }

  @override
  Future<void> deleteItem(MediaItem item) async {
    try {
      await _dio.delete<dynamic>('/Items/${item.id}');
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Your Jellyfin account isn\'t allowed to delete media.');
      }
      rethrow;
    }
  }

  /// `POST /Items/{id}` replaces the whole record, so read it, change the
  /// two fields, lock them, and send everything back.
  @override
  Future<void> editDetails(MediaItem item,
      {required String title,
      required String summary,
      String? sortTitle,
      int? year,
      List<String>? genres}) {
    return _manage(() async {
      final r = await _dio.get<Map<String, dynamic>>('/Items/${item.id}',
          queryParameters: {'userId': _uid});
      final dto = Map<String, dynamic>.of(r.data ?? const {});
      final locked = {
        ...((dto['LockedFields'] as List?) ?? const []).map((f) => '$f'),
        'Name',
        'Overview',
        // Jellyfin has no lock for the sort name or year; a normal refresh
        // doesn't replace values that are already set.
        if (genres != null) 'Genres',
      };
      dto
        ..['Name'] = title
        ..['Overview'] = summary
        ..['LockedFields'] = locked.toList();
      if (sortTitle != null) dto['ForcedSortName'] = sortTitle;
      if (year != null) dto['ProductionYear'] = year;
      if (genres != null) dto['Genres'] = genres;
      await _dio.post<dynamic>('/Items/${item.id}', data: dto);
    });
  }

  @override
  Future<void> refreshMetadata(MediaItem item) =>
      _manage(() => _dio.post<dynamic>('/Items/${item.id}/Refresh',
              queryParameters: {
                'metadataRefreshMode': 'FullRefresh',
                'imageRefreshMode': 'FullRefresh',
                'replaceAllMetadata': false,
                'replaceAllImages': false,
              }));

  @override
  Future<List<MatchCandidate>> searchMatches(MediaItem item,
      {required String title, int? year}) async {
    final type = item.kind == MediaKind.show ? 'Series' : 'Movie';
    final r = await _manage(() => _dio.post<List<dynamic>>(
          '/Items/RemoteSearch/$type',
          data: {
            'SearchInfo': {'Name': title, 'Year': ?year},
            'ItemId': item.id,
            'IncludeDisabledProviders': true,
          },
        ));
    return [
      for (final raw in r.data ?? const [])
        if (raw is Map<String, dynamic>)
          MatchCandidate(
            id: (((raw['ProviderIds'] as Map?) ?? const {}).entries)
                    .map((e) => '${e.key}:${e.value}'.toLowerCase())
                    .firstOrNull ??
                '${raw['Name']}',
            title: '${raw['Name'] ?? ''}',
            year: asInt(raw['ProductionYear']),
            image: raw['ImageUrl'] is String
                ? ImageRef(raw['ImageUrl'] as String)
                : null,
            source: raw['SearchProviderName'] as String?,
            overview: raw['Overview'] as String?,
            raw: raw,
          ),
    ];
  }

  @override
  Future<void> applyMatch(MediaItem item, MatchCandidate match) =>
      _manage(() => _dio.post<dynamic>(
            '/Items/RemoteSearch/Apply/${item.id}',
            queryParameters: {'replaceAllImages': true},
            data: match.raw,
          ));

  static String _imageType(ArtworkKind kind) =>
      kind == ArtworkKind.poster ? 'Primary' : 'Backdrop';

  @override
  Future<List<ArtworkOption>> artwork(MediaItem item, ArtworkKind kind) async {
    final r = await _manage(() => _dio.get<Map<String, dynamic>>(
          '/Items/${item.id}/RemoteImages',
          queryParameters: {
            'type': _imageType(kind),
            'includeAllLanguages': false,
            'limit': 60,
          },
        ));
    return [
      for (final raw in (r.data?['Images'] as List?) ?? const [])
        if ((raw as Map)['Url'] is String)
          ArtworkOption(
            id: raw['Url'] as String,
            image: ImageRef('${raw['ThumbnailUrl'] ?? raw['Url']}'),
            source: raw['ProviderName'] as String?,
            width: asInt(raw['Width']),
            height: asInt(raw['Height']),
          ),
    ];
  }

  @override
  Future<void> setArtwork(
          MediaItem item, ArtworkKind kind, ArtworkOption option) =>
      _manage(() => _dio.post<dynamic>(
            '/Items/${item.id}/RemoteImages/Download',
            queryParameters: {'type': _imageType(kind), 'imageUrl': option.id},
          ));

  /// A file goes up as base64 (what Jellyfin's image endpoint expects); a
  /// link is downloaded by the server.
  @override
  Future<void> uploadArtwork(MediaItem item, ArtworkKind kind,
      {Uint8List? bytes, String? mimeType, String? url}) {
    if (url != null) {
      return _manage(() => _dio.post<dynamic>(
            '/Items/${item.id}/RemoteImages/Download',
            queryParameters: {'type': _imageType(kind), 'imageUrl': url},
          ));
    }
    return _manage(() => _dio.post<dynamic>(
          '/Items/${item.id}/Images/${_imageType(kind)}',
          data: base64Encode(bytes ?? Uint8List(0)),
          options: Options(contentType: mimeType ?? 'image/jpeg'),
        ));
  }

  // -- playlists ------------------------------------------------------------

  static String? _playlistMediaType(MediaItem item) => item.kind.isMusic
      ? 'Audio'
      : (item.kind.isVideo ||
              item.kind == MediaKind.show ||
              item.kind == MediaKind.season)
          ? 'Video'
          : null;

  @override
  bool canAddToPlaylist(MediaItem item) => _playlistMediaType(item) != null;

  @override
  Future<List<MediaItem>> playlistsFor(MediaItem item) async {
    final type = _playlistMediaType(item);
    final r = await _dio.get<Map<String, dynamic>>('/Items', queryParameters: {
      'userId': _uid,
      'includeItemTypes': 'Playlist',
      'recursive': true,
      'sortBy': 'SortName',
      'fields': _listFields,
    });
    return visiblePlaylists([
      for (final raw in (r.data?['Items'] as List?) ?? const [])
        // A playlist holds one media type; an empty one may not say yet.
        if ((raw as Map)['MediaType'] == null || raw['MediaType'] == type)
          parse(raw as Map<String, dynamic>),
    ]);
  }

  @override
  Future<List<MediaItem>> playlistTracks(MediaItem playlist, {int? limit}) =>
      _list('/Playlists/${playlist.id}/Items', {'limit': ?limit});

  /// Jellyfin can't filter a playlist's items by id, so read them lean: no
  /// images, user data or extra fields (`Id` and `PlaylistItemId` always come).
  @override
  Future<List<MediaItem>> playlistEntriesOf(
      MediaItem playlist, MediaItem item) async {
    final r = await _dio.get<dynamic>('/Playlists/${playlist.id}/Items',
        queryParameters: {
          'userId': _uid,
          'enableImages': false,
          'enableUserData': false,
        });
    return [for (final e in _parseList(r.data)) if (e.id == item.id) e];
  }

  @override
  Future<void> addToPlaylist(MediaItem playlist, MediaItem item) =>
      _dio.post<dynamic>('/Playlists/${playlist.id}/Items',
          queryParameters: {'ids': item.id, 'userId': _uid});

  @override
  Future<void> createPlaylist(String title, MediaItem item) =>
      _dio.post<dynamic>('/Playlists', data: {
        'Name': title,
        'Ids': [item.id],
        'UserId': _uid,
        'MediaType': ?_playlistMediaType(item),
      });

  // -- library scans --------------------------------------------------------

  @override
  bool get canScanLibraries => true;

  @override
  Future<void> scanLibrary(Library? library) async {
    try {
      if (library == null) {
        await _dio.post<dynamic>('/Library/Refresh');
      } else {
        await _dio.post<dynamic>('/Items/${library.id}/Refresh',
            queryParameters: {
              'recursive': true,
              'metadataRefreshMode': 'Default',
              'imageRefreshMode': 'Default',
              'replaceAllMetadata': false,
              'replaceAllImages': false,
            });
      }
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw const BackendException(
            'Only a Jellyfin administrator can scan libraries.');
      }
      rethrow;
    }
  }

  @override
  Future<bool> isWatchlisted(MediaItem item) async => item.isFavorite;

  @override
  Future<void> setWatchlisted(MediaItem item, bool value) => value
      ? _dio.post<dynamic>('/UserFavoriteItems/${item.id}',
          queryParameters: {'userId': _uid})
      : _dio.delete<dynamic>('/UserFavoriteItems/${item.id}',
          queryParameters: {'userId': _uid});

  @override
  void dispose() => _dio.close();
}
