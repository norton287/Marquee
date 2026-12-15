import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/backend.dart';
import '../../core/models.dart';
import '../theme.dart';
import '../widgets.dart';

/// Scrubber with buffered range, chapter ticks, a time bubble while
/// scrubbing, and left/right key support for remotes.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.buffer,
    required this.duration,
    required this.onSeek,
    this.chapters = const [],
    this.onInteract,
    this.step = const Duration(seconds: 10),
    this.backStep,
  });

  final ValueListenable<Duration> position;
  final ValueListenable<Duration> buffer;
  final Duration duration;
  final List<Duration> chapters;
  final ValueChanged<Duration> onSeek;

  /// Called on any interaction so the controls can stay visible.
  final VoidCallback? onInteract;
  /// Arrow-key step forward; [backStep] (defaults to [step]) going back.
  final Duration step;
  final Duration? backStep;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _scrub; // 0..1 while dragging
  double? _hover;
  bool _focused = false;

  Duration _at(double f) => Duration(
      milliseconds: (widget.duration.inMilliseconds * f.clamp(0.0, 1.0)).round());

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final dir = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => -1,
      LogicalKeyboardKey.arrowRight => 1,
      _ => 0,
    };
    if (dir == 0) return KeyEventResult.ignored;
    widget.onInteract?.call();
    final target = widget.position.value +
        (dir < 0 ? (widget.backStep ?? widget.step) : widget.step) * dir;
    widget.onSeek(target < Duration.zero
        ? Duration.zero
        : (target > widget.duration ? widget.duration : target));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.duration > Duration.zero;
    return Focus(
      onKeyEvent: _onKey,
      onFocusChange: (v) => setState(() => _focused = v),
      child: Semantics(
        slider: true,
        label: 'Seek',
        child: LayoutBuilder(builder: (context, c) {
          final width = c.maxWidth;
          double frac(Offset local) => (local.dx / width).clamp(0.0, 1.0);
          final bubbleAt = _scrub ?? _hover;
          return MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onHover: (e) => setState(() => _hover = frac(e.localPosition)),
            onExit: (_) => setState(() => _hover = null),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: enabled
                  ? (d) {
                      widget.onInteract?.call();
                      widget.onSeek(_at(frac(d.localPosition)));
                    }
                  : null,
              onHorizontalDragStart: enabled
                  ? (d) => setState(() => _scrub = frac(d.localPosition))
                  : null,
              onHorizontalDragUpdate: enabled
                  ? (d) {
                      widget.onInteract?.call();
                      setState(() => _scrub = frac(d.localPosition));
                    }
                  : null,
              onHorizontalDragEnd: enabled
                  ? (_) {
                      final s = _scrub;
                      setState(() => _scrub = null);
                      if (s != null) widget.onSeek(_at(s));
                    }
                  : null,
              onHorizontalDragCancel: () => setState(() => _scrub = null),
              child: SizedBox(
                height: 36,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: ListenableBuilder(
                        listenable:
                            Listenable.merge([widget.position, widget.buffer]),
                        builder: (context, _) {
                          final total = widget.duration.inMilliseconds;
                          double f(Duration d) => total <= 0
                              ? 0
                              : (d.inMilliseconds / total).clamp(0.0, 1.0);
                          return CustomPaint(
                            painter: _SeekPainter(
                              progress: _scrub ?? f(widget.position.value),
                              buffered: f(widget.buffer.value),
                              ticks: [
                                for (final ch in widget.chapters)
                                  if (ch > Duration.zero) f(ch),
                              ],
                              active:
                                  _focused || _scrub != null || _hover != null,
                              focused: _focused,
                            ),
                          );
                        },
                      ),
                    ),
                    if (bubbleAt != null && enabled)
                      Positioned(
                        left: (bubbleAt * width - 34).clamp(0.0, width - 68),
                        bottom: 34,
                        child: Container(
                          width: 68,
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            formatClock(_at(bubbleAt)),
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

class _SeekPainter extends CustomPainter {
  _SeekPainter({
    required this.progress,
    required this.buffered,
    required this.ticks,
    required this.active,
    required this.focused,
  });
  final double progress;
  final double buffered;
  final List<double> ticks;
  final bool active;
  final bool focused;

  @override
  void paint(Canvas canvas, Size size) {
    final h = active ? 6.0 : 4.0;
    final y = size.height / 2;
    RRect bar(double from, double to) => RRect.fromLTRBR(
        size.width * from, y - h / 2, size.width * to, y + h / 2,
        Radius.circular(h / 2));
    canvas.drawRRect(bar(0, 1), Paint()..color = Colors.white24);
    canvas.drawRRect(
        bar(0, buffered.clamp(progress, 1.0)), Paint()..color = Colors.white38);
    canvas.drawRRect(bar(0, progress), Paint()..color = Palette.accent);
    final tick = Paint()..color = Colors.black.withValues(alpha: 0.7);
    for (final t in ticks) {
      canvas.drawRect(
          Rect.fromLTWH(size.width * t - 1, y - h / 2, 2, h), tick);
    }
    final center = Offset(size.width * progress, y);
    if (focused) {
      canvas.drawCircle(center, 12, Paint()..color = Colors.white);
    }
    canvas.drawCircle(
        center, active ? 8 : 6, Paint()..color = Palette.accent);
  }

  @override
  bool shouldRepaint(_SeekPainter old) =>
      old.progress != progress ||
      old.buffered != buffered ||
      old.active != active ||
      old.focused != focused ||
      !listEquals(old.ticks, ticks);
}

/// Round control used over video. Always has a tooltip (and so a label).
class PlayerButton extends StatelessWidget {
  const PlayerButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 26,
    this.filled = false,
    this.focusNode,
    this.autofocus = false,
    this.iconWidget,
  });
  final IconData icon;

  /// Drawn instead of [icon] when set (e.g. a [SkipIcon]).
  final Widget? iconWidget;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  final bool filled;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      focusNode: focusNode,
      autofocus: autofocus,
      tooltip: tooltip,
      onPressed: onPressed,
      iconSize: size,
      padding: EdgeInsets.all(filled ? 14 : 10),
      style: ButtonStyle(
        foregroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.disabled) ? Colors.white30 : Colors.white),
        backgroundColor: WidgetStateProperty.resolveWith((s) {
          if (s.contains(WidgetState.focused)) return Colors.white24;
          return filled ? Colors.black45 : Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.focused)
                ? const BorderSide(color: Colors.white, width: 2.5)
                : null),
      ),
      icon: iconWidget ?? Icon(icon),
    );
  }
}

