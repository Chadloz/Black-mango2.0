import 'dart:convert';

class M3uEntry {
  final String name;
  final String group;
  final String logo;
  final String url;

  /// The list's id for the channel and feed (IPTV-Org: "PressTV.ir@SD"). Empty if it has none.
  final String tvgId;

  /// Hints some lists give for a link: the identity to play it with (often a web browser's), and
  /// the website to say sent you. Some servers refuse a player that doesn't send them.
  final String userAgent;
  final String referrer;

  const M3uEntry(this.name, this.group, this.logo, this.url, {this.tvgId = '', this.userAgent = '', this.referrer = ''});

  /// What gets saved with the channel for playing it later (the item's extra info), or null.
  String? get extra => PlayHints(ua: userAgent, ref: referrer, tvg: tvgId).toExtra();
}

/// The play hints saved with a channel from an M3U list.
class PlayHints {
  final String ua;
  final String ref;
  final String tvg;
  const PlayHints({this.ua = '', this.ref = '', this.tvg = ''});

  static const none = PlayHints();

  /// Reads them back from an item's extra info. Other kinds of extra info (Stalker commands,
  /// movie details) have none of these keys, so they read as no hints.
  static PlayHints of(String? extra) {
    if (extra == null || !extra.contains('"')) return none;
    try {
      final m = jsonDecode(extra);
      if (m is! Map) return none;
      return PlayHints(ua: '${m['ua'] ?? ''}', ref: '${m['ref'] ?? ''}', tvg: '${m['tvg'] ?? ''}');
    } catch (_) {
      return none;
    }
  }

  String? toExtra() => ua.isEmpty && ref.isEmpty && tvg.isEmpty
      ? null
      : jsonEncode({if (ua.isNotEmpty) 'ua': ua, if (ref.isNotEmpty) 'ref': ref, if (tvg.isNotEmpty) 'tvg': tvg});
}

final _attrRe = RegExp(r'([\w-]+)="([^"]*)"');
final _controlRe = RegExp(r'[\x00-\x1f\x7f]');

// The display name is everything after the first comma that isn't inside quotes.
String _extinfName(String line) {
  var inQuote = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (ch == '"') inQuote = !inQuote;
    if (ch == ',' && !inQuote) return line.substring(i + 1).trim();
  }
  return '';
}

String _decode(String v) {
  try {
    return Uri.decodeComponent(v);
  } catch (_) {
    return v;
  }
}

List<M3uEntry> parseM3u(String text) {
  final out = <M3uEntry>[];
  String? name;
  var group = '';
  var logo = '';
  var tvgId = '';
  var ua = '';
  var ref = '';
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTINF')) {
      name = _extinfName(line);
      group = '';
      logo = '';
      tvgId = '';
      ua = '';
      ref = '';
      for (final m in _attrRe.allMatches(line)) {
        final k = m.group(1)!.toLowerCase();
        final v = m.group(2)!;
        if (k == 'group-title') group = v;
        if (k == 'tvg-logo') logo = v;
        if (k == 'tvg-id') tvgId = v.trim();
        if (k == 'http-user-agent') ua = v.trim();
        if (k == 'http-referrer' || k == 'http-referer') ref = v.trim();
        if (k == 'tvg-name' && (name == null || name.isEmpty)) name = v;
      }
    } else if (line.startsWith('#EXTGRP:')) {
      if (group.isEmpty) group = line.substring(8).trim();
    } else if (line.toUpperCase().startsWith('#EXTVLCOPT:')) {
      // VLC options some lists give per link: who to say we are, and which website sent us.
      final opt = line.substring(11);
      final eq = opt.indexOf('=');
      if (eq > 0) {
        final k = opt.substring(0, eq).trim().toLowerCase();
        final v = opt.substring(eq + 1).trim();
        if (k == 'http-user-agent') ua = v;
        if (k == 'http-referrer' || k == 'http-referer') ref = v;
      }
    } else if (!line.startsWith('#') && name != null) {
      var url = line;
      // Kodi-style hints after a "|": link|User-Agent=...&Referer=...
      final bar = url.indexOf('|');
      if (bar > 0) {
        for (final pair in url.substring(bar + 1).split('&')) {
          final eq = pair.indexOf('=');
          if (eq <= 0) continue;
          final k = pair.substring(0, eq).trim().toLowerCase();
          final v = _decode(pair.substring(eq + 1).trim());
          if (k == 'user-agent') ua = v;
          if (k == 'referer' || k == 'referrer') ref = v;
        }
        url = url.substring(0, bar).trim();
      }
      // A space or a control character inside a link breaks it: send spaces the way links
      // spell them (%20) and drop the rest.
      url = url.replaceAll(' ', '%20').replaceAll(_controlRe, '');
      out.add(M3uEntry(name.isEmpty ? 'Unknown' : name, group, logo, url, tvgId: tvgId, userAgent: ua, referrer: ref));
      name = null;
    }
  }
  return out;
}

/// Xtream-style links reveal the type: /movie/... and /series/...
String kindFromUrl(String url) {
  final l = url.toLowerCase();
  if (l.contains('/movie/')) return 'movie';
  if (l.contains('/series/')) return 'series';
  return 'live';
}
