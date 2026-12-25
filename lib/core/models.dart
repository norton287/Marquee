import 'package:flutter/foundation.dart';

enum ServerKind { plex, jellyfin, demo }

enum MediaKind {
  movie,
  show,
  season,
  episode,
  artist,
  album,
  track,
  collection,
  playlist,
  folder,
  video,
  unknown;

  bool get isVideo => this == movie || this == episode || this == video;
  bool get isAudio => this == track;
  bool get isPlayable => isVideo || isAudio;
  bool get isMusic => this == artist || this == album || this == track;

  String get label => switch (this) {
        movie => 'Movies',
        show => 'Shows',
        season => 'Seasons',
        episode => 'Episodes',
        artist => 'Artists',
        album => 'Albums',
        track => 'Tracks',
        collection => 'Collections',
        playlist => 'Playlists',
        folder => 'Folders',
        video => 'Videos',
        unknown => 'Other',
      };
}

enum LibraryKind { movies, shows, music, other }

/// A lazily sized image. `{w}` and `{h}` in the template are replaced with
/// pixel sizes so each server can do its own resizing.
@immutable
class ImageRef {
  const ImageRef(this.template, {this.headers});
  final String template;
  final Map<String, String>? headers;

  String url(int width, {double aspect = 2 / 3}) {
    // Bucket widths so scrolling grids reuse cache entries.
    final w = ((width / 80).ceil() * 80).clamp(80, 1920);
    return template
        .replaceAll('{w}', '$w')
        .replaceAll('{h}', '${(w / aspect).round()}');
  }
}

@immutable
class ServerConfig {
  const ServerConfig({
    required this.id,
    required this.kind,
    required this.name,
    required this.baseUrl,
    this.token = '',
    this.userId,
    this.userName,
    this.userThumb,
    this.accountToken,
    this.homeToken,
    this.machineId,
    this.connections = const [],
  });

  final String id;
  final ServerKind kind;
  final String name;
  final String baseUrl;
  final String token;
  final String? userId;
  final String? userName;
  final String? userThumb;

  /// Plex only: the active profile's plex.tv token (watchlist lives on plex.tv).
  final String? accountToken;

  /// Plex only: the primary plex.tv account token from sign-in, used to list
  /// and switch Plex Home profiles even when a managed user is active.
  final String? homeToken;
  final String? machineId;

  /// Plex only: every address the server advertises, best first.
  final List<String> connections;

  static const _keep = Object();

  ServerConfig copyWith({
    String? baseUrl,
    String? name,
    String? token,
    String? userId,
    String? userName,
    Object? userThumb = _keep,
    String? accountToken,
    String? homeToken,
    List<String>? connections,
  }) =>
      ServerConfig(
        id: id,
        kind: kind,
        name: name ?? this.name,
        baseUrl: baseUrl ?? this.baseUrl,
        token: token ?? this.token,
        userId: userId ?? this.userId,
        userName: userName ?? this.userName,
        userThumb:
            userThumb == _keep ? this.userThumb : userThumb as String?,
        accountToken: accountToken ?? this.accountToken,
        homeToken: homeToken ?? this.homeToken,
        machineId: machineId,
        connections: connections ?? this.connections,
      );

  /// Public part, safe for plain preferences.
  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'name': name,
        'baseUrl': baseUrl,
        'userId': userId,
        'userName': userName,
        'userThumb': userThumb,
        'machineId': machineId,
        'connections': connections,
      };

  Map<String, dynamic> secrets() => {
        'token': token,
        'accountToken': accountToken,
        'homeToken': homeToken,
      };

  factory ServerConfig.fromJson(
          Map<String, dynamic> j, Map<String, dynamic> secrets) =>
      ServerConfig(
        id: j['id'] as String,
        kind: ServerKind.values.byName(j['kind'] as String),
        name: j['name'] as String? ?? 'Server',
        baseUrl: j['baseUrl'] as String? ?? '',
        token: secrets['token'] as String? ?? '',
        accountToken: secrets['accountToken'] as String?,
        homeToken: (secrets['homeToken'] ?? secrets['accountToken']) as String?,
        userId: j['userId'] as String?,
        userName: j['userName'] as String?,
        userThumb: j['userThumb'] as String?,
        machineId: j['machineId'] as String?,
        connections:
            (j['connections'] as List?)?.cast<String>() ?? const <String>[],
      );
}

