import 'track_memory.dart';
import 'vod_failover.dart';
import 'ts_relay.dart';
import 'live_buffer.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import '../history/history_service.dart';
import '../catalog/catalog_service.dart';
import '../prefs.dart';
import 'server_health.dart';
import 'package:drift/drift.dart' show Value;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../storage/database.dart';
import '../accounts/account_repository.dart';
import '../net/fetch.dart';
import '../catalog/details.dart';
import '../providers/stalker.dart';
import '../providers/m3u.dart';
import '../catalog/iptv_org_links.dart';
import '../startup_log.dart';

/// One shared mpv player for the whole app.
class PlaybackService {
  final AccountRepository accounts;

  /// Set by Services at startup.
  HistoryService? history;
  CatalogService? catalog;
  ServerHealth? health;
  int _openFailsInRow = 0; // reconnects that failed to open at all
  int _busyInRow = 0; // reconnects refused with 403 (account already in use)
  final Set<String> _triedAccounts = {};
  final Set<String> _triedHosts = {}; // servers that already failed for this pick
  final Set<String> _triedLinks = {}; // M3U links already tried for this pick (IPTV-Org backups)
  final Map<String, bool> _freeList = {}; // account id -> one of the free channel lists
  final Map<String, String> _listUrl = {}; // account id -> its M3U list's address
  final handedOff = ValueNotifier<bool>(false); // playing in VLC instead
  final subsVisible = ValueNotifier<bool>(false);
  double _lastVolume = 100;
  /// The channel you actually picked, when failover switched to a backup (for highlighting).
  Item? failoverOrigin;

  PlaybackService(this.accounts) {
    _applyStartupPrefs();
    TsRelay.onJumps = _onJumps; // a provider that keeps cutting the stream and losing footage
    TsRelay.onDrop = _onDrop; // a provider that keeps dropping the connection: room for more cushion
    // Stalker portals drop sessions that stop checking in: check in every 2 minutes while playing.
    Timer.periodic(const Duration(minutes: 2), (_) => _stalkerKeepAlive());
    // Every minute of smooth live watching counts toward easing a channel's extra buffer back down.
    Timer.periodic(const Duration(minutes: 1), (_) => _bufferTick());
    // Save movie/episode progress every 10 seconds while playing.
    Timer.periodic(const Duration(seconds: 10), (_) {
      final cur = current.value;
      if (cur != null && cur.kind != 'live' && player.state.playing) _saveProgress();
    });
    // Print mpv's network events (reconnects, drops, timeouts) to the Terminal.
    player.stream.log.listen((l) {
      final t = l.text.toLowerCase();
      if (t.contains('http error 403')) _last403 = DateTime.now();
      if (t.contains('failed to resolve hostname')) _lastNoServer = DateTime.now();
      final hm = RegExp(r'http error (\d{3})').firstMatch(t);
      if (hm != null) {
        _lastHttpCode = int.tryParse(hm.group(1)!);
        _lastHttpAt = DateTime.now();
      }
      if (t.contains('empty segment')) return; // normal for ad-spliced free channels
      if (t.contains('reconnect') || t.contains('http') || t.contains('end of file') || t.contains('timeout') || t.contains('eof') || t.contains('resolve')) {
        debugPrint('[mpv] ${l.prefix}: ${l.text.trim()}');
      }
    });
    // Live channels never truly end. If one does, the provider dropped it: reconnect.
    player.stream.completed.listen((done) {
      if (done) _onDropped('ended');
    });
    // Only real failures count. Decoding hiccups like "Error decoding audio" are normal in the
    // first moments of a live stream and mpv recovers on its own. Reopening for them restarts
    // the connection for nothing (and trips one-connection limits).
    player.stream.error.listen((e) {
      final t = e.toLowerCase();
      final fatal = t.contains('failed to open') ||
          t.contains('failed to recognize') ||
          t.contains('loading failed') ||
          t.contains('no video or audio');
      if (fatal) {
        _onDropped('error: $e');
      } else {
        debugPrint('[playback] ignored non-fatal: $e');
      }
    });
    // Once playback passes one second, the stream counts as started.
    player.stream.position.listen((p) {
      if (p > const Duration(seconds: 1) && !_started) {
        _started = true;
        _openFailsInRow = 0;
        reconnecting.value = null; // a working stream never keeps an old warning
        _logTracks();
        _vodRetries = 0;
        _afterVodStart();
        _ensureWatchers();
        _startFreezeWatch();
        _refreshActiveTracks();
        final h = Uri.tryParse(_lastUrl ?? '')?.host ?? '';
        if (h.isNotEmpty) health?.ok(h);
      }
    });
    // Clear the reconnect badge once video is flowing again.
    player.stream.buffering.listen((b) {
      if (b) _onStall();
      if (!b && player.state.playing && !_reconnectPending) {
        reconnecting.value = null;
        _openFailsInRow = 0;
        _busyInRow = 0;
        _noVideoReconnects = 0; // video is flowing again
      }
    });
  }

