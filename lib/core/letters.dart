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
/// one, its title as it is (Plex sorts an item with no `titleSort` by its
/// plain title: "The Buggles" under T, checked on the owner's PMS).
String letterOf(MediaItem item) {
  final sort = item.sortName ?? item.sortTitle;
  return letterOfTitle(
      sort != null && sort.trim().isNotEmpty ? sort : item.title);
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

  // Two neighbours read together tell the boundary without knowing where
  // the '#' head ends: a '#' just before a lettered item is the head, a
  // '#' just after one is the tail (after Z).
  // Of several matches (a stray symbol-led title inside a letter makes a
  // false one), the one nearest the estimate.
  int? boundary() {
    final found = <int>[];
    for (final j in known.keys) {
      final b = known[j]!, a = known[j - 1];
      final lb = letterOf(b);
      // The very first item: nothing before it.
      if (j == 0 && lb != '#' && letterRank(lb, tail: false) >= target) {
        found.add(0);
      }
      // The last item is still before the letter: it starts at the end.
      if (j == total - 1 && lb != '#' && letterRank(lb, tail: false) < target) {
        found.add(total);
      }
      if (a == null) continue;
      final la = letterOf(a);
      if (la == '#' && lb == '#') continue;
      final ra = la == '#' ? 0 : letterRank(la, tail: false);
      final rb = lb == '#' ? 27 : letterRank(lb, tail: false);
      if (ra < target && target <= rb) found.add(j);
    }
    if (found.isEmpty) return null;
    final near = estimate ?? 0;
    found.sort((x, y) => (x - near).abs().compareTo((y - near).abs()));
    return found.first;
  }

  // The estimate (or one off: Plex albums), then 60 either side; only then
  // the full search.
  if (estimate != null) {
    await fetch((estimate - 2).clamp(0, total - 1), 5);
    if (boundary() case final j?) return j;
    await fetch((estimate - window).clamp(0, total - 1), window * 2 + 1);
    if (boundary() case final j?) return j;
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