@immutable
class Library {
  const Library({
    required this.serverId,
    required this.id,
    required this.title,
    required this.kind,
    this.art,
  });
  final String serverId;
  final String id;
  final String title;
  final LibraryKind kind;
  final ImageRef? art;
}

enum StreamType { video, audio, subtitle }

@immutable
class MediaStreamInfo {
  const MediaStreamInfo({
    required this.id,
    required this.type,
    required this.title,
    this.codec,
    this.language,
    this.isDefault = false,
    this.isForced = false,
    this.isExternal = false,
    this.isTransient = false,
    this.selected = false,
    this.channels,
    this.url,
  });
  final String id;
  final StreamType type;
  final String title;
  final String? codec;
  final String? language;
  final bool isDefault;
  final bool isForced;
  final bool isExternal;

  /// True for a temporary server-side stream (Plex `transient="1"`), which PMS
  /// deletes as soon as `subtitleStreamID=0` is written to the part.
  final bool isTransient;
  final bool selected;
  final int? channels;

  /// Set for sidecar subtitles the player can load directly.
  final String? url;
}

@immutable
class MediaVersion {
  const MediaVersion({
    required this.id,
    this.partId,
    this.partKey,
    this.container,
    this.videoCodec,
    this.audioCodec,
    this.width,
    this.height,
    this.bitrateKbps,
    this.audioChannels,
    this.hdr,
    this.streams = const [],
    this.name,
  });
  final String id;
  final String? partId;
  final String? partKey;
  final String? container;
  final String? videoCodec;
  final String? audioCodec;
  final int? width;
  final int? height;
  final int? bitrateKbps;
  final int? audioChannels;

  /// 'HDR10', 'HLG', 'DV' …
  final String? hdr;
  final List<MediaStreamInfo> streams;
  final String? name;

  List<MediaStreamInfo> get audio =>
      streams.where((s) => s.type == StreamType.audio).toList();
  List<MediaStreamInfo> get subtitles =>
      streams.where((s) => s.type == StreamType.subtitle).toList();

  /// HDR / Dolby Vision, or bigger than 1080p: what "Play HDR and 4K" off
  /// converts down.
  bool get beyondHd => hdr != null || (width ?? 0) > 1920 || (height ?? 0) > 1088;

  String? get resolution {
    final w = width ?? 0, h = height ?? 0;
    if (w == 0 && h == 0) return null;
    if (w >= 3800 || h >= 2000) return '4K';
    if (w >= 1900 || h >= 1000) return '1080p';
    if (w >= 1260 || h >= 700) return '720p';
    return 'SD';
  }

  String? get audioLayout => switch (audioChannels) {
        null => null,
        1 => 'Mono',
        2 => 'Stereo',
        6 => '5.1',
        8 => '7.1',
        final n => '$n ch',
      };

  /// A few words naming this version ("4K", "720p", or the server's name).
  String get shortLabel => name ?? resolution ?? 'this';

  String get label => [
        ?name,
        ?resolution,
        ?hdr,
        ?videoCodec?.toUpperCase(),
        if (bitrateKbps != null)
          '${(bitrateKbps! / 1000).toStringAsFixed(1)} Mbps',
      ].join(' · ');
}

@immutable
class Chapter {
  const Chapter({required this.title, required this.start, this.thumb});
  final String title;
  final Duration start;
  final ImageRef? thumb;
}

enum MarkerType { intro, credits }

@immutable
class Marker {
  const Marker({required this.type, required this.start, required this.end});
  final MarkerType type;
  final Duration start;
  final Duration end;
}

@immutable
class Person {
  const Person({required this.name, this.role, this.image});
  final String name;
  final String? role;
  final ImageRef? image;
}

