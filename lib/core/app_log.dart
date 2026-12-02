import 'package:flutter/foundation.dart';

/// Keeps the last 3,000 log lines in memory so they can be copied from Settings.
/// Logins are hidden as lines are recorded, whatever shape the link has (see [mask]).
class AppLog {
  static const _max = 3000;
  static final _lines = <String>[];

  // Any link: scheme://... up to a space or a quote.
  static final _link = RegExp(r'''[a-z][a-z0-9+.\-]*://[^\s"'<>]+''', caseSensitive: false);
  static final _trailing = RegExp(r'[.,;:!?)\]}]+$');
  static final _digits = RegExp(r'^\d+$');
  // Link folders that never carry a login, so they stay readable.
  static const _plainParts = {
    'live', 'movie', 'movies', 'series', 'hls', 'timeshift', 'play', 'c', 'r', 'ch', 'server',
    'stalker_portal', 'portal', 'iptv', 'playlist', 'playlists', 'countries', 'categories',
    'languages', 'main', 'master', 'refs', 'heads',
  };
  // Link settings (after the ?) that never carry a login; every other value is hidden.
  static const _plainKeys = {
    'action', 'type', 'extension', 'output', 'format', 'jshttprequest', 'p', 'page', 'genre',
    'category', 'category_id', 'stream', 'stream_id', 'ch_id', 'series', 'series_id', 'vod_id',
    'movie_id', 'season_id', 'episode_id', 'sortby', 'search', 'hd', 'fav', 'period',
  };
  // Outside links too: key=value pairs that are logins or device ids, MACs, and bearer tokens.
  static final _keyCreds = RegExp(
      r'\b((?:username|password|pass|mac|play_token|token|sn|sn2|serial|device_id|device_id2|signature|auth)=)[^&\s;"]+',
      caseSensitive: false);
  static final _mac = RegExp(r'\b(?:[0-9A-Fa-f]{2}[:-]){4}([0-9A-Fa-f]{2}[:-][0-9A-Fa-f]{2})\b');
  static final _bearer = RegExp(r'''(bearer\s+)[^\s"',;]+''', caseSensitive: false);

  /// Hides logins in [m]. In every link: a login before the server name, every folder between
  /// the server name and the last part (except plain words like live or movie), the last part
  /// when it isn't a file name or a number, and every value after the ? except harmless ones.
  /// Elsewhere: username=, password=, mac=, token= and similar values, MAC addresses (all but
  /// the last two pairs, which account names already show) and bearer tokens.
  /// http://server:8080/user/pass/123.ts -> http://server:8080/***/***/123.ts
  static String mask(String m) => m
      .replaceAllMapped(_link, (x) => _maskLink(x[0]!))
      .replaceAllMapped(_keyCreds, (x) => '${x[1]}***')
      .replaceAllMapped(_mac, (x) => '**:**:**:**:${x[1]}')
      .replaceAllMapped(_bearer, (x) => '${x[1]}***');

  static String _maskLink(String link) {
    // A link at the end of a sentence keeps its period outside.
    final end = _trailing.firstMatch(link)?[0] ?? '';
    var rest = link.substring(0, link.length - end.length);
    final cut = rest.indexOf('://') + 3;
    final out = StringBuffer(rest.substring(0, cut));
    rest = rest.substring(cut);
    var fragment = '';
    final hash = rest.indexOf('#');
    if (hash >= 0) {
      fragment = '#***';
      rest = rest.substring(0, hash);
    }
    String? query;
    final q = rest.indexOf('?');
    if (q >= 0) {
      query = rest.substring(q + 1);
      rest = rest.substring(0, q);
    }
    final slash = rest.indexOf('/');
    var host = slash < 0 ? rest : rest.substring(0, slash);
    final at = host.lastIndexOf('@');
    if (at >= 0) host = '***@${host.substring(at + 1)}';
    out.write(host);
    if (slash >= 0) {
      final parts = rest.substring(slash + 1).split('/');
      for (var i = 0; i < parts.length; i++) {
        final p = parts[i];
        final last = i == parts.length - 1;
        final keep = p.isEmpty ||
            _plainParts.contains(p.toLowerCase()) ||
            (last && (p.contains('.') || _digits.hasMatch(p)));
        out
          ..write('/')
          ..write(keep ? p : '***');
      }
    }
    if (query != null) {
      out
        ..write('?')
        ..write(query.split('&').map((kv) {
          final eq = kv.indexOf('=');
          final key = eq < 0 ? kv : kv.substring(0, eq);
          if (kv.isEmpty || _plainKeys.contains(key.toLowerCase())) return kv;
          return eq < 0 ? '***' : '$key=***';
        }).join('&'));
    }
    return '$out$fragment$end';
  }

  static void start() {
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) add(message);
      // The Terminal gets the masked line too, so a pasted log never carries a working link.
      original(message == null ? null : mask(message), wrapWidth: wrapWidth);
    };
  }

  static void add(String m) {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final clean = mask(m);
    _lines.add('${two(t.hour)}:${two(t.minute)}:${two(t.second)} $clean');
    if (_lines.length > _max) _lines.removeRange(0, _lines.length - _max);
  }

  static int get count => _lines.length;

  static String text({int? last}) {
    final l = (last == null || last >= _lines.length) ? _lines : _lines.sublist(_lines.length - last);
    return l.join('\n');
  }

  static void clear() => _lines.clear();
}