/// Circular-arrow skip icon showing [seconds]. Uses Material's numbered
/// icons where they exist (5, 10, 30) and draws the number otherwise.
class SkipIcon extends StatelessWidget {
  const SkipIcon({
    super.key,
    required this.seconds,
    required this.forward,
    this.size = 34,
  });
  final int seconds;
  final bool forward;
  final double size;

  @override
  Widget build(BuildContext context) {
    final numbered = switch ((forward, seconds)) {
      (false, 5) => Icons.replay_5_rounded,
      (false, 10) => Icons.replay_10_rounded,
      (false, 30) => Icons.replay_30_rounded,
      (true, 5) => Icons.forward_5_rounded,
      (true, 10) => Icons.forward_10_rounded,
      (true, 30) => Icons.forward_30_rounded,
      _ => null,
    };
    if (numbered != null) return Icon(numbered, size: size);
    final color = IconTheme.of(context).color;
    return SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // replay_rounded is the bare arrow; mirrored it points forward.
          Transform.flip(
            flipX: forward,
            child: Icon(Icons.replay_rounded, size: size),
          ),
          Padding(
            padding: EdgeInsets.only(top: size * 0.12),
            child: Text(
              '$seconds',
              style: TextStyle(
                color: color,
                fontSize: size * 0.3,
                fontWeight: FontWeight.w800,
                height: 1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Titled list used for the audio, subtitle, quality and chapter panels.
class OptionPanel extends StatelessWidget {
  const OptionPanel({super.key, required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // Built eagerly rather than as a lazy ListView: a row that starts below
    // the fold would otherwise not exist yet, so its `autofocus` never fires
    // and a remote is left with nothing focused. These lists are short.
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(title, style: Theme.of(context).textTheme.titleLarge),
          ),
          ...children,
        ],
      ),
    );
  }
}

class OptionHeading extends StatelessWidget {
  const OptionHeading(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        child: Text(
          text.toUpperCase(),
          style: const TextStyle(
            fontSize: 11.5,
            letterSpacing: 1.3,
            fontWeight: FontWeight.w800,
            color: Palette.muted,
          ),
        ),
      );
}

class OptionTile extends StatelessWidget {
  const OptionTile({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.detail,
    this.leadingIcon,
    this.autofocus = false,
  });
  final String label;
  final String? detail;
  final IconData? leadingIcon;
  final bool selected;
  final VoidCallback onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    // Arrow-key moves scroll the list already; this also covers the row
    // that takes focus when the panel opens, which may start off screen.
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused) {
          Scrollable.ensureVisible(context,
              alignment: 0.5, duration: const Duration(milliseconds: 150));
        }
      },
      child: _tile(),
    );
  }

  Widget _tile() {
    return ListTile(
      dense: true,
      autofocus: autofocus,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      focusColor: Palette.surfaceHigh,
      leading: Icon(
        selected ? Icons.check_rounded : leadingIcon,
        color: selected ? Palette.accent : Palette.muted,
        size: 20,
      ),
      title: Text(
        label,
        style: TextStyle(
          fontSize: 14.5,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: Palette.text,
        ),
      ),
      trailing: detail == null
          ? null
          : Text(detail!,
              style: const TextStyle(color: Palette.muted, fontSize: 12.5)),
      onTap: onTap,
    );
  }
}

