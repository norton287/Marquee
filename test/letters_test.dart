import 'package:flutter_test/flutter_test.dart';
import 'package:marquee/core/jellyfin.dart';
import 'package:marquee/core/letters.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/plex.dart';

MediaItem _item(String title, {String? sortTitle, String? sortName}) => MediaItem(
    serverId: 's', id: title, kind: MediaKind.album, title: title,
    sortTitle: sortTitle, sortName: sortName);

void main() {
  group('letter rule', () {
    test('first letter, punctuation skipped, accents folded, the rest under #', () {
      expect(letterOfTitle('Beatles'), 'B');
      expect(letterOfTitle('R.E.M.'), 'R');
      expect(letterOfTitle('élan'), 'E');
      expect(letterOfTitle('...And Justice for All'), 'A');
      expect(letterOfTitle('  "Heroes"'), 'H');
      expect(letterOfTitle('2Pac'), '#');
      expect(letterOfTitle('東京事変'), '#');
      expect(letterOfTitle(''), '#');
    });

    test("an item goes by the server's sort name", () {
      expect(letterOf(_item('The Beatles')), 'B');
      expect(letterOf(_item('The Beatles', sortName: 'beatles')), 'B');
      expect(letterOf(_item('The The', sortTitle: 'The')), 'T');
    });

    test('the column order', () {
      expect(letterKeys.length, 27);
      expect(letterKeys.first, '#');
      expect(letterKeys[1], 'A');
      expect(letterKeys.last, 'Z');
    });

    test('Plex and Jellyfin keep the sort name', () {
      final plex = PlexBackend(const ServerConfig(
          id: 'p', kind: ServerKind.plex, name: 'P', baseUrl: 'http://h', token: 't'));
      expect(plex.parse({'ratingKey': '1', 'type': 'album', 'title': 'The Wall',
          'titleSort': 'Wall'}).sortName, 'Wall');
      final jf = JellyfinBackend(const ServerConfig(
          id: 'j', kind: ServerKind.jellyfin, name: 'J', baseUrl: 'http://h',
          token: 't', userId: 'u'));
      final a = jf.parse({'Id': '1', 'Type': 'MusicAlbum', 'Name': 'The Wall',
          'SortName': 'wall'});
      expect(a.sortName, 'wall');
      expect(a.sortTitle, isNull);
    });
  });
}
