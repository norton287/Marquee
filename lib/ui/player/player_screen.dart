import 'dart:async';

import 'package:floating/floating.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/backend.dart';
import '../../core/car_log.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../music.dart';
import '../nav.dart';
import '../theme.dart';
import '../widgets.dart';
import 'player_widgets.dart';
import 'up_next.dart';

bool get _isAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
bool get _isMobile =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);
bool get _isDesktop =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS);

bool _real(String id) => id != 'auto' && id != 'no';

/// Turns raw mpv errors (which embed full stream URLs and tokens) into clean
/// user-facing text.
String cleanPlayerError(String message) {
  final lower = message.toLowerCase();
  if (lower.startsWith('failed to open http') ||
      lower.startsWith('tcp:') ||
      lower.contains('://') ||
      lower.contains('/transcode/universal/')) {
    return 'The player couldn\'t open the video stream from the server.';
  }
  final scrubbed = CarLog.scrub(message).trim();
  return scrubbed.length > 200 ? '${scrubbed.substring(0, 200)}…' : scrubbed;
}

/// Video player engine behind [PlayerScreen]; swapped in widget tests so
/// player flows can be driven without libmpv.
abstract class VideoPlayer {
  Stream<Duration> get position;
  Stream<Duration> get buffer;
  Stream<Duration> get duration;
  Stream<bool> get playing;
  Stream<bool> get buffering;
  Stream<double> get volume;
  Stream<Tracks> get tracks;
  Stream<Track> get track;
  Stream<bool> get completed;
  Stream<String> get error;

  Future<void> open(String url,
      {Map<String, String>? headers, Duration? start});
  Future<void> play();
  Future<void> pause();
  Future<void> playOrPause();
  Future<void> seek(Duration to);
  Future<void> setRate(double rate);
  Future<void> setVolume(double volume);
  Future<void> setAudioTrack(AudioTrack track);
  Future<void> setSubtitleTrack(SubtitleTrack track);
  Widget buildVideo(BoxFit fit);
  Future<void> dispose();
}

class MediaKitVideoPlayer implements VideoPlayer {
  MediaKitVideoPlayer({bool androidSurface = false})
      : _player = Player(
          configuration: const PlayerConfiguration(
            title: ClientInfo.product,
            bufferSize: 64 * 1024 * 1024,
          ),
        ) {
    // Android TV: render decoded frames straight through MediaCodec's surface
    // (vo=mediacodec_embed) and prefer hardware decoding (hwdec=mediacodec),
    // instead of media_kit's default GPU path that uploads every frame as a
    // Flutter texture. On a 10-foot-box SoC that texture-upload + compositing
    // couldn't keep up with 1080p video and dropped output frames (choppy,
    // audio-video drift) — worst on AV1 music videos, which also decode in
    // software (the bundled libmpv has no MediaCodec AV1 decoder). The surface
    // path presents every frame regardless, and h264/hevc/vp9 now decode in
    // hardware too. Phones/tablets keep the GPU path so their picture-in-
    // picture (a Flutter texture) is unaffected; desktop keeps its default.
    _video = VideoController(
      _player,
      configuration: androidSurface && _isAndroid
          ? const VideoControllerConfiguration(
              vo: 'mediacodec_embed',
              hwdec: 'mediacodec',
            )
          : const VideoControllerConfiguration(),
    );
  }

  final Player _player;
  late final VideoController _video;

  @override
  Stream<Duration> get position => _player.stream.position;
  @override
  Stream<Duration> get buffer => _player.stream.buffer;
  @override
  Stream<Duration> get duration => _player.stream.duration;
  @override
  Stream<bool> get playing => _player.stream.playing;
  @override
  Stream<bool> get buffering => _player.stream.buffering;
  @override
  Stream<double> get volume => _player.stream.volume;
  @override
  Stream<Tracks> get tracks => _player.stream.tracks;
  @override
  Stream<Track> get track => _player.stream.track;
  @override
  Stream<bool> get completed => _player.stream.completed;
  @override
  Stream<String> get error => _player.stream.error;

  @override
  Future<void> open(String url,
          {Map<String, String>? headers, Duration? start}) =>
      _player.open(Media(
        url,
        httpHeaders: (headers == null || headers.isEmpty) ? null : headers,
        start: start,
      ));

  @override
  Future<void> play() => _player.play();
  @override
  Future<void> pause() => _player.pause();
  @override
  Future<void> playOrPause() => _player.playOrPause();
  @override
  Future<void> seek(Duration to) => _player.seek(to);
  @override
  Future<void> setRate(double rate) => _player.setRate(rate);
  @override
  Future<void> setVolume(double volume) => _player.setVolume(volume);
  @override
  Future<void> setAudioTrack(AudioTrack track) => _player.setAudioTrack(track);
  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) =>
      _player.setSubtitleTrack(track);

  @override
  Widget buildVideo(BoxFit fit) => Video(
        controller: _video,
        controls: NoVideoControls,
        fit: fit,
        fill: Colors.black,
      );

  @override
  Future<void> dispose() => _player.dispose();
}

/// Makes the video player [PlayerScreen] plays through (tests swap in a fake).
/// On Android TV the player renders through MediaCodec's surface rather than a
/// Flutter texture (see [MediaKitVideoPlayer]).
final videoPlayerFactoryProvider = Provider<VideoPlayer Function()>((ref) {
  final tv = ref.watch(deviceIsTvProvider);
  return () => MediaKitVideoPlayer(androidSurface: tv);
});