  final Player player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn, libass: true));
  late final VideoController controller = () {
    // Timed for the log: on Windows this is where the picture surface is set up with the graphics card.
    final sw = Stopwatch()..start();
    StartupLog.doing('create the video surface');
    final c = VideoController(player);
    debugPrint('[startup] video surface created: ${sw.elapsedMilliseconds} ms');
    return c;
  }();

  /// What's playing right now (null = nothing).
  final current = ValueNotifier<Item?>(null);

  /// Reconnect status for the UI (null = all good).
  final reconnecting = ValueNotifier<String?>(null);

  // Passwords cached in memory only, never written anywhere.
  final _passCache = <String, String>{};

  String? _lastUrl;
  bool _started = false; // true once the stream has actually played
  DateTime? _last403;
  DateTime? _lastNoServer; // the stream's server name didn't resolve (it doesn't exist, or no internet)
  int? _lastHttpCode; // last HTTP error status seen (404, 502...)

  /// Logs the stream's tracks once it starts, e.g. to diagnose a silent channel.
  Future<void> _logTracks() async {
    try {
      final np = player.platform as NativePlayer;
      final n = int.tryParse(await _getP(np, 'track-list/count')) ?? 0;
      final parts = <String>[];
      for (var i = 0; i < n && i < 12; i++) {
        final type = await _getP(np, 'track-list/$i/type');
        if (type == 'sub') continue;
        final codec = await _getP(np, 'track-list/$i/codec');
        final lang = await _getP(np, 'track-list/$i/lang');
        final sel = await _getP(np, 'track-list/$i/selected');
        final ch = type == 'audio' ? await _getP(np, 'track-list/$i/demux-channel-count') : '';
        parts.add('$type $codec${lang.isNotEmpty ? ' [$lang]' : ''}${ch.isNotEmpty ? ' ${ch}ch' : ''}${sel == 'yes' ? ' *' : ''}');
      }
      final vol = await _getP(np, 'volume');
      final mute = await _getP(np, 'mute');
      debugPrint('[tracks] ${parts.join(' | ')}  (volume $vol, mute $mute)');
    } catch (e) {
      debugPrint('[tracks] could not read: $e');
    }
  }
  DateTime? _lastHttpAt;
  bool _shuttingDown = false; // a server just refused us (often the one-connection limit)
  int _startRetries = 0;
  bool _reconnectPending = false;
  final List<DateTime> _recentReconnects = [];
  static const _maxReconnects = 8;

  /// Builds the play link at play time, so Xtream passwords stay in the Keychain.
  /// Stalker asks the portal for a fresh link every time (they expire within minutes).
  Future<String> urlFor(Item item) async {
    if (item.url.isNotEmpty) return item.url;
    final acct = await accounts.get(item.accountId);
    if (acct == null) throw BMError('That account no longer exists.');
    _types[acct.id] = acct.type;
    if (acct.type == 'stalker') {
      final x = stalkerExtra(item.extra);
      final cmd = '${x['cmd'] ?? ''}';
      if (cmd.isEmpty) throw BMError('This title has no portal link saved. Reload the account or reopen its category.');
      final s = StalkerHub.of(acct);
      if (item.kind == 'live') return s.liveLink(cmd, channelId: item.streamId);
      // Movies play from their own command; an episode is its season's command plus the episode number.
      return s.vodLink(cmd, episode: '${x['series'] ?? ''}');
    }
    final pass = _passCache[acct.id] ??= (await accounts.password(acct.id) ?? '');
    final u = Uri.encodeComponent(acct.username);
    final p = Uri.encodeComponent(pass);
    switch (item.kind) {
      case 'movie':
        return '${acct.server}/movie/$u/$p/${item.streamId}.${item.ext.isEmpty ? 'mp4' : item.ext}';
      case 'episode':
        return '${acct.server}/series/$u/$p/${item.streamId}.${item.ext.isEmpty ? 'mkv' : item.ext}';
      case 'series':
        throw BMError('Pick an episode to play a show.');
      default:
        return '${acct.server}/live/$u/$p/${item.streamId}.ts';
    }
  }

  /// FFmpeg-level reconnect. Live streams also reconnect at "end of file",
  /// since a live channel only "ends" when the provider drops the connection.
  /// Network settings depend on how the stream arrives.
  Future<void> _configureFor(Item item, String url) async {
    final np = player.platform;
    if (np is! NativePlayer) return;
    // Never hand a link to yt-dlp (or youtube-dl), even if it's installed: IPTV doesn't need it,
    // and it would let a provider's link start another program. (Security review, Oct 2026.)
    await _setP(np, 'ytdl', 'no');
    final path = (Uri.tryParse(url)?.path ?? '').toLowerCase();
    // Stalker live links (/play/live.php?...) don't look like .ts, but they are endless MPEG-TS.
    final isEndlessTs = path.endsWith('.ts') || RegExp(r'/\d+$').hasMatch(path) || (item.kind == 'live' && _stalkerKnown(item));
    final isFile = RegExp(r'\.(mkv|mp4|avi|mov|m4v|wmv|flv|webm)$').hasMatch(path);
    // Stalker: a busy one-connection server can take up to ~45 s to answer. Wait for it
    // instead of giving up at 15 s and retrying (each retry would queue behind the last).
    // Other live channels that go through the relay: the relay does the reconnecting, and that
    // takes time (8 s to be sure the provider went quiet, then up to 10 more to get back on). At
    // 15 s the player gave up mid-reconnect and opened a second connection of its own, which is
    // what "reconnect failed: Client is closed" was. So the player outwaits the relay.
    final relayed = item.kind == 'live' && isEndlessTs && TsRelay.relays(url);
    await _setP(np, 'network-timeout', item.kind == 'live' && _stalkerKnown(item) ? '60' : (relayed ? '40' : '15'));
    if (isEndlessTs || isFile) {
      // One continuous download: let FFmpeg reconnect on drops.
      // Live .ts also reconnects at "end of file", since a live channel never truly ends.
      await _setP(np, 
        'stream-lavf-o',
        [
          'reconnect=1',
          'reconnect_streamed=1',
          'reconnect_on_network_error=1',
          'reconnect_delay_max=5',
          if (item.kind == 'live' && isEndlessTs) 'reconnect_at_eof=1',
        ].join(','),
      );
      await _setP(np, 'demuxer-lavf-o', '');
      // Live .ts: how much to read before deciding which tracks exist. Looking longer (20 MB,
      // 10 s, more like VLC) was tried for a silent channel; it didn't help and slowed some starts.
      await _setP(np, 'demuxer-lavf-probesize', '5000000');
      await _setP(np, 'demuxer-lavf-analyzeduration', '0');
    } else {
      // HLS and redirect links: FFmpeg's reused connections fail on many CDNs,
      // so use a fresh connection per segment and retry segments instead.
      await _setP(np, 'stream-lavf-o', '');
      await _setP(np, 'demuxer-lavf-o', 'http_persistent=0,seg_max_retry=3,max_reload=10');
    }
  }

  Future<void> play(Item item, {bool autoplay = true, bool isFailover = false}) async {
    final seq = ++_playSeq;
    // Flipping through a Stalker account's channels: ask the portal only once you've stayed on
    // one for about a second, so the channels you pass don't tie up its one connection.
    if (!isFailover && item.kind == 'live' && current.value != null && await _isStalker(item)) {
      await _saveProgress();
      _reconnectPending = true; // the old stream's hiccups don't matter anymore
      current.value = item; // highlight the pick right away
      await Future.delayed(const Duration(milliseconds: 900));
      if (seq != _playSeq) return; // you kept flipping
    }
    if (!isFailover) {
      VodFailover.lastSwitch.value = null;
      _vodRetries = 0;
      cancelUpNext(); // a new pick ends any Up next countdown
      if (VodFailover.undoing) {
        VodFailover.undoing = false;
      } else {
        VodFailover.undone.clear();
        if (item.kind == 'movie' || item.kind == 'episode') {
          final pref = await VodFailover.preferred(item);
          if (pref != null) item = pref;
        }
      }
    }
    if (!isFailover) {
      _triedAccounts.clear();
      _triedHosts.clear();
      _triedLinks.clear();
      failoverOrigin = null;
    }
    handedOff.value = false;
    _triedAccounts.add(item.accountId);
    if (item.url.isNotEmpty) {
      _triedLinks.add(item.url);
      // Which list a channel came from decides how a refusal is handled and where its backups are.
      if (!_freeList.containsKey(item.accountId)) {
        final a = await accounts.get(item.accountId);
        _freeList[item.accountId] = a?.username.startsWith('pack:') ?? false;
        _listUrl[item.accountId] = await accounts.playlistUrl(item.accountId) ?? '';
      }
    }
    // Found dead on this account in the last 30 minutes: go straight to a backup without asking
    // its server again (asking again only extends a lockout). No backup anywhere: try it anyway.
    if (!isFailover && item.kind == 'live' && _isDead(item) && catalog != null) {
      final alts = await catalog!.failoverCandidates(item, _triedAccounts);
      if (alts.isNotEmpty) {
        debugPrint('[stalker] ${item.name} was down on this account recently; going straight to a backup');
        current.value = item;
        reconnecting.value = 'Not working on this account right now, finding a backup...';
        _failoverOrGiveUp(item, "This channel isn't working on this account right now.");
        return;
      }
    }
    String url;
    try {
      url = await urlFor(item);
    } on BMError catch (e) {
      // A portal that won't hand out a link is as good as down: try the same channel elsewhere.
      if (!isFailover && item.kind == 'live' && _stalkerKnown(item) && catalog != null) {
        debugPrint('[stalker] no link for ${item.name}: $e');
        current.value = item;
        reconnecting.value = 'Portal not answering, finding a backup...';
        _failoverOrGiveUp(item, '$e');
        return;
      }
      rethrow;
    }
    // A channel that played better as HLS on this account opens that way (see _onJumps).
    url = _hlsChoice(item, url);
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isNotEmpty) _triedHosts.add(host);
    // Known-down server: go straight to a backup instead of waiting on it.
    if (!isFailover && item.kind == 'live' && host.isNotEmpty && (health?.isDown(host) ?? false) && catalog != null) {
      final alts = await catalog!.failoverCandidates(item, _triedAccounts, excludeHosts: {..._triedHosts, ...?health?.downHosts});
      if (alts.isNotEmpty) {
        current.value = item;
        reconnecting.value = 'Server down, finding a backup...';
        _failoverOrGiveUp(item, 'This server is down right now. Try again later or pick another channel.');
        return;
      }
      // No backup anywhere: try this server anyway instead of refusing.
    }
    await _saveProgress();
    final resumeAt = item.kind == 'live' ? null : await history?.resumePosition(item);
    _recentReconnects.clear();
    _longReconnects.clear();
    _noVideoReconnects = 0;
    _unstableFor = null;
    _hlsTried = null;
    _stalls.clear();
    _smoothMinutes = 0;
    _reconnectPending = false;
    _started = false;
    _startRetries = 0;
    _lastNoServer = null; // a new pick starts clean
    reconnecting.value = null;
    _lastUrl = url;
    current.value = item;
    await _configureFor(item, url);
    // Begin right at your saved spot (no jump after loading, so no race).
    await _setStart(item.kind == 'live' ? null : resumeAt);
    await _applyTrackPrefs(item);
    TsRelay.cancelPending(); // requests for what you walked away from can't hold a connection slot
    _openedAt = DateTime.now();
    await _openP(Media(_wrap(item, url), httpHeaders: _headersFor(item)), play: autoplay);
    if (item.kind == 'live' && _stalkerKnown(item)) {
      // Normal Stalker starts take 3-5 s. Longer means the server is still holding your last channel.
      Future.delayed(const Duration(seconds: 6), () {
        if (seq == _playSeq && !_started && current.value?.id == item.id && reconnecting.value == null) {
          reconnecting.value = 'Waiting for the provider to start this channel...';
        }
      });
    }
    if (item.kind == 'live') {
      history?.record(item);
    } else if (resumeAt != null) {
      debugPrint('[playback] resuming at ${resumeAt.inSeconds}s');
    }
  }

  /// Plays one episode of a show.
  Future<void> playEpisode(Item show, EpisodeInfo ep) => play(episodeItemFor(show, ep));

  /// App is quitting: save progress and hang up cleanly so the provider releases the connection.
  /// Keeps the session info, so the next launch can restore it.
  Future<void> shutdown() async {
    _shuttingDown = true;
    await _saveProgress();
    try {
      await _stopP();
    } catch (_) {}
  }

  Future<void> stop() async {
    TsRelay.cancelPending();
    await _saveProgress();
    failoverOrigin = null;
    handedOff.value = false;
    current.value = null;
    reconnecting.value = null;
    _lastUrl = null;
    await _stopP();
  }

  /// Tries the same channel on another account before showing an error.
  int _vodRetries = 0;

  /// A movie or episode hit a fatal error: one quiet retry at the same spot, then other accounts.
  void _vodError(Item item, String url, String why) {
    if (_vodRetries < 1) {
      _vodRetries++;
      _reconnectPending = true;
      final pos = player.state.position;
      reconnecting.value = 'Retrying...';
      debugPrint('[playback] ${item.kind} failed ($why), one retry');
      Future.delayed(const Duration(milliseconds: 2500), () async {
        _reconnectPending = false;
        if (current.value?.id != item.id) return;
        if (pos.inSeconds >= 5) {
          await _setP(player.platform as NativePlayer, 'start', '${pos.inSeconds}');
        }
        await _reopen(item, url);
        await _playP();
      });
      return;
    }
    _vodRetries = 0;
    _vodFailover(item, "This ${item.kind == 'movie' ? 'movie' : 'episode'} won't play on any of your accounts right now.");
  }

  /// Same movie or episode on another account, at the same spot.
  Future<void> _vodFailover(Item item, String giveUpMsg, {bool countFailure = true}) async {
    if (VodFailover.undone.contains(item.id)) {
      // You chose this account with Undo, so don't switch on your behalf.
      final name = (await accounts.get(item.accountId))?.name ?? 'this account';
      reconnecting.value = "This won't play on $name right now. Pick it again to let Black Mango switch accounts.";
      return;
    }
    if (_triedAccounts.length >= 4) {
      reconnecting.value = giveUpMsg;
      return;
    }
    final pos = player.state.position;
    final dur = player.state.duration;
    if (countFailure) VodFailover.recordFailure(item.accountId);
    _reconnectPending = true;
    reconnecting.value = 'Looking for it on your other accounts...';
    final alts = await VodFailover.candidates(item, _triedAccounts,
        excludeHosts: {..._triedHosts, ...?health?.downHosts});
    _reconnectPending = false;
    if (current.value?.id != item.id) return; // you already picked something else
    if (alts.isEmpty) {
      debugPrint('[playback] ${item.kind} failover: no match for ${item.name}');
      reconnecting.value = giveUpMsg;
      return;
    }
    final alt = alts.first;
    final prev = VodFailover.lastSwitch.value;
    final chained = prev != null && prev.now.id == item.id;
    final s = VodSwitch(
      original: chained ? prev.original : item,
      now: alt.item,
      originalAccount: chained ? prev.originalAccount : ((await accounts.get(item.accountId))?.name ?? 'the first account'),
      nowAccount: (await accounts.get(alt.item.accountId))?.name ?? 'another account',
      needsSubs: alt.needsSubs,
    );
    if (chained) {
      s.originalEntry = prev.originalEntry;
      s.writtenKeys.addAll(prev.writtenKeys);
    }
    await VodFailover.carry(s, item, alt.item, pos, dur);
    VodFailover.lastSwitch.value = s;
    debugPrint('[playback] ${item.kind} failover: ${item.name} -> ${alt.item.name} on ${s.nowAccount}'
        '${alt.needsSubs ? ' (other language, checking for English subtitles)' : ''}');
    try {
      await play(alt.item, isFailover: true);
      reconnecting.value = 'Trying it on ${s.nowAccount}...';
    } catch (_) {
      reconnecting.value = giveUpMsg;
    }
  }

  /// A switched movie or episode started: merge Continue Watching, remember the account,
  /// and for another-language versions, make sure English subtitles exist.
  void _afterVodStart() {
    final s = VodFailover.lastSwitch.value;
    final cur = current.value;
    if (s == null || cur == null || s.settled || cur.id != s.now.id) return;
    VodFailover.settle(s);
    if (!s.needsSubs) return;
    Future.delayed(const Duration(seconds: 6), () async {
      if (current.value?.id != cur.id) return;
      if (await _hasEnglishSubs()) return;
      debugPrint('[playback] ${cur.name} is another language without English subtitles; trying the next account');
      _vodFailover(cur, "Couldn't find it in your language on your other accounts.", countFailure: false);
    });
  }

  // Every request to the video engine goes through one of these, so a freeze line in the log
  // can name the request the app was stuck on (StartupLog.doing). They change nothing else.
  Future<void> _setP(NativePlayer np, String name, String value) {
    StartupLog.doing('set $name');
    return np.setProperty(name, value);
  }

  Future<String> _getP(NativePlayer np, String name) {
    StartupLog.doing('read $name');
    return np.getProperty(name);
  }

  Future<void> _openP(Media media, {bool play = true}) {
    StartupLog.doing('open a stream');
    return player.open(media, play: play);
  }

  Future<void> _stopP() {
    StartupLog.doing('stop the player');
    return player.stop();
  }

  Future<void> _playP() {
    StartupLog.doing('play');
    return player.play();
  }

  Future<String> _prop(NativePlayer np, String name) async {
    try {
      return await _getP(np, name);
    } catch (_) {
      return '';
    }
  }

  Future<bool> _hasEnglishSubs() async {
    final np = player.platform as NativePlayer;
    final n = int.tryParse(await _prop(np, 'track-list/count')) ?? 0;
    for (var i = 0; i < n; i++) {
      if (await _prop(np, 'track-list/$i/type') != 'sub') continue;
      final lang = (await _prop(np, 'track-list/$i/lang')).toLowerCase();
      final title = (await _prop(np, 'track-list/$i/title')).toLowerCase();
      if (lang == 'en' || lang == 'eng' || title.contains('english')) return true;
    }
    return false;
  }

  /// Undo an automatic switch: back to the account you picked, at the current spot.
  Future<void> undoVodSwitch() async {
    final s = VodFailover.lastSwitch.value;
    if (s == null) return;
    final pos = player.state.position;
    await VodFailover.restore(s, pos);
    debugPrint('[playback] undo: back to ${s.originalAccount}');
    VodFailover.undoing = true;
    await play(s.original);
  }

  /// Track defaults for this video: your choice for this show if you made one,
  /// otherwise Settings, otherwise your Mac's language.
  Future<void> _applyTrackPrefs(Item item) async {
    final np = player.platform;
    if (np is! NativePlayer) return;
    final mem = TrackMemory.load(item);
    final mac = TrackMemory.macLang();
    String pick(Object? remembered, String? setting) {
      if (remembered is String && remembered.isNotEmpty) return remembered;
      if (setting != null && setting.isNotEmpty) return setting;
      return mac;
    }
    await _setP(np, 'alang', TrackMemory.expand(pick(mem['a'], Prefs.getStr('audio.lang'))));
    await _setP(np, 'slang', TrackMemory.expand(pick(mem['s'], Prefs.getStr('subs.lang'))));
    final on = mem['on'] is bool ? mem['on'] as bool : Prefs.getBool('subs.on');
    subsVisible.value = on;
    await _setP(np, 'sub-visibility', on ? 'yes' : 'no');
    if (mem.isNotEmpty) debugPrint('[tracks] using your saved choice for this show: $mem');
    // Live buffer: hold a few seconds in reserve before starting a channel, so short
    // provider stalls are absorbed instead of becoming skips. Movies don't need it.
    // A channel that has proved flaky gets its own bigger cushion (see LiveBuffer).
    final buf = item.kind == 'live' ? LiveBuffer.total(item) : 0;
    if (item.kind == 'live' && LiveBuffer.extra(item) > 0) {
      debugPrint('[buffer] ${item.name}: using ${buf}s (this channel has extra buffer)');
    }
    await _setP(np, 'cache-pause-initial', buf > 0 ? 'yes' : 'no');
    await _setP(np, 'cache-pause-wait', '${buf > 0 ? buf : 1}');
  }

  /// Track menu: pick an audio track (remembered for this show).
  Future<void> chooseAudio(AudioTrack t) async {
    await player.setAudioTrack(t);
    TrackMemory.save(current.value, audio: t.language ?? '');
  }

  /// Track menu: subtitles off (remembered for this show).
  Future<void> subsOff() async {
    subsVisible.value = false;
    final np = player.platform;
    if (np is NativePlayer) await _setP(np, 'sub-visibility', 'no');
    TrackMemory.save(current.value, subsOn: false);
  }

  // ---------- Remote-style controls ----------

  /// Skip within a movie or episode (negative = back).
  Future<void> skip(int secs) async {
    final s = player.state;
    var t = s.position + Duration(seconds: secs);
    if (t < Duration.zero) t = Duration.zero;
    if (s.duration > Duration.zero && t > s.duration) t = s.duration - const Duration(seconds: 1);
    await player.seek(t);
  }

  Future<void> restartCurrent() => player.seek(Duration.zero);

  Future<void> nextEpisode() => _stepEpisode(1);
  Future<void> prevEpisode() => _stepEpisode(-1);

  Future<void> _stepEpisode(int step) async {
    final cur = current.value;
    if (cur == null || cur.kind != 'episode') return;
    final n = await VodFailover.neighborEpisode(cur, step);
    if (current.value?.id != cur.id) return;
    if (n == null) {
      final msg = step > 0 ? 'That was the last episode.' : 'This is the first episode.';
      reconnecting.value = msg;
      Future.delayed(const Duration(seconds: 3), () {
        if (reconnecting.value == msg) reconnecting.value = null;
      });
      return;
    }
    cancelUpNext();
    await play(n);
  }

  /// "Up next" after an episode ends: 10-second countdown, then the next episode.
  final upNext = ValueNotifier<Item?>(null);
  final upNextIn = ValueNotifier<int>(0);
  Timer? _upNextTimer;

  void cancelUpNext() {
    _upNextTimer?.cancel();
    _upNextTimer = null;
    if (upNext.value != null) upNext.value = null;
  }

  Future<void> playUpNext() async {
    final n = upNext.value;
    cancelUpNext();
    if (n != null) await play(n);
  }

  Future<void> _onEnded() async {
    final cur = current.value;
    if (cur == null || cur.kind != 'episode' || upNext.value != null) return;
    final next = await VodFailover.neighborEpisode(cur, 1);
    if (next == null || current.value?.id != cur.id) return;
    debugPrint('[playback] episode ended, up next: ${next.name}');
    upNextIn.value = 10;
    upNext.value = next;
    _upNextTimer?.cancel();
    _upNextTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (current.value?.id != cur.id) {
        cancelUpNext();
        return;
      }
      upNextIn.value = upNextIn.value - 1;
      if (upNextIn.value <= 0) playUpNext();
    });
  }

  // ---------- Which tracks are actually playing (Track menu checkmarks) ----------

  String activeAudioId = '';
  String activeSubId = '';
  final trackTick = ValueNotifier<int>(0);
  bool _watching = false;

  void _ensureWatchers() {
    if (_watching) return;
    _watching = true;
    player.stream.completed.listen((done) {
      if (done) _onEnded();
    });
    player.stream.track.listen((_) => _refreshActiveTracks());
    player.stream.tracks.listen((_) => _refreshActiveTracks());
  }

  Future<void> _refreshActiveTracks() async {
    final np = player.platform;
    if (np is! NativePlayer) return;
    activeAudioId = await _prop(np, 'current-tracks/audio/id');
    activeSubId = await _prop(np, 'current-tracks/sub/id');
    trackTick.value++;
  }

  // ---------- Frozen-picture watchdog ----------
  // Ad-supported channels splice in ads on different track IDs. If the player stays on a
  // video track that stopped receiving data, the picture freezes while audio continues.
  // Signal: mpv recalculates video-bitrate and audio-bitrate from the data arriving for the
  // selected tracks (at keyframes). Video's number frozen 12s while audio's keeps changing
  // = starved video track.
  // Prefs 'watchdog.act' = true lets it recover (newest video track, then reopen).
  // Off by default: it only logs, so we can prove it before it acts.

  Timer? _freezeTimer;
  String? _wdVbr;
  String? _wdAbr;
  DateTime _wdVideoMoved = DateTime.now();
  DateTime _wdAudioMoved = DateTime.now();
  int _wdStage = 0;
  int? _wdItemId;
  bool _wdNoticed = false;
  final List<DateTime> _wdRecoveries = [];

  void _startFreezeWatch() {
    _freezeTimer ??= Timer.periodic(const Duration(seconds: 1), (_) => _freezeTick());
  }

  void _wdReset() {
    _wdVbr = null;
    _wdAbr = null;
    _wdVideoMoved = DateTime.now();
    _wdAudioMoved = DateTime.now();
    _wdNoticed = false;
  }

  Future<void> _freezeTick() async {
    final cur = current.value;
    final st = player.state;
    final np = player.platform;
    if (cur == null || np is! NativePlayer || !st.playing || st.buffering || _reconnectPending) {
      _wdReset();
      return;
    }
    if (_wdItemId != cur.id) {
      _wdItemId = cur.id;
      _wdStage = 0;
      _wdReset();
      return;
    }
    if ((await _prop(np, 'current-tracks/video/id')).isEmpty) return; // radio / audio-only
    if (await _prop(np, 'current-tracks/video/albumart') == 'yes') return; // still cover image
    final vbr = await _prop(np, 'video-bitrate');
    final abr = await _prop(np, 'audio-bitrate');
    final now = DateTime.now();
    if (vbr != _wdVbr) {
      if (_wdVbr != null) _wdStage = 0;
      _wdVbr = vbr;
      _wdVideoMoved = now;
      _wdNoticed = false;
    }
    if (abr != _wdAbr) {
      _wdAbr = abr;
      _wdAudioMoved = now;
    }
    final videoStale = now.difference(_wdVideoMoved) >= const Duration(seconds: 12);
    final audioFresh = now.difference(_wdAudioMoved) < const Duration(seconds: 4);
    if (!videoStale || !audioFresh || abr.isEmpty) return;

    if (!Prefs.getBool('watchdog.act')) {
      if (!_wdNoticed) {
        _wdNoticed = true;
        debugPrint('[playback] watchdog (watching only): picture may be frozen on ${cur.name} '
            '(video data unchanged 12s while audio flows). If the picture really froze, tell Claude.');
      }
      return;
    }

    // Acting mode. Don't loop forever on a channel that's simply broken.
    _wdRecoveries.removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    if (_wdRecoveries.length >= 3) return;
    if (_wdStage == 0) {
      _wdStage = 1;
      _wdRecoveries.add(now);
      final n = int.tryParse(await _prop(np, 'track-list/count')) ?? 0;
      var newest = -1;
      for (var i = 0; i < n; i++) {
        if (await _prop(np, 'track-list/$i/type') != 'video') continue;
        if (await _prop(np, 'track-list/$i/albumart') == 'yes') continue;
        final id = int.tryParse(await _prop(np, 'track-list/$i/id')) ?? -1;
        if (id > newest) newest = id;
      }
      final curId = int.tryParse(await _prop(np, 'current-tracks/video/id')) ?? -1;
      if (newest > 0 && newest != curId) {
        debugPrint('[playback] picture froze while audio continued; switching to the newest video track ($curId -> $newest)');
        await _setP(np, 'vid', '$newest');
        _wdReset();
        return;
      }
    }
    if (_wdStage == 1) {
      _wdStage = 2;
      _wdRecoveries.add(now);
      _wdReset();
      final url = _lastUrl;
      if (url == null) return;
      debugPrint('[playback] picture still frozen; reopening the stream');
      final tpos = double.tryParse(await _prop(np, 'time-pos'));
      if (cur.kind != 'live' && tpos != null && tpos > 5) {
        await _setP(np, 'start', '${tpos.floor()}');
      }
      await _reopen(cur, url);
      await _playP();
    }
  }

  Future<void> _failoverOrGiveUp(Item item, String giveUpMsg) async {
    final cat = catalog;
    if (item.kind != 'live' || cat == null || _triedAccounts.length >= 4) {
      reconnecting.value = giveUpMsg;
      return;
    }
    _reconnectPending = true;
    // Match against the channel you picked, not the backup that just failed: a chain of backups
    // must not drift (US channel -> unlabeled copy -> another country's channel).
    final ref = failoverOrigin ?? item;
    // IPTV-Org has more links for some channels than its lists carry: try those first.
    final link = await _iptvOrgAlternate(ref);
    if (link != null) {
      _reconnectPending = false;
      if (current.value?.id != item.id) return;
      debugPrint('[playback] failover: ${item.name} -> another IPTV-Org link for it (${Uri.tryParse(link.url)?.host ?? '?'})');
      failoverOrigin ??= item;
      try {
        await play(link, isFailover: true);
        reconnecting.value = 'Trying another link for ${ref.name}...';
      } catch (_) {
        reconnecting.value = giveUpMsg;
      }
      return;
    }
    final alts = await cat.failoverCandidates(ref, _triedAccounts, excludeHosts: {..._triedHosts, ...?health?.downHosts});
    _reconnectPending = false;
    if (current.value?.id != item.id) return; // you already picked something else
    if (alts.isEmpty) {
      reconnecting.value = giveUpMsg;
      return;
    }
    final alt = alts.first;
    final acctName = (await accounts.get(alt.accountId))?.name ?? 'another account';
    // Another country's channel is the last resort (it's used only when nothing closer is left).
    final lastResort = ref.country.isNotEmpty && alt.country.isNotEmpty && alt.country != ref.country;
    debugPrint('[playback] failover: ${item.name} -> ${alt.name} on $acctName'
        '${lastResort ? ' (last resort: ${alt.country}; no ${ref.country} backup left)' : ''}');
    failoverOrigin ??= item;
    try {
      await play(alt, isFailover: true);
      reconnecting.value = lastResort
          ? 'Trying ${alt.name} on $acctName (${alt.country}: no ${ref.country} backup left)...'
          : 'Trying ${alt.name} on $acctName...';
    } catch (_) {
      reconnecting.value = giveUpMsg;
    }
  }

  /// The next of IPTV-Org's other links for [ref] (a channel from an IPTV-Org list), as a copy
  /// of it that plays that link, or null when there's none left to try.
  Future<Item?> _iptvOrgAlternate(Item ref) async {
    if (ref.url.isEmpty || !IptvOrgLinks.isIptvOrg(_listUrl[ref.accountId] ?? '')) return null;
    final tvg = PlayHints.of(ref.extra).tvg;
    if (tvg.isEmpty) return null;
    final links = await IptvOrgLinks.alternates(tvg, _triedLinks);
    final down = health?.downHosts ?? const <String>{};
    final usable = links.where((e) => !down.contains(Uri.tryParse(e.url)?.host ?? '')).toList();
    if (usable.isEmpty) return null;
    final next = usable.first;
    return ref.copyWith(url: next.url, extra: Value(next.extra ?? ref.extra));
  }

  Future<void> _applyStartupPrefs() async {
    final np = player.platform;
    if (np is NativePlayer) {
      try {
        await _setP(np, 'volume-max', '150');
        // Keep a subtitle track loaded but hidden, so turning subs on is instant.
        // (Switching tracks mid-stream forces a re-read that stalls live streams.)
        await _setP(np, 'subs-fallback', 'yes');
        await _setP(np, 'slang', Prefs.getStr('subs.lang') ?? 'en,eng');
        final alang = Prefs.getStr('audio.lang');
        if (alang != null && alang.isNotEmpty) await _setP(np, 'alang', alang);
        subsVisible.value = Prefs.getBool('subs.on');
        await _setP(np, 'sub-visibility', subsVisible.value ? 'yes' : 'no');
      } catch (e) {
        debugPrint('[playback] startup settings: $e');
      }
    }
    await player.setVolume(Prefs.getDouble('player.volume') ?? 100);
  }

  /// Show or hide subtitles without switching tracks (no stall).
  Future<void> setSubsVisible(bool on) async {
    subsVisible.value = on;
    Prefs.setBool('subs.on', on);
    final np = player.platform;
    if (np is NativePlayer) await _setP(np, 'sub-visibility', on ? 'yes' : 'no');
  }

  /// Pick a subtitle language. Only switches tracks if it's a different one.
  Future<void> chooseSubtitle(SubtitleTrack t) async {
    if (player.state.track.subtitle.id != t.id) await player.setSubtitleTrack(t);
    subsVisible.value = true;
    final np = player.platform;
    if (np is NativePlayer) await _setP(np, 'sub-visibility', 'yes');
    // Remembered for this show; Settings stays your everyday default.
    TrackMemory.save(current.value, sub: t.language ?? '', subsOn: true);
  }

  Future<void> setAudioLang(String codes) async {
    Prefs.setStr('audio.lang', codes.isEmpty ? null : codes);
    final np = player.platform;
    if (np is NativePlayer) await _setP(np, 'alang', codes);
  }

  Future<void> setSubLang(String codes) async {
    Prefs.setStr('subs.lang', codes);
    final np = player.platform;
    if (np is NativePlayer) await _setP(np, 'slang', codes);
  }

  Future<void> setVolume(double v) async {
    await player.setVolume(v);
    if (v > 0) Prefs.setDouble('player.volume', v);
  }

  Future<void> toggleMute() async {
    final v = player.state.volume;
    if (v > 0) {
      _lastVolume = v;
      await player.setVolume(0);
    } else {
      await player.setVolume(_lastVolume <= 0 ? 100 : _lastVolume);
    }
  }

  /// Opening in VLC: movies pause; live hangs up (one-connection accounts) but the panel stays.
  Future<void> handOff() async {
    final cur = current.value;
    if (cur == null) return;
    // Hang up completely, movies included: a paused stream still holds the connection,
    // and many providers refuse a second one. Your spot is saved, so Resume picks back up.
    if (cur.kind != 'live') await _saveProgress();
    handedOff.value = true;
    try {
      await _stopP();
    } catch (_) {}
  }

  /// mpv's start position for the next file (null = from the top).
  Future<void> _setStart(Duration? at) async {
    final np = player.platform;
    if (np is! NativePlayer) return;
    try {
      await _setP(np, 'start', at == null ? 'none' : '${at.inSeconds}');
    } catch (e) {
      debugPrint('[playback] start position: $e');
    }
  }

  Future<void> _saveProgress() async {
    final cur = current.value;
    final h = history;
    if (cur == null || h == null || cur.kind == 'live') return;
    final pos = player.state.position;
    if (pos < const Duration(seconds: 5)) return;
    await h.record(cur, position: pos, duration: player.state.duration);
  }

  /// App-level backup reconnect for live streams, throttled like 1.x.
  void _onDropped(String why) {
    if (_shuttingDown || handedOff.value) return;
    final was403 = _last403 != null && DateTime.now().difference(_last403!) < const Duration(seconds: 10);
    if (was403) _busyInRow++;
    // A 403 means the server is up but still holding our old connection: not a dead server.
    // A 4xx answer (404 missing channel, 403 busy) proves the server is up: don't count it as down.
    final code = _lastHttpCode ?? 0;
    // 509 is how some providers say "too many connections": also busy, not down.
    final was4xx = _lastHttpAt != null &&
        DateTime.now().difference(_lastHttpAt!) < const Duration(seconds: 10) &&
        ((code >= 400 && code < 500) || code == 509);
    if (why.contains('Failed to open') && !was403 && !was4xx) {
      final h = Uri.tryParse(_lastUrl ?? '')?.host ?? '';
      if (h.isNotEmpty) health?.fail(h, _lastUrl ?? '');
      _openFailsInRow++;
    }
    final item = current.value;
    final url = _lastUrl;
    if (item == null || url == null || _reconnectPending) return;
    if (item.kind == 'movie' || item.kind == 'episode') {
      _vodError(item, url, why);
      return;
    }
    if (item.kind != 'live') return;
    // The relay found this channel dead on this account (410: no video, silence, or a Stalker 407 lockout):
    // remember it for 30 minutes and go straight to a backup instead of asking that server again.
    if (was4xx && (code == 410 || (code == 407 && _stalkerKnown(item)))) {
      // Starved (the provider was sending almost no video) can clear up quickly: 10 minutes, not 30.
      final starved = code == 410 && TsRelay.starvedJustNow;
      _deadUntil[_deadKey(item)] = DateTime.now().add(Duration(minutes: starved ? 10 : 30));
      debugPrint(starved
          ? '[playback] ${item.name}: this provider is sending almost no video for it; skipping it on this account for 10 minutes'
          : '[stalker] ${item.name} is down on this account; skipping it there for 30 minutes');
      _failoverOrGiveUp(
          item,
          starved
              ? 'This provider is sending almost no video for this channel right now. Try again in a few minutes, or pick another channel.'
              : "This channel isn't working on this account right now. Try again in 30 minutes, or pick another channel.");
      return;
    }
    // Opened as HLS and it didn't start: this account doesn't serve HLS (or not this channel).
    // Back to the regular stream, and don't try HLS on this account for a week.
    if (!_started && _hlsActive) {
      _revertHls(item, 'it did not start');
      return;
    }
    // Never got going: one retry (covers one-connection-limit providers), then give up clearly.
    if (!_started) {
      // A 403 usually means our old connection is still open, so be patient before failing over.
      final just403 = _last403 != null && DateTime.now().difference(_last403!) < const Duration(seconds: 10);
      // Stalker already waited up to a minute for the server: go straight to a backup.
      final stalker = _stalkerKnown(item);
      // 458 is how some providers say "this account is already playing somewhere else". One portal
      // also answers it with nothing else using the account (Chad, November 13: a whole group of
      // its channels at once), so there it's the provider refusing those channels for now. Either
      // way, asking again right away doesn't help, on any kind of account: go to a backup.
      final refused458 = was4xx && code == 458;
      // The server's name doesn't exist (a dead free channel, usually): retrying can't help either.
      final noServer = _lastNoServer != null && DateTime.now().difference(_lastNoServer!) < const Duration(seconds: 10);
      // A flat refusal won't change in a few seconds either: 401 (login refused) and 407 (locked
      // out) anywhere, and 403 on the free lists, where no account is involved, so it isn't the
      // one-connection limit that makes a provider's 403 worth waiting out.
      final refused = was4xx && (code == 401 || code == 407 || (code == 403 && (_freeList[item.accountId] ?? false)));
      if (refused) debugPrint('[playback] ${item.name}: refused (HTTP $code); going to a backup');
      if (refused458) debugPrint('[playback] ${item.name}: the provider answered 458 (account in use somewhere else, or the provider is blocking this channel for now)');
      if (noServer) debugPrint("[playback] ${item.name}: its server name doesn't exist; not retrying");
      if (refused458 || refused || noServer || _startRetries >= (stalker ? 0 : (just403 ? 3 : 1))) {
        _failoverOrGiveUp(
            item,
            refused458
                ? 'The provider refused this channel (error 458). The account may be in use somewhere else, or the provider is blocking this channel for now. Try again in a minute, or pick another channel.'
                : refused
                ? 'The server refused this channel (error $code). Pick another channel, or try again later.'
                : noServer
                ? "Couldn't find this channel's server. If your internet is working, the channel's address is out of date."
                : stalker
                ? "This channel didn't start on this account. Try again in a minute, or pick another channel."
                : just403
                    ? 'This account is already in use (one connection at a time). Close VLC or other devices using it, then try again.'
                    : "This channel isn't working right now. Try another one.");
        return;
      }
      _startRetries++;
      _reconnectPending = true;
      reconnecting.value = 'Retrying...';
      debugPrint('[playback] stream did not start ($why), one retry in 2.5s');
      // After a 403, give the provider longer to release the old connection.
      final recent403 = _last403 != null && DateTime.now().difference(_last403!) < const Duration(seconds: 10);
      Future.delayed(Duration(milliseconds: recent403 ? 4000 * _startRetries : 2500), () async {
        _reconnectPending = false;
        if (current.value?.id != item.id) return;
        await _reopen(item, url);
        await _playP();
      });
      return;
    }
    // Mid-show: if reopening keeps failing outright, the server is gone. Fail over now.
    // Still refused after ~50s of patient retries: something else is using the account.
    if (_busyInRow >= 6) {
      _busyInRow = 0;
      reconnecting.value = 'This account is already in use (one connection at a time). Close VLC or other devices using it, then try again.';
      return;
    }
    if (_openFailsInRow >= 3) {
      _openFailsInRow = 0;
      _failoverOrGiveUp(item, 'Stream unstable. Pick it again or try another channel.');
      return;
    }
    final now = DateTime.now();
    _recentReconnects.removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    if (_recentReconnects.length >= _maxReconnects) {
      _failoverOrGiveUp(item, 'Stream unstable. Pick it again or try another channel.');
      return;
    }
    // Stuck loops the per-minute limit misses: a channel that keeps dropping over a longer
    // stretch, or one that never shows video across 3 reconnects. Both go to a backup.
    _longReconnects.removeWhere((t) => now.difference(t) > const Duration(minutes: 10));
    if (_longReconnects.length >= 12 || _noVideoReconnects >= 3) {
      debugPrint(_noVideoReconnects >= 3
          ? '[playback] ${item.name}: 3 reconnects without video; switching to a backup'
          : '[playback] ${item.name}: 12 reconnects in 10 minutes; switching to a backup');
      _longReconnects.clear();
      _noVideoReconnects = 0;
      _failoverOrGiveUp(item, 'This channel keeps dropping. Try again later, or pick another channel.');
      return;
    }
    _longReconnects.add(now);
    _noVideoReconnects++;
    _recentReconnects.add(now);
    _reconnectPending = true;
    reconnecting.value = 'Reconnecting (${_recentReconnects.length}/$_maxReconnects)...';
    debugPrint('[playback] live stream $why, reconnecting');
    // Back off: 0.8s, 1.6s, 3.2s, 6.4s, then 8s, so the provider can release the old connection.
    final backoffMs = (800 * (1 << (_recentReconnects.length - 1))).clamp(800, 8000);
    final waitMs = was403 ? 8000 : backoffMs; // give the provider time to release the old connection
    Future.delayed(Duration(milliseconds: waitMs), () async {
      _reconnectPending = false;
      if (current.value?.id != item.id) return;
      await _reopen(item, url);
      // A reopened stream can come back paused; make sure it plays.
      await _playP();
    });
  }

  // ---------- Stalker ----------

  /// Account type per account id, filled in as items play.
  final _types = <String, String>{};

  Future<bool> _isStalker(Item item) async {
    final t = _types[item.accountId] ??= (await accounts.get(item.accountId))?.type ?? '';
    return t == 'stalker';
  }

  bool _stalkerKnown(Item item) => _types[item.accountId] == 'stalker';

  /// Stalker stream servers expect the MAG box's identity. A channel from an M3U list plays with
  /// the list's hints when it gives them (often a web browser's identity, and the website to say
  /// sent you: some servers refuse a player without them). Everyone else gets VLC's identity.
  Map<String, String> _headersFor(Item item) {
    if (_stalkerKnown(item)) return {'User-Agent': stalkerUserAgent};
    final h = item.url.isEmpty ? PlayHints.none : PlayHints.of(item.extra);
    return {'User-Agent': h.ua.isNotEmpty ? h.ua : bmUserAgent, if (h.ref.isNotEmpty) 'Referer': h.ref};
  }

  /// Stalker live goes through the relay, which asks the portal for a fresh link on every reconnect
  /// and keeps one request per account (a new one closes the previous).
  String _wrap(Item item, String url) => _stalkerKnown(item) && item.kind == 'live'
      ? TsRelay.wrap(url, live: true, refresh: () => urlFor(item), group: item.accountId)
      : TsRelay.wrap(url);

  int _playSeq = 0; // bumps on every play(), so a flip you moved past can bow out

  // ---------- Smoother live TV ----------

  final List<DateTime> _longReconnects = []; // reconnects in the last 10 minutes (stuck-loop check)
  int _noVideoReconnects = 0; // reconnects in a row that never brought video back
  final List<DateTime> _stalls = []; // stalls on this channel in the last 5 minutes
  DateTime _openedAt = DateTime.now(); // when the current stream was last opened or reopened
  int _smoothMinutes = 0; // minutes of live watching since the last stall

  /// A short note on the player for a few seconds ("Extra buffer for this channel: 8 s").
  final playerNote = ValueNotifier<String?>(null);
  Timer? _noteTimer;

  void _note(String msg) {
    playerNote.value = msg;
    _noteTimer?.cancel();
    _noteTimer = Timer(const Duration(seconds: 5), () => playerNote.value = null);
  }

  /// A short note on the player for a few seconds (for buttons like the auto-float switch).
  void showNote(String msg) => _note(msg);

  int? _unstableFor; // the channel we already handled "keeps cutting" for
  int? _hlsTried; // the channel we already switched to HLS during this viewing
  final List<DateTime> _drops = []; // provider drops on this channel in the last 2 minutes
  int? _dropsFor;

  /// The relay reconnected after the provider dropped the connection. 4 drops in 2 minutes:
  /// this channel may use up to 30 seconds of cushion (it still grows only when it stalls).
  void _onDrop() {
    final item = current.value;
    if (item == null || item.kind != 'live') return;
    if (_dropsFor != item.id) {
      _dropsFor = item.id;
      _drops.clear();
    }
    final now = DateTime.now();
    _drops
      ..add(now)
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 2));
    if (_drops.length >= 4 && !LiveBuffer.isHeavy(item)) {
      LiveBuffer.markHeavy(item);
      debugPrint('[buffer] ${item.name}: provider keeps dropping the connection; '
          'this channel can now get up to ${LiveBuffer.maxHeavy}s of buffer');
    }
  }
  bool _hlsActive = false; // the current live stream is the HLS version

  static String _hlsKey(Item i) => 'hls.${i.accountId}|${i.streamId}';

  /// The same Xtream live channel as HLS (.../live/user/pass/123.m3u8), or null if this link
  /// isn't one of those.
  static String? _hlsUrlOf(String url) {
    final u = Uri.tryParse(url);
    if (u == null || !u.path.contains('/live/')) return null;
    if (u.path.endsWith('.ts')) return u.replace(path: '${u.path.substring(0, u.path.length - 3)}.m3u8').toString();
    if (RegExp(r'/\d+$').hasMatch(u.path)) return u.replace(path: '${u.path}.m3u8').toString();
    return null;
  }

  static String _tsUrlOf(String url) {
    final u = Uri.tryParse(url);
    if (u == null || !u.path.endsWith('.m3u8')) return url;
    return u.replace(path: '${u.path.substring(0, u.path.length - 5)}.ts').toString();
  }

  /// HLS failed to start on this account in the last week: don't try it there again yet.
  static bool _hlsBlocked(String accountId) {
    final t = int.tryParse(Prefs.getStr('hlsno.$accountId') ?? '');
    return t != null && DateTime.now().millisecondsSinceEpoch - t < const Duration(days: 7).inMilliseconds;
  }

  String _hlsChoice(Item item, String url) {
    _hlsActive = false;
    if (item.kind != 'live' || _stalkerKnown(item)) return url;
    if (Prefs.getStr(_hlsKey(item)) == null || _hlsBlocked(item.accountId)) return url;
    final h = _hlsUrlOf(url);
    if (h == null) return url;
    _hlsActive = true;
    debugPrint('[playback] ${item.name}: opening as HLS (remembered for this channel)');
    _watchHlsStart(item);
    return h;
  }

  Timer? _hlsWatch;

  /// HLS gets 12 seconds to show a picture. A provider's HLS can load its list and then fail on
  /// every chunk without the player ever giving up, so don't wait on it: go back to the regular stream.
  void _watchHlsStart(Item item) {
    _hlsWatch?.cancel();
    _hlsWatch = Timer(const Duration(seconds: 12), () {
      if (_hlsActive && !_started && current.value?.id == item.id) _revertHls(item, 'no picture within 12 s');
    });
  }

  /// Back to the regular stream, and no HLS on this account for a week.
  void _revertHls(Item item, String why) {
    final url = _lastUrl;
    if (!_hlsActive || url == null) return;
    _hlsWatch?.cancel();
    _hlsActive = false;
    final ts = _tsUrlOf(url);
    Prefs.setStr(_hlsKey(item), null);
    Prefs.setStr('hlsno.${item.accountId}', '${DateTime.now().millisecondsSinceEpoch}');
    debugPrint("[playback] ${item.name}: HLS didn't work on this account ($why); back to the regular stream");
    _note("HLS isn't working on this account, so back to the regular stream.");
    _lastUrl = ts;
    _startRetries = 0;
    _reopen(item, ts).then((_) => _playP());
  }

  /// The relay reports footage lost at reconnects (jumps), counted over 2 minutes.
  /// 3 jumps: try the channel as HLS on the same account (chunks: a dropped connection loses
  /// nothing) and remember that. 6 jumps (or HLS not possible): note, and switch accounts.
  void _onJumps(int jumps) {
    final item = current.value;
    if (item == null || item.kind != 'live') return;
    final url = _lastUrl;
    if (jumps >= 3 &&
        !_hlsActive &&
        _hlsTried != item.id &&
        !_stalkerKnown(item) &&
        !_hlsBlocked(item.accountId) &&
        url != null &&
        _hlsUrlOf(url) != null) {
      _switchToHls(item, _hlsUrlOf(url)!);
      return;
    }
    if (jumps >= 6) _onUnstable();
  }

  Future<void> _switchToHls(Item item, String hls) async {
    _hlsTried = item.id;
    await Prefs.setStr(_hlsKey(item), '1');
    debugPrint('[playback] ${item.name}: keeps jumping; switching this channel to HLS on the same account');
    _note('Switched this channel to HLS for a steadier picture');
    _hlsActive = true;
    _started = false; // so a failed HLS start falls back to the regular stream
    _startRetries = 0;
    _lastUrl = hls;
    _watchHlsStart(item);
    await _reopen(item, hls);
    await _playP();
  }

  /// The provider keeps cutting this live stream and footage gets lost each time (the picture
  /// jumps): say so, and switch to the same channel on another account if one has it. With no
  /// backup it keeps playing here with just the note.
  Future<void> _onUnstable() async {
    final item = current.value;
    if (item == null || item.kind != 'live' || _unstableFor == item.id) return;
    _unstableFor = item.id;
    final alts = catalog == null ? const <Item>[] : await catalog!.failoverCandidates(item, {item.accountId});
    if (current.value?.id != item.id) return; // you moved on meanwhile
    if (alts.isEmpty) {
      debugPrint('[playback] ${item.name}: provider keeps cutting the stream; no other account has it');
      _note('This provider keeps cutting the stream. No other account has this channel.');
      return;
    }
    debugPrint('[playback] ${item.name}: provider keeps cutting the stream; switching accounts');
    _deadUntil[_deadKey(item)] = DateTime.now().add(const Duration(minutes: 30));
    _note('This provider keeps cutting the stream. Switching to another account.');
    _failoverOrGiveUp(item, 'This channel keeps getting cut off. Try again later, or pick another channel.');
  }

  /// The picture stopped to rebuffer. Two of those within 5 minutes on a live channel earns it
  /// 3 more seconds of cushion (up to 15), remembered for that channel.
  void _onStall() {
    final cur = current.value;
    if (cur == null || cur.kind != 'live' || !_started || _reconnectPending) return;
    final now = DateTime.now();
    // The first seconds of a channel (or of a reconnect) always settle in: not a stall.
    if (now.difference(_openedAt) < const Duration(seconds: 10)) return;
    _smoothMinutes = 0;
    // Back-to-back hiccups count as one stall.
    if (_stalls.isNotEmpty && now.difference(_stalls.last) < const Duration(seconds: 10)) return;
    _stalls.removeWhere((t) => now.difference(t) > const Duration(minutes: 5));
    _stalls.add(now);
    if (_stalls.length < 2) return;
    _stalls.clear();
    if (LiveBuffer.total(cur) >= LiveBuffer.maxFor(cur)) return;
    LiveBuffer.setExtra(cur, LiveBuffer.extra(cur) + LiveBuffer.stepFor(cur)).then((_) async {
      final after = LiveBuffer.total(cur);
      debugPrint('[buffer] ${cur.name} stalled twice in 5 minutes; this channel now gets ${after}s of buffer');
      _note('Extra buffer for this channel: $after s');
      final np = player.platform;
      if (np is NativePlayer && current.value?.id == cur.id) {
        try {
          await _setP(np, 'cache-pause-wait', '$after'); // takes effect at the next rebuffer
        } catch (_) {}
      }
    });
  }

  /// Once a minute: 30 minutes of smooth live watching takes a channel's extra buffer down a step.
  void _bufferTick() {
    final cur = current.value;
    if (cur == null || cur.kind != 'live' || !_started || !player.state.playing || player.state.buffering) return;
    _smoothMinutes++;
    if (_smoothMinutes < 30) return;
    _smoothMinutes = 0;
    final extra = LiveBuffer.extra(cur);
    if (extra <= 0) return;
    LiveBuffer.setExtra(cur, extra - LiveBuffer.step).then((_) {
      debugPrint('[buffer] ${cur.name} played smoothly for 30 minutes; down to ${LiveBuffer.total(cur)}s');
    });
  }

  /// Stalker channels found dead on an account ('account|stream' -> until when).
  final _deadUntil = <String, DateTime>{};

  // M3U channels have no stream id, only their link: keyed by the account and stream id alone,
  // one dead M3U channel marked every channel of its list dead.
  String _deadKey(Item item) => '${item.accountId}|${item.streamId.isNotEmpty ? item.streamId : item.url}';

  bool _isDead(Item item) {
    final until = _deadUntil[_deadKey(item)];
    return until != null && DateTime.now().isBefore(until);
  }

  /// Reopens a stream. Stalker links expire within minutes, so ask for a fresh one first.
  Future<void> _reopen(Item item, String url) async {
    if (await _isStalker(item)) {
      try {
        url = await urlFor(item);
        _lastUrl = url;
      } catch (e) {
        debugPrint('[stalker] could not get a fresh link: $e');
      }
    }
    _openedAt = DateTime.now();
    await _openP(Media(_wrap(item, url), httpHeaders: _headersFor(item)));
  }

  /// Every 2 minutes while a Stalker channel plays, so the portal keeps the session.
  Future<void> _stalkerKeepAlive() async {
    final cur = current.value;
    if (cur == null || !player.state.playing || !_stalkerKnown(cur)) return;
    final a = await accounts.get(cur.accountId);
    if (a != null) await StalkerHub.of(a).watchdog();
  }
}
