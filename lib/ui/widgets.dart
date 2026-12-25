import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/backend.dart';
import '../core/models.dart';
import '../core/pro_gate.dart';
import '../core/providers.dart';
import 'nav.dart';
import 'pro_widgets.dart';
import 'theme.dart';

// ---------------------------------------------------------------------------
// Artwork
// ---------------------------------------------------------------------------

IconData kindIcon(MediaKind kind) => switch (kind) {
      MediaKind.movie => Icons.movie_outlined,
      MediaKind.show || MediaKind.season || MediaKind.episode => Icons.tv,
      MediaKind.artist => Icons.person_outline,
      MediaKind.album => Icons.album_outlined,
      MediaKind.track => Icons.music_note_outlined,
      MediaKind.collection => Icons.collections_bookmark_outlined,
      MediaKind.playlist => Icons.queue_music,
      MediaKind.folder => Icons.folder_outlined,
      _ => Icons.play_circle_outline,
    };

/// A network image that never leaves a hole: a tinted placeholder with an
/// icon shows while loading, when there is no art, and on failure.
class Artwork extends StatelessWidget {
  const Artwork({
    super.key,
    required this.image,
    this.aspect = 2 / 3,
    this.icon = Icons.image_outlined,
    this.seed = '',
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.showIcon = true,
  });

  final ImageRef? image;
  final double aspect;
  final IconData icon;
  final String seed;
  final BoxFit fit;
  final Alignment alignment;

  /// Banners sit behind text, so they skip the placeholder icon.
  final bool showIcon;

  /// Widget tests turn this off so nothing reaches for the network.
  static bool network = true;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final placeholder =
          _Placeholder(icon: showIcon ? icon : null, seed: seed);
      final ref = image;
      if (ref == null || !network || !c.maxWidth.isFinite) return placeholder;
      final px = (c.maxWidth * MediaQuery.devicePixelRatioOf(context)).round();
      return CachedNetworkImage(
        imageUrl: ref.url(px, aspect: aspect),
        httpHeaders: ref.headers,
        fit: fit,
        alignment: alignment,
        width: double.infinity,
        height: double.infinity,
        fadeInDuration: const Duration(milliseconds: 180),
        fadeOutDuration: const Duration(milliseconds: 80),
        placeholder: (_, _) => placeholder,
        errorWidget: (_, _, _) => placeholder,
      );
    });
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.icon, required this.seed});
  final IconData? icon;
  final String seed;

  @override
  Widget build(BuildContext context) {
    final hue = (seed.hashCode % 360).abs().toDouble();
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            HSLColor.fromAHSL(1, hue, 0.22, 0.20).toColor(),
            HSLColor.fromAHSL(1, (hue + 40) % 360, 0.25, 0.11).toColor(),
          ],
        ),
      ),
      child: icon == null
          ? null
          : Center(
              child: Icon(icon,
                  color: Colors.white.withValues(alpha: 0.28), size: 30),
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// Focus / hover / press
// ---------------------------------------------------------------------------

/// One interaction model for touch, mouse, keyboard and D-pad. The builder
/// gets `active` (focused or hovered) so it can draw its own highlight.
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.onTap,
    required this.builder,
    this.onLongPress,
    this.autofocus = false,
    this.focusNode,
    this.grow = 1.05,
  });

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget Function(BuildContext context, bool focused, bool hovered)
      builder;
  final bool autofocus;
  final FocusNode? focusNode;

  /// Scale applied while focused.
  final double grow;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return FocusableActionDetector(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      enabled: widget.onTap != null,
      mouseCursor: SystemMouseCursors.click,
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) => widget.onTap?.call()),
        ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
            onInvoke: (_) => widget.onTap?.call()),
      },
      onShowFocusHighlight: (v) {
        setState(() => _focused = v);
        if (v) {
          // Walks every enclosing scrollable, so a card in a horizontal
          // shelf also pulls the vertical page into view.
          context.findRenderObject()?.showOnScreen(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
              );
        }
      },
      onShowHoverHighlight: (v) => setState(() => _hovered = v),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onSecondaryTap: widget.onLongPress,
        child: AnimatedScale(
          scale: _focused ? widget.grow : 1,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
          child: widget.builder(context, _focused, _hovered),
        ),
      ),
    );
  }
}