/// Full-screen video playback: direct play first, transcode on request or as
/// a fallback, with resume, tracks, chapters, intro skipping, up-next and
/// picture in picture.
class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key, required this.args});
  final PlayerArgs args;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  late final VideoPlayer _player;
  late final ProviderContainer _container;
  late final bool _tv;
  late final Floating? _floating;

  final _subs = <StreamSubscription<dynamic>>[];
  final _rootFocus = FocusNode(debugLabel: 'player');
  final _playFocus = FocusNode(debugLabel: 'play-pause');

  /// "Try again" on the error screen: the remote starts there.
  final _retryFocus = FocusNode(debugLabel: 'error: try again');
  final _transcodeFocus = FocusNode(debugLabel: 'error: try transcoding');
  final _backFocus = FocusNode(debugLabel: 'error: back');
  // The Up next card's buttons: explicit routes to and from them, since the
  // geometric search lost the remote near them (TV, 2026-11-30).
  final _nextPlayFocus = FocusNode(debugLabel: 'up next: play now');
  final _nextDismissFocus = FocusNode(debugLabel: 'up next: dismiss');

  bool get _focusInCard {
    final f = FocusManager.instance.primaryFocus;
    return f == _nextPlayFocus || f == _nextDismissFocus;
  }
  final _position = ValueNotifier(Duration.zero);
  final _buffer = ValueNotifier(Duration.zero);

  // What is playing.
  late MediaItem _item;
  late List<MediaItem> _queue;
  int _queueIndex = -1;
  PlaybackSource? _source;
  Object? _error;
  bool _loading = true;
  bool _detailLoaded = false;
  bool _firstLoad = true;
  bool _fallbackTried = false;

  /// Transcode even if the file fits under [_maxBitrate]: direct play
  /// failed, or the user pressed "Try transcoding".
  bool _forceTranscode = false;

  /// An audio/subtitle, quality or chapter panel is up. The controls stay put
  /// meanwhile: hiding them pulls focus back to the player, which would take
  /// it out of the panel and leave the remote seeking the video instead.
  int _openPanels = 0;
  bool get _panelOpen => _openPanels > 0;
  bool _defaultsApplied = false;
  int _generation = 0;

  // Player state.
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = true;
  Tracks _tracks = const Tracks();
  Track _track = const Track();
  double _volume = 100;

  // User choices for this session.
  int? _maxBitrate;
  String? _versionId;
  String? _audioId;
  String? _subtitleId;
  double _rate = 1;
  BoxFit _fit = BoxFit.contain;

  // Overlays.
  bool _controls = true;
  bool _peek = false;
  Timer? _hideTimer;
  Timer? _peekTimer;
  Timer? _reportTimer;
  Timer? _countdownTimer;
  Timer? _flashTimer;
  Timer? _failTimer;
  String? _flash;
  MediaItem? _next;
  List<Marker> _markers = const [];
  Marker? _intro;
  final _skippedIntros = <Marker>{};
  bool _upNext = false;
  // The countdown is the time left (no credits marker): the end plays next.
  bool _upNextToEnd = false;
  bool _upNextDismissed = false;
  int _countdown = 0;

  // Window modes.
  bool _pipAvailable = false;
  bool _fullscreen = false;
  bool _mini = false;
  Rect? _restoreBounds;

  MediaBackend? get _backend =>
      _container.read(backendsProvider)[_item.serverId];

  @override
  void initState() {
    super.initState();
    _item = widget.args.item;
    _queue = widget.args.queue;
    _queueIndex = _queue.indexWhere(
        (i) => i.id == _item.id && i.serverId == _item.serverId);
    _versionId = widget.args.versionId;
    _container = ProviderScope.containerOf(context, listen: false);
    // Home or away maximum, by how this server is reached.
    _maxBitrate = ref
        .read(settingsProvider)
        .maxBitrateFor(local: _backend?.isLocal ?? true);
    _tv = ref.read(tvProvider);
    _floating = _isAndroid && !_tv ? Floating() : null;
    _player = ref.read(videoPlayerFactoryProvider)();
    _listen();
    WidgetsBinding.instance.addPostFrameCallback((_) => _init());
  }

  /// Read once: `ref` can't be used in dispose.
  MusicController? _music;

  Future<void> _init() async {
    final music = ref.read(musicProvider.notifier);
    _music = music;
    music.holdForVideo(true);
    if (_isMobile) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
      if (!_tv && MediaQuery.sizeOf(context).shortestSide < 600) {
        unawaited(SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]));
      }
    }
    if (_floating != null && !_tv) {
      unawaited(() async {
        try {
          final ok = await _floating.isPipAvailable;
          if (mounted) setState(() => _pipAvailable = ok);
        } catch (_) {}
      }());
    }
    await _load();
  }

  void _listen() {
    _subs.addAll([
      _player.position.listen((p) {
        // While (re)opening, mpv reports zero; keep showing the resume point.
        if (_loading && p == Duration.zero) return;
        _position.value = p;
        _tick(p);
      }),
      _player.buffer.listen((b) => _buffer.value = b),
      _player.duration.listen((d) {
        if (!mounted || d <= Duration.zero) return;
        // Real playback has started. Stand down the fail timer, and clear any
        // error dialog raised prematurely (a slow transcode mpv reported a
        // stall for before its first frame): the video is now playing behind
        // it, so the dialog is stale.
        _failTimer?.cancel();
        final hadError = _error != null;
        setState(() {
          _duration = d;
          _error = null;
        });
        if (hadError) {
          // The error buttons held the remote (TV); hand focus back to the
          // player once they're gone so it isn't stranded on a dead node.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _rootFocus.requestFocus();
          });
        }
      }),
      _player.playing.listen((v) {
        if (!mounted || v == _playing) return;
        setState(() => _playing = v);
        if (_source != null && !_loading) {
          _report(v ? PlayState.playing : PlayState.paused);
        }
        _armPip();
        v ? _armHide() : _hideTimer?.cancel();
      }),
      _player.buffering.listen((v) {
        if (mounted) setState(() => _buffering = v);
      }),
      _player.volume.listen((v) => _volume = v),
      _player.tracks.listen((t) {
        if (!mounted) return;
        setState(() => _tracks = t);
        _applyDefaults();
      }),
      _player.track.listen((t) {
        if (mounted) setState(() => _track = t);
      }),
      _player.completed.listen((done) {
        if (done) _onCompleted();
      }),
      _player.error.listen(_onPlayerError),
    ]);
  }

  // -- loading --------------------------------------------------------------

  MediaVersion? get _version =>
      _item.versions.where((v) => v.id == _versionId).firstOrNull ??
      _item.versions.firstOrNull;

  Future<void> _load({Duration? at}) async {
    final gen = ++_generation;
    final backend = _backend;
    _reportTimer?.cancel();
    _failTimer?.cancel();
    final hadError = _error != null;
    setState(() {
      _loading = true;
      _error = null;
      _defaultsApplied = false;
      _duration = Duration.zero;
    });
    // The error screen's buttons are going: give the remote back to the
    // player instead of leaving it on nothing.
    if (hadError) _rootFocus.requestFocus();
    try {
      if (backend == null) throw StateError('That server was removed');
      if (!_detailLoaded) {
        try {
          // Fresh copy: current resume point, every stream and chapter.
          _item = await backend.item(_item.id, kind: _item.kind);
        } catch (_) {}
        _detailLoaded = true;
        unawaited(_loadExtras(backend, _item));
      }
      final prev = _source;
      if (prev != null) {
        _source = null;
        try {
          await backend.reportProgress(
              _item, prev, at ?? _position.value, PlayState.stopped);
        } catch (_) {}
        if (!mounted || gen != _generation) return;
      }
      final settings = ref.read(settingsProvider);
      final v = _version;
      // A limit, SDR conversion or a forced transcode means the server may pick
      // the tracks; apply the language preferences up front so nothing unwanted
      // gets burned in. (A file that fits still direct plays; then the player
      // applies them instead.)
      final transcoding = _maxBitrate != null ||
          _forceTranscode ||
          (!settings.allowHdr && (v?.beyondHd ?? false));
      final audioId = _audioId ??
          (transcoding && settings.audioLanguage != null
              ? v?.audio
                  .where((s) =>
                      languageMatches(settings.audioLanguage!, s.language))
                  .map((s) => s.id)
                  .firstOrNull
              : null);
      final subtitleId = _subtitleId ??
          (transcoding
              ? (settings.subtitleLanguage == null
                  ? ''
                  : (v?.subtitles
                          .where((s) => languageMatches(
                              settings.subtitleLanguage!, s.language))
                          .map((s) => s.id)
                          .firstOrNull ??
                      ''))
              : null);
      final source = await backend.playback(
        _item,
        PlaybackRequest(
          versionId: _versionId,
          maxBitrateKbps: _maxBitrate,
          audioStreamId: audioId,
          subtitleStreamId: subtitleId,
          forceTranscode: _forceTranscode,
          sdrOnly: !settings.allowHdr,
        ),
      );
      if (!mounted || gen != _generation) return;

      var start = at;
      if (start == null) {
        start = _firstLoad && widget.args.startOver
            ? Duration.zero
            : _item.viewOffset;
        final total = _item.duration ?? Duration.zero;
        final nearEnd = total > Duration.zero &&
            start.inSeconds > total.inSeconds * 0.97;
        if (nearEnd || start < const Duration(seconds: 5)) {
          start = Duration.zero;
        }
      }
      var resolvedSubtitleId = subtitleId;
      if (resolvedSubtitleId != null &&
          resolvedSubtitleId.isNotEmpty &&
          source.method == PlayMethod.transcode &&
          !source.subtitleStreams.any((s) => s.id == resolvedSubtitleId)) {
        resolvedSubtitleId = '';
        _showFlash('That subtitle is no longer available');
      }
      if (source.version != null &&
          _item.versions.any((ver) => ver.id == source.version!.id)) {
        _item = _item.copyWith(versions: [
          for (final ver in _item.versions)
            ver.id == source.version!.id ? source.version! : ver,
        ]);
      }
      _firstLoad = false;
      _source = source;
      _audioId = audioId;
      _subtitleId = resolvedSubtitleId;
      _position.value = start;
      // Drop any error emitted by the just-stopped stream before opening the
      // replacement one.
      _failTimer?.cancel();
      await _player.open(
        source.url,
        headers: source.headers.isEmpty ? null : source.headers,
        start: start > Duration.zero ? start : null,
      );
      await _player.setRate(_rate);
      if (!mounted || gen != _generation) return;
      _flushStop(); // the old stream is closed now: stop its session
      setState(() => _loading = false);
      _report(PlayState.started);
      _reportTimer = Timer.periodic(const Duration(seconds: 10), (_) {
        if (_playing) _report(PlayState.playing);
      });
      _armHide();
    } catch (e) {
      if (mounted && gen == _generation) {
        _flushStop();
        setState(() {
          _error = e;
          _loading = false;
        });
        _focusError();
      }
    }
  }

  /// The error screen draws inside the player's own focus node, which
  /// already has focus, so its button's autofocus never fires: hand the
  /// remote to "Try again" once it is built (TV: the buttons were dead).
  void _focusError() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _error != null) _retryFocus.requestFocus();
    });
  }

  /// Cycles the error screen's buttons with the remote. The nested focus
  // scopes (the player's root Focus wraps the error overlay) confuse the
  // framework's directional traversal, so step through the buttons
  // explicitly instead of relying on geometric focus search (TV).
  void _moveErrorFocus(bool next) {
    final direct =
        !_forceTranscode && _source?.method != PlayMethod.transcode;
    final nodes = <FocusNode>[_retryFocus, if (direct) _transcodeFocus, _backFocus];
    final index = nodes.indexWhere((node) => node.hasPrimaryFocus);
    final nextIndex = index < 0
        ? 0
        : (index + (next ? 1 : nodes.length - 1)) % nodes.length;
    nodes[nextIndex].requestFocus();
  }

  Future<void> _loadExtras(MediaBackend backend, MediaItem item) async {
    MediaItem? next;
    if (_queueIndex >= 0 && _queueIndex + 1 < _queue.length) {
      next = _queue[_queueIndex + 1];
    } else if (_queue.isEmpty) {
      try {
        next = await backend.nextEpisode(item);
      } catch (_) {}
    }
    var markers = item.markers;
    try {
      if (markers.isEmpty) markers = await backend.markers(item);
    } catch (_) {}
    if (!mounted || _item.id != item.id) return;
    setState(() {
      _next = next;
      _markers = markers;
    });
  }

  void _onPlayerError(String message) {
    if (!mounted) return;
    debugPrint('player: ${CarLog.scrub(message)}');
    // mpv reports recoverable hiccups here too (a missing audio device, one
    // undecodable track). Give the file a few seconds to start before
    // deciding it really failed.
    if (_duration > Duration.zero) return;
    final gen = _generation;
    _failTimer?.cancel();
    // A transcode can take far longer than a direct play to produce its first
    // frame — a weak server spinning one up may stall for the better part of a
    // minute — so don't declare it failed on the 6 s direct-play budget. The
    // buffering spinner keeps showing meanwhile, and if the stream does start
    // after the window, the duration listener clears any dialog that slipped
    // through (so a truly dead transcode still errors eventually, without a
    // slow one ever flashing a false "can't play").
    final transcoding =
        _forceTranscode || _source?.method == PlayMethod.transcode;
    _failTimer = Timer(
        transcoding ? const Duration(seconds: 45) : const Duration(seconds: 6),
        () {
      if (mounted && gen == _generation && _duration == Duration.zero) {
        _onPlaybackFailed(message);
      }
    });
  }

  void _onPlaybackFailed(String message) {
    final source = _source;
    if (source != null &&
        source.method == PlayMethod.directPlay &&
        !_forceTranscode &&
        !_fallbackTried) {
      _fallbackTried = true;
      // Keep the quality limit; a file under it would just direct play
      // (and fail) again, so the transcode has to be forced.
      _forceTranscode = true;
      _showFlash('Direct play failed — transcoding instead');
      _load(at: _position.value);
    } else {
      setState(() => _error = StateError(cleanPlayerError(message)));
      _focusError();
    }
  }

  /// Without transcoding, the player chooses tracks; apply the saved
  /// language preferences once the file's tracks are known.
  void _applyDefaults() {
    final source = _source;
    if (_defaultsApplied || source == null) return;
    final audio = _tracks.audio.where((t) => _real(t.id)).toList();
    final subs = _tracks.subtitle.where((t) => _real(t.id)).toList();
    if (audio.isEmpty && subs.isEmpty) return;
    _defaultsApplied = true;
    final settings = ref.read(settingsProvider);

    if (source.method == PlayMethod.transcode) {
      // A text subtitle the server delivers next to the transcoded video
      // (Jellyfin); Plex burns its choice into the video stream instead.
      if (!source.burnsSubtitles) {
        final chosen = source.subtitleStreams
            .where((s) => s.id == _subtitleId && s.url != null)
            .firstOrNull;
        if (chosen != null) {
          _player.setSubtitleTrack(SubtitleTrack.uri(chosen.url!,
              title: chosen.title, language: chosen.language));
        }
      }
      return;
    }
    final audioLang = settings.audioLanguage;
    if (audioLang != null) {
      final match =
          audio.where((t) => languageMatches(audioLang, t.language)).firstOrNull;
      if (match != null) _player.setAudioTrack(match);
    }
    final subLang = settings.subtitleLanguage;
    if (subLang == null) {
      // "Off" still honours forced tracks (signs, foreign dialogue).
      final forced = subs
          .where((t) => (t.title ?? '').toLowerCase().contains('forced'))
          .firstOrNull;
      _player.setSubtitleTrack(forced ?? SubtitleTrack.no());
    } else {
      final match =
          subs.where((t) => languageMatches(subLang, t.language)).firstOrNull;
      if (match != null) {
        _player.setSubtitleTrack(match);
      } else {
        final sidecar = source.subtitleStreams
            .where((s) =>
                s.isExternal &&
                s.url != null &&
                languageMatches(subLang, s.language))
            .firstOrNull;
        _player.setSubtitleTrack(sidecar == null
            ? SubtitleTrack.no()
            : SubtitleTrack.uri(sidecar.url!,
                title: sidecar.title, language: sidecar.language));
      }
    }
  }

  // -- progress, markers, up next -------------------------------------------

  void _report(PlayState state) {
    final source = _source;
    if (source == null) return;
    _enqueueReport(_item, source, _position.value, state);
  }

  /// Reports go to the server one at a time, in the order they were made:
  /// a "paused" (the stream hitting its end) that overtook the "stopped"
  /// behind it left the finished video paused on the server's stream list.
  Future<void> _reportChain = Future.value();

  /// The video that just ended or was skipped: told to the server as stopped
  /// once its stream has really been replaced ([_flushStop]), not while the
  /// player is still reading it (the server restarts or keeps a session whose
  /// stream is still being fetched).
  ({MediaItem item, PlaybackSource source, Duration at})? _pendingStop;

  void _enqueueReport(
      MediaItem item, PlaybackSource source, Duration at, PlayState state) {
    final backend = _backend;
    if (backend == null) return;
    _reportChain = _reportChain.then((_) async {
      // Progress for a stream that has been replaced would revive its session.
      if (state != PlayState.stopped && !identical(_source, source)) return;
      try {
        await backend.reportProgress(item, source, at, state);
      } catch (_) {}
    });
  }

  void _flushStop() {
    final stop = _pendingStop;
    if (stop == null) return;
    _pendingStop = null;
    _enqueueReport(stop.item, stop.source, stop.at, PlayState.stopped);
  }

  void _tick(Duration p) {
    if (!mounted || _loading) return;
    Marker? intro;
    Marker? credits;
    for (final m in _markers) {
      if (m.type == MarkerType.intro &&
          p >= m.start &&
          p < m.end - const Duration(seconds: 1)) {
        intro = m;
      }
      if (m.type == MarkerType.credits) credits = m;
    }
    if (intro != null &&
        ref.read(settingsProvider).autoSkipIntro &&
        _skippedIntros.add(intro)) {
      _player.seek(intro.end);
      _showFlash('Skipped intro');
      intro = null;
    }
    if (intro != _intro) setState(() => _intro = intro);

    final total = _duration;
    if (_next == null || total == Duration.zero) return;
    final timing = UpNextTiming.of(total, credits?.start);
    final trigger = timing.from;
    if (_upNext) {
      // Seeking back out of the ending withdraws the offer and its countdown.
      if (p < trigger - const Duration(seconds: 1)) {
        _countdownTimer?.cancel();
        _focusOffCard();
        setState(() => _upNext = false);
      } else if (_upNextToEnd && ref.read(settingsProvider).autoPlayNext) {
        final left = timing.secondsLeft(total, p);
        if (left != _countdown) setState(() => _countdown = left);
      }
    } else if (!_upNextDismissed &&
        p >= trigger &&
        total - p > const Duration(seconds: 2)) {
      _startUpNext(toEnd: timing.toEnd, left: timing.secondsLeft(total, p));
    }
  }

  /// [toEnd]: no credits to skip, so the countdown shows the [left] seconds
  /// of the video and its real end ([_onCompleted]) plays the next one.
  void _startUpNext({bool toEnd = false, int left = 0}) {
    final auto = ref.read(settingsProvider).autoPlayNext;
    setState(() {
      _upNext = true;
      _upNextToEnd = toEnd;
      _countdown = !auto ? 0 : toEnd ? left : 12;
    });
    _countdownTimer?.cancel();
    if (!auto) return;
    if (toEnd) {
      // The real end ([_onCompleted]) plays the next one; this only watches
      // for a stream that stops short of its stated length and never reports
      // its end ([UpNextTiming.stalledAtEnd]).
      var lastAt = _position.value;
      var stillSince = DateTime.now();
      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || !_upNext) return t.cancel();
        final p = _position.value;
        final now = DateTime.now();
        if (p != lastAt || !_playing || _loading || _source == null) {
          // Moving, paused by the user, or reopening: not stalled.
          lastAt = p;
          stillSince = now;
          return;
        }
        const toTheEnd = UpNextTiming(from: Duration.zero, toEnd: true);
        if (toTheEnd.stalledAtEnd(_duration, p, now.difference(stillSince))) {
          t.cancel();
          _playNext();
        }
      });
      return;
    }
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || !_upNext) return t.cancel();
      if (!_playing) return; // Paused: hold the countdown.
      if (_countdown <= 1) {
        t.cancel();
        _playNext();
      } else {
        setState(() => _countdown--);
      }
    });
  }

  /// The card is about to go: a focused button would leave the remote on
  /// nothing.
  void _focusOffCard() {
    if (!_focusInCard) return;
    _controls ? _playFocus.requestFocus() : _rootFocus.requestFocus();
  }

  void _dismissUpNext() {
    _countdownTimer?.cancel();
    _focusOffCard();
    setState(() {
      _upNext = false;
      _upNextDismissed = true;
    });
  }

  void _onCompleted() {
    if (!mounted || _loading) return;
    // Reopening a stream (quality or track change) ends the old one, which
    // also reports "completed". Only the real end of the file counts.
    final remaining = _duration - _position.value;
    // Counting down to the end (no credits): that end is the one, even if the
    // file's stated length runs past its real content (a reopen sets
    // _loading, caught above).
    final awaited = _upNext && _upNextToEnd;
    if (!awaited &&
        (_duration == Duration.zero || remaining > const Duration(seconds: 5))) {
      return;
    }
    if (_next != null && ref.read(settingsProvider).autoPlayNext) {
      _playNext();
    } else {
      _close();
    }
  }

  void _playNext() {
    final next = _next;
    if (next == null) return;
    _countdownTimer?.cancel();
    _focusOffCard();
    // Close out the episode that just ended so it is marked watched.
    final source = _source;
    final finished = _item;
    final end = _duration > Duration.zero ? _duration : _position.value;
    _flushStop(); // skipped again before the last one was sent
    if (source != null) {
      _pendingStop = (item: finished, source: source, at: end);
    }
    setState(() {
      if (_queueIndex >= 0 && _queueIndex + 1 < _queue.length) {
        _queueIndex++;
      }
      _item = next;
      _source = null;
      _detailLoaded = false;
      _next = null;
      _markers = const [];
      _intro = null;
      _skippedIntros.clear();
      _upNext = false;
      _upNextDismissed = false;
      _versionId = null;
      _audioId = null;
      _subtitleId = null;
      _fallbackTried = false;
    });
    _position.value = Duration.zero;
    _load(at: Duration.zero);
  }

  // -- transport ------------------------------------------------------------

  void _togglePlay() => _player.playOrPause();

  void _seekTo(Duration to) {
    final max = _duration > Duration.zero ? _duration : to;
    final clamped =
        to < Duration.zero ? Duration.zero : (to > max ? max : to);
    _position.value = clamped;
    _player.seek(clamped);
  }

  void _seekBy(Duration delta) => _seekTo(_position.value + delta);

  /// Skip lengths from Settings, read at the moment of the skip.
  int get _backSeconds => ref.read(settingsProvider).skipBackSeconds;
  int get _forwardSeconds => ref.read(settingsProvider).skipForwardSeconds;
  void _skipBack() => _seekBy(Duration(seconds: -_backSeconds));
  void _skipForward() => _seekBy(Duration(seconds: _forwardSeconds));

  int get _chapterIndex {
    var index = -1;
    for (var i = 0; i < _item.chapters.length; i++) {
      if (_position.value >= _item.chapters[i].start) index = i;
    }
    return index;
  }

  void _chapter(int delta) {
    final chapters = _item.chapters;
    if (chapters.isEmpty) return;
    var target = _chapterIndex + delta;
    // "Previous" first returns to the start of the current chapter.
    if (delta < 0 &&
        _chapterIndex >= 0 &&
        _position.value - chapters[_chapterIndex].start >
            const Duration(seconds: 3)) {
      target = _chapterIndex;
    }
    target = target.clamp(0, chapters.length - 1);
    _seekTo(chapters[target].start);
    _showFlash(chapters[target].title);
  }

  void _setVolume(double v) {
    final next = v.clamp(0.0, 100.0);
    _player.setVolume(next);
    _showFlash('Volume ${next.round()}%');
  }

  // -- overlays -------------------------------------------------------------

  void _armHide() {
    _hideTimer?.cancel();
    if (!_playing || _panelOpen) return;
    _hideTimer = Timer(const Duration(seconds: 4), _hideControls);
  }

  void _showControls({bool focusPlay = false}) {
    if (!mounted) return;
    if (!_controls) setState(() => _controls = true);
    if (focusPlay) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _playFocus.requestFocus());
    }
    _armHide();
  }

  void _hideControls() {
    // The error screen keeps the remote on its buttons.
    if (_error != null) return;
    if (!mounted || !_controls || _panelOpen) return;
    setState(() => _controls = false);
    // A focused Up next button keeps the remote (it stays on screen).
    if (!_focusInCard) _rootFocus.requestFocus();
  }

  /// Shows just the scrubber for a moment (seeking with the controls hidden).
  void _peekBar() {
    _peekTimer?.cancel();
    if (!_peek) setState(() => _peek = true);
    _peekTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _peek = false);
    });
  }

  void _showFlash(String text) {
    _flashTimer?.cancel();
    setState(() => _flash = text);
    _flashTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _flash = null);
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    // Error screen: arrows move between its buttons and OK presses them;
    // the player's skip/play shortcuts used to swallow both (TV).
    if (_error != null) {
      if (key == LogicalKeyboardKey.mediaStop ||
          key == LogicalKeyboardKey.escape) {
        _close();
        return KeyEventResult.handled;
      }
      // Nothing focused yet (e.g. a tap moved it): any key finds the button.
      if (_rootFocus.hasPrimaryFocus) {
        _retryFocus.requestFocus();
        return KeyEventResult.handled;
      }
      // Cycle the error screen's buttons with the remote. The nested focus
      // scopes confuse the framework's directional traversal, so step
      // through the buttons explicitly (TV, 2026-12-08): an unhandled Up
      // landed on the whole-screen _rootFocus, stranding the remote there
      // with no button highlighted.
      if (key == LogicalKeyboardKey.arrowLeft ||
          key == LogicalKeyboardKey.arrowRight ||
          key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.arrowDown) {
        _moveErrorFocus(key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.arrowDown);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final repeat = event is KeyRepeatEvent;

    if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      if (!repeat) _togglePlay();
      _showControls();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlay) {
      _player.play();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPause) {
      _player.pause();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaStop) {
      _close();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaFastForward) {
      _skipForward();
      _peekBar();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaRewind) {
      _skipBack();
      _peekBar();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext && _next != null) {
      if (!repeat) _playNext();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_fullscreen) {
        _toggleFullscreen();
      } else {
        _close();
      }
      return KeyEventResult.handled;
    }
    if (_isDesktop && !repeat) {
      if (key == LogicalKeyboardKey.keyF) {
        _toggleFullscreen();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyM) {
        _setVolume(_volume > 0 ? 0 : 100);
        return KeyEventResult.handled;
      }
    }

    // The Up next card's buttons take the arrows themselves: the seek and
    // show-controls shortcuts below (and the geometric search) left the
    // remote unable to reach either button or step between them (TV,
    // 2026-12-24).
    if (_upNext && _next != null && _moveInUpNextCard(key)) {
      if (_controls) _armHide();
      return KeyEventResult.handled;
    }

    if (_controls) {
      _armHide();
      // Up from the scrubber: the geometric search left the remote on
      // nothing visible (TV, 2026-11-30). Go to the Up next card when it's
      // there, else the play button.
      if (key == LogicalKeyboardKey.arrowUp &&
          FocusManager.instance.primaryFocus?.context
                  ?.findAncestorWidgetOfExactType<SeekBar>() !=
              null) {
        (_upNext && _next != null ? _nextPlayFocus : _playFocus)
            .requestFocus();
        return KeyEventResult.handled;
      }
      // Let focus traversal and the focused button have the key.
      return KeyEventResult.ignored;
    }
    final select = key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA;
    // A focused Up next button (kept when the controls hid) takes OK itself:
    // Dismiss must dismiss.
    if (select && _focusInCard) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowLeft) {
      _skipBack();
      _peekBar();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _skipForward();
      _peekBar();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      if (_isDesktop) {
        _setVolume(_volume + (key == LogicalKeyboardKey.arrowUp ? 5 : -5));
      } else {
        _showControls(focusPlay: true);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA) {
      if (repeat) return KeyEventResult.handled;
      // One press does the obvious thing for what is on screen.
      if (_intro != null) {
        _seekTo(_intro!.end);
      } else if (_upNext) {
        _playNext();
      } else {
        _togglePlay();
        _showControls(focusPlay: true);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Arrow keys for the Up next card. Up from anything below it lands on
  /// "Play now"; Left/Right step between its two buttons; Down goes back to
  /// the controls. Returns whether the key was used.
  bool _moveInUpNextCard(LogicalKeyboardKey key) {
    if (_focusInCard) {
      if (key == LogicalKeyboardKey.arrowLeft) {
        _nextPlayFocus.requestFocus();
      } else if (key == LogicalKeyboardKey.arrowRight) {
        _nextDismissFocus.requestFocus();
      } else if (key == LogicalKeyboardKey.arrowDown) {
        _showControls(focusPlay: true);
      } else if (key != LogicalKeyboardKey.arrowUp) {
        return false;
      }
      return true;
    }
    if (key != LogicalKeyboardKey.arrowUp || _panelOpen) return false;
    final from = FocusManager.instance.primaryFocus;
    final card = _nextPlayFocus.rect;
    // Controls hidden: nothing is focused but the player itself. Controls
    // showing: only a control below the card goes up into it (the top bar's
    // own Up/Down keep working).
    if (_controls &&
        from != null &&
        from != _rootFocus &&
        from.rect.center.dy < card.center.dy) {
      return false;
    }
    _nextPlayFocus.requestFocus();
    return true;
  }

  // -- window modes ---------------------------------------------------------

  void _armPip() {
    final f = _floating;
    if (f == null || !_pipAvailable) return;
    // Leaving the app while playing drops into picture in picture.
    (_playing ? f.enable(const OnLeavePiP()) : f.cancelOnLeavePiP())
        .then<void>((_) {}, onError: (Object _) {});
  }

  Future<void> _enterPip() async {
    try {
      await _floating?.enable(const ImmediatePiP());
    } catch (e) {
      _showFlash('Picture in picture isn\'t available');
    }
  }

  Future<void> _toggleFullscreen() async {
    if (!_isDesktop || _mini) return;
    final next = !_fullscreen;
    await windowManager.setFullScreen(next);
    if (mounted) setState(() => _fullscreen = next);
  }

  /// Desktop stand-in for picture in picture: a small always-on-top window.
  Future<void> _toggleMini() async {
    if (!_isDesktop) return;
    if (!_mini) {
      if (_fullscreen) {
        await windowManager.setFullScreen(false);
        _fullscreen = false;
      }
      _restoreBounds = await windowManager.getBounds();
      await windowManager.setAlwaysOnTop(true);
      await windowManager.setSize(const Size(480, 270));
      await windowManager.setAlignment(Alignment.bottomRight);
    } else {
      await windowManager.setAlwaysOnTop(false);
      final bounds = _restoreBounds;
      if (bounds != null) await windowManager.setBounds(bounds);
    }
    if (mounted) setState(() => _mini = !_mini);
  }

  void _close() {
    if (!mounted) return;
    context.canPop() ? context.pop() : context.go('/home');
  }

  @override
  void dispose() {
    _music?.holdForVideo(false);
    _generation++;
    for (final t in [
      _hideTimer, _peekTimer, _reportTimer, _countdownTimer, _flashTimer,
      _failTimer,
    ]) {
      t?.cancel();
    }
    for (final s in _subs) {
      s.cancel();
    }
    _flushStop();
    // Final position, then refresh everything that shows watch state.
    final source = _source;
    final item = _item;
    final position = _position.value;
    final backend = _backend;
    final container = _container;
    () async {
      try {
        if (source != null && backend != null) {
          await backend.reportProgress(
              item, source, position, PlayState.stopped);
        }
      } catch (_) {}
      try {
        container.invalidate(continueWatchingProvider);
        container.invalidate(nextUpProvider);
        container.invalidate(itemProvider(item.ref));
        container.invalidate(childrenProvider);
      } catch (_) {}
    }();
    if (_isMobile) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(const []);
    }
    _floating?.cancelOnLeavePiP().then<void>((_) {}, onError: (Object _) {});
    if (_isDesktop) {
      if (_mini) {
        windowManager.setAlwaysOnTop(false);
        final bounds = _restoreBounds;
        if (bounds != null) windowManager.setBounds(bounds);
      }
      if (_fullscreen) windowManager.setFullScreen(false);
    }
    _player.dispose();
    _position.dispose();
    _buffer.dispose();
    _rootFocus.dispose();
    _playFocus.dispose();
    _retryFocus.dispose();
    _transcodeFocus.dispose();
    _backFocus.dispose();
    _nextPlayFocus.dispose();
    _nextDismissFocus.dispose();
    super.dispose();
  }

  // -- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final video = _player.buildVideo(_fit);
    final full = PopScope(
      // On a TV, Back first puts the controls away.
      canPop: !(_tv && _controls && _playing),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _hideControls();
      },
      child: Focus(
        focusNode: _rootFocus,
        autofocus: true,
        onKeyEvent: _onKey,
        child: MouseRegion(
          cursor: _controls || !_playing
              ? SystemMouseCursors.basic
              : SystemMouseCursors.none,
          onHover: (_) => _showControls(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              video,
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _controls ? _hideControls() : _showControls(),
                onDoubleTapDown: _isMobile
                    ? (d) {
                        final left = d.localPosition.dx <
                            MediaQuery.sizeOf(context).width / 2;
                        left ? _skipBack() : _skipForward();
                        _showFlash(left
                            ? '−$_backSeconds s'
                            : '+$_forwardSeconds s');
                      }
                    : null,
                onDoubleTap: _isMobile
                    ? () {}
                    : (_isDesktop ? _toggleFullscreen : null),
              ),
              if ((_loading || _buffering) && _error == null)
                const IgnorePointer(child: Loading()),
              if (_flash != null)
                Align(
                  alignment: const Alignment(0, -0.62),
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(_flash!,
                          style:
                              const TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                ),
              if (_error != null)
                _errorView()
              else if (_mini)
                _miniOverlay()
              else ...[
                _overlay(),
                _prompts(),
              ],
            ],
          ),
        ),
      ),
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: _floating != null && _pipAvailable
          ? PiPSwitcher(
              floating: _floating,
              childWhenDisabled: full,
              childWhenEnabled: video,
            )
          : full,
    );
  }

  Widget _errorView() {
    final direct =
        !_forceTranscode && _source?.method != PlayMethod.transcode;
    return ColoredBox(
      color: Colors.black87,
      child: Center(
        child: ConstrainedBox(
          // Wide enough that the action buttons stay on one row on TV, so
          // D-pad left/right can move between them (a 440 cap made them wrap
          // vertically and left the remote stuck on the first button).
          constraints: const BoxConstraints(maxWidth: 700),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline_rounded,
                    size: 44, color: Palette.muted),
                const SizedBox(height: 14),
                Text('Can\'t play this',
                    style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(CarLog.scrub(friendlyError(_error!)),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Palette.muted)),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton(
                      focusNode: _retryFocus,
                      autofocus: true,
                      onPressed: () => _load(at: _position.value),
                      child: const Text('Try again'),
                    ),
                    if (direct)
                      OutlinedButton(
                        focusNode: _transcodeFocus,
                        onPressed: () {
                          _forceTranscode = true;
                          _load(at: _position.value);
                        },
                        child: const Text('Try transcoding'),
                      ),
                    OutlinedButton(
                      focusNode: _backFocus,
                      onPressed: _close, child: const Text('Back')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _miniOverlay() {
    return AnimatedOpacity(
      opacity: _controls ? 1 : 0,
      duration: const Duration(milliseconds: 160),
      child: IgnorePointer(
        ignoring: !_controls,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              PlayerButton(
                icon: _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                tooltip: _playing ? 'Pause' : 'Play',
                filled: true,
                size: 34,
                onPressed: _togglePlay,
              ),
              const SizedBox(width: 12),
              PlayerButton(
                icon: Icons.open_in_full_rounded,
                tooltip: 'Restore window',
                filled: true,
                onPressed: _toggleMini,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Skip intro / up next. Shown whether or not the controls are.
  Widget _prompts() {
    final next = _next;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 180),
      right: 24,
      bottom: _controls ? 132 : 36,
      child: SafeArea(
        child: _upNext && next != null
            ? _UpNextCard(
                next: next,
                countdown: _countdown,
                playFocus: _nextPlayFocus,
                dismissFocus: _nextDismissFocus,
                onPlay: _playNext,
                onDismiss: _dismissUpNext,
              )
            : (_intro != null
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: () => _seekTo(_intro!.end),
                    icon: const Icon(Icons.fast_forward_rounded, size: 20),
                    label: const Text('Skip intro'),
                  )
                : const SizedBox.shrink()),
      ),
    );
  }

  Widget _overlay() {
    // Watched so the buttons relabel if Settings change mid-playback.
    final skip = ref.watch(settingsProvider.select(
        (s) => (back: s.skipBackSeconds, forward: s.skipForwardSeconds)));
    final source = _source;
    final chapters = _item.chapters;
    final bottomBar = Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SeekBar(
            position: _position,
            buffer: _buffer,
            duration: _duration,
            chapters: [for (final c in chapters) c.start],
            onSeek: _seekTo,
            onInteract: _armHide,
            step: Duration(seconds: skip.forward),
            backStep: Duration(seconds: skip.back),
          ),
          if (_controls)
            Row(
              children: [
                ValueListenableBuilder(
                  valueListenable: _position,
                  builder: (context, p, _) => Text(
                    '${formatClock(p)} / ${formatClock(_duration)}',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: Row(
                      children: [
                        if (chapters.isNotEmpty) ...[
                          PlayerButton(
                            icon: Icons.skip_previous_rounded,
                            tooltip: 'Previous chapter',
                            onPressed: () => _chapter(-1),
                          ),
                          PlayerButton(
                            icon: Icons.skip_next_rounded,
                            tooltip: 'Next chapter',
                            onPressed: () => _chapter(1),
                          ),
                          PlayerButton(
                            icon: Icons.format_list_bulleted_rounded,
                            tooltip: 'Chapters',
                            onPressed: _openChapters,
                          ),
                        ],
                        PlayerButton(
                          icon: Icons.subtitles_outlined,
                          tooltip: 'Audio and subtitles',
                          onPressed: _openTracks,
                        ),
                        PlayerButton(
                          icon: Icons.tune_rounded,
                          tooltip: 'Quality and playback',
                          onPressed: _openSettings,
                        ),
                        if (_next != null)
                          PlayerButton(
                            icon: Icons.fast_forward_rounded,
                            tooltip: 'Next episode',
                            onPressed: _playNext,
                          ),
                        if (_isDesktop)
                          PlayerButton(
                            icon: _fullscreen
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                            tooltip:
                                _fullscreen ? 'Exit full screen' : 'Full screen',
                            onPressed: _toggleFullscreen,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        // Scrubber alone while seeking with the controls hidden.
        if (_peek && !_controls)
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              top: false,
              child: ExcludeFocus(child: bottomBar),
            ),
          ),
        AnimatedOpacity(
          opacity: _controls ? 1 : 0,
          duration: const Duration(milliseconds: 180),
          child: IgnorePointer(
            ignoring: !_controls,
            child: ExcludeFocus(
              excluding: !_controls,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Two scrims keep the middle of the picture untouched.
                  const IgnorePointer(
                    child: Column(
                      children: [
                        _Scrim(height: 120, top: true),
                        Spacer(),
                        _Scrim(height: 190, top: false),
                      ],
                    ),
                  ),
                  Align(
                    alignment: Alignment.topCenter,
                    child: SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 8, 14, 0),
                        child: Row(
                          children: [
                            PlayerButton(
                              icon: Icons.arrow_back_rounded,
                              tooltip: 'Back',
                              onPressed: _close,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    _item.cardTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w700),
                                  ),
                                  if (_item.kind == MediaKind.episode)
                                    Text(
                                      _item.cardSubtitle ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          fontSize: 13,
                                          color: Colors.white70),
                                    ),
                                ],
                              ),
                            ),
                            if (source != null) ...[
                              const SizedBox(width: 10),
                              Tag(source.method.label.toUpperCase()),
                            ],
                            if (_pipAvailable)
                              PlayerButton(
                                icon: Icons.picture_in_picture_alt_rounded,
                                tooltip: 'Picture in picture',
                                onPressed: _enterPip,
                              ),
                            if (_isDesktop)
                              PlayerButton(
                                icon: Icons.picture_in_picture_alt_rounded,
                                tooltip: 'Mini player',
                                onPressed: _toggleMini,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        PlayerButton(
                          icon: Icons.replay_rounded,
                          iconWidget: SkipIcon(
                              seconds: skip.back, forward: false, size: 34),
                          tooltip: 'Back ${skip.back} seconds',
                          size: 34,
                          onPressed: _skipBack,
                        ),
                        const SizedBox(width: 28),
                        PlayerButton(
                          focusNode: _playFocus,
                          icon: _playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          tooltip: _playing ? 'Pause' : 'Play',
                          size: 50,
                          filled: true,
                          onPressed: _togglePlay,
                        ),
                        const SizedBox(width: 28),
                        PlayerButton(
                          icon: Icons.replay_rounded,
                          iconWidget: SkipIcon(
                              seconds: skip.forward, forward: true, size: 34),
                          tooltip: 'Forward ${skip.forward} seconds',
                          size: 34,
                          onPressed: _skipForward,
                        ),
                      ],
                    ),
                  ),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: SafeArea(top: false, child: bottomBar),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  // -- panels ---------------------------------------------------------------

  String _trackLabel(String? title, String? language, String id) {
    final parts = [
      if ((language ?? '').isNotEmpty) language!.toUpperCase(),
      if ((title ?? '').isNotEmpty) title!,
    ];
    return parts.isEmpty ? 'Track $id' : parts.join(' · ');
  }

  void _pick(VoidCallback action) {
    Navigator.of(context, rootNavigator: true).pop();
    action();
  }

  Future<void> _openPanel(WidgetBuilder builder) async {
    _hideTimer?.cancel();
    _openPanels++;
    try {
      await showPanel<void>(context, builder: builder);
    } finally {
      _openPanels--;
      // Closing the panel hands focus back to the button that opened it
      // (unless another panel immediately took its place).
      if (!_panelOpen) _showControls();
    }
  }

  void _openTracks() {
    final source = _source;
    if (source == null) return;
    final transcoding = source.method == PlayMethod.transcode;
    final audio = _tracks.audio.where((t) => _real(t.id)).toList();
    final subs = _tracks.subtitle.where((t) => _real(t.id)).toList();
    final sidecars = source.subtitleStreams
        .where((s) => s.isExternal && s.url != null)
        .toList();
    // Start the remote on the subtitle in use; "Off" when there isn't one.
    final subtitleOn = transcoding
        ? source.subtitleStreams.any((s) => s.id == _subtitleId)
        : subs.any((t) => t.id == _track.subtitle.id) ||
            sidecars.any((s) => s.url == _track.subtitle.id);
    final noSubtitles = transcoding
        ? source.subtitleStreams.isEmpty
        : (subs.isEmpty && sidecars.isEmpty);
    _openPanel(
      (_) => OptionPanel(
        title: 'Audio and subtitles',
        children: [
          const OptionHeading('Audio'),
          if (transcoding)
            for (final s in source.audioStreams)
              OptionTile(
                label: s.title,
                selected: s.id == _audioId ||
                    (_audioId == null && (s.selected || s.isDefault)),
                onTap: () => _pick(() {
                  final already = s.id == _audioId ||
                      (_audioId == null && (s.selected || s.isDefault));
                  if (already) return;
                  _audioId = s.id;
                  _load(at: _position.value);
                }),
              )
          else
            for (final t in audio)
              OptionTile(
                label: _trackLabel(t.title, t.language, t.id),
                detail: [
                  ?t.codec?.toUpperCase(),
                  if ((t.audiochannels ?? t.channelscount) != null)
                    '${t.audiochannels ?? t.channelscount} ch',
                ].join(' · '),
                selected: _track.audio.id == t.id ||
                    (_track.audio.id == 'auto' && t == audio.first),
                onTap: () => _pick(() {
                  final already = _track.audio.id == t.id ||
                      (_track.audio.id == 'auto' && t == audio.first);
                  if (!already) _player.setAudioTrack(t);
                }),
              ),
          const OptionHeading('Subtitles'),
          if (transcoding) ...[
            OptionTile(
              label: 'Off',
              autofocus: !subtitleOn,
              selected: (_subtitleId ?? '').isEmpty,
              onTap: () => _pick(() {
                if ((_subtitleId ?? '').isEmpty) return;
                _subtitleId = '';
                _player.setSubtitleTrack(SubtitleTrack.no());
                _load(at: _position.value);
              }),
            ),
            for (final s in source.subtitleStreams)
              OptionTile(
                label: s.title,
                autofocus: s.id == _subtitleId,
                selected: s.id == _subtitleId,
                onTap: () => _pick(() {
                  if (s.id == _subtitleId) return;
                  _subtitleId = s.id;
                  _load(at: _position.value);
                }),
              ),
          ] else ...[
            OptionTile(
              label: 'Off',
              autofocus: !subtitleOn,
              selected: _track.subtitle.id == 'no',
              onTap: () => _pick(() {
                if (_track.subtitle.id != 'no') {
                  _player.setSubtitleTrack(SubtitleTrack.no());
                }
              }),
            ),
            for (final t in subs)
              OptionTile(
                label: _trackLabel(t.title, t.language, t.id),
                detail: t.codec?.toUpperCase(),
                autofocus: _track.subtitle.id == t.id,
                selected: _track.subtitle.id == t.id,
                onTap: () => _pick(() {
                  if (_track.subtitle.id != t.id) _player.setSubtitleTrack(t);
                }),
              ),
            for (final s in sidecars)
              OptionTile(
                label: s.title,
                detail: 'External',
                autofocus: _track.subtitle.id == s.url,
                selected: _track.subtitle.id == s.url,
                onTap: () => _pick(() {
                  if (_track.subtitle.id == s.url) return;
                  _player.setSubtitleTrack(SubtitleTrack.uri(s.url!,
                      title: s.title, language: s.language));
                }),
              ),
          ],
          if (noSubtitles)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 6),
              child: Text(
                'No subtitles on this video',
                style: TextStyle(color: Palette.muted, fontSize: 13),
              ),
            ),
          if (_backend?.canSearchSubtitles(_item) ?? false)
            OptionTile(
              label: 'Search for subtitles…',
              leadingIcon: Icons.search_rounded,
              selected: false,
              onTap: () => _pick(_openSubtitleSearch),
            ),
        ],
      ),
    );
  }

  Future<void> _openSubtitleSearch() async {
    final backend = _backend;
    if (backend == null) return;
    final targetId = _item.id;
    final shouldResume = _playing || _loading;
    final versionId = (_source?.version ?? _version)?.id;
    _hideTimer?.cancel();
    _openPanels++;
    await _player.pause();
    final settings = ref.read(settingsProvider);
    final initialLang =
        settings.subtitleLanguage ?? settings.audioLanguage ?? 'eng';
    MediaStreamInfo? chosen;
    try {
      if (!mounted || _item.id != targetId) return;
      chosen = await showPanel<MediaStreamInfo>(
        context,
        width: 440,
        builder: (_) => SubtitleSearchPanel(
          backend: backend,
          item: _item,
          versionId: versionId,
          initialLanguage: initialLang,
        ),
      );
    } finally {
      _openPanels--;
    }
    if (!mounted || _item.id != targetId) return;
    if (chosen == null) {
      if (shouldResume && _error == null) await _player.play();
      if (!_panelOpen) _showControls();
      return;
    }
    try {
      final refreshed = await backend.item(_item.id, kind: _item.kind);
      if (!mounted || _item.id != targetId) return;
      _item = refreshed;
    } catch (_) {
      // Keep the newly downloaded stream on the active version even if the
      // metadata refresh hiccupped, so transcode reloads still see it.
      final v = _version;
      if (v != null && !v.streams.any((s) => s.id == chosen!.id)) {
        final patched = MediaVersion(
          id: v.id,
          partId: v.partId,
          partKey: v.partKey,
          container: v.container,
          videoCodec: v.videoCodec,
          audioCodec: v.audioCodec,
          width: v.width,
          height: v.height,
          bitrateKbps: v.bitrateKbps,
          audioChannels: v.audioChannels,
          hdr: v.hdr,
          streams: [...v.streams, chosen],
          name: v.name,
        );
        _item = _item.copyWith(versions: [
          for (final ver in _item.versions) ver.id == v.id ? patched : ver,
        ]);
      }
    }
    if (!mounted || _item.id != targetId) return;
    final currentSource = _source;
    if (currentSource != null &&
        currentSource.method != PlayMethod.transcode &&
        chosen.url != null) {
      final updatedSubs = [
        ...currentSource.subtitleStreams,
        if (!currentSource.subtitleStreams.any((s) => s.id == chosen!.id))
          chosen,
      ];
      setState(() {
        _source = PlaybackSource(
          url: currentSource.url,
          headers: currentSource.headers,
          method: currentSource.method,
          sessionId: currentSource.sessionId,
          version: _version ?? currentSource.version,
          mediaSourceId: currentSource.mediaSourceId,
          audioStreams: currentSource.audioStreams,
          subtitleStreams: _version?.subtitles ?? updatedSubs,
          burnsSubtitles: currentSource.burnsSubtitles,
        );
      });
      await _player.setSubtitleTrack(SubtitleTrack.uri(
        chosen.url!,
        title: chosen.title,
        language: chosen.language,
      ));
      if (shouldResume && _error == null) await _player.play();
      _showFlash('Subtitles: ${chosen.title}');
      if (!_panelOpen) _showControls();
    } else {
      _subtitleId = chosen.id;
      _showFlash('Subtitles: ${chosen.title}');
      await _load(at: _position.value);
      if (!shouldResume && mounted && _item.id == targetId) {
        await _player.pause();
      }
      if (!_panelOpen) _showControls();
    }
  }

  void _openSettings() {
    final source = _source;
    final v = source?.version ?? _version;
    final sourceKbps = _version?.bitrateKbps;
    _openPanel(
      (_) => OptionPanel(
        title: 'Quality and playback',
        children: [
          if (source != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                [source.method.label, if (v != null && v.label.isNotEmpty) v.label]
                    .join(' — '),
                style: const TextStyle(color: Palette.muted, fontSize: 13),
              ),
            ),
          const OptionHeading('Quality'),
          for (final q in QualityOption.all)
            // Offering a bitrate above the file's own would only waste CPU.
            if (q.kbps == null || sourceKbps == null || q.kbps! < sourceKbps)
              OptionTile(
                label: q.label,
                detail: q.kbps == null ? 'Direct play' : 'Transcode',
                autofocus: q.kbps == _maxBitrate,
                selected: q.kbps == _maxBitrate,
                onTap: () => _pick(() {
                  if (q.kbps == _maxBitrate) return;
                  _maxBitrate = q.kbps;
                  _forceTranscode = false;
                  _fallbackTried = q.kbps != null;
                  _load(at: _position.value);
                }),
              ),
          const OptionHeading('Speed'),
          for (final r in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
            OptionTile(
              label: r == 1.0 ? 'Normal' : '$r×',
              selected: _rate == r,
              onTap: () => _pick(() {
                _rate = r;
                _player.setRate(r);
              }),
            ),
          const OptionHeading('Picture'),
          for (final (fit, label) in const [
            (BoxFit.contain, 'Fit to screen'),
            (BoxFit.cover, 'Fill screen (crop)'),
            (BoxFit.fill, 'Stretch'),
          ])
            OptionTile(
              label: label,
              selected: _fit == fit,
              onTap: () => _pick(() => setState(() => _fit = fit)),
            ),
        ],
      ),
    );
  }

  void _openChapters() {
    final current = _chapterIndex;
    final chapters = _item.chapters;
    _openPanel(
      (_) => OptionPanel(
        title: 'Chapters',
        children: [
          for (var i = 0; i < chapters.length; i++)
            OptionTile(
              label: chapters[i].title,
              detail: formatClock(chapters[i].start),
              autofocus: i == (current < 0 ? 0 : current),
              selected: i == current,
              onTap: () => _pick(() => _seekTo(chapters[i].start)),
            ),
        ],
      ),
    );
  }
}

class _Scrim extends StatelessWidget {
  const _Scrim({required this.height, required this.top});
  final double height;
  final bool top;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: top ? Alignment.topCenter : Alignment.bottomCenter,
          end: top ? Alignment.bottomCenter : Alignment.topCenter,
          colors: const [Color(0xCC000000), Color(0x00000000)],
        ),
      ),
    );
  }
}

class _UpNextCard extends StatelessWidget {
  const _UpNextCard({
    required this.next,
    required this.countdown,
    required this.onPlay,
    required this.onDismiss,
    required this.playFocus,
    required this.dismissFocus,
  });
  final MediaItem next;
  final int countdown;
  final FocusNode playFocus;
  final FocusNode dismissFocus;
  final VoidCallback onPlay;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 340,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Palette.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Palette.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 112,
                  height: 63,
                  child: Artwork(
                    image: next.thumb ?? next.backdrop ?? next.poster,
                    aspect: 16 / 9,
                    icon: kindIcon(next.kind),
                    seed: next.title,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      countdown > 0 ? 'UP NEXT IN $countdown' : 'UP NEXT',
                      style: const TextStyle(
                        fontSize: 11,
                        letterSpacing: 1.3,
                        fontWeight: FontWeight.w800,
                        color: Palette.accent,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      next.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    if (next.episodeCode != null)
                      Text(next.episodeCode!,
                          style: const TextStyle(
                              fontSize: 12.5, color: Palette.muted)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  focusNode: playFocus,
                  onPressed: onPlay,
                  child: const Text('Play now'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                  focusNode: dismissFocus,
                  onPressed: onDismiss,
                  child: const Text('Dismiss')),
            ],
          ),
        ],
      ),
    );
  }
}
