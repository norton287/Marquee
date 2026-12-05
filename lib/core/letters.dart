import 'backend.dart';
import 'models.dart';

/// The A–Z column's entries, in list order: '#' (digits, symbols, other
/// scripts) first, then A–Z.
const List<String> letterKeys = [
  '#', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
  'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
];

final _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// The column letter [title] sorts under: its first letter or digit
/// (servers skip leading punctuation when sorting), capitalized, accents
/// folded; anything not A–Z is '#'.
String letterOfTitle(String title) {
  final at = title.indexOf(_letterOrDigit);
  if (at < 0) return '#';
  final c = MediaBackend.foldAccent(
      String.fromCharCode(title.substring(at).runes.first).toUpperCase());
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