/// Rounded artwork frame with the focus ring and hover lift.
class ArtFrame extends StatelessWidget {
  const ArtFrame({
    super.key,
    required this.child,
    this.focused = false,
    this.hovered = false,
    this.radius = 10,
  });
  final Widget child;
  final bool focused;
  final bool hovered;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: focused
              ? Colors.white
              : (hovered
                  ? Colors.white.withValues(alpha: 0.45)
                  : Colors.white.withValues(alpha: 0.06)),
          width: focused ? 3 : 1,
        ),
      ),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: focused
            ? const [BoxShadow(color: Colors.black54, blurRadius: 18)]
            : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: child,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Badges
// ---------------------------------------------------------------------------

class Tag extends StatelessWidget {
  const Tag(this.text, {super.key, this.filled = false, this.color});
  final String text;
  final bool filled;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Palette.text;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: filled ? c : Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(5),
        border: filled ? null : Border.all(color: c.withValues(alpha: 0.5)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          height: 1.25,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.3,
          color: filled ? Palette.bg : c,
        ),
      ),
    );
  }
}

/// Technical badges for a file: resolution, HDR, codec, audio layout.
List<Widget> versionTags(MediaVersion? v, {bool compact = false}) {
  if (v == null) return const [];
  return [
    if (v.resolution != null && (!compact || v.resolution == '4K'))
      Tag(v.resolution!),
    if (v.hdr != null) Tag(v.hdr!),
    if (!compact && v.videoCodec != null) Tag(v.videoCodec!.toUpperCase()),
    if (!compact && v.audioLayout != null) Tag(v.audioLayout!),
  ];
}

class ServerDot extends ConsumerWidget {
  const ServerDot(this.serverId, {super.key, this.size = 8});
  final String serverId;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final kind = ref.watch(serversProvider.select((l) =>
        l.where((s) => s.id == serverId).map((s) => s.kind).firstOrNull));
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: serverColor(kind),
      ),
    );
  }
}

Color serverColor(ServerKind? kind) => switch (kind) {
      ServerKind.plex => Palette.plex,
      ServerKind.jellyfin => Palette.jellyfin,
      _ => Palette.muted,
    };

// ---------------------------------------------------------------------------
// Media card
// ---------------------------------------------------------------------------

enum CardShape { poster, landscape, square }

double cardAspect(CardShape s) => switch (s) {
      CardShape.poster => 2 / 3,
      CardShape.landscape => 16 / 9,
      CardShape.square => 1,
    };

/// Height of the two text lines under a card at the current text scale.
double cardTextHeight(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(13.5) * 1.3 +
    MediaQuery.textScalerOf(context).scale(12) * 1.3 +
    11;

class MediaCard extends ConsumerWidget {
  const MediaCard({
    super.key,
    required this.item,
    this.shape,
    this.playOnTap = false,
    this.autofocus = false,
    this.contextual = false,
    this.focusNode,
  });

  final MediaItem item;
  final CardShape? shape;

  /// Lets a list move the remote's focus onto this card (a letter jump).
  final FocusNode? focusNode;

  /// Resume straight away (continue watching); long-press opens details.
  final bool playOnTap;
  final bool autofocus;

  /// Shown inside its parent (a season's page), so use the plain title.
  final bool contextual;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = shape ?? (item.squareArt ? CardShape.square : CardShape.poster);
    final multiServer =
        ref.watch(serversProvider.select((l) => l.length > 1));
    final image = s == CardShape.landscape
        ? (item.thumb ?? item.backdrop ?? item.poster)
        : item.poster;
    final unplayed = item.unplayedCount ?? 0;
    final showCount = !item.kind.isPlayable &&
        !item.kind.isMusic &&
        unplayed > 0 &&
        (item.kind == MediaKind.show || item.kind == MediaKind.season);

    return Pressable(
      autofocus: autofocus,
      focusNode: focusNode,
      onTap: () => playOnTap && item.kind.isPlayable
          ? playItem(context, item)
          : openItem(context, item),
      onLongPress: () => openItem(context, item),
      builder: (context, focused, hovered) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: cardAspect(s),
            child: ArtFrame(
              focused: focused,
              hovered: hovered,
              radius: item.kind == MediaKind.artist ? 999 : 10,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Artwork(
                    image: image,
                    aspect: cardAspect(s),
                    icon: kindIcon(item.kind),
                    seed: item.title,
                  ),
                  if (s == CardShape.landscape && (focused || hovered || playOnTap))
                    Align(
                      alignment: Alignment.center,
                      child: AnimatedOpacity(
                        opacity: focused || hovered ? 1 : 0,
                        duration: const Duration(milliseconds: 140),
                        child: const CircleAvatar(
                          radius: 22,
                          backgroundColor: Colors.black54,
                          child: Icon(Icons.play_arrow_rounded,
                              color: Colors.white, size: 30),
                        ),
                      ),
                    ),
                  Positioned(
                    top: 6,
                    left: 6,
                    child: Wrap(
                      spacing: 4,
                      children: s == CardShape.poster
                          ? versionTags(item.versions.firstOrNull,
                              compact: true)
                          : const [],
                    ),
                  ),
                  Positioned(
                    top: 6,
                    right: 6,
                    child: showCount
                        ? Tag('$unplayed', filled: true, color: Palette.accent)
                        : (item.played && !item.kind.isMusic
                            ? const CircleAvatar(
                                radius: 9,
                                backgroundColor: Colors.black54,
                                child: Icon(Icons.check,
                                    size: 12, color: Colors.white),
                              )
                            : const SizedBox.shrink()),
                  ),
                  if (item.inProgress)
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: ProgressLine(item.progress),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              if (multiServer) ...[
                ServerDot(item.serverId, size: 7),
                const SizedBox(width: 5),
              ],
              Expanded(
                child: Text(
                  contextual ? item.title : item.cardTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 13.5, height: 1.3, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          Text(
            (contextual
                    ? (item.kind == MediaKind.episode
                        ? item.episodeCode
                        : item.year?.toString())
                    : item.cardSubtitle) ??
                '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
                fontSize: 12, height: 1.3, color: Palette.muted),
          ),
        ],
      ),
    );
  }
}