/// Searches remote subtitle providers (OpenSubtitles, etc.) via the server,
/// downloads a chosen match, or lets the user return cleanly when none exist.
class SubtitleSearchPanel extends StatefulWidget {
  const SubtitleSearchPanel({
    super.key,
    required this.backend,
    required this.item,
    required this.initialLanguage,
    this.versionId,
    this.closeLabel,
  });

  final MediaBackend backend;
  final MediaItem item;
  final String initialLanguage;
  final String? versionId;

  /// The bottom button's label. Null → "Back to <movie/episode>" (the player's
  /// framing); the Manage menu passes "Close".
  final String? closeLabel;

  @override
  State<SubtitleSearchPanel> createState() => _SubtitleSearchPanelState();
}

class _SubtitleSearchPanelState extends State<SubtitleSearchPanel> {
  late String _language;
  List<SubtitleCandidate> _results = const [];
  bool _searching = true;
  Object? _error;
  String? _downloadingId;
  bool _menuOpen = false;
  int _gen = 0;

  final _firstResultFocus = FocusNode(debugLabel: 'subtitle result 0');
  final _retryFocus = FocusNode(debugLabel: 'retry subtitle search');
  final _backFocus = FocusNode(debugLabel: 'back to video');

  String get _noun =>
      widget.item.kind == MediaKind.episode ? 'episode' : 'movie';
  String get _backLabel => widget.closeLabel ?? 'Back to $_noun';

  @override
  void initState() {
    super.initState();
    _language = mediaLanguages
            .where((l) => languageMatches(l.$1, widget.initialLanguage))
            .map((l) => l.$1)
            .firstOrNull ??
        'eng';
    _search();
  }