typedef ItemRef = ({String serverId, String id, MediaKind kind});

@immutable
class MediaItem {
  const MediaItem({
    required this.serverId,
    required this.id,
    required this.kind,
    required this.title,
    this.overview,
    this.tagline,
    this.year,
    this.duration,
    this.viewOffset = Duration.zero,
    this.played = false,
    this.unplayedCount,
    this.childCount,
    this.poster,
    this.thumb,
    this.backdrop,
    this.parentId,
    this.grandparentId,
    this.parentTitle,
    this.grandparentTitle,
    this.index,
    this.parentIndex,
    this.contentRating,
    this.rating,
    this.genres = const [],
    this.people = const [],
    this.studio,
    this.addedAt,
    this.lastViewedAt,
    this.versions = const [],
    this.chapters = const [],
    this.markers = const [],
    this.isFavorite = false,
    this.externalIds = const {},
    this.external = false,
    this.libraryId,
    this.playlistEntryId,
    this.sortTitle,
    this.sortName,
    this.smart = false,
  });

  final String serverId;
  final String id;
  final MediaKind kind;
  final String title;
  final String? overview;
  final String? tagline;
  final int? year;
  final Duration? duration;
  final Duration viewOffset;
  final bool played;
  final int? unplayedCount;
  final int? childCount;

  /// Portrait (or square for music) artwork.
  final ImageRef? poster;

  /// Landscape still, used for episodes and continue watching.
  final ImageRef? thumb;
  final ImageRef? backdrop;

  /// Season for an episode, show for a season, album for a track.
  final String? parentId;

  /// Show for an episode, artist for a track.
  final String? grandparentId;
  final String? parentTitle;
  final String? grandparentTitle;
  final int? index;
  final int? parentIndex;
  final String? contentRating;

  /// 0–10.
  final double? rating;
  final List<String> genres;
  final List<Person> people;
  final String? studio;
  final DateTime? addedAt;
  final DateTime? lastViewedAt;
  final List<MediaVersion> versions;
  final List<Chapter> chapters;
  final List<Marker> markers;
  final bool isFavorite;

  /// 'tmdb', 'imdb', 'plex' …
  final Map<String, String> externalIds;

  /// True for items that are not on the server (e.g. Plex watchlist entries).
  final bool external;

  /// The library the item lives in, where the server says so (Plex). Used to
  /// keep hidden libraries out of merged shelves and search.
  final String? libraryId;

  /// This item's entry in the playlist it was read from (Plex
  /// `playlistItemID`, Jellyfin `PlaylistItemId`). Not the item's own id:
  /// the same video can be in a playlist twice. Null outside playlists.
  final String? playlistEntryId;

  /// The title the server sorts by when it differs from [title] (Plex
  /// `titleSort`, Jellyfin `ForcedSortName`); null when it's the title.
  final String? sortTitle;

  /// The name the server actually sorts lists by (Plex `titleSort`,
  /// Jellyfin's computed `SortName`, often lower-case), for the A–Z column.
  final String? sortName;

  /// A smart playlist, filled by a rule; items can't be removed by hand.
  final bool smart;

  ItemRef get ref => (serverId: serverId, id: id, kind: kind);

  double get progress {
    final d = duration?.inMilliseconds ?? 0;
    if (d <= 0) return 0;
    return (viewOffset.inMilliseconds / d).clamp(0.0, 1.0);
  }

  bool get inProgress => viewOffset > const Duration(seconds: 5) && !played;

  String? get episodeCode {
    if (kind != MediaKind.episode) return null;
    final s = parentIndex, e = index;
    if (s == null && e == null) return null;
    return '${s != null ? 'S$s' : ''}${s != null && e != null ? ' · ' : ''}${e != null ? 'E$e' : ''}';
  }

  /// Title for a card when the item is shown out of context (home shelves).
  String get cardTitle => switch (kind) {
        MediaKind.episode => grandparentTitle ?? title,
        _ => title,
      };