class ProgressLine extends StatelessWidget {
  const ProgressLine(this.value, {super.key, this.height = 4});
  final double value;
  final double height;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Colors.black54),
          FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: value.clamp(0.02, 1.0),
            child: const ColoredBox(color: Palette.accent),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shelves and grids
// ---------------------------------------------------------------------------

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.title, {super.key, this.trailing});
  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(l.gutter, 22, l.gutter, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontSize: l.tv ? 24 : (l.phone ? 18 : 20),
                  ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// Generic horizontal row of fixed-width tiles.
class HorizontalShelf extends StatelessWidget {
  const HorizontalShelf({
    super.key,
    required this.title,
    required this.itemCount,
    required this.itemWidth,
    required this.itemHeight,
    required this.itemBuilder,
    this.trailing,
  });

  final String title;
  final int itemCount;
  final double itemWidth;
  final double itemHeight;
  final IndexedWidgetBuilder itemBuilder;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(title, trailing: trailing),
        SizedBox(
          // Room above and below for the focus scale.
          height: itemHeight + 24,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            padding: EdgeInsets.symmetric(horizontal: l.gutter, vertical: 12),
            itemCount: itemCount,
            separatorBuilder: (_, _) => SizedBox(width: l.shelfGap),
            itemBuilder: (context, i) => SizedBox(
              width: itemWidth,
              child: itemBuilder(context, i),
            ),
          ),
        ),
      ],
    );
  }
}

class MediaShelf extends StatelessWidget {
  const MediaShelf({
    super.key,
    required this.title,
    required this.items,
    this.shape,
    this.playOnTap = false,
    this.autofocusFirst = false,
  });

  final String title;
  final List<MediaItem> items;
  final CardShape? shape;
  final bool playOnTap;
  final bool autofocusFirst;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final l = AppLayout.of(context);
    final s = shape ??
        (items.first.squareArt ? CardShape.square : CardShape.poster);
    final w = switch (s) {
      CardShape.poster => l.posterWidth,
      CardShape.landscape => l.landscapeWidth,
      CardShape.square => l.squareWidth,
    };
    return HorizontalShelf(
      title: title,
      itemCount: items.length,
      itemWidth: w,
      itemHeight: w / cardAspect(s) + cardTextHeight(context),
      itemBuilder: (context, i) => MediaCard(
        item: items[i],
        shape: s,
        playOnTap: playOnTap,
        autofocus: autofocusFirst && i == 0,
      ),
    );
  }
}

/// A shelf fed by a provider: skeleton while loading, nothing when empty or
/// failed (the page stays useful even if one row can't load).
class AsyncMediaShelf extends StatelessWidget {
  const AsyncMediaShelf({
    super.key,
    required this.title,
    required this.value,
    this.shape,
    this.playOnTap = false,
  });
  final String title;
  final AsyncValue<List<MediaItem>> value;
  final CardShape? shape;
  final bool playOnTap;

