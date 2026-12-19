import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../net/fetch.dart';
import '../providers/m3u.dart';

/// IPTV-Org keeps several links for some channels, but the lists the free packs load carry only
/// one per channel: the one with the highest resolution, even when it has stopped working
/// (Press TV, December 2026: its 720p link was dead while a working one sat in IPTV-Org's files).
/// IPTV-Org also publishes "raw" lists, one per country file, that keep every link. When an
/// IPTV-Org channel fails, this finds that channel's other links there.
class IptvOrgLinks {
  static const _raw = 'https://iptv-org.github.io/iptv/raw/';
  static final _cache = <String, (DateTime, List<M3uEntry>)>{};
  static final _country = RegExp(r'\.([a-z]{2})(?:@|$)', caseSensitive: false);

  /// Whether an account's playlist address is one of IPTV-Org's lists.
  static bool isIptvOrg(String listUrl) => Uri.tryParse(listUrl)?.host == 'iptv-org.github.io';

  /// The other links IPTV-Org has for channel [tvgId] ("PressTV.ir@SD"): the same feed first,
  /// then the channel's other feeds. Leaves out the links in [skip].
  static Future<List<M3uEntry>> alternates(String tvgId, Set<String> skip) async {
    final cc = _country.firstMatch(tvgId)?.group(1)?.toLowerCase();
    if (cc == null) return const [];
    final list = await _load(cc);
    final id = tvgId.toLowerCase();
    final channel = id.split('@').first;
    final same = list.where((e) => e.tvgId.toLowerCase() == id);
    final other = list.where((e) => e.tvgId.toLowerCase() != id && e.tvgId.toLowerCase().split('@').first == channel);
    final seen = <String>{...skip};
    return [
      for (final e in [...same, ...other])
        if (seen.add(e.url)) e,
    ];
  }

  /// A country's raw list, kept for 12 hours (10 minutes when it didn't load).
  static Future<List<M3uEntry>> _load(String cc) async {
    final hit = _cache[cc];
    if (hit != null) {
      final age = DateTime.now().difference(hit.$1);
      if (age < (hit.$2.isEmpty ? const Duration(minutes: 10) : const Duration(hours: 12))) return hit.$2;
    }
    try {
      final text = await fetchText(Uri.parse('$_raw$cc.m3u'), timeout: const Duration(seconds: 20));
      final list = await Isolate.run(() => parseM3u(text)); // the US list is thousands of links
      _cache[cc] = (DateTime.now(), list);
      debugPrint('[iptv-org] loaded the "$cc" list of backup links: ${list.length} links');
      return list;
    } catch (e) {
      debugPrint('[iptv-org] could not load the "$cc" list of backup links: $e');
      _cache[cc] = (DateTime.now(), const []);
      return const [];
    }
  }
}