  String? get cardSubtitle => switch (kind) {
        MediaKind.episode =>
          [?episodeCode, title].join(' — '),
        MediaKind.season => grandparentTitle ?? parentTitle,
        MediaKind.album => parentTitle ?? year?.toString(),
        MediaKind.track => grandparentTitle ?? parentTitle,
        MediaKind.collection || MediaKind.playlist =>
          childCount != null ? '$childCount items' : null,
        MediaKind.folder => null,
        _ => year?.toString(),
      };

  bool get squareArt =>
      kind.isMusic || kind == MediaKind.playlist || kind == MediaKind.folder;

  MediaItem copyWith({
    Duration? viewOffset,
    bool? played,
    bool? isFavorite,
    List<Marker>? markers,
    List<MediaVersion>? versions,
    String? playlistEntryId,
  }) =>
      MediaItem(
        serverId: serverId,
        id: id,
        kind: kind,
        title: title,
        overview: overview,
        tagline: tagline,
        year: year,
        duration: duration,
        viewOffset: viewOffset ?? this.viewOffset,
        played: played ?? this.played,
        unplayedCount: unplayedCount,
        childCount: childCount,
        poster: poster,
        thumb: thumb,
        backdrop: backdrop,
        parentId: parentId,
        grandparentId: grandparentId,
        parentTitle: parentTitle,
        grandparentTitle: grandparentTitle,
        index: index,
        parentIndex: parentIndex,
        contentRating: contentRating,
        rating: rating,
        genres: genres,
        people: people,
        studio: studio,
        addedAt: addedAt,
        lastViewedAt: lastViewedAt,
        versions: versions ?? this.versions,
        chapters: chapters,
        markers: markers ?? this.markers,
        isFavorite: isFavorite ?? this.isFavorite,
        externalIds: externalIds,
        external: external,
        libraryId: libraryId,
        playlistEntryId: playlistEntryId ?? this.playlistEntryId,
        sortTitle: sortTitle,
        sortName: sortName,
        smart: smart,
      );
}

@immutable
class Shelf {
  const Shelf(this.title, this.items, {this.landscape = false});
  final String title;
  final List<MediaItem> items;
  final bool landscape;
}

@immutable
class Paged {
  const Paged(this.items, this.total);
  final List<MediaItem> items;
  final int total;
}

enum SortField {
  title('Title'),
  added('Date added'),
  released('Release date'),
  rating('Rating'),

  /// Songs only (a music library's Tracks tab).
  plays('Most played');

  const SortField(this.label);
  final String label;
}

/// What a library grid is showing.
enum LibraryView { items, albums, artists, tracks }

/// One way a library can be filtered (Plex `/filters`, Jellyfin's lists).
@immutable
class FilterCategory {
  const FilterCategory(this.id, this.title,
      {this.searchable = false, this.more = false, this.path});

  /// The server's name for it (Plex `genre`, `actor`…), also the key in
  /// [LibraryQuery.filters].
  final String id;
  final String title;

  /// Long lists (actors, directors…) get a search box.
  final bool searchable;

  /// Technical ones (codecs, languages…) go under "More".
  final bool more;

  /// Where the server lists its values (Plex category `key`).
  final String? path;

  @override
  bool operator ==(Object other) => other is FilterCategory && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// One choice in a [FilterCategory]; equal by [id] (the title is for chips).
@immutable
class FilterValue {
  const FilterValue(this.id, this.title);
  final String id;
  final String title;

  @override
  bool operator ==(Object other) => other is FilterValue && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

@immutable
class LibraryQuery {
  const LibraryQuery({
    this.sort = SortField.title,
    this.descending = false,
    this.unwatchedOnly = false,
    this.view = LibraryView.items,
    this.filters = const {},
  });
  final SortField sort;
  final bool descending;
  final bool unwatchedOnly;
  final LibraryView view;

  /// Category id → chosen values. Values in one category are alternatives
  /// (or); categories narrow each other (and).
  final Map<String, List<FilterValue>> filters;