  @override
  Widget build(BuildContext context) {
    final items = value.value;
    if (items != null) {
      return MediaShelf(
          title: title, items: items, shape: shape, playOnTap: playOnTap);
    }
    if (value.hasError) return const SizedBox.shrink();
    return ShelfSkeleton(title: title, shape: shape ?? CardShape.poster);
  }
}

class ShelfSkeleton extends StatelessWidget {
  const ShelfSkeleton({super.key, required this.title, required this.shape});
  final String title;
  final CardShape shape;

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    final w = switch (shape) {
      CardShape.poster => l.posterWidth,
      CardShape.landscape => l.landscapeWidth,
      CardShape.square => l.squareWidth,
    };
    return HorizontalShelf(
      title: title,
      itemCount: 8,
      itemWidth: w,
      itemHeight: w / cardAspect(shape) + cardTextHeight(context),
      itemBuilder: (_, _) => Align(
        alignment: Alignment.topCenter,
        child: AspectRatio(
          aspectRatio: cardAspect(shape),
          child: const DecoratedBox(
            decoration: BoxDecoration(
              color: Palette.surface,
              borderRadius: BorderRadius.all(Radius.circular(10)),
            ),
          ),
        ),
      ),
    );
  }
}

/// Where a full-length list sits in its scroll view: row [columns] items
/// wide, [rowExtent] apart, the first starting at [leading].
@immutable
class ListGeometry {
  const ListGeometry(
      {required this.leading, required this.columns, required this.rowExtent});
  final double leading;
  final int columns;
  final double rowExtent;

  /// The scroll offset that puts [index]'s row at the top.
  double offsetOf(int index) => leading + (index ~/ columns) * rowExtent;

  /// The first index of the row at the top when scrolled to [offset].
  int indexAt(double offset) =>
      (((offset - leading) / rowExtent).floor() * columns).clamp(0, 1 << 30);

  @override
  bool operator ==(Object other) =>
      other is ListGeometry &&
      other.leading == leading &&
      other.columns == columns &&
      other.rowExtent == rowExtent;

  @override
  int get hashCode => Object.hash(leading, columns, rowExtent);
}

/// A card-shaped grey box: a place in a list whose page hasn't loaded.
class CardPlaceholder extends StatelessWidget {
  const CardPlaceholder({super.key, required this.shape});
  final CardShape shape;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.topCenter,
        child: AspectRatio(
          aspectRatio: cardAspect(shape),
          child: const DecoratedBox(
            decoration: BoxDecoration(
              color: Palette.surface,
              borderRadius: BorderRadius.all(Radius.circular(10)),
            ),
          ),
        ),
      );
}

/// Responsive grid of media cards as a sliver. With [itemAt] it's a
/// full-length list of [count]: places [itemAt] has no item for yet show
/// a [CardPlaceholder].
class MediaSliverGrid extends StatelessWidget {
  const MediaSliverGrid({
    super.key,
    this.items = const [],
    this.shape,
    this.contextual = false,
    this.autofocusFirst = false,
    this.count,
    this.itemAt,
    this.focusNodeFor,
    this.onLayout,
  });
  final List<MediaItem> items;
  final CardShape? shape;
  final bool contextual;
  final bool autofocusFirst;
  final int? count;
  final MediaItem? Function(int index)? itemAt;
  final FocusNode? Function(int index)? focusNodeFor;

  /// Told where the rows are on each layout (for jumps).
  final ValueChanged<ListGeometry>? onLayout;

