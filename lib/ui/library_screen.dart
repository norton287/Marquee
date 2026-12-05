import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/backend.dart';
import '../core/letters.dart';
import '../core/models.dart';
import '../core/providers.dart';
import '../core/storage.dart';
import 'letter_column.dart';
import 'libraries_screen.dart';
import 'library_pages.dart';
import 'music.dart';
import 'nav.dart';
import 'phone_input.dart';
import 'theme.dart';
import 'widgets.dart';

enum _Tab { recommended, browse, artists, tracks, collections, folders }

bool _isVideo(LibraryKind k) =>
    k == LibraryKind.movies || k == LibraryKind.shows;

/// One library: Recommended rows (movies and TV, the default there), a paged
/// grid with sorting and an unwatched filter, collections and the raw folder
/// tree.
class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key, required this.libraryRef});
  final LibraryRef libraryRef;

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> {
  final _scroll = ScrollController();

  /// The paged tabs' list, full length; pages load as they come into view.
  final _pages = LibraryPages();
  Object? _shownPageError;

  /// Where the list's rows are (from its last layout).
  ListGeometry? _geometry;

  // The A–Z column. [_lit]: letters with items (null until counted: all
  // offered). [_dimmed]: letters a jump found empty (servers whose counts
  // are off). [_starts]: where each letter was found, until the list resets.
  Set<String>? _lit;
  final _dimmed = <String>{};
  final _starts = <String, int>{};
  String _current = '#';

  /// The server's "sorts before" count per letter, fetched with the list:
  /// a jump starts from it instead of asking again.
  Map<String, int>? _counts;

  /// Letters being looked for (pressed again: the same search), and the
  /// newest jump: only it may scroll and move focus.
  final _finding = <String, Future<int>>{};
  int _jumpSeq = 0;

  /// The card or row a jump (or Left from the column) puts the remote's
  /// focus on.
  final _jumpFocus = FocusNode(debugLabel: 'letter jump target');
  int? _jumpIndex;

  /// The list's part of the focus tree (the column sits outside it), and
  /// the last thing focused in it: where Left from the column goes back to.
  final _listArea = FocusNode(
      debugLabel: 'library list', canRequestFocus: false, skipTraversal: true);
  FocusNode? _lastInList;
  /// Where a tab's sort and filters are saved: Tracks keeps its own (song
  /// filters differ from album filters on the server).
  String _savedKeyFor(_Tab t) =>
      AppSettings.libraryKey(widget.libraryRef.serverId, widget.libraryRef.libraryId) +
      (t == _Tab.tracks ? '#tracks' : '');
  String get _savedKey => _savedKeyFor(_tab);

  /// Each library's sort, Unwatched and filters, saved in settings so they
  /// survive a restart. (Without the view: the tab decides that, so a
  /// saved Artists view can't open under the Albums tab.)
  late LibraryQuery _query =
      ref.read(settingsProvider).libraryQueries[_savedKey] ??
          const LibraryQuery();
  final _filterButton = FocusNode(debugLabel: 'filter button');
  /// The tab the user picked; until then, the library kind decides.
  _Tab? _picked;
  Library? _library;

  /// The library itself couldn't be read.
  Object? _libraryError;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _pages.addListener(_pagesChanged);
    _scroll.addListener(_updateCurrent);
    FocusManager.instance.addListener(_focusMoved);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reload());
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusMoved);
    _jumpFocus.dispose();
    _listArea.dispose();
    _pages.dispose();
    _scroll.dispose();
    _filterButton.dispose();
    super.dispose();
  }

  void _pagesChanged() {
    if (!mounted) return;
    setState(() {});
    _updateCurrent();
    // A later page failed: say why once (the places stay grey; scrolling
    // tries again).
    final e = _pages.pageError;
    if (e != null && !identical(e, _shownPageError)) {
      _shownPageError = e;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  _Tab _tabFor(LibraryKind? kind) =>
      _picked ??
      (kind != null && _isVideo(kind) ? _Tab.recommended : _Tab.browse);

  _Tab get _tab => _tabFor(_library?.kind);

  bool get _paged =>
      _tab == _Tab.browse || _tab == _Tab.artists || _tab == _Tab.tracks;

  Future<void> _reload() async {
    final gen = ++_generation;
    setState(() {
      _libraryError = null;
      _lit = null;
      _dimmed.clear();
      _starts.clear();
      _finding.clear();
      _counts = null;
      _current = '#';
      _jumpIndex = null;
    });
    try {
      final Library lib = _library ??
          await ref.read(libraryProvider(widget.libraryRef).future);
      if (!mounted || gen != _generation) return;
      _library = lib;
      // The other tabs come from providers; only the paged ones load here.
      if (!_paged) {
        setState(() {});
        return;
      }
      final backend = ref.read(backendsProvider)[lib.serverId]!;
      final query = _query;
      await _pages.reset((start, limit) =>
          backend.libraryItems(lib, start: start, limit: limit, query: query));
      if (!mounted || gen != _generation || !_lettersShown) return;
      // Which letters have anything (counted once per list). If that fails
      // the list still shows, with every letter offered.
      try {
        final counts = await backend.letterCounts(lib, query: query);
        if (!mounted || gen != _generation) return;
        _counts = counts;
        final lit = await backend.lettersPresent(lib,
            query: query, total: _pages.total, counts: counts);
        if (mounted && gen == _generation) setState(() => _lit = lit);
      } catch (_) {}
    } catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() => _libraryError = e);
    }
  }

  /// The A–Z column is for Title order, A to Z, with enough to jump over.
  bool get _lettersShown =>
      _paged &&
      _query.sort == SortField.title &&
      !_query.descending &&
      _pages.started &&
      _pages.error == null &&
      _pages.total >= 60;

  Set<String> get _litLetters =>
      (_lit ?? letterKeys.toSet()).difference(_dimmed);

  /// The letter of the row at the top, by its last item (a jump's row can
  /// start with the letter before): from the item, or (not loaded yet)
  /// from where the letters were found to start.
  void _updateCurrent() {
    final g = _geometry;
    if (!mounted || g == null || !_scroll.hasClients || _pages.total == 0) return;
    final top = (g.indexAt(_scroll.offset + 1) + g.columns - 1)
        .clamp(0, _pages.total - 1);
    // A page ahead, so holding Down on the remote doesn't reach grey
    // places (they can't take focus).
    _pages.want(top + _pages.pageSize);
    final item = _pages.at(top);
    String? letter;
    if (item != null) {
      letter = letterOf(item);
    } else {
      var best = -1;
      for (final e in _starts.entries) {
        if (e.value <= top && e.value > best) {
          best = e.value;
          letter = e.key;
        }
      }
    }
    if (letter != null && letter != _current) setState(() => _current = letter!);
  }

  void _layout(ListGeometry g) {
    if (g == _geometry) return;
    _geometry = g;
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateCurrent());
  }

  void _focusMoved() {
    final node = FocusManager.instance.primaryFocus;
    if (node == null || node == _listArea) return;
    for (FocusNode? n = node.parent; n != null; n = n.parent) {
      if (n == _listArea) {
        _lastInList = node;
        return;
      }
    }
  }

  /// Shows [letter]'s first item at the top; on TV the remote's focus goes
  /// to it. A letter found empty is dimmed (the jump lands on the next).
  Future<void> _jump(String letter) async {
    final lib = _library;
    if (lib == null || _pages.total == 0) return;
    final gen = _generation;
    final seq = ++_jumpSeq;
    final backend = ref.read(backendsProvider)[lib.serverId]!;
    final messenger = ScaffoldMessenger.of(context);
    final tv = AppLayout.of(context).tv;
    final query = _query, total = _pages.total;
    try {
      final start = _starts[letter] ??
          await (_finding[letter] ??=
              _findStart(backend, lib, letter, query, total).whenComplete(() {
            if (gen == _generation) _finding.remove(letter);
          }));
      if (!mounted || gen != _generation) return;
      _starts[letter] = start;
      final at = start.clamp(0, _pages.total - 1);
      await _pages.ensure(at);
      if (!mounted || gen != _generation) return;
      final item = _pages.at(at);
      if (item == null) return; // the page failed (its snackbar says why)
      if (letter != '#' && letterOf(item) != letter) {
        setState(() => _dimmed.add(letter));
      }
      // Only the newest jump moves anything, and only while this page is
      // the one on screen and (remote) the column still has the focus.
      final inColumn = FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<LetterColumn>() !=
          null;
      if (seq != _jumpSeq ||
          ModalRoute.of(context)?.isCurrent == false ||
          (tv && !inColumn)) {
        return;
      }
      final g = _geometry;
      if (g != null && _scroll.hasClients) {
        _scroll.jumpTo(g.offsetOf(at).clamp(0.0, _scroll.position.maxScrollExtent));
      }
      setState(() {
        _current = letterOf(item);
        _jumpIndex = at;
      });
      if (tv) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _jumpFocus.context != null) _jumpFocus.requestFocus();
        });
      }
    } catch (e) {
      if (!mounted || gen != _generation) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  /// Where [letter] starts: from the count fetched with the list (else the
  /// server's), confirmed by reading through the list's own pages — the
  /// page it lands on is the one that's shown, so a jump is usually one
  /// request (the owner found ~3 s on Tracks with four in a row).
  Future<int> _findStart(MediaBackend backend, Library lib, String letter,
      LibraryQuery query, int total) async {
    final estimate = letter == '#'
        ? 0
        : (_counts?[letter] ??
            await backend.countBefore(lib, letter, query: query));
    return findLetterStart(letter,
        total: total, estimate: estimate, read: _pages.read);
  }

  /// Left from the column: back to where the remote was in the list, or
  /// the top row's first item if that's gone.
  void _leaveColumn() {
    final last = _lastInList;
    if (last != null && (last.context?.mounted ?? false)) {
      last.requestFocus();
      return;
    }
    final g = _geometry;
    if (g == null || !_scroll.hasClients) return;
    setState(() => _jumpIndex =
        g.indexAt(_scroll.offset + 1).clamp(0, _pages.total - 1));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _jumpFocus.context != null) _jumpFocus.requestFocus();
    });
  }

  FocusNode? _focusNodeFor(int index) => index == _jumpIndex ? _jumpFocus : null;

  /// [index]'s item, asking for its page when it isn't loaded (after this
  /// frame: the list is building).
  MediaItem? _itemAt(int index) {
    final item = _pages.at(index);
    if (item == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pages.want(index);
      });
    }
    return item;
  }

  void _setQuery(LibraryQuery q) {
    if (q == _query) return;
    _query = q;
    final saved = q.copyWith(view: LibraryView.items);
    final key = _savedKey;
    ref.read(settingsProvider.notifier).change((s) => s.copyWith(
          libraryQueries: {...s.libraryQueries, key: saved}
            // The plain default needn't be kept.
            ..removeWhere((k, v) => k == key && v == const LibraryQuery()),
        ));
    _reload();
  }

  /// After a chip goes (OK on it with the remote), land on Filter rather
  /// than lose focus or jump to the first card.
  void _focusFilterButton() => WidgetsBinding.instance
      .addPostFrameCallback((_) => _filterButton.requestFocus());

  void _removeFilter(String category, FilterValue value) {
    final filters = {
      for (final e in _query.filters.entries)
        e.key: e.key == category
            ? [for (final v in e.value) if (v != value) v]
            : e.value,
    }..removeWhere((_, v) => v.isEmpty);
    setState(() {});
    _setQuery(_query.copyWith(filters: filters));
    _focusFilterButton();
  }

  Future<void> _openFilters(Library library, List<FilterCategory> cats) =>
      showPanel<void>(
        context,
        width: 440,
        builder: (_) => _FilterPanel(
          library: library,
          categories: cats,
          query: _query,
          onChanged: (q) {
            if (mounted) setState(() {});
            _setQuery(q);
          },
        ),
      );

  void _setTab(_Tab t) {
    if (t == _tab) return;
    final leavingTracks = _tab == _Tab.tracks;
    _picked = t;
    // Tracks and Albums each have their own saved sort and filters.
    if (t == _Tab.tracks || leavingTracks) {
      _query = ref.read(settingsProvider).libraryQueries[_savedKeyFor(t)] ??
          const LibraryQuery();
    }
    _query = _query.copyWith(
        view: switch (t) {
          _Tab.artists => LibraryView.artists,
          _Tab.tracks => LibraryView.tracks,
          _ => LibraryView.items,
        });
    _reload();
  }

  /// Plays up to 200 random songs of the library, or (filtered) up to 500
  /// of the songs shown, shuffled.
  Future<void> _shuffleSongs(Library lib) async {
    // Stays enabled (a disabled chip drops the remote's focus): repeat
    // presses are ignored while the songs are fetched.
    if (_shuffling) return;
    setState(() => _shuffling = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final music = ref.read(musicProvider.notifier);
      final backend = ref.read(backendsProvider)[lib.serverId]!;
      if (_query.filterCount > 0) {
        final page = await backend.libraryItems(lib, limit: 500, query: _query);
        if (page.items.isNotEmpty) {
          await music.playQueue([...page.items]..shuffle(), 0);
        }
        return;
      }
      final songs = await backend.randomTracks(lib);
      if (songs.isNotEmpty) await music.playQueue(songs, 0);
    } catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(friendlyError(e))));
    } finally {
      if (mounted) setState(() => _shuffling = false);
    }
  }

  bool _shuffling = false;

  @override
  Widget build(BuildContext context) {
    // Something was deleted: the hand-paged grid starts over.
    ref.listen(contentRevisionProvider, (_, _) => _reload());
    final l = AppLayout.of(context);
    final lib = _library ??
        ref.watch(libraryProvider(widget.libraryRef)).value;
    final kind = lib?.kind ?? LibraryKind.other;
    final tab = _tabFor(lib?.kind);
    final tabs = <(_Tab, String)>[
      if (_isVideo(kind)) (_Tab.recommended, 'Recommended'),
      (_Tab.browse, kind == LibraryKind.music ? 'Albums' : 'All'),
      if (kind == LibraryKind.music) (_Tab.artists, 'Artists'),
      if (kind == LibraryKind.music) (_Tab.tracks, 'Tracks'),
      if (kind != LibraryKind.other) (_Tab.collections, 'Collections'),
      if (kind != LibraryKind.other) (_Tab.folders, 'Folders'),
    ];
    final paged = tab == _Tab.browse || tab == _Tab.artists || tab == _Tab.tracks;
    // The tabs that can be filtered, and which filters they use.
    final filterable = _query.view == LibraryView.items || _query.view == LibraryView.tracks;
    final filterKey = (widget.libraryRef,
        _query.view == LibraryView.tracks ? LibraryView.tracks : LibraryView.items);

    return Scaffold(
      appBar: AppBar(
        leading: const Padding(
            padding: EdgeInsets.only(left: 8), child: BackOrHome()),
        title: Text(lib?.title ?? ''),
        actions: [
          if (paged && _pages.total > 0)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Text('${_pages.total}',
                    style: const TextStyle(color: Palette.muted)),
              ),
            ),
        ],
      ),
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: Focus(
      focusNode: _listArea,
      // Pages that failed get another go once the list is scrolled.
      child: NotificationListener<ScrollEndNotification>(
        onNotification: (_) {
          _pages.retryFailed();
          return false;
        },
        child: CustomScrollView(
        controller: _scroll,
        slivers: [
          SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.fromLTRB(l.gutter, 4, l.gutter, 4),
              child: Row(
                children: [
                  for (final (t, label) in tabs) ...[
                    ChoiceChip(
                      label: Text(label),
                      selected: t == tab,
                      onSelected: (_) => _setTab(t),
                    ),
                    const SizedBox(width: 8),
                  ],
                  if (paged) ...[
                    const SizedBox(width: 8),
                    _SortButton(
                        query: _query, onChanged: _setQuery, songs: tab == _Tab.tracks),
                    if (tab == _Tab.tracks && lib != null) ...[
                      const SizedBox(width: 8),
                      ActionChip(
                        avatar: _shuffling
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.shuffle_rounded, size: 18),
                        label: const Text('Shuffle'),
                        onPressed: () => _shuffleSongs(lib),
                      ),
                    ],
                    if (kind == LibraryKind.movies ||
                        kind == LibraryKind.shows) ...[
                      const SizedBox(width: 8),
                      FilterChip(
                        label: const Text('Unwatched'),
                        selected: _query.unwatchedOnly,
                        onSelected: (v) =>
                            _setQuery(_query.copyWith(unwatchedOnly: v)),
                      ),
                    ],
                    if (lib != null &&
                        filterable &&
                        (ref.watch(filterCategoriesProvider(filterKey))
                                    .value ??
                                const [])
                            .isNotEmpty) ...[
                      const SizedBox(width: 8),
                      ActionChip(
                        focusNode: _filterButton,
                        avatar: const Icon(Icons.filter_list_rounded, size: 18),
                        label: Text(_query.filterCount == 0
                            ? 'Filter'
                            : 'Filter (${_query.filterCount})'),
                        onPressed: () => _openFilters(
                            lib,
                            ref
                                .read(filterCategoriesProvider(filterKey))
                                .value!),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          // What's filtered, each removable (OK on a chip removes it).
          if (paged && filterable && _query.filterCount > 0)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(l.gutter, 2, l.gutter, 6),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    for (final e in _query.filters.entries)
                      for (final v in e.value)
                        InputChip(
                          label: Text(v.title),
                          tooltip: 'Remove ${v.title}',
                          onPressed: () => _removeFilter(e.key, v),
                          onDeleted: () => _removeFilter(e.key, v),
                        ),
                    TextButton(
                      onPressed: () {
                        _setQuery(_query.copyWith(filters: const {}));
                        _focusFilterButton();
                      },
                      child: const Text('Clear all'),
                    ),
                  ],
                ),
              ),
            ),
          if (tab == _Tab.recommended)
            _RecommendedRows(
              value: ref.watch(libraryRecommendedProvider(widget.libraryRef)),
              onRetry: () => ref
                  .invalidate(libraryRecommendedProvider(widget.libraryRef)),
            )
          else if (tab == _Tab.collections)
            _ProviderGrid(
              value: ref.watch(libraryCollectionsProvider(widget.libraryRef)),
              empty: 'No collections in this library',
            )
          else if (tab == _Tab.folders)
            _ProviderGrid(
              value: ref.watch(libraryFoldersProvider(widget.libraryRef)),
              empty: 'This library has no folders to browse',
            )
          else if ((_libraryError ?? _pages.error) case final e?)
            SliverFillRemaining(
              hasScrollBody: false,
              child: MessageView.error(e, onRetry: _reload),
            )
          else if (_library == null || !_pages.started)
            const SliverToBoxAdapter(
              child: Padding(padding: EdgeInsets.all(24), child: Loading()),
            )
          else if (_pages.total == 0)
            SliverFillRemaining(
              hasScrollBody: false,
              child: _query.filterCount > 0 && filterable
                  ? MessageView(
                      icon: Icons.filter_list_off_rounded,
                      title: 'Nothing matches these filters',
                      body: 'Remove a filter, or clear them all.',
                      action: 'Clear all',
                      onAction: () =>
                          _setQuery(_query.copyWith(filters: const {})),
                    )
                  : MessageView(
                      icon: Icons.inbox_outlined,
                      title: _query.unwatchedOnly
                          ? 'All caught up'
                          : 'Nothing here yet',
                      body: _query.unwatchedOnly
                          ? 'Everything in this library has been watched.'
                          : null,
                    ),
            )
          else if (tab == _Tab.tracks)
            _SongList(
              count: _pages.total,
              itemAt: _itemAt,
              autofocusFirst: l.tv,
              focusNodeFor: _focusNodeFor,
              onLayout: _layout,
              // The queue plays on through the loaded songs around it.
              onPlay: (i) {
                final (run, at) = _pages.runAround(i);
                if (run.isNotEmpty) playItem(context, run[at], queue: run);
              },
            )
          else
            MediaSliverGrid(
              count: _pages.total,
              itemAt: _itemAt,
              shape: kind == LibraryKind.music ? CardShape.square : CardShape.poster,
              autofocusFirst: l.tv,
              focusNodeFor: _focusNodeFor,
              onLayout: _layout,
            ),
        ],
        ),
      ),
          )),
          if (_lettersShown)
            Padding(
              padding: EdgeInsets.fromLTRB(0, 8, l.tv ? 16 : 4, 8),
              child: SizedBox(
                width: l.tv ? 40 : 26,
                child: LetterColumn(
                  current: _current,
                  lit: _litLetters,
                  onJump: _jump,
                  onLeave: _leaveColumn,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The Recommended tab: the server's rows for this library.
class _RecommendedRows extends StatelessWidget {
  const _RecommendedRows({required this.value, required this.onRetry});
  final AsyncValue<List<Shelf>> value;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final tv = AppLayout.of(context).tv;
    return value.when(
      loading: () => SliverList.list(children: const [
        ShelfSkeleton(title: '', shape: CardShape.landscape),
        ShelfSkeleton(title: '', shape: CardShape.poster),
      ]),
      error: (e, _) => SliverFillRemaining(
          hasScrollBody: false,
          child: MessageView.error(e, onRetry: onRetry)),
      data: (shelves) => shelves.isEmpty
          ? const SliverFillRemaining(
              hasScrollBody: false,
              child: MessageView(
                icon: Icons.auto_awesome_outlined,
                title: 'Nothing to recommend yet',
                body: 'Watch something from this library and suggestions '
                    'will show up here.',
              ),
            )
          : SliverList.list(children: [
              for (var i = 0; i < shelves.length; i++)
                MediaShelf(
                  title: shelves[i].title,
                  items: shelves[i].items,
                  shape: shelves[i].landscape ? CardShape.landscape : null,
                  // Wide rows are continue watching / next up: play them.
                  playOnTap: shelves[i].landscape,
                  autofocusFirst: tv && i == 0,
                ),
              const SizedBox(height: 24),
            ]),
    );
  }
}

class _ProviderGrid extends StatelessWidget {
  const _ProviderGrid({required this.value, required this.empty});
  final AsyncValue<List<MediaItem>> value;
  final String empty;

  @override
  Widget build(BuildContext context) {
    return value.when(
      loading: () => const SliverFillRemaining(
          hasScrollBody: false, child: Loading()),
      error: (e, _) => SliverFillRemaining(
          hasScrollBody: false, child: MessageView.error(e)),
      data: (items) => items.isEmpty
          ? SliverFillRemaining(
              hasScrollBody: false,
              child: MessageView(icon: Icons.inbox_outlined, title: empty),
            )
          : MediaSliverGrid(items: items),
    );
  }
}

class _SortButton extends StatelessWidget {
  const _SortButton({required this.query, required this.onChanged, this.songs = false});
  final LibraryQuery query;
  final ValueChanged<LibraryQuery> onChanged;

  /// The Tracks tab: Most played is offered (songs only).
  final bool songs;

  @override
  Widget build(BuildContext context) {
    return SelectMenu(
      items: [
        for (final f in SortField.values)
          // Most played is for songs; Rating means nothing for them.
          if (songs ? f != SortField.rating : f != SortField.plays)
          SelectMenuItem(
            label: f.label,
            selected: query.sort == f,
            icon: query.sort == f
                ? (query.descending
                    ? Icons.arrow_downward_rounded
                    : Icons.arrow_upward_rounded)
                : null,
            // Picking the current field flips direction; a new field starts
            // with the direction that makes sense for it.
            onPressed: () => onChanged(query.copyWith(
              sort: f,
              descending:
                  query.sort == f ? !query.descending : f != SortField.title,
            )),
          ),
      ],
      builder: (context, focusNode, toggle) => ActionChip(
        focusNode: focusNode,
        avatar: const Icon(Icons.sort_rounded, size: 18),
        label: Text(query.sort.label),
        onPressed: toggle,
      ),
    );
  }
}

/// Filter panel: categories, then one category's values. Ticking a value
/// applies at once (the grid behind updates); Back returns to the
/// categories, then closes.
class _FilterPanel extends ConsumerStatefulWidget {
  const _FilterPanel({
    required this.library,
    required this.categories,
    required this.query,
    required this.onChanged,
  });
  final Library library;
  final List<FilterCategory> categories;
  final LibraryQuery query;
  final ValueChanged<LibraryQuery> onChanged;

  @override
  ConsumerState<_FilterPanel> createState() => _FilterPanelState();
}

class _FilterPanelState extends ConsumerState<_FilterPanel> {
  late LibraryQuery _query = widget.query;
  FilterCategory? _open;
  bool _showMore = false;

  /// The values as shown, chosen ones first — ordered once per load so a
  /// tick never moves the row the remote is on.
  List<FilterValue>? _values;

  /// A category's full list, kept so search filters it in the app (Plex
  /// sends every actor at once). Null when the server must search (Jellyfin
  /// people: nothing until a name is typed).
  List<FilterValue>? _all;
  Object? _error;
  final _search = TextEditingController();
  int _loadGeneration = 0;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<FilterValue> _chosen(FilterCategory c) =>
      _query.filters[c.id] ?? const [];

  Future<void> _openCategory(FilterCategory c) async {
    _search.clear();
    setState(() {
      _open = c;
      _values = null;
      _all = null;
      _error = null;
    });
    await _load();
  }

  List<FilterValue> _chosenFirst(FilterCategory c, List<FilterValue> values) {
    final chosen = _chosen(c);
    return [
      ...chosen.where(values.contains),
      ...values.where((v) => !chosen.contains(v)),
    ];
  }

  Future<void> _load() async {
    final c = _open;
    if (c == null) return;
    final q = _search.text.trim().toLowerCase();
    final all = _all;
    if (all != null) {
      // Search what's already here.
      setState(() => _values = _chosenFirst(
          c,
          q.isEmpty
              ? all
              : all.where((v) => v.title.toLowerCase().contains(q)).toList()));
      return;
    }
    final generation = ++_loadGeneration;
    final backend = ref.read(backendsProvider)[widget.library.serverId];
    try {
      final values = await backend!.filterValues(widget.library, c,
          search: c.searchable && q.isNotEmpty ? _search.text : null);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        // A full list (anything before a search) is kept for searching.
        if (q.isEmpty && values.isNotEmpty) _all = values;
        _values = _chosenFirst(c, values);
      });
    } catch (e) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = e);
      }
    }
  }

  void _toggle(FilterCategory c, FilterValue v) {
    final current = _chosen(c);
    final next = current.contains(v)
        ? [for (final x in current) if (x != v) x]
        : [...current, v];
    final filters = {..._query.filters, c.id: next}
      ..removeWhere((_, values) => values.isEmpty);
    setState(() => _query = _query.copyWith(filters: filters));
    widget.onChanged(_query);
  }

  @override
  Widget build(BuildContext context) {
    final open = _open;
    return PopScope(
      // Back from a category's values returns to the list of categories.
      canPop: open == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && open != null) setState(() => _open = null);
      },
      child: open == null ? _categories() : _valuesOf(open),
    );
  }

  Widget _categories() {
    final everyday = widget.categories.where((c) => !c.more).toList();
    final more = widget.categories.where((c) => c.more).toList();
    Widget row(FilterCategory c, {required bool first}) {
      final chosen = _chosen(c);
      return ListTile(
        autofocus: first,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        focusColor: Palette.surfaceHigh,
        title: Text(c.title),
        subtitle: chosen.isEmpty
            ? null
            : Text(chosen.map((v) => v.title).join(', '),
                maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => _openCategory(c),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text('Filter',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Text(
                'Choices in one category show either; categories narrow '
                'each other.',
                style: TextStyle(color: Palette.muted)),
          ),
          // Eager rows: a lazy list never builds off-screen autofocus.
          for (final (i, c) in everyday.indexed) row(c, first: i == 0),
          if (more.isNotEmpty && !_showMore)
            ListTile(
              autofocus: everyday.isEmpty,
              leading: const Icon(Icons.expand_more_rounded),
              title: const Text('More filters'),
              onTap: () => setState(() => _showMore = true),
            ),
          if (_showMore)
            for (final (i, c) in more.indexed)
              row(c, first: everyday.isEmpty && i == 0),
          if (_query.filterCount > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    setState(() =>
                        _query = _query.copyWith(filters: const {}));
                    widget.onChanged(_query);
                  },
                  icon: const Icon(Icons.filter_list_off_rounded),
                  label: const Text('Clear all filters'),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _valuesOf(FilterCategory c) {
    // Chosen ones first (ordered when loaded, not on every tick).
    final ordered = _values;
    final chosen = _chosen(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 16, 4),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => setState(() => _open = null),
              ),
              Expanded(
                child: Text(c.title,
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w700)),
              ),
              if (chosen.isNotEmpty)
                Text('${chosen.length} chosen',
                    style: const TextStyle(color: Palette.muted)),
            ],
          ),
        ),
        if (c.searchable)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: RemoteTextField(
              child: TextField(
                controller: _search,
                // Nothing else in the panel is focused when it opens.
                autofocus: true,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search ${c.title.toLowerCase()}',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: phoneTypeButton(context, _search,
                      label: c.title, onText: (_) => _load()),
                ),
                onChanged: (_) => _load(),
              ),
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(friendlyError(_error!),
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          )
        else if (ordered == null)
          const Padding(padding: EdgeInsets.all(32), child: Loading())
        else if (ordered.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
                c.searchable && _search.text.trim().isEmpty
                    ? 'Type a name to search.'
                    : 'Nothing to choose here.',
                style: const TextStyle(color: Palette.muted)),
          )
        else
          // Lazy: a category can hold hundreds of names.
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
              itemCount: ordered.length,
              itemBuilder: (context, i) {
                final v = ordered[i];
                final on = chosen.contains(v);
                return ListTile(
                  key: ValueKey(v.id),
                  autofocus: i == 0 && !c.searchable,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                  focusColor: Palette.surfaceHigh,
                  leading: Icon(
                      on
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      color: on ? Palette.accent : Palette.muted),
                  title: Text(v.title),
                  onTap: () => _toggle(c, v),
                );
              },
            ),
          ),
      ],
    );
  }
}


