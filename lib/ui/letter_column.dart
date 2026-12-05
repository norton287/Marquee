import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/letters.dart';
import 'theme.dart';

/// The A–Z column at a library list's right edge: '#', A–Z, the letter
/// you're in highlighted, letters with nothing dimmed.
///
/// Remote: the column is one tall focus target (level with every row of
/// the list, so Right from any row's end reaches it) that hands focus to
/// the [current] letter; Up/Down move over lit letters, OK jumps, Left
/// calls [onLeave]. Touch: tap a letter, or drag along the
/// column (a jump per letter, throttled).
class LetterColumn extends StatefulWidget {
  const LetterColumn({
    super.key,
    required this.current,
    required this.lit,
    required this.onJump,
    this.onLeave,
  });
  final String current;
  final Set<String> lit;
  final ValueChanged<String> onJump;
  final VoidCallback? onLeave;

  @override
  State<LetterColumn> createState() => _LetterColumnState();
}

class _LetterColumnState extends State<LetterColumn> {
  late final _nodes = [
    for (final l in letterKeys) FocusNode(debugLabel: 'letter $l'),
  ];
  final _entry = FocusNode(debugLabel: 'letter column');

  @override
  void initState() {
    super.initState();
    _entry.addListener(() {
      if (_entry.hasPrimaryFocus) {
        _nodes[letterKeys.indexOf(widget.current).clamp(0, letterKeys.length - 1)]
            .requestFocus();
      }
    });
  }

  // Dragging: the last letter jumped to, when, and one waiting out the
  // throttle.
  String? _dragJumped;
  DateTime _dragAt = DateTime(0);
  String? _dragPending;
  static const _throttle = Duration(milliseconds: 60);

  @override
  void dispose() {
    for (final n in _nodes) {
      n.dispose();
    }
    _entry.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(int i, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final step = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      for (var j = i + step; j >= 0 && j < letterKeys.length; j += step) {
        if (widget.lit.contains(letterKeys[j])) {
          _nodes[j].requestFocus();
          break;
        }
      }
      return KeyEventResult.handled; // the ends: stay put
    }
    if (event is KeyRepeatEvent) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA) {
      if (widget.lit.contains(letterKeys[i])) widget.onJump(letterKeys[i]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft && widget.onLeave != null) {
      widget.onLeave!();
      return KeyEventResult.handled;
    }
    // Nothing to the right of the column.
    if (key == LogicalKeyboardKey.arrowRight) return KeyEventResult.handled;
    return KeyEventResult.ignored;
  }

  String _letterAt(double dy) {
    final h = context.size?.height ?? 1;
    return letterKeys[(dy / h * letterKeys.length).floor().clamp(0, letterKeys.length - 1)];
  }

  void _drag(double dy) {
    final l = _letterAt(dy);
    if (!widget.lit.contains(l) || l == _dragJumped) return;
    final now = DateTime.now();
    if (now.difference(_dragAt) < _throttle) {
      _dragPending = l;
      return;
    }
    _dragJump(l, now);
  }

  void _dragJump(String l, DateTime now) {
    _dragJumped = l;
    _dragAt = now;
    _dragPending = null;
    widget.onJump(l);
  }

  void _dragEnd() {
    final l = _dragPending;
    if (l != null && l != _dragJumped) _dragJump(l, DateTime.now());
    _dragJumped = null;
    _dragPending = null;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (d) {
        final l = _letterAt(d.localPosition.dy);
        if (widget.lit.contains(l)) widget.onJump(l);
      },
      onVerticalDragStart: (d) => _drag(d.localPosition.dy),
      onVerticalDragUpdate: (d) => _drag(d.localPosition.dy),
      onVerticalDragEnd: (_) => _dragEnd(),
      onVerticalDragCancel: _dragEnd,
      child: Focus(
        focusNode: _entry,
        child: Column(
        children: [
          for (final (i, l) in letterKeys.indexed)
            Expanded(
              child: Focus(
                focusNode: _nodes[i],
                // Reached through the column (_entry), not one by one.
                skipTraversal: true,
                onKeyEvent: (_, e) => _onKey(i, e),
                child: ListenableBuilder(
                  listenable: _nodes[i],
                  builder: (context, _) => _Letter(
                    letter: l,
                    current: l == widget.current,
                    lit: widget.lit.contains(l),
                    focused: _nodes[i].hasFocus,
                  ),
                ),
              ),
            ),
        ],
      ),
      ),
    );
  }
}

class _Letter extends StatelessWidget {
  const _Letter({
    required this.letter,
    required this.current,
    required this.lit,
    required this.focused,
  });
  final String letter;
  final bool current;
  final bool lit;
  final bool focused;

  @override
  Widget build(BuildContext context) {
    final color = focused
        ? Palette.onAccent
        : current
            ? Palette.accent
            : lit
                ? Palette.text
                : Palette.muted.withValues(alpha: 0.35);
    return Center(
      child: AspectRatio(
        aspectRatio: 1,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: focused ? Palette.accent : null,
            shape: BoxShape.circle,
          ),
          child: Padding(
            padding: const EdgeInsets.all(2),
            child: FittedBox(
              child: Text(
                letter,
                style: TextStyle(
                  color: color,
                  fontWeight: current || focused ? FontWeight.w800 : FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