  @override
  Widget build(BuildContext context) {
    final l = AppLayout.of(context);
    final s = shape ??
        (items.isNotEmpty && items.first.squareArt
            ? CardShape.square
            : CardShape.poster);
    final target = switch (s) {
      CardShape.poster => l.posterWidth,
      CardShape.landscape => l.landscapeWidth,
      CardShape.square => l.squareWidth,
    };
    // TVs get a fixed column count so cards scale with the screen (see
    // AppLayout.tvCardWidth); shelves use the same counts.
    final gap = l.tv ? l.shelfGap : l.shelfGap + 2;
    final tvCols = switch (s) {
      CardShape.poster => AppLayout.tvPosterColumns,
      CardShape.square => AppLayout.tvSquareColumns,
      CardShape.landscape => AppLayout.tvLandscapeColumns,
    };
    final at = itemAt ?? (int i) => items[i];
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(l.gutter, 12, l.gutter, 32),
      sliver: SliverLayoutBuilder(builder: (context, c) {
        final cols = l.tv
            ? tvCols
            : (l.phone && s != CardShape.landscape)
                ? AppLayout.phonePosterColumns
                : ((c.crossAxisExtent + gap) / (target + gap))
                    .floor()
                    .clamp(2, 12);
        final w = (c.crossAxisExtent - gap * (cols - 1)) / cols;
        final extent = w / cardAspect(s) + cardTextHeight(context);
        onLayout?.call(ListGeometry(
            leading: c.precedingScrollExtent,
            columns: cols,
            rowExtent: extent + gap + 4));
        return SliverGrid.builder(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: gap,
            mainAxisSpacing: gap + 4,
            mainAxisExtent: extent,
          ),
          itemCount: count ?? items.length,
          itemBuilder: (context, i) {
            final item = at(i);
            if (item == null) return CardPlaceholder(shape: s);
            return MediaCard(
              key: ValueKey(item.id),
              item: item,
              shape: s,
              contextual: contextual,
              autofocus: autofocusFirst && i == 0,
              focusNode: focusNodeFor?.call(i),
            );
          },
        );
      }),
    );
  }
}

// ---------------------------------------------------------------------------
// States
// ---------------------------------------------------------------------------

String friendlyError(Object error) {
  if (error is BackendException) return error.message;
  if (error is DioException) {
    final code = error.response?.statusCode;
    if (code == 401 || code == 403) {
      return 'The server rejected this sign-in. Remove the server in Settings and add it again.';
    }
    if (code == 404) return 'The server no longer has this.';
    if (code != null) return 'The server answered with an error ($code).';
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.sendTimeout =>
        'The server took too long to answer.',
      _ => 'Can\'t reach the server. Check that it is on and that this device is on the right network.',
    };
  }
  if (error is ProLocked) return error.toString();
  if (error is StateError) return error.message;
  if (error is FormatException) return error.message;
  return '$error';
}

class MessageView extends StatelessWidget {
  const MessageView({
    super.key,
    required this.icon,
    required this.title,
    this.body,
    this.action,
    this.onAction,
    this.content,
  });
  final IconData icon;
  final String title;
  final String? body;
  final String? action;
  final VoidCallback? onAction;

  /// Shown instead of the icon, title and action (a locked server's card).
  final Widget? content;

  factory MessageView.error(Object error, {VoidCallback? onRetry}) =>
      error is ProLocked
          // A server locked by the Marquee Pro gate: the way back in, not
          // an error (final review, 2026-12-04).
          ? const MessageView(
              icon: Icons.lock_outline_rounded,
              title: 'Marquee Pro needed',
              content: ProNeededCard(offerDemo: true),
            )
          : MessageView(
        icon: Icons.cloud_off_outlined,
        title: 'Something went wrong',
        body: friendlyError(error),
        action: onRetry == null ? null : 'Try again',
        onAction: onRetry,
      );

