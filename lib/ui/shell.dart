import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/models.dart';
import '../core/providers.dart';
import 'add_server_screen.dart';
import 'music.dart';
import 'pro_widgets.dart';
import 'theme.dart';
import 'widgets.dart';

class _Dest {
  const _Dest(this.label, this.icon, this.selectedIcon);
  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

const _destinations = [
  _Dest('Home', Icons.home_outlined, Icons.home_rounded),
  _Dest('Libraries', Icons.video_library_outlined, Icons.video_library_rounded),
  _Dest('Search', Icons.search_rounded, Icons.search_rounded),
  _Dest('Explore', Icons.explore_outlined, Icons.explore_rounded),
  _Dest('Settings', Icons.settings_outlined, Icons.settings_rounded),
];

/// Bottom bar on phones; a side rail on tablets, desktops and TVs.
class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.shell});
  final StatefulNavigationShell shell;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  StatefulNavigationShell get shell => widget.shell;

  /// Parent of everything in the side rail, to tell rail focus from page focus.
  final _navArea = FocusNode(
      debugLabel: 'side nav', canRequestFocus: false, skipTraversal: true);
  /// Parent of the mini player, which sits below the page's focus scope.
  final _miniArea = FocusNode(
      debugLabel: 'mini player', canRequestFocus: false, skipTraversal: true);
  final _navItems = [
    for (final d in _destinations) FocusNode(debugLabel: 'nav ${d.label}'),
  ];

  /// Where focus was in each tab when the user moved into the rail, so
  /// pressing right goes back to the same card.
  final _lastInTab = <int, FocusNode>{};

  /// Where focus was in the page when the user moved down to the mini
  /// player, so pressing up goes back to it.
  FocusNode? _beforeMini;

  /// Open for 2 s after Back on the rail at Home asked "press again to
  /// exit" (TV).
  Timer? _exitWindow;

  @override
  void dispose() {
    _exitWindow?.cancel();
    _navArea.dispose();
    _miniArea.dispose();
    for (final n in _navItems) {
      n.dispose();
    }
    super.dispose();
  }

  void _go(int i) {
    final fromRail = FocusManager.instance.primaryFocus;
    shell.goBranch(i, initialLocation: i == shell.currentIndex);
    if (fromRail == null || !_inNav(fromRail)) return;
    // Only Libraries: the other tabs' first visit happens to enter on a
    // sensible control via the scope search (Settings' Libraries row, Search's
    // field) and their top-left control is not a better one (Settings': a
    // server's Remove button).
    if (_destinations[i].label != 'Libraries') return;
    // A tab's first page is a new route, and its scope takes focus when it
    // opens (first visit only), leaving nothing focused. The next arrow key
    // then searched from the whole page and picked the nearest control: the
    // backup button at the bottom of Libraries (TV, 2027-01-01). Keep the
    // remote on the rail item, so Right enters at the page's first control.
    void keep(int frames) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final f = FocusManager.instance.primaryFocus;
        if (f != null && f is FocusScopeNode && f == _topPage) {
          _navItems[shell.currentIndex].requestFocus();
        } else if (frames > 1) {
          keep(frames - 1);
        }
      });
    }

    keep(3);
  }

  /// Whether [node] is [area] or sits under it now. Walks the real parent
  /// chain: `FocusNode.ancestors` is cached, and a node detached when its
  /// widget went away (a library hidden in Settings removes its card) kept
  /// listing its old page, so Right from the rail asked a dead node for focus
  /// and nothing happened (the Google TV, 2026-12-02).
  static bool _under(FocusNode node, FocusNode area) {
    for (FocusNode? n = node; n != null; n = n.parent) {
      if (n == area) return true;
    }
    return false;
  }

  /// [node]'s widget is still in the tree.
  static bool _alive(FocusNode node) => node.context?.mounted ?? false;

  bool _inNav(FocusNode node) => _under(node, _navArea);

  bool _inMini(FocusNode node) => _under(node, _miniArea);

  /// The focusable controls in [area] that aren't inside another one (an
  /// InkWell holding buttons counts once). Descendants list children before
  /// their parent.
  static List<FocusNode> _stops(FocusNode area) => [
        for (final n in area.traversalDescendants)
          if (n.canRequestFocus &&
              !n.ancestors
                  .takeWhile((a) => a != area)
                  .any((a) => a.canRequestFocus && !a.skipTraversal))
            n,
      ];

  /// The mini player's controls from left to right (track bar, Pause/Play,
  /// Next, Stop), or empty while nothing is queued.
  List<FocusNode> get _miniStops =>
      _stops(_miniArea)..sort((a, b) => a.rect.left.compareTo(b.rect.left));

  /// The mini player's leftmost stop (OK opens Now playing), or null while
  /// nothing is queued.
  FocusNode? get _miniFirst => _miniStops.firstOrNull;

  /// Up/Down in the rail: the next rail item above or below, staying put at
  /// either end.
  void _moveInRail(FocusNode node, TraversalDirection dir) {
    double top(FocusNode n) => n.rect.top;
    final stops = _stops(_navArea)..sort((a, b) => top(a).compareTo(top(b)));
    final at = stops.indexWhere((n) => _under(node, n));
    if (at < 0) return;
    final to = at + (dir == TraversalDirection.down ? 1 : -1);
    if (to >= 0 && to < stops.length) stops[to].requestFocus();
  }

  /// The route scope of the page on top of the current tab.
  FocusScopeNode? get _topPage {
    final nav = shell.route.branches[shell.currentIndex].navigatorKey
        .currentState;
    if (nav == null) return null;
    for (final c in nav.focusNode.children) {
      final ctx = c.context;
      if (c is FocusScopeNode &&
          ctx != null &&
          (ModalRoute.of(ctx)?.isCurrent ?? false)) {
        return c;
      }
    }
    return null;
  }

  /// Whether [n] can take focus where the user can see it: the mini player,
  /// or the page on top of the current tab (not one covered by it).
  bool _usable(FocusNode? n) {
    if (n == null || !_alive(n) || !n.canRequestFocus) return false;
    if (_inMini(n)) return true;
    final page = _topPage;
    return page != null && n != page && _under(n, page);
  }

  /// Focus [preferred] if it is still usable, else the page on top: where it
  /// was focused last, or its first control.
  void _focusPage([FocusNode? preferred]) {
    if (_usable(preferred)) {
      preferred!.requestFocus();
      return;
    }
    final page = _topPage;
    if (page == null) return;
    FocusNode n = page;
    while (n is FocusScopeNode && n.focusedChild != null) {
      n = n.focusedChild!;
    }
    if (n is FocusScopeNode || !_usable(n)) {
      // Nothing remembered: the control nearest the top left of what's on
      // screen. Only outermost ones ([_stops]): the first focusable node in
      // tree order can sit inside a card and draw no highlight (the Google
      // TV, 2026-12-02).
      final view = page.rect;
      final stops = [
        for (final d in _stops(page))
          if (d.canRequestFocus && _alive(d) && view.overlaps(d.rect)) d,
      ]..sort((a, b) {
          final byTop = a.rect.top.compareTo(b.rect.top);
          return byTop != 0 ? byTop : a.rect.left.compareTo(b.rect.left);
        });
      if (stops.isNotEmpty) stops.first.requestFocus();
      return;
    }
    n.requestFocus();
  }

  /// Arrow keys with a remote. Each page lives in its own route focus scope
  /// that stops at its edges, so the default traversal can never leave the
  /// page for the rail. Run the default first; when it finds nothing to the
  /// left, step into the rail ourselves.
  ///
  /// The rail and the mini player sit outside every page's scope, so the
  /// default search from them sees every page of every tab — including the
  /// ones covered by the page on top (Flutter keeps covered routes
  /// focusable) — and the cursor vanished onto those (TV, 2026-11-25). From
  /// them every key goes to a chosen target instead. (They stay plain nodes,
  /// not scopes, so Tab on a desktop keeps reaching them.)
  void _onDirection(DirectionalFocusIntent intent) {
    final node = FocusManager.instance.primaryFocus;
    if (node == null) return;
    final dir = intent.direction;
    if (_inNav(node)) {
      switch (dir) {
        case TraversalDirection.right:
          _focusPage(_lastInTab[shell.currentIndex]);
        case TraversalDirection.up:
        case TraversalDirection.down:
          _moveInRail(node, dir);
        case TraversalDirection.left:
          break;
      }
      return;
    }
    if (_inMini(node)) {
      final stops = _miniStops;
      final at = stops.indexWhere((n) => _under(node, n));
      switch (dir) {
        case TraversalDirection.up:
          _focusPage(_beforeMini);
        case TraversalDirection.right:
          if (at >= 0 && at + 1 < stops.length) {
            stops[at + 1].requestFocus();
          }
        case TraversalDirection.left:
          if (at > 0) {
            stops[at - 1].requestFocus();
          } else {
            // Right from the rail comes back here.
            _lastInTab[shell.currentIndex] = node;
            _navItems[shell.currentIndex].requestFocus();
          }
        case TraversalDirection.down:
          break;
      }
      return;
    }
    if (node.focusInDirection(dir)) return;
    if (!_inPageScope(node)) return;
    if (dir == TraversalDirection.down) {
      // Nothing further down in the page: the mini player is below it,
      // outside the page's focus scope, so step into it ourselves.
      final mini = _miniFirst;
      if (mini != null) {
        _beforeMini = node;
        mini.requestFocus();
      }
      return;
    }
    if (dir == TraversalDirection.left) {
      _lastInTab[shell.currentIndex] = node;
      _navItems[shell.currentIndex].requestFocus();
    }
  }

  /// Whether [node] sits in its page's own route scope. Only step out of a
  /// page from there: an open menu (MenuAnchor draws in an overlay but sits
  /// under the page) has its own scope that stops at its ends, and leaving it
  /// would strand the menu open behind the focus. The page's route scope is
  /// the one with no other scope between it and its Navigator.
  bool _inPageScope(FocusNode node) {
    final ctx = node.context;
    final nav = ctx == null ? null : Navigator.maybeOf(ctx)?.focusNode;
    final scope = node.nearestScope;
    if (nav == null || scope == null) return false;
    return scope.ancestors
        .takeWhile((a) => a != nav)
        .every((a) => a is! FocusScopeNode);
  }

  /// TV Back once a tab is at its first page (the user, 2026-11-30: Back
  /// there left the app). Steps out instead: the page → that tab's rail item
  /// (Right comes back) → Home → "Press Back again to exit"; a second Back
  /// within 2 s leaves (user's pick). Deeper pages never get here: go_router
  /// pops the tab's own navigator first.
  void _onBack() {
    final node = FocusManager.instance.primaryFocus;
    final i = shell.currentIndex;
    // An open menu (no route of its own) closes first, as with Escape
    // (review, 2026-11-30: Back moved to the rail and left it open).
    final ctx = node?.context;
    if (node != null &&
        ctx != null &&
        !_inNav(node) &&
        !_inMini(node) &&
        !_inPageScope(node)) {
      Actions.maybeInvoke(ctx, const DismissIntent());
      return;
    }
    if (node == null || !_inNav(node)) {
      if (node != null) _lastInTab[i] = node;
      _navItems[i].requestFocus();
      return;
    }
    if (i != 0) {
      _go(0);
      _navItems[0].requestFocus();
      return;
    }
    if (_exitWindow?.isActive ?? false) {
      _exitWindow!.cancel();
      SystemNavigator.pop();
      return;
    }
    _exitWindow = Timer(const Duration(seconds: 2), () {});
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(
        content: Text('Press Back again to exit'),
        duration: Duration(seconds: 2),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    final body = Column(
      children: [
        // The one-time "Marquee Pro ends tomorrow" pop-up (gated builds).
        Expanded(child: ProReminderHost(child: shell)),
        Focus(
          focusNode: _miniArea,
          child: Consumer(
            builder: (context, ref, child) {
              ref.listen<bool>(
                musicProvider.select((s) => s.current != null),
                (hadTrack, hasTrack) {
                  if (hadTrack == true && !hasTrack) {
                    final f = FocusManager.instance.primaryFocus;
                    if (f != null && _inMini(f)) {
                      _focusPage(_beforeMini);
                    }
                  }
                },
              );
              return child!;
            },
            child: FocusTraversalGroup(child: const MiniPlayer()),
          ),
        ),
      ],
    );
    if (!l.sideNav) {
      return Scaffold(
        body: body,
        bottomNavigationBar: NavigationBar(
          selectedIndex: shell.currentIndex,
          onDestinationSelected: _go,
          destinations: [
            for (final d in _destinations)
              NavigationDestination(
                icon: Icon(d.icon),
                selectedIcon: Icon(d.selectedIcon, color: Palette.accent),
                label: d.label,
              ),
          ],
        ),
      );
    }
    final expanded = l.width >= 1360 && !l.tv;
    return PopScope(
      // TV: Back at a tab's first page steps out ([_onBack]); elsewhere the
      // system's Back (leave the app) as before.
      canPop: !l.tv,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onBack();
      },
      child: Scaffold(
      body: SafeArea(
        child: Actions(
          actions: {
            DirectionalFocusIntent: _DirectionalAction(_onDirection),
          },
          child: Row(
            children: [
              Focus(
                focusNode: _navArea,
                child: FocusTraversalGroup(
                  child: _SideNav(
                    index: shell.currentIndex,
                    expanded: expanded,
                    tv: l.tv,
                    onSelect: _go,
                    focusNodes: _navItems,
                  ),
                ),
              ),
              Expanded(child: FocusTraversalGroup(child: body)),
            ],
          ),
        ),
      ),
    ),
    );
  }
}