  @override
  void dispose() {
    _gen++;
    _firstResultFocus.dispose();
    _retryFocus.dispose();
    _backFocus.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final gen = ++_gen;
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final results = await widget.backend.searchSubtitles(
        widget.item,
        language: _language,
        versionId: widget.versionId,
      );
      if (!mounted || gen != _gen) return;
      setState(() {
        _results = results;
        _searching = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || gen != _gen || _menuOpen) return;
        if (_results.isNotEmpty) {
          _firstResultFocus.requestFocus();
        } else {
          _backFocus.requestFocus();
        }
      });
    } catch (e) {
      if (!mounted || gen != _gen) return;
      setState(() {
        _error = e;
        _searching = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && gen == _gen && !_menuOpen) _retryFocus.requestFocus();
      });
    }
  }

  Future<void> _download(SubtitleCandidate c) async {
    if (_downloadingId != null) return;
    final fallbackMessenger = pageMessenger(context);
    setState(() => _downloadingId = c.id);
    try {
      final stream = await widget.backend.downloadSubtitle(
        widget.item,
        c,
        versionId: widget.versionId,
      );
      if (!mounted) return;
      if (stream == null) {
        throw const BackendException(
            'The server didn\'t attach that subtitle.');
      }
      Navigator.of(context).pop(stream);
    } catch (e) {
      if (!mounted) return;
      setState(() => _downloadingId = null);
      final m = (ModalRoute.of(context)?.isActive ?? false)
          ? ScaffoldMessenger.of(context)
          : fallbackMessenger;
      m
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  String _subtitleMeta(SubtitleCandidate c) => [
        if ((c.provider ?? '').isNotEmpty) c.provider!,
        if ((c.codec ?? '').isNotEmpty) c.codec!.toUpperCase(),
        if (c.perfectMatch) 'File match',
        if (c.hearingImpaired) 'SDH',
        if (c.forced) 'Forced',
      ].join(' · ');

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 20, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Search subtitles',
                        style: Theme.of(context).textTheme.titleLarge),
                    Text(
                      widget.item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(color: Palette.muted, fontSize: 13),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SelectMenu(
                onOpenChanged: (open) => _menuOpen = open,
                items: [
                  for (final (code, name) in mediaLanguages)
                    SelectMenuItem(
                      label: name,
                      selected: code == _language,
                      icon: code == _language ? Icons.check_rounded : null,
                      onPressed: () {
                        if (code == _language || _downloadingId != null) return;
                        setState(() => _language = code);
                        _search();
                      },
                    ),
                ],
                builder: (context, focusNode, toggle) => OutlinedButton.icon(
                  focusNode: focusNode,
                  onPressed: () {
                    if (_downloadingId == null) toggle();
                  },
                  icon: const Icon(Icons.language_rounded, size: 18),
                  label: Text(languageLabel(_language)),
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(child: _body()),
      ],
    );
  }

  Widget _body() {
    if (_searching) {
      return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Loading(),
            const SizedBox(height: 14),
            Text(
              'Searching for ${languageLabel(_language)} subtitles…',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Palette.muted),
            ),
            const SizedBox(height: 20),
            OutlinedButton(
              focusNode: _backFocus,
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(),
              child: Text(_backLabel),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_outlined,
                size: 40, color: Palette.muted),
            const SizedBox(height: 12),
            Text(
              friendlyError(_error!),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Palette.muted),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton(
                  focusNode: _retryFocus,
                  autofocus: true,
                  onPressed: _search,
                  child: const Text('Try again'),
                ),
                OutlinedButton(
                  focusNode: _backFocus,
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(_backLabel),
                ),
              ],
            ),
          ],
        ),
      );
    }
    if (_results.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.subtitles_off_outlined,
                size: 40, color: Palette.muted),
            const SizedBox(height: 12),
            Text(
              'No subtitles found for ${languageLabel(_language)}',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'Try another language above or return to the $_noun.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Palette.muted, fontSize: 13),
            ),
            const SizedBox(height: 20),
            FilledButton(
              focusNode: _backFocus,
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(),
              child: Text(_backLabel),
            ),
          ],
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, c) in _results.indexed)
            Builder(
              builder: (rowContext) => Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) {
                  if (focused) {
                    Scrollable.ensureVisible(rowContext,
                        alignment: 0.5,
                        duration: const Duration(milliseconds: 150));
                  }
                },
                child: ListTile(
                  focusNode: i == 0 ? _firstResultFocus : null,
                  autofocus: i == 0,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                  focusColor: Palette.surfaceHigh,
                  title: Text(
                    c.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w500),
                  ),
                  subtitle: Text(
                    _subtitleMeta(c),
                    style:
                        const TextStyle(color: Palette.muted, fontSize: 12.5),
                  ),
                  trailing: _downloadingId == c.id
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2.2),
                        )
                      : const Icon(Icons.download_rounded,
                          size: 20, color: Palette.muted),
                  onTap: () => _download(c),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: OutlinedButton(
              focusNode: _backFocus,
              onPressed: () => Navigator.of(context).pop(),
              child: Text(_backLabel),
            ),
          ),
        ],
      ),
    );
  }
}