  @override
  Widget build(BuildContext context) {
    final custom = content;
    if (custom != null) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Padding(padding: const EdgeInsets.all(24), child: custom),
        ),
      );
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 44, color: Palette.muted),
              const SizedBox(height: 16),
              Text(title,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleLarge),
              if (body != null) ...[
                const SizedBox(height: 8),
                Text(body!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Palette.muted)),
              ],
              if (action != null) ...[
                const SizedBox(height: 20),
                // The remote starts here: an error usually replaces a
                // spinner, so nothing else on the page holds focus (TV).
                FilledButton(
                    autofocus: true,
                    onPressed: onAction,
                    child: Text(action!)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class Loading extends StatelessWidget {
  const Loading({super.key});
  @override
  Widget build(BuildContext context) => const Center(
        child: SizedBox(
          width: 28,
          height: 28,
          child: CircularProgressIndicator(strokeWidth: 3),
        ),
      );
}

// ---------------------------------------------------------------------------
// TV focus trap for modal overlays
// ---------------------------------------------------------------------------

/// Traps remote focus inside [child] while it is mounted.
///
/// On TV a background page can autofocus over an open dialog while it loads
/// (Home's Resume, a library grid, …), leaving nothing in the modal focused
/// so the remote can't click any of its options. [FocusTrap] keeps primary
/// focus inside the overlay: it seeds focus on [firstFocus] (or the first
/// focusable descendant) once built, and moves focus back whenever it leaves
/// the trap's subtree. Only active on TV layouts.
class FocusTrap extends StatefulWidget {
  const FocusTrap({
    super.key,
    required this.child,
    this.firstFocus,
  });

  final Widget child;
  final FocusNode? firstFocus;

  @override
  State<FocusTrap> createState() => _FocusTrapState();
}

class _FocusTrapState extends State<FocusTrap> {
  late final FocusScopeNode _area = FocusScopeNode(debugLabel: 'focus trap');
  bool _seedScheduled = false;

  /// The last control inside the trap that held focus, so a steal puts the
  /// remote back where the user had it, not on the first row.
  FocusNode? _lastInside;

  bool get _tv {
    final layout = context.getInheritedWidgetOfExactType<AppLayout>();
    return layout?.tv ?? false;
  }

  /// While the modal's route is closing, focus legitimately returns to the
  /// opener outside the trap: don't fight it.
  bool get _routeCurrent => ModalRoute.of(context)?.isCurrent ?? true;

  bool _inside(FocusNode node) {
    for (FocusNode? n = node; n != null; n = n.parent) {
      if (n == _area) return true;
    }
    return false;
  }

  bool _usable(FocusNode? node) =>
      node != null &&
      node.canRequestFocus &&
      (node.context?.mounted ?? false) &&
      _inside(node);

  /// First focusable descendant of the trap (buttons, pressables, fields),
  /// in focus-tree order. Read from the focus tree itself: walking widget
  /// elements for a `FocusableActionDetectorElement` found nothing (that
  /// element type does not exist, and `visitChildElements` only sees direct
  /// children), so the trap seeded and recovered nothing (TV, 2026-12-08).
  FocusNode? _firstFocusable() => _area.traversalDescendants.firstOrNull;

  FocusNode? get _target =>
      widget.firstFocus ??
      (_usable(_lastInside) ? _lastInside : null) ??
      _firstFocusable();

  /// Moves primary focus back into the trap when a background page (or the
  /// rail/mini player) steals it away.
  void _guard() {
    if (!_tv || !mounted || !_routeCurrent) return;
    final f = FocusManager.instance.primaryFocus;
    if (f == null) return;
    if (_inside(f)) {
      if (f == _area) {
        // Parked on the trap's own scope: no control has focus, so the
        // remote's OK presses nothing. Seed a control (deferred: a control's
        // own autofocus may still be about to land).
        _scheduleSeed();
      } else {
        _lastInside = f;
      }
      return;
    }
    _scheduleSeed();
  }

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_guard);
    // Deferred two frames: controls' autofocus requests land first, so the
    // seed never steals focus from the control the panel meant to focus
    // (e.g. Now playing's Play button over its Slider).
    _scheduleSeed(2);
  }

  void _scheduleSeed([int frames = 1]) {
    if (!mounted || _seedScheduled) return;
    _seedScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _seedScheduled = false;
      if (!mounted) return;
      if (frames > 1) {
        _scheduleSeed(frames - 1);
        return;
      }
      _seedNow();
    });
  }

  void _seedNow() {
    if (!_tv || !mounted || !_routeCurrent) return;
    final f = FocusManager.instance.primaryFocus;
    if (f != null && f != _area && _inside(f)) {
      _lastInside = f;
      return; // already inside (e.g. autofocus fired)
    }
    final target = _target;
    if (target == null) return; // nothing focusable yet; autofocus may land
    target.requestFocus();
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_guard);
    _area.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FocusScope(node: _area, child: widget.child);
}