/// Same as Flutter's DirectionalFocusAction (arrow keys still move the
/// cursor inside text fields), but routed through [AppShell]'s handler.
class _DirectionalAction extends Action<DirectionalFocusIntent> {
  _DirectionalAction(this.onInvoke);
  final void Function(DirectionalFocusIntent) onInvoke;

  @override
  void invoke(DirectionalFocusIntent intent) {
    final inText =
        FocusManager.instance.primaryFocus?.context?.widget is EditableText;
    if (intent.ignoreTextFields && inText) return;
    onInvoke(intent);
  }
}

class _SideNav extends ConsumerWidget {
  const _SideNav({
    required this.index,
    required this.expanded,
    required this.tv,
    required this.onSelect,
    required this.focusNodes,
  });
  final int index;
  final bool expanded;
  final bool tv;
  final ValueChanged<int> onSelect;
  final List<FocusNode> focusNodes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The account switched last (or the first): see [profileServer].
    final plexServer = profileServer(ref.watch(serversProvider),
        ref.watch(settingsProvider.select((s) => s.profileServerId)));
    return Container(
      width: expanded ? 216 : (tv ? AppLayout.tvRailWidth : 84),
      decoration: const BoxDecoration(
        border: Border(right: BorderSide(color: Palette.outline)),
      ),
      padding: EdgeInsets.symmetric(horizontal: expanded ? 14 : 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 22),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: expanded ? 10 : 0),
            child: expanded
                ? const Wordmark()
                : const Center(child: Wordmark(compact: true)),
          ),
          const SizedBox(height: 26),
          for (var i = 0; i < _destinations.length; i++) ...[
            if (i == _destinations.length - 1) ...[
              const Spacer(),
              if (plexServer != null) ...[
                _SideProfileItem(
                  server: plexServer,
                  expanded: expanded,
                  onTap: () =>
                      showPlexProfileDialog(context, ref),
                ),
                const SizedBox(height: 6),
              ],
            ],
            _SideItem(
              dest: _destinations[i],
              selected: i == index,
              expanded: expanded,
              focusNode: focusNodes[i],
              onTap: () => onSelect(i),
            ),
            const SizedBox(height: 6),
          ],
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _SideProfileItem extends StatelessWidget {
  const _SideProfileItem({
    required this.server,
    required this.expanded,
    required this.onTap,
  });
  final ServerConfig server;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = server.userName ?? 'Profile';
    return Semantics(
      button: true,
      label: 'Switch Plex profile ($name)',
      child: Pressable(
        onTap: onTap,
        grow: 1,
        builder: (context, focused, hovered) {
          final color = focused ? Palette.text : Palette.muted;
          final avatar =
              PlexAvatar(name: name, thumb: server.userThumb, size: 24);
          return AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: EdgeInsets.symmetric(
                vertical: expanded ? 11 : 9, horizontal: expanded ? 12 : 2),
            decoration: BoxDecoration(
              color: focused
                  ? Palette.surfaceHigh
                  : (hovered ? Palette.surface : null),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                  color: focused ? Colors.white : Colors.transparent, width: 2),
            ),
            child: expanded
                ? Row(children: [
                    avatar,
                    const SizedBox(width: 14),
                    Flexible(
                      child: Text(name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: color, fontWeight: FontWeight.w600)),
                    ),
                  ])
                : Column(children: [
                    avatar,
                    const SizedBox(height: 3),
                    Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11,
                            color: color,
                            fontWeight: FontWeight.w600)),
                  ]),
          );
        },
      ),
    );
  }
}