  int get filterCount =>
      filters.values.fold(0, (n, values) => n + values.length);

  /// Saved per library (sort, Unwatched, filters; the view follows the tab).
  Map<String, dynamic> toJson() => {
        'sort': sort.name,
        'descending': descending,
        'unwatchedOnly': unwatchedOnly,
        'filters': {
          for (final e in filters.entries)
            if (e.value.isNotEmpty)
              e.key: [for (final v in e.value) {'id': v.id, 'title': v.title}],
        },
      };

  /// Tolerant: anything malformed is dropped rather than thrown.
  static LibraryQuery fromJson(Map<String, dynamic> j) {
    final filters = j['filters'];
    return LibraryQuery(
      sort: SortField.values.asNameMap()['${j['sort']}'] ?? SortField.title,
      descending: j['descending'] == true,
      unwatchedOnly: j['unwatchedOnly'] == true,
      filters: {
        if (filters is Map)
          for (final e in filters.entries)
            if (e.value is List)
              '${e.key}': [
                for (final v in (e.value as List).whereType<Map>())
                  if (v['id'] != null)
                    FilterValue('${v['id']}', '${v['title'] ?? v['id']}'),
              ],
      }..removeWhere((_, v) => v.isEmpty),
    );
  }

  LibraryQuery copyWith({
    SortField? sort,
    bool? descending,
    bool? unwatchedOnly,
    LibraryView? view,
    Map<String, List<FilterValue>>? filters,
  }) =>
      LibraryQuery(
        sort: sort ?? this.sort,
        descending: descending ?? this.descending,
        unwatchedOnly: unwatchedOnly ?? this.unwatchedOnly,
        view: view ?? this.view,
        filters: filters ?? this.filters,
      );

  /// [filters] without empty categories, in a stable order (for ==).
  List<(String, Set<String>)> get _filterKey => [
        for (final k in (filters.keys.toList()..sort()))
          if (filters[k]!.isNotEmpty) (k, {...filters[k]!.map((v) => v.id)}),
      ];