/// Bottom sheet on phones, side panel on wide screens.
Future<T?> showPanel<T>(BuildContext context,
    {required WidgetBuilder builder, double width = 400}) {
  final wide = MediaQuery.sizeOf(context).width >= 700;
  final page = ScaffoldMessenger.maybeOf(context);
  // The panel's own messenger: a page snackbar is drawn under the panel's
  // route (behind a phone's bottom sheet, under the side panel's barrier).
  Widget content(BuildContext context) => _PanelScope(
        page: page,
        child: ScaffoldMessenger(
          // passthrough: the panel keeps the constraints it had (tight width
          // and height on the side panel).
          child: Stack(fit: StackFit.passthrough, children: [
            FocusTrap(child: Builder(builder: builder)),
            const Positioned.fill(
              child: IgnorePointer(
                child: Scaffold(
                    backgroundColor: Colors.transparent,
                    body: SizedBox.shrink()),
              ),
            ),
          ]),
        ),
      );
  if (!wide) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => ConstrainedBox(
        constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: content(context),
      ),
    );
  }
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (context, _, _) => Align(
      alignment: Alignment.centerRight,
      child: Material(
        color: Palette.surface,
        child: SafeArea(
          child: SizedBox(
            width: width,
            height: double.infinity,
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: content(context),
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, a, _, child) => SlideTransition(
      position: Tween(begin: const Offset(1, 0), end: Offset.zero)
          .animate(CurvedAnimation(parent: a, curve: Curves.easeOutCubic)),
      child: child,
    ),
  );
}

class _PanelScope extends InheritedWidget {
  const _PanelScope({required this.page, required super.child});
  final ScaffoldMessengerState? page;

  @override
  bool updateShouldNotify(_PanelScope old) => page != old.page;
}

/// The messenger of the page under a [showPanel] panel (or the nearest one
/// outside a panel). Use it for a message said as the panel closes: the
/// panel's own messenger goes away with it.
ScaffoldMessengerState pageMessenger(BuildContext context) =>
    context.getInheritedWidgetOfExactType<_PanelScope>()?.page ??
    ScaffoldMessenger.of(context);

/// Where a panel's message goes now: the panel while it is open, the page once
/// it is closing (a message on a closing panel vanishes with it). [context]
/// must be mounted.
ScaffoldMessengerState panelMessenger(BuildContext context) =>
    (ModalRoute.of(context)?.isActive ?? true)
        ? ScaffoldMessenger.of(context)
        : pageMessenger(context);

/// "★ 7.8" with a real icon, so it never depends on a font having the glyph.
InlineSpan ratingSpan(double rating, {Color color = Palette.text, double size = 15}) =>
    TextSpan(children: [
      WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Icon(Icons.star_rounded, size: size, color: const Color(0xFFFFC857)),
      ),
      TextSpan(text: ' ${rating.toStringAsFixed(1)}'),
    ]);

String formatDuration(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60;
  if (h > 0) return '${h}h ${m}m';
  return '${m}m';
}

String formatClock(Duration d) {
  final h = d.inHours;
  final m = (d.inMinutes % 60).toString().padLeft(h > 0 ? 2 : 1, '0');
  final s = (d.inSeconds % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

// ---------------------------------------------------------------------------
// Menus
// ---------------------------------------------------------------------------

class SelectMenuItem {
  const SelectMenuItem({
    required this.label,
    required this.onPressed,
    this.icon,
    this.selected = false,
  });
  final String label;
  final VoidCallback onPressed;
  final IconData? icon;

  /// The current choice. Focus lands here when the menu opens.
  final bool selected;
}

/// A drop-down menu that works with a remote: opening it moves focus onto the
/// current choice (MenuAnchor alone leaves focus on the button, so the D-pad
/// keeps driving the page underneath), and closing it puts focus back on the
/// button.
class SelectMenu extends StatefulWidget {
  const SelectMenu({
    super.key,
    required this.items,
    required this.builder,
    this.alignmentOffset,
    this.onOpenChanged,
  });
  final List<SelectMenuItem> items;

  /// Builds the button. Attach [focusNode] to it and call [toggle] on press.
  final Widget Function(
      BuildContext context, FocusNode focusNode, VoidCallback toggle) builder;
  final Offset? alignmentOffset;
  final ValueChanged<bool>? onOpenChanged;

  @override
  State<SelectMenu> createState() => _SelectMenuState();
}

class _SelectMenuState extends State<SelectMenu> {
  final _button = FocusNode(debugLabel: 'menu button');
  final _controller = MenuController();
  List<FocusNode> _items = [];
  bool _open = false;

  @override
  void initState() {
    super.initState();
    _syncNodes();
  }

  @override
  void didUpdateWidget(SelectMenu old) {
    super.didUpdateWidget(old);
    _syncNodes();
  }

  void _syncNodes() {
    while (_items.length > widget.items.length) {
      _items.removeLast().dispose();
    }
    _items = [
      ..._items,
      for (var i = _items.length; i < widget.items.length; i++)
        FocusNode(debugLabel: 'menu item $i'),
    ];
  }

  @override
  void dispose() {
    _button.dispose();
    for (final n in _items) {
      n.dispose();
    }
    super.dispose();
  }

  void _focusCurrent() {
    if (_items.isEmpty) return;
    final i = widget.items.indexWhere((it) => it.selected);
    // The menu's items are built in the overlay on the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_controller.isOpen) _items[i < 0 ? 0 : i].requestFocus();
    });
  }

  void _handleOpen() {
    if (!_open && mounted) setState(() => _open = true);
    widget.onOpenChanged?.call(true);
    _focusCurrent();
  }

  void _handleClose() {
    if (_open && mounted) setState(() => _open = false);
    widget.onOpenChanged?.call(false);
  }

  void _toggle() =>
      _controller.isOpen ? _controller.close() : _controller.open();

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // On Android TV, Back while the dropdown is open closes the menu rather
      // than popping an enclosing panel or page route.
      canPop: !_open,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _controller.close();
      },
      child: MenuAnchor(
        controller: _controller,
        childFocusNode: _button,
        alignmentOffset: widget.alignmentOffset,
        onOpen: _handleOpen,
        onClose: _handleClose,
        menuChildren: [
          for (var i = 0; i < widget.items.length; i++)
            MenuItemButton(
              focusNode: _items[i],
              leadingIcon: Icon(widget.items[i].icon, size: 18),
              onPressed: widget.items[i].onPressed,
              child: Text(widget.items[i].label),
            ),
        ],
        builder: (context, _, _) => widget.builder(context, _button, _toggle),
      ),
    );
  }
}