class _SideItem extends StatelessWidget {
  const _SideItem({
    required this.dest,
    required this.selected,
    required this.expanded,
    required this.focusNode,
    required this.onTap,
  });
  final _Dest dest;
  final bool selected;
  final bool expanded;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: dest.label,
      child: Pressable(
        focusNode: focusNode,
        onTap: onTap,
        grow: 1,
        builder: (context, focused, hovered) {
          final color = selected || focused ? Palette.text : Palette.muted;
          final icon = Icon(selected ? dest.selectedIcon : dest.icon,
              color: selected ? Palette.accent : color, size: 24);
          return AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: EdgeInsets.symmetric(
                vertical: expanded ? 11 : 9, horizontal: expanded ? 12 : 2),
            decoration: BoxDecoration(
              color: focused
                  ? Palette.surfaceHigh
                  : (selected || hovered ? Palette.surface : null),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                  color: focused ? Colors.white : Colors.transparent,
                  width: 2),
            ),
            child: expanded
                ? Row(children: [
                    icon,
                    const SizedBox(width: 14),
                    Flexible(
                      child: Text(dest.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: color, fontWeight: FontWeight.w600)),
                    ),
                  ])
                : Column(children: [
                    icon,
                    const SizedBox(height: 3),
                    Text(dest.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11,
                            color: color,
                            fontWeight: FontWeight.w600)),
                  ]),
          );
        },
      ),
    );
  }
}

class Wordmark extends StatelessWidget {
  const Wordmark({super.key, this.compact = false, this.size = 20});
  final bool compact;
  final double size;

  @override
  Widget build(BuildContext context) {
    final mark = Container(
      width: size * 1.5,
      height: size * 1.5,
      decoration: BoxDecoration(
        color: Palette.accent,
        borderRadius: BorderRadius.circular(size * 0.45),
      ),
      child: Icon(Icons.play_arrow_rounded,
          color: Palette.onAccent, size: size * 1.2),
    );
    if (compact) return mark;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        mark,
        SizedBox(width: size * 0.5),
        Flexible(
          child: Text(
            'Marquee',
            maxLines: 1,
            overflow: TextOverflow.fade,
            softWrap: false,
            style: TextStyle(
              fontSize: size,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
            ),
          ),
        ),
      ],
    );
  }
}
