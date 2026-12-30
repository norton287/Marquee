import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:marquee/core/models.dart';
import 'package:marquee/core/plex.dart';

class FakeList {
  FakeList(this.title, this.keys,
      {this.type = 'video', this.content, this.section});
  final String title;
  final List<String> keys;
  final String type;
  final String? content;
  final String? section;
}

/// Enough of a Plex server for playlist copy and restore: items, playlists,
/// batched writes that drop repeats, and keys a profile can't see (omitted
/// from reads but accepted by writes, as the real server does).
class FakePlex {
  FakePlex({this.machineId = 'machine'});

  final String machineId;
  final items = <String, Map<String, dynamic>>{};
  final unseen = <String>{};
  final lists = <String, FakeList>{};
  final sections = <String, String>{'1': 'movie', '3': 'artist'};
  final gets = <String>[];
  final writes = <String>[];
  int? failPutsAfter;
  bool refuseSmart = false;
  List<String> smartResult = [];
  int _next = 100;
  int _puts = 0;

  void addItems(Iterable<String> keys) {
    for (final k in keys) {
      item(k, title: 'Movie $k');
    }
  }

  void item(String key,
      {required String title,
      String? guid,
      String type = 'movie',
      String? parent,
      String? grandparent,
      int? year,
      int? index,
      int? parentIndex}) {
    items[key] = {
      'ratingKey': key,
      'type': type,
      'title': title,
      'guid': guid ?? 'plex://$type/$key',
      'parentTitle': ?parent,
      'grandparentTitle': ?grandparent,
      'year': ?year,
      'index': ?index,
      'parentIndex': ?parentIndex,
    };
  }

  void playlist(String id, String title, List<String> keys,
      {String type = 'video', String? content, String? section}) {
    addItems(keys.where((k) => !items.containsKey(k)));
    lists[id] = FakeList(title, [...keys],
        type: type, content: content, section: section);
  }

  Map<String, dynamic> _head(String id) {
    final l = lists[id]!;
    return {
      'ratingKey': id,
      'type': 'playlist',
      'title': l.title,
      'playlistType': l.type,
      'smart': l.content != null,
      'leafCount': l.keys.length,
      'content': ?l.content,
      'librarySectionID': ?l.section,
    };
  }

  List<String> _uriKeys(String uri) => uri.split('/').last.split(',');

  PlexBackend backend({Set<String> hidden = const {}, String token = 't'}) {
    final dio = Dio(BaseOptions(baseUrl: 'http://plex'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
      final path = o.path;
      final q = o.queryParameters;
      void ok(Map<String, dynamic> container) => h.resolve(Response(
          requestOptions: o,
          statusCode: 200,
          data: jsonDecode(jsonEncode({'MediaContainer': container}))
              as Map<String, dynamic>));
      void list(Iterable<Map<String, dynamic>> m) => ok({'Metadata': [...m]});
      void fail(int code) => h.reject(DioException(
          requestOptions: o,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: o, statusCode: code)));
      Iterable<Map<String, dynamic>> visible(Iterable<String> keys) => [
            for (final k in keys)
              if (items.containsKey(k) && !unseen.contains(k)) items[k]!
          ];

      final parts = path.split('/').where((s) => s.isNotEmpty).toList();
      if (o.method == 'GET') {
        gets.add(path);
        if (path == '/identity') return ok({'machineIdentifier': machineId});
        if (path == '/playlists') return list(lists.keys.map(_head));
        if (parts.first == 'playlists' && parts.length == 2) {
          return list([_head(parts[1])]);
        }
        if (parts.first == 'playlists') {
          return list([
            for (final k in lists[parts[1]]!.keys)
              if (items[k] != null) items[k]!
          ]);
        }
        if (path == '/library/sections') {
          return ok({
            'Directory': [
              for (final s in sections.entries)
                {'key': s.key, 'type': s.value, 'title': 'Library ${s.key}'}
            ]
          });
        }
        if (path == '/library/all') {
          return list(items.values.where((m) => q['guid'] != null
              ? m['guid'] == q['guid']
              : '${m['title']}'
                  .toLowerCase()
                  .contains('${q['title']}'.toLowerCase())));
        }
        if (path.startsWith('/library/metadata/')) {
          final found = visible(parts.last.split(','));
          return found.isEmpty ? fail(404) : list(found);
        }
        return fail(404);
      }

      writes.add('${o.method} $path');
      if (o.method == 'POST') {
        final smart = '${q['smart']}' == '1';
        if (smart && refuseSmart) return fail(400);
        final id = '${_next++}';
        lists[id] = FakeList(
            '${q['title']}',
            smart ? [...smartResult] : {..._uriKeys('${q['uri']}')}.toList(),
            type: '${q['type']}',
            content: smart ? '${q['uri']}' : null);
        return list([_head(id)]);
      }
      if (o.method == 'PUT') {
        if (failPutsAfter != null && _puts++ >= failPutsAfter!) {
          return fail(500);
        }
        final l = lists[parts[1]]!;
        for (final k in _uriKeys('${q['uri']}')) {
          if (!l.keys.contains(k)) l.keys.add(k);
        }
        return ok({});
      }
      if (o.method == 'DELETE') {
        lists.remove(parts[1]);
        return ok({});
      }
      return fail(404);
    }));
    return PlexBackend(
        ServerConfig(
            id: 'plex-$machineId',
            kind: ServerKind.plex,
            name: 'Plex',
            baseUrl: 'http://plex',
            token: token,
            machineId: machineId),
        dio: dio)
      ..hiddenLibraries = hidden;
  }
}