  static bool _sameFilters(LibraryQuery a, LibraryQuery b) {
    final x = a._filterKey, y = b._filterKey;
    if (x.length != y.length) return false;
    for (var i = 0; i < x.length; i++) {
      if (x[i].$1 != y[i].$1 ||
          x[i].$2.length != y[i].$2.length ||
          !x[i].$2.containsAll(y[i].$2)) {
        return false;
      }
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is LibraryQuery &&
      other.sort == sort &&
      other.descending == descending &&
      other.unwatchedOnly == unwatchedOnly &&
      other.view == view &&
      _sameFilters(this, other);

  @override
  int get hashCode => Object.hash(sort, descending, unwatchedOnly, view,
      Object.hashAllUnordered(
          [for (final (k, ids) in _filterKey) Object.hash(k, Object.hashAllUnordered(ids))]));
}

enum PlayMethod {
  directPlay('Direct play'),
  directStream('Direct stream'),
  transcode('Transcoding');

  const PlayMethod(this.label);
  final String label;
}

@immutable
class PlaybackRequest {
  const PlaybackRequest({
    this.versionId,
    this.maxBitrateKbps,
    this.audioStreamId,
    this.subtitleStreamId,
    this.forceTranscode = false,
    this.sdrOnly = false,
  });
  final String? versionId;

  /// The most the stream may use; null = no limit. A file at or under it
  /// plays untouched (direct play); a bigger one is transcoded down.
  final int? maxBitrateKbps;

  /// Transcode even if the file fits (direct play failed, or the user asked
  /// for it). Without [maxBitrateKbps] the server picks 20 Mbps.
  final bool forceTranscode;

  /// HD only: HDR / Dolby Vision or above-1080p video must not direct play;
  /// the server converts it to 1080p SDR.
  final bool sdrOnly;
  final String? audioStreamId;

  /// '' = subtitles off.
  final String? subtitleStreamId;
}

@immutable
class PlaybackSource {
  const PlaybackSource({
    required this.url,
    required this.method,
    required this.sessionId,
    this.headers = const {},
    this.version,
    this.mediaSourceId,
    this.audioStreams = const [],
    this.subtitleStreams = const [],
    this.burnsSubtitles = false,
  });
  final String url;
  final Map<String, String> headers;
  final PlayMethod method;
  final String sessionId;
  final MediaVersion? version;
  final String? mediaSourceId;

  /// Server side stream lists; used for track switching while transcoding
  /// and for loading sidecar subtitles.
  final List<MediaStreamInfo> audioStreams;
  final List<MediaStreamInfo> subtitleStreams;

  /// True when the server burns the chosen subtitle into the transcoded video
  /// stream (Plex), so the player must not also overlay a sidecar copy.
  final bool burnsSubtitles;
}

enum PlayState { started, playing, paused, stopped }

@immutable
class QualityOption {
  const QualityOption(this.label, this.kbps);
  final String label;
  final int? kbps;

  static const all = [
    QualityOption('Original', null),
    QualityOption('4K · 40 Mbps', 40000),
    QualityOption('1080p · 20 Mbps', 20000),
    QualityOption('1080p · 12 Mbps', 12000),
    QualityOption('1080p · 8 Mbps', 8000),
    QualityOption('720p · 4 Mbps', 4000),
    QualityOption('720p · 2 Mbps', 2000),
    QualityOption('480p · 1.5 Mbps', 1500),
    QualityOption('360p · 0.7 Mbps', 700),
  ];

  static QualityOption of(int? kbps) =>
      all.firstWhere((q) => q.kbps == kbps, orElse: () => all.first);
}

const mediaLanguages = <(String, String)>[
  ('eng', 'English'),
  ('spa', 'Spanish'),
  ('fra', 'French'),
  ('deu', 'German'),
  ('ita', 'Italian'),
  ('por', 'Portuguese'),
  ('nld', 'Dutch'),
  ('jpn', 'Japanese'),
  ('kor', 'Korean'),
  ('zho', 'Chinese'),
  ('hin', 'Hindi'),
  ('ara', 'Arabic'),
  ('rus', 'Russian'),
];

const _languageAliases = {
  'eng': ['en', 'eng'],
  'spa': ['es', 'spa'],
  'fra': ['fr', 'fra', 'fre'],
  'deu': ['de', 'deu', 'ger'],
  'ita': ['it', 'ita'],
  'por': ['pt', 'por'],
  'nld': ['nl', 'nld', 'dut'],
  'jpn': ['ja', 'jpn'],
  'kor': ['ko', 'kor'],
  'zho': ['zh', 'zho', 'chi'],
  'hin': ['hi', 'hin'],
  'ara': ['ar', 'ara'],
  'rus': ['ru', 'rus'],
};

/// Two-letter ISO 639-1 code for [code] (Plex's `/subtitles` search returns
/// 500 on 3-letter codes like `eng`, while Jellyfin wants `eng`).
String iso639_1(String code) {
  final norm = code.toLowerCase().split(RegExp('[-_]')).first;
  for (final aliases in _languageAliases.values) {
    if (aliases.contains(norm)) return aliases.first;
  }
  return norm;
}

/// Human label for a language code, e.g. `'eng'` → `'English'`.
String languageLabel(String code) {
  for (final (id, name) in mediaLanguages) {
    if (languageMatches(id, code)) return name;
  }
  return code.toUpperCase();
}

/// Files tag languages as 'en', 'eng', 'en-US' … so compare loosely.
bool languageMatches(String preferred, String? actual) {
  if (actual == null || actual.isEmpty) return false;
  final code = actual.toLowerCase().split(RegExp('[-_]')).first;
  return (_languageAliases[preferred] ?? [preferred]).contains(code);
}

int? asInt(Object? v) => switch (v) {
      final int i => i,
      final num n => n.toInt(),
      final String s => int.tryParse(s) ?? double.tryParse(s)?.toInt(),
      _ => null,
    };

double? asDouble(Object? v) => switch (v) {
      final num n => n.toDouble(),
      final String s => double.tryParse(s),
      _ => null,
    };

bool asBool(Object? v) => v == true || v == 1 || v == '1' || v == 'true';

// ---------------------------------------------------------------------------
// Managing items (refresh, match, artwork)
// ---------------------------------------------------------------------------

/// What the Manage menu on a details page can do for an item.
enum ManageAction {
  edit('Edit details…'),
  refresh('Refresh metadata'),
  analyze('Analyze'),
  match('Fix match…'),
  unmatch('Unmatch'),
  poster('Change poster…'),
  upload('Upload poster…'),
  background('Change background…'),
  uploadBackground('Upload background…'),
  subtitles('Search subtitles…'),
  delete('Delete…'),
  deleteVersion('Delete a version…'),
  removeFromPlaylist('Remove from playlist…'),
  deletePlaylist('Delete playlist…');

  const ManageAction(this.label);
  final String label;
}

enum ArtworkKind {
  poster('Poster'),
  background('Background');

  const ArtworkKind(this.label);
  final String label;
}

/// One result of a "fix match" search.
@immutable
class MatchCandidate {
  const MatchCandidate({
    required this.id,
    required this.title,
    this.year,
    this.score,
    this.image,
    this.source,
    this.overview,
    this.raw = const {},
  });

  /// Plex: the agent guid. Jellyfin: a provider id such as "tmdb:603".
  final String id;
  final String title;
  final int? year;

  /// 0–100 where the server ranks results (Plex).
  final int? score;
  final ImageRef? image;

  /// Where the result came from, e.g. "TheMovieDb".
  final String? source;
  final String? overview;

  /// The server's own record, sent back as-is when applying (Jellyfin).
  final Map<String, dynamic> raw;
}

/// One choice when changing a poster or background.
@immutable
class ArtworkOption {
  const ArtworkOption({
    required this.id,
    required this.image,
    this.selected = false,
    this.source,
    this.width,
    this.height,
  });

  /// Plex: the image key to select. Jellyfin: the remote image URL.
  final String id;
  final ImageRef image;

  /// The one in use now (Plex says; Jellyfin doesn't).
  final bool selected;
  final String? source;
  final int? width;
  final int? height;
}

/// One remote subtitle offered by a server's on-demand subtitle search.
@immutable
class SubtitleCandidate {
  const SubtitleCandidate({
    required this.id,
    required this.title,
    required this.languageCode,
    this.language,
    this.codec,
    this.provider,
    this.hearingImpaired = false,
    this.forced = false,
    this.perfectMatch = false,
    this.score,
  });

  /// Plex: stream key (`/library/streams/…`). Jellyfin: remote subtitle id.
  final String id;
  final String title;
  final String languageCode;
  final String? language;
  final String? codec;
  final String? provider;
  final bool hearingImpaired;
  final bool forced;
  final bool perfectMatch;
  final double? score;
}

/// A show's seasons or a season's episodes (or a whole show's episodes) in
/// series order: season number, then episode number. Servers hand them back
/// in the show's own "episode sorting" (Plex's "Newest first", Jellyfin's
/// display order), which showed episodes in reverse and played them that way.
/// A list that isn't all seasons or all episodes, or has one without a
/// number, is left as the server sent it.
List<MediaItem> inSeriesOrder(List<MediaItem> items) {
  if (items.length < 2) return items;
  final kind = items.first.kind;
  if (kind != MediaKind.season && kind != MediaKind.episode) return items;
  if (items.any((i) => i.kind != kind || i.index == null)) return items;
  final at = {for (var n = 0; n < items.length; n++) items[n]: n};
  return [...items]..sort((a, b) {
      final bySeason = (a.parentIndex ?? 0).compareTo(b.parentIndex ?? 0);
      if (bySeason != 0) return bySeason;
      final byNumber = a.index!.compareTo(b.index!);
      return byNumber != 0 ? byNumber : at[a]!.compareTo(at[b]!);
    });
}
