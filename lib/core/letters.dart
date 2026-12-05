import 'backend.dart';
import 'models.dart';

/// The A–Z column's entries, in list order: '#' (digits, symbols, other
/// scripts) first, then A–Z.
const List<String> letterKeys = [
  '#', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
  'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
];

/// The column letter [title] sorts under: its first character (after
/// spaces), capitalized, accents folded; anything not A–Z is '#'. A
/// leading bracket, quote or dot counts as '#' too: servers sort those
/// before the digits (Plex's own jump bar files them under #), and the
/// letter search needs the rule to agree with the server's order.
String letterOfTitle(String title) {
  final t = title.trimLeft();
  if (t.isEmpty) return '#';
  final c = MediaBackend.foldAccent(
      String.fromCharCode(t.runes.first).toUpperCase());
  final u = c.length == 1 ? c.codeUnitAt(0) : 0;
  return u >= 65 && u <= 90 ? c : '#';
}

/// The column letter of [item], by the name its server sorts on; without
/// one, its title minus a leading "The ".
String letterOf(MediaItem item) {
  final sort = item.sortName ?? item.sortTitle;
  if (sort != null && sort.trim().isNotEmpty) return letterOfTitle(sort);
  final t = item.title.trimLeft();
  return letterOfTitle(
      t.length > 4 && t.toUpperCase().startsWith('THE ') ? t.substring(4) : t);
}

/// Reads [count] items of a title-ordered list from [start].
typedef ReadItems = Future<List<MediaItem>> Function(int start, int count);

/// Where [letter] sits in list order: head '#' 0, A–Z 1…26, and '#' items
/// after Z (other scripts, which Plex sorts last) 27.
int letterRank(String letter, {required bool tail}) =>
    letter == '#' ? (tail ? 27 : 0) : letterKeys.indexOf(letter);

/// The index of the first item in a title-ordered list of [total] whose
/// rank is at least [letter]'s: where the letter starts, or (an empty
/// letter) where the next one does; [total] when nothing follows.
///
/// [estimate] is the server's "sorts before" count. It's confirmed by
/// reading [window] items either side; when it's off (Plex albums) or
/// missing, a binary search of single-item reads finds the boundary.
Future<int> findLetterStart(
  String letter, {
  required int total,
  required int? estimate,
  required ReadItems read,
  int window = 60,
}) async {
  if (letter == '#' || total <= 0) return 0;
  final target = letterRank(letter, tail: false);
  final known = <int, MediaItem>{};
  Future<void> fetch(int start, int count) async {
    final got = await read(start, count);
    for (var i = 0; i < got.length; i++) {
      known[start + i] = got[i];
    }
  }

  // The '#' head ends at the first lettered item; '#' items after it are
  // the tail. Usually the first read finds it.
  var headEnd = 0;
  for (;; headEnd++) {
    if (headEnd >= total) return total;
    if (!known.containsKey(headEnd)) {
      final before = known.length;
      await fetch(headEnd, window * 2);
      if (known.length == before) return total; // the server's total was off
    }
    if (letterOf(known[headEnd]!) != '#') break;
  }
  int rank(int i) {
    final l = letterOf(known[i]!);
    return letterRank(l, tail: i > headEnd);
  }

  // What's been read narrows [lo, hi): everything below lo ranks under the
  // letter, hi ranks at or above it.
  var lo = headEnd, hi = total;
  void narrow() {
    for (final i in known.keys) {
      if (i < headEnd) continue;
      if (rank(i) < target) {
        if (i + 1 > lo) lo = i + 1;
      } else if (i < hi) {
        hi = i;
      }
    }
  }

  narrow();
  if (lo < hi && estimate != null) {
    final from = (estimate - window).clamp(0, total - 1);
    await fetch(from, window * 2 + 1);
    narrow();
  }
  while (lo < hi) {
    final mid = (lo + hi) ~/ 2;
    if (!known.containsKey(mid)) {
      await fetch(mid, 1);
      if (!known.containsKey(mid)) {
        hi = mid; // past the real end of the list
        continue;
      }
    }
    if (rank(mid) < target) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  // A server whose order disagrees with the letter rule can leave lo past
  // hi: hi is still an item at or after the letter.
  return lo < hi ? lo : hi;
}