/// Wraps a [TextField] so a TV remote can leave it: a text field keeps every
/// arrow key for its caret, so without this the D-pad is stuck inside.
/// ↑/↓ leave a one-line field ([multiline]: only from its first/last line).
/// On TV, → at the end of the text and ← at its start move on too, which is
/// how the remote reaches a field's suffix button (📱 type on your phone).
class RemoteTextField extends StatelessWidget {
  const RemoteTextField({super.key, required this.child, this.multiline});
  final Widget child;

  /// For a multi-line field: ↑/↓ only leave it from the first / last line,
  /// so a keyboard can still move between lines.
  final TextEditingController? multiline;

  TextEditingController? get _controller =>
      multiline ?? (child is TextField ? (child as TextField).controller : null);

  bool _atEdge(TraversalDirection dir) {
    final c = _controller;
    if (c == null) return true;
    final caret = c.selection.isValid ? c.selection.extentOffset : c.text.length;
    final at = caret.clamp(0, c.text.length);
    return switch (dir) {
      TraversalDirection.up =>
        multiline == null || !c.text.substring(0, at).contains('\n'),
      TraversalDirection.down =>
        multiline == null || !c.text.substring(at).contains('\n'),
      TraversalDirection.left => c.selection.isCollapsed && at == 0,
      TraversalDirection.right =>
        c.selection.isCollapsed && at == c.text.length,
    };
  }

  @override
  Widget build(BuildContext context) {
    final tv = ProviderScope.containerOf(context, listen: false).read(tvProvider);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        if (event is KeyUpEvent) return KeyEventResult.ignored;
        final dir = switch (event.logicalKey) {
          LogicalKeyboardKey.arrowDown => TraversalDirection.down,
          LogicalKeyboardKey.arrowUp => TraversalDirection.up,
          LogicalKeyboardKey.arrowLeft when tv => TraversalDirection.left,
          LogicalKeyboardKey.arrowRight when tv => TraversalDirection.right,
          _ => null,
        };
        // Only while the text itself has focus (not the suffix button). Detect
        // it by the EditableText widget ancestor, never the focus node's
        // debugLabel: Flutter sets that label to null in release builds
        // (`kReleaseMode`), so the old check was always false on a release APK —
        // the directional hop never fired and every field trapped the D-pad
        // (field→field and field→button navigation dead on the TVs). The suffix
        // "type on phone" button is a sibling of the editable, not a descendant,
        // so it still reads as not-in-text.
        final primary = FocusManager.instance.primaryFocus;
        final inText =
            primary?.context?.findAncestorWidgetOfExactType<EditableText>() !=
                null;
        if (dir == null || !inText || !_atEdge(dir)) {
          return KeyEventResult.ignored;
        }
        // inText true ⇒ primary is non-null (the chain above reached a widget).
        return primary!.focusInDirection(dir)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: child,
    );
  }
}

/// ⓘ at the end of a song row: opens the song's own page (details, Play,
/// Playlists, Manage) — e.g. to add one song of an album to a playlist, where
/// the album's own Playlists button adds them all. Right from the row on TV.
class SongDetailsButton extends StatelessWidget {
  const SongDetailsButton({super.key, required this.song});
  final MediaItem song;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'Song details',
        icon: const Icon(Icons.info_outline, color: Palette.muted),
        onPressed: () => openItem(context, song),
      );
}
