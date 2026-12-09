import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/models.dart';

/// Loads [limit] items of a list from [start].
typedef PageLoader = Future<Paged> Function(int start, int limit);

/// A library list that knows its full length: pages load as they're wanted
/// (scrolled into view, or jumped to), in any order, and positions without
/// a page yet read as null.
class LibraryPages extends ChangeNotifier {
  LibraryPages({this.pageSize = 60});
  final int pageSize;

  PageLoader? _load;
  int _generation = 0;
  final _pages = <int, List<MediaItem>>{};
  final _loading = <int, Future<void>>{};
  final _failed = <int>{};

  /// Pages that arrived short although the list goes on past them: their
  /// tail places are grey, and they may load again (see [_fetch]).
  final _incomplete = <int>{};
  int _total = 0;
  bool _started = false;
  Object? _error;
  Object? _pageError;
  bool _disposed = false;

  /// How long the list is (0 until the first page answers).
  int get total => _total;

  /// The first page has answered (with items or an error).
  bool get started => _started;

  /// The first page failed: there's no list to show.
  Object? get error => _error;

  /// The latest later page that failed (the list still shows).
  Object? get pageError => _pageError;

  /// The item at [index], or null while its page isn't loaded.
  MediaItem? at(int index) {
    final page = _pages[index ~/ pageSize];
    final i = index % pageSize;
    return page != null && i < page.length ? page[i] : null;
  }

  /// Starts over with [load] (a new sort, filter or tab): drops everything
  /// and loads the first page. A page of the old list that answers later
  /// is ignored.
  Future<void> reset(PageLoader load) {
    _generation++;
    _load = load;
    _pages.clear();
    _loading.clear();
    _failed.clear();
    _incomplete.clear();
    _total = 0;
    _started = false;
    _error = null;
    _pageError = null;
    _notify();
    return _fetch(0);
  }

  /// Loads [index]'s page unless it's loaded, loading, or failed (until
  /// [retryFailed]).
  void want(int index) {
    if (!_started || index < 0 || index >= _total) return;
    final p = index ~/ pageSize;
    if (_loading.containsKey(p) || _failed.contains(p)) return;
    if (_pages.containsKey(p) && !_incomplete.contains(p)) return;
    _fetch(p);
  }

  /// Completes once [index]'s page has loaded or failed.
  Future<void> ensure(int index) async {
    if (!_started || index < 0 || index >= _total) return;
    final p = index ~/ pageSize;
    if (_pages.containsKey(p) && !_incomplete.contains(p)) return;
    _failed.remove(p);
    await (_loading[p] ?? _fetch(p));
  }

  /// [count] items from [start] (fewer at the end of the list), loading
  /// the pages they're on — the same pages the list shows, so a letter
  /// search reads what a jump then displays.
  Future<List<MediaItem>> read(int start, int count) async {
    final end = (start + count).clamp(0, _total);
    if (start < 0 || start >= end) return const [];
    await Future.wait([
      for (var p = start ~/ pageSize; p <= (end - 1) ~/ pageSize; p++)
        ensure(p * pageSize),
    ]);
    // The list can have shrunk (it ended early); a page that failed must
    // fail the read: leaving its items out would shift every later index.
    final upTo = end.clamp(0, _total);
    final items = <MediaItem>[];
    for (var i = start; i < upTo; i++) {
      final item = at(i);
      if (item == null) throw _pageError ?? StateError('page of $i not loaded');
      items.add(item);
    }
    return items;
  }

  /// Failed pages may load again (after the user scrolls). The list is
  /// told, so grey places already on screen ask again.
  void retryFailed() {
    if (_failed.isEmpty) return;
    _failed.clear();
    _notify();
  }

  /// The contiguous loaded items around [index] and [index]'s place in
  /// them (a queue that plays on from a tapped song).
  (List<MediaItem>, int) runAround(int index) {
    final p = index ~/ pageSize;
    if (!_pages.containsKey(p)) return (const [], 0);
    var first = p, last = p;
    while (_pages.containsKey(first - 1)) {
      first--;
    }
    while (_pages.containsKey(last + 1)) {
      last++;
    }
    return (
      [for (var q = first; q <= last; q++) ..._pages[q]!],
      index - first * pageSize,
    );
  }

  Future<void> _fetch(int p) {
    final load = _load!;
    final gen = _generation;
    final future = () async {
      // Registered in _loading before anything runs (even a loader that
      // throws at once).
      await Future<void>.value();
      try {
        final page = await load(p * pageSize, pageSize);
        if (gen != _generation) return;
        if (!_started) {
          _started = true;
          _total = page.total;
        }
        final short = page.items.length < pageSize;
        // The last page the server's total claims is short by design.
        // A short page before that is either the real end (the total
        // overstated the list) or one read that came back shortchanged
        // (a busy server, a scan in flight): taking it as the end would
        // cut off everything after it over a single glitch. The next
        // page says which: empty, and the list really ends here.
        final lastClaimed = _total > 0 && (p + 1) * pageSize >= _total;
        if (short && !lastClaimed) {
          final next = await load((p + 1) * pageSize, pageSize);
          if (gen != _generation) return;
          if (next.items.isEmpty) {
            _pages[p] = page.items;
            _incomplete.remove(p);
            final end = p * pageSize + page.items.length;
            if (end < _total) _total = end;
          } else {
            // The list goes on, so this page missed items once: ask
            // again before showing anything.
            final retry = await load(p * pageSize, pageSize);
            if (gen != _generation) return;
            if (!_pages.containsKey(p + 1)) {
              _pages[p + 1] = next.items;
              if (next.items.length < pageSize) {
                _incomplete.add(p + 1);
                _failed.add(p + 1);
              }
            }
            if (retry.items.length == pageSize) {
              _pages[p] = retry.items;
              _incomplete.remove(p);
              _failed.remove(p);
            } else {
              // Still short: show what arrived, keep the tail reachable
              // and let a later retry ([retryFailed]) try this page again.
              _pages[p] = retry.items;
              _incomplete.add(p);
              _failed.add(p);
              _pageError = StateError('That part of the library came back incomplete.');
            }
          }
        } else {
          _pages[p] = page.items;
          _incomplete.remove(p);
          if (short) {
            final end = p * pageSize + page.items.length;
            if (end < _total) _total = end;
          }
        }
      } catch (e) {
        if (gen != _generation) return;
        if (!_started) {
          _started = true;
          _error = e;
        } else {
          _failed.add(p);
          _pageError = e;
        }
      } finally {
        if (gen == _generation) _loading.remove(p);
      }
      _notify();
    }();
    _loading[p] = future;
    return future;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