/// A music library's songs: one row each (album art, title, "artist ·
/// album", length), full length: rows not loaded yet are grey. Selecting
/// one plays on from it.
class _SongList extends StatelessWidget {
  const _SongList({
    required this.count,
    required this.itemAt,
    required this.onPlay,
    this.autofocusFirst = false,
    this.focusNodeFor,
    this.onLayout,
  });
  final int count;
  final MediaItem? Function(int index) itemAt;
  final ValueChanged<int> onPlay;
  final bool autofocusFirst;
  final FocusNode? Function(int index)? focusNodeFor;
  final ValueChanged<ListGeometry>? onLayout;

  static String _length(Duration d) {
    final s = d.inSeconds;
    String two(int n) => n.toString().padLeft(2, '0');
    return s >= 3600
        ? '${s ~/ 3600}:${two(s ~/ 60 % 60)}:${two(s % 60)}'
        : '${s ~/ 60}:${two(s % 60)}';
  }

  /// Every row the same height (a two-line tile at this text size), so a
  /// row's place is known before it loads.
  static double rowHeight(BuildContext context) {
    final t = MediaQuery.textScalerOf(context);
    final lines = t.scale(16) * 1.5 + t.scale(14) * 1.43 + 16;
    return lines < 72 ? 72 : lines.ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    final height = rowHeight(context);
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(l.gutter - 16, 4, l.gutter - 16, 32),
      sliver: SliverLayoutBuilder(builder: (context, c) {
        onLayout?.call(ListGeometry(
            leading: c.precedingScrollExtent, columns: 1, rowExtent: height));
        return SliverFixedExtentList.builder(
          itemExtent: height,
          itemCount: count,
          itemBuilder: (context, i) {
            final song = itemAt(i);
            if (song == null) {
              return const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Row(children: [
                  SizedBox.square(
                    dimension: 44,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Palette.surface,
                        borderRadius: BorderRadius.all(Radius.circular(4)),
                      ),
                    ),
                  ),
                ]),
              );
            }
            final by = [
              song.grandparentTitle,
              song.parentTitle,
            ].whereType<String>().where((t) => t.isNotEmpty).join(' · ');
            final length = song.duration;
            final row = ListTile(
              key: ValueKey(song.id),
              autofocus: autofocusFirst && i == 0,
              focusNode: focusNodeFor?.call(i),
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox.square(
                  dimension: 44,
                  child: Artwork(
                      image: song.poster, aspect: 1, icon: Icons.music_note, seed: song.title),
                ),
              ),
              title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: by.isEmpty
                  ? null
                  : Text(by, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: length == null || length == Duration.zero
                  ? null
                  : Text(_length(length), style: const TextStyle(color: Palette.muted)),
              onTap: () => onPlay(i),
              onLongPress: () => openItem(context, song),
            );
            return Row(children: [Expanded(child: row), SongDetailsButton(song: song)]);
          },
        );
      }),
    );
  }
}
