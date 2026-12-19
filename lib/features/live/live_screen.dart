import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../../app/theme.dart';
import '../../core/services.dart';
import '../../core/storage/database.dart';
import '../../core/widgets/account_picker.dart';
import '../../core/widgets/fold_tab.dart';
import '../../core/widgets/tag_chips.dart';
import '../../core/widgets/keep_scroll.dart';
import '../../core/widgets/side_scroll.dart';
import '../../core/widgets/skin_pill.dart';
import '../../app/skins.dart';
import '../../app/skin_textures.dart';
import '../../core/catalog/display_name.dart';
import '../../core/widgets/filter_menu.dart';
import '../../core/widgets/track_menu.dart';
import '../../core/widgets/player_controls.dart';
import '../../core/widgets/player_message.dart';
import '../../core/epg/epg_service.dart';
import '../../core/hotkeys.dart';
import '../../core/widgets/mini_player.dart';
import '../../app/nav.dart';
import '../../core/favorites/favorites_service.dart';
import '../../core/prefs.dart';

String _fmt(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (m) => ',');

class LiveScreen extends StatefulWidget {
  const LiveScreen({super.key});

  @override
  State<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends State<LiveScreen> {
  Set<String> _accounts = {}; // empty = all accounts
  Set<String> _countries = {};
  Set<String> _languages = {};
  String? _genre;
  String _query = '';
  List<Item> _items = [];
  List<String> _genres = [];
  List<String> _countryOpts = [];
  List<String> _langOpts = [];
  Map<String, String> _acctNames = {};
  bool _loading = true;
  int _gen = 0;
  Timer? _debounce;
  StreamSubscription<List<Account>>? _acctSub;
  final _scroll = KeepScrollController(screen: 1); // keeps your spot through the floating player
  final _searchCtrl = TextEditingController(); // keeps search text across layout changes
  int _sel = -1; // keyboard selection in the list
  Offset? _hoverFrom; // where the mouse was when it first moved after a key press
  StreamSubscription<HK>? _hkSub;
  StreamSubscription<int>? _gotoSub;
  Set<String> _favKeys = {};
  bool _favOnly = false;
  StreamSubscription<Set<String>>? _favSub;
  double? _guideW; // guide width while playing, set by dragging the divider
  bool _folded = false; // the guide folded away while playing, with the tab on the divider

  @override
  void initState() {
    super.initState();
    _accounts = Prefs.getSet('live.accounts');
    _countries = Prefs.getSet('live.countries');
    _languages = Prefs.getSet('live.languages');
    _genre = Prefs.getStr('live.genre');
    _favOnly = Prefs.getBool('live.favOnly');
    _guideW = Prefs.getDouble('live.guideW');
    Services.playback.current.addListener(_onCurrent);
    Prefs.changes.addListener(_onPrefs);
    _hkSub = Hotkeys.events.stream.listen(_onHotkey);
    _gotoSub = Hotkeys.gotoChannel.stream.listen(_goto);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) MiniPlayerHost.install(context);
    });
    _favSub = Services.favorites.watchKeys().listen((k) {
      if (!mounted) return;
      setState(() => _favKeys = k);
      if (_favOnly) _reload();
    });
    // Refresh whenever accounts change (added, renamed, deleted, or reloaded).
    _acctSub = Services.accounts.watchAll().listen((list) {
      if (!mounted) return;
      final names = {for (final a in list) a.id: a.name};
      setState(() {
        _acctNames = names;
        _accounts = _accounts.where(names.containsKey).toSet();
      });
      _reload();
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _acctSub?.cancel();
    _favSub?.cancel();
    Services.playback.current.removeListener(_onCurrent);
    Prefs.changes.removeListener(_onPrefs);
    _hkSub?.cancel();
    _gotoSub?.cancel();
    _scroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _savePrefs() {
    Prefs.setSet('live.accounts', _accounts);
    Prefs.setSet('live.countries', _countries);
    Prefs.setSet('live.languages', _languages);
    Prefs.setStr('live.genre', _genre);
    Prefs.setBool('live.favOnly', _favOnly);
    if (_guideW != null) Prefs.setDouble('live.guideW', _guideW!);
  }

  Future<void> _reload() async {
    final gen = ++_gen;
    _savePrefs();
    setState(() => _loading = true);
    final cat = Services.catalog;
    final countryOpts = await cat.countries('live', accountIds: _accounts);
    final langOpts = await cat.languages('live', accountIds: _accounts);
    final countries = _countries.where(countryOpts.contains).toSet();
    final languages = _languages.where(langOpts.contains).toSet();
    final genres = await cat.genres('live', accountIds: _accounts, countries: countries, languages: languages);
    final genre = (_genre != null && genres.contains(_genre)) ? _genre : null;
    final items = await cat.items('live',
        accountIds: _accounts, genre: genre, countries: countries, languages: languages, query: _query);
    if (!mounted || gen != _gen) return;
    setState(() {
      _countryOpts = countryOpts;
      _langOpts = langOpts;
      _countries = countries;
      _languages = languages;
      _genres = genres;
      _genre = genre;
      _items = _favOnly ? items.where((x) => _favKeys.contains(favKey(x))).toList() : items;
      if (Prefs.getStr('live.sort') == 'az') _items = _sortedAz(_items);
      _sel = -1;
      _loading = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealCurrent());
  }

  int _playingIndex() {
    final cur = Services.playback.current.value;
    if (cur == null) return -1;
    var i = _items.indexWhere((x) => x.id == cur.id);
    final origin = Services.playback.failoverOrigin;
    if (i < 0 && origin != null) i = _items.indexWhere((x) => x.id == origin.id);
    return i;
  }

  void _onHotkey(HK a) {
    if (_items.isEmpty) return;
    _hoverFrom = null; // the keyboard has the list now; a real mouse move hands it back
    // Channel flipping works from anywhere (fullscreen too) while a live channel plays.
    if (a == HK.channelNext || a == HK.channelPrev) {
      final cur = Services.playback.current.value;
      if (cur == null || cur.kind != 'live') return;
      final i = _playingIndex();
      if (i < 0) return;
      final j = (i + (a == HK.channelNext ? 1 : -1)) % _items.length;
      setState(() => _sel = j);
      _play(_items[j]);
      _revealIndex(j);
      return;
    }
    if (AppNav.index.value != AppNav.live) return;
    if (_sel < 0) _sel = _playingIndex();
    switch (a) {
      case HK.navDown:
        setState(() => _sel = (_sel + 1).clamp(0, _items.length - 1));
        _revealIndex(_sel);
      case HK.navUp:
        setState(() => _sel = (_sel - 1).clamp(0, _items.length - 1));
        _revealIndex(_sel);
      case HK.playSelected:
        debugPrint(_sel >= 0 && _sel < _items.length ? '[keys] playing selected #${_sel + 1}' : '[keys] Enter: nothing selected');
        if (_sel >= 0 && _sel < _items.length) _play(_items[_sel]);
      default:
        break;
    }
  }

  /// Tune to a channel by its number in the list (as shown, within current filters).
  void _goto(int n) {
    if (n < 1 || n > _items.length) {
      debugPrint('[live] no channel $n in this list');
      return;
    }
    _hoverFrom = null;
    setState(() => _sel = n - 1);
    _play(_items[n - 1]);
    _revealIndex(n - 1);
  }

  /// Keeps a row visible. Does nothing if it already is.
  void _revealIndex(int i) {
    if (i < 0 || !_scroll.hasClients) return;
    const rowH = 60.0;
    final pos = i * rowH;
    final view = _scroll.position.viewportDimension;
    final off = _scroll.offset;
    if (pos >= off && pos + rowH <= off + view) return;
    final target = (pos - view / 2 + rowH / 2).clamp(0.0, _scroll.position.maxScrollExtent).toDouble();
    _scroll.jumpTo(target);
  }

  static final _tagPrefix =
      RegExp(r'^\s*(?:\|[^|]{1,8}\||\[[^\]]{1,8}\]|[a-z]{2,4}(?:[-_ ][a-z]{2,3})?\s*[:|\-–])\s*');

  /// A-Z by the channel's own name: "US: ESPN" and "UK: ESPN" sort together under E.
  List<Item> _sortedAz(List<Item> items) {
    String key(Item i) {
      var s = i.name.toLowerCase().trim();
      for (var n = 0; n < 2; n++) {
        final t = s.replaceFirst(_tagPrefix, '');
        if (t == s || t.trim().isEmpty) break;
        s = t;
      }
      s = s.replaceFirst(RegExp(r'^(?:vip|hd|fhd|uhd|4k)\s+'), ''); // "VIP SKY CINEMA" files under S
      return s.replaceAll(RegExp(r'[^a-z0-9 ]'), '').trim();
    }
    final keyed = [for (final i in items) (key(i), i)]..sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final k in keyed) k.$2];
  }

  void _onPrefs() {
    if (mounted) setState(() {});
  }

  void _onCurrent() => WidgetsBinding.instance.addPostFrameCallback((_) => _revealCurrent());

  /// Keeps the playing channel visible in the list. Does nothing if it already is.
  void _revealCurrent() {
    final cur = Services.playback.current.value;
    if (cur == null || !_scroll.hasClients) return;
    var i = _items.indexWhere((x) => x.id == cur.id);
    final origin = Services.playback.failoverOrigin;
    if (i < 0 && origin != null) i = _items.indexWhere((x) => x.id == origin.id);
    if (i < 0) return;
    const rowH = 60.0;
    final pos = i * rowH;
    final view = _scroll.position.viewportDimension;
    final off = _scroll.offset;
    if (pos >= off && pos + rowH <= off + view) return;
    final target = (pos - view / 2 + rowH / 2).clamp(0.0, _scroll.position.maxScrollExtent).toDouble();
    _scroll.jumpTo(target);
  }

  void _onSearch(String v) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      _query = v;
      _reload();
    });
  }

  Future<void> _play(Item item) async {
    try {
      await Services.playback.play(item);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not play: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => ValueListenableBuilder<Item?>(
        valueListenable: Services.playback.current,
        builder: (context, playing, _) {
          // Live TV's player only shows live channels; movies and shows float in the mini player.
          final cur = (playing != null && playing.kind == 'live') ? playing : null;
          final countLine = Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _loading ? 'Loading...' : '${_fmt(_items.length)} channels',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: BMFonts.mono, fontSize: 11, color: BMColors.dim),
                  ),
                ),
                MenuAnchor(
                  menuChildren: [
                    for (final (value, label) in const [(null, 'Provider order'), ('az', 'A–Z')])
                      MenuItemButton(
                        leadingIcon: Icon(Prefs.getStr('live.sort') == value ? Icons.check : null, size: 16),
                        onPressed: () {
                          Prefs.setStr('live.sort', value);
                          _reload();
                        },
                        child: Text(label),
                      ),
                  ],
                  builder: (context, ctrl, _) => TextButton.icon(
                    onPressed: () => ctrl.isOpen ? ctrl.close() : ctrl.open(),
                    icon: Icon(Icons.sort, size: 14, color: BMColors.dim),
                    label: Text(
                      'Sort: ${Prefs.getStr('live.sort') == 'az' ? 'A–Z' : 'Provider order'}',
                      style: TextStyle(fontFamily: BMFonts.mono, fontSize: 11, color: BMColors.dim),
                    ),
                  ),
                ),
              ],
            ),
          );
          // Guide on the left, video on the right, until it truly can't fit; stack only in tiny windows.
          if (box.maxWidth >= 620) {
            // Playing: slimmer guide so the video gets the room. Idle: the guide takes it all.
            final maxGuide = max(260.0, box.maxWidth - 320);
            final listW = cur == null
                ? box.maxWidth
                : (_guideW ?? (box.maxWidth * 0.3).clamp(280.0, 420.0).toDouble()).clamp(260.0, maxGuide).toDouble();
            // Folded away (only while something plays): kept alive off screen, so the guide's
            // search and scroll position are still there when it comes back.
            final folded = _folded && cur != null;
            return Row(
              children: [
                Offstage(
                  offstage: folded,
                  child: SizedBox(
                    width: listW,
                    child: Column(
                      children: [_toolbar(compact: cur != null), _pills(), countLine, Expanded(child: _list(cur))],
                    ),
                  ),
                ),
                if (folded) FoldedStrip(onTap: () => setState(() => _folded = false)),
                if (cur != null && !folded) _dragHandle(box.maxWidth, listW),
                if (cur != null) Expanded(child: _PlayerArea(item: cur, acctNames: _acctNames)),
              ],
            );
          }
          // Narrow window: video on top (slim bar when idle), guide underneath.
          final playerH = cur == null ? 120.0 : min(box.maxWidth * 9 / 16 + 40, box.maxHeight * 0.6);
          return Column(
            children: [
              SizedBox(height: playerH, child: _PlayerArea(item: cur, acctNames: _acctNames)),
              const Divider(height: 1),
              // A tiny window (the floating player shrinks it) has no room for the guide: leave it
              // out rather than overflow.
              Expanded(
                child: LayoutBuilder(
                  builder: (context, rest) => rest.maxHeight < 200
                      ? const SizedBox.shrink()
                      : Column(
                          children: [
                            _toolbar(compact: box.maxWidth < 600),
                            _pills(),
                            countLine,
                            Expanded(child: _list(cur)),
                          ],
                        ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _toolbar({required bool compact}) {
    final search = SkinTextures.box(TextureArea.raised, BMColors.surfaceHigh, radius: BorderRadius.circular(10), child: TextField(
      controller: _searchCtrl,
      onChanged: _onSearch,
      decoration: InputDecoration(
        hintText: 'Search channels...',
        suffixIcon: _searchCtrl.text.isEmpty
            ? null
            : IconButton(
                tooltip: 'Clear search',
                icon: const Icon(Icons.close, size: 18),
                onPressed: () {
                  _searchCtrl.clear();
                  _onSearch('');
                },
              ),
        prefixIcon: Icon(Icons.search, color: BMColors.dim),
        isDense: true,
        filled: true,
        fillColor: Colors.transparent, // the box around it has the color (and texture)
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
      ),
    ));
    final filters = FilterMenu(
      countries: _countryOpts,
      languages: _langOpts,
      selCountries: _countries,
      selLanguages: _languages,
      onChanged: (c, l) {
        setState(() {
          _countries = c;
          _languages = l;
        });
        _reload();
      },
    );
    final accounts = AccountPicker(
      names: _acctNames,
      selected: _accounts,
      onChanged: (s) {
        setState(() => _accounts = s);
        _reload();
      },
    );
    if (compact) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Column(
          children: [
            search,
            const SizedBox(height: 8),
            Row(children: [Expanded(child: filters), const SizedBox(width: 8), Expanded(child: accounts)]),
          ],
        ),
      );
    }
    return LayoutBuilder(builder: (context, box) {
      // Slim guide: search on top, Filters and Accounts below, so nothing gets cut off.
      if (box.maxWidth < 480) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: Column(
            children: [
              search,
              const SizedBox(height: 8),
              Row(children: [Expanded(child: filters), const SizedBox(width: 8), Expanded(child: accounts)]),
            ],
          ),
        );
      }
      return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Row(
        children: [
          Expanded(child: search),
          const SizedBox(width: 12),
          filters,
          const SizedBox(width: 8),
          accounts,
        ],
      ),
    );
    });
  }

  /// The line between guide and video. Drag it like a spreadsheet column.
  Widget _dragHandle(double total, double current) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragUpdate: (d) => setState(
          () => _guideW = (current + d.delta.dx).clamp(260.0, max(260.0, total - 320)).toDouble(),
        ),
        onHorizontalDragEnd: (_) => _savePrefs(),
        // No alignment here: that would let the Stack shrink to the grip's 5 px and clip the
        // fold tab to a sliver you can barely click. Full width, the whole tab shows and clicks.
        child: SizedBox(
          width: kFoldLine,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(width: 1, color: BMColors.border),
              Container(
                width: 5,
                height: 44,
                decoration: BoxDecoration(color: BMColors.dim, borderRadius: BorderRadius.circular(3)),
              ),
              // Fold the list away (only ever on a click).
              Positioned(top: 8, child: FoldTab(onTap: () => setState(() => _folded = true))),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pills() {
    return SizedBox(
      height: 44 + SideScroll.barSpace,
      child: SideScroll(builder: (c) => ListView(
        controller: c,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, SideScroll.barSpace),
        children: [
          _Pill(label: 'All', selected: _genre == null && !_favOnly, onTap: () {
            setState(() {
              _genre = null;
              _favOnly = false;
            });
            _reload();
          }),
          _Pill(label: '★ Favorites', selected: _favOnly, onTap: () {
            setState(() {
              _favOnly = true;
              _genre = null;
            });
            _reload();
          }),
          for (final g in _genres)
            _Pill(label: g, selected: _genre == g, onTap: () {
              setState(() {
                _genre = g;
                _favOnly = false;
              });
              _reload();
            }),
        ],
      )),
    );
  }

  Widget _list(Item? cur) {
    if (_items.isEmpty) {
      return Center(
        child: _loading
            ? const CircularProgressIndicator()
            : Text('No channels match. Load an account in Accounts, or loosen the filters.',
                style: TextStyle(color: BMColors.dim)),
      );
    }
    // Number column fits the biggest number in the list, plus a little gap.
    final numberWidth = Prefs.getBool('live.hideNumbers') ? 0.0 : _items.length.toString().length * 7.5 + 10;
    final origin = Services.playback.failoverOrigin;
    return Stack(
      children: [
        // Three highlights, each with its own look: playing (accent tint and the sound bars),
        // keyboard (accent outline), mouse (the soft hover bar). Only one of the last two shows at
        // a time: while the arrow keys drive, the mouse's bar is hidden (the list scrolls under a
        // resting mouse, which made a second box wander around); moving the mouse a little hands
        // the list back to the mouse and clears the outline.
        MouseRegion(
          onHover: (e) {
            if (_sel < 0) return;
            final from = _hoverFrom ??= e.position;
            if ((e.position - from).distance > 12) setState(() => _sel = -1);
          },
          child: ListView.builder(
      controller: _scroll,
      itemCount: _items.length,
      itemExtent: 60,
      itemBuilder: (context, i) {
        final it = _items[i];
        return _ChannelRow(
          index: i,
          item: it,
          accountName: _acctNames[it.accountId] ?? '',
          active: cur?.id == it.id,
          // The channel you picked, when a backup is playing instead: a small tag, no tint.
          picked: origin?.id == it.id && cur?.id != it.id,
          onTap: () => _play(it),
          numberWidth: numberWidth,
          isFav: _favKeys.contains(favKey(it)),
          onFav: () => Services.favorites.toggle(it),
          selected: i == _sel,
          keyboard: _sel >= 0,
        );
      },
    ),
        ),
        // Jump to the top or bottom; B (or the shortcut you set) goes back to where you were.
        Positioned(right: 10, bottom: 10, child: JumpButtons(controller: _scroll)),
      ],
    );
  }
}

class _PlayerArea extends StatelessWidget {
  final Item? item;
  final Map<String, String> acctNames;
  const _PlayerArea({required this.item, required this.acctNames});

  @override
  Widget build(BuildContext context) {
    final cur = item;
    if (cur == null) {
      return Container(
        color: Colors.black,
        alignment: Alignment.center,
        child: Text('Select a channel to begin', style: TextStyle(color: BMColors.dim, fontSize: 16)),
      );
    }
    return Container(
      color: Colors.black,
      child: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                Video(
                  controller: Services.playback.controller,
                  // mpv draws subtitles itself (libass), including image-based ones.
                  subtitleViewConfiguration: const SubtitleViewConfiguration(visible: false),
                  controls: (state) => BMControls(state: state, rightInset: 0),
                ),
                const Positioned.fill(child: HandOffOverlay()),
                const PlayerMessage(),
              ],
            ),
          ),
          Container(
            width: double.infinity,
            height: 40,
            decoration: SkinTextures.panel(BMColors.surface),
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: displayName(cur.name).title, style: TextStyle(fontWeight: FontWeight.w700, color: BMColors.text)),
                TextSpan(text: '   ${acctNames[cur.accountId] ?? ''}', style: TextStyle(color: BMColors.mango)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _Pill({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) => SkinPill(label: label, selected: selected, onTap: onTap);
}

class _ChannelRow extends StatelessWidget {
  final int index;
  final Item item;
  final String accountName;
  final bool active;
  final VoidCallback onTap;
  final double numberWidth;
  final bool isFav;
  final VoidCallback onFav;
  final bool selected;
  final bool picked;
  final bool keyboard; // the arrow keys are driving the list: no mouse highlight on any row
  const _ChannelRow({required this.index, required this.item, required this.accountName, required this.active, required this.onTap, required this.numberWidth, required this.isFav, required this.onFav, this.selected = false, this.picked = false, this.keyboard = false});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: Services.epg.changes,
      builder: (context, _, _) {
    Services.epg.request(item);
    final now = Services.epg.nowFor(item);
    final next = Services.epg.nextFor(item);
    final sub = now != null
        ? 'Now: ${now.title} (until ${epgTime(now.end)})${next != null ? '  ·  Next: ${next.title}' : ''}'
        : [item.genre, item.country, item.category].where((s) => s.isNotEmpty).join('  ·  ');
    return InkWell(
      onTap: onTap,
      hoverColor: keyboard ? Colors.transparent : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: active ? BMColors.mango.withAlpha(0x22) : null,
          image: active ? SkinTextures.image(Skins.skin, TextureArea.accent) : null,
          border: Border(bottom: BorderSide(color: BMColors.border, width: 0.5)),
        ),
        // Keyboard selection: an outline drawn on top, so nothing in the row shifts.
        foregroundDecoration: selected ? BoxDecoration(border: Border.all(color: BMColors.mango, width: 1.5)) : null,
        child: Row(
          children: [
            if (numberWidth > 0)
            SizedBox(
              width: numberWidth,
              child: Text('${index + 1}', style: TextStyle(fontFamily: BMFonts.mono, fontSize: 12, color: BMColors.dim)),
            ),
            _Logo(url: item.logo, name: item.name),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Clean channel name, with country and quality as small tags ("HBO COMEDY" US HD).
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          displayName(item.name).title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: active ? BMColors.mango : BMColors.text),
                        ),
                      ),
                      if (displayName(item.name).tags.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        TagChips(displayName(item.name).tags, max: 3),
                      ],
                      if (picked) ...[
                        const SizedBox(width: 6),
                        Tooltip(
                          message: "The channel you picked. It wasn't working, so a backup is playing.",
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              border: Border.all(color: BMColors.mango),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('PICKED',
                                style: TextStyle(fontSize: 9.5, height: 1.3, fontWeight: FontWeight.w700, color: BMColors.mango, fontFamily: BMFonts.mono)),
                          ),
                        ),
                      ],
                    ],
                  ),
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: sub, style: TextStyle(color: BMColors.dim)),
                      if (accountName.isNotEmpty)
                        TextSpan(text: '   $accountName', style: TextStyle(color: BMColors.mango, fontWeight: FontWeight.w600)),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
            ),
            if (active) Icon(Icons.graphic_eq, color: BMColors.mango, size: 18),
            IconButton(
              tooltip: isFav ? 'Remove from favorites' : 'Add to favorites',
              onPressed: onFav,
              hoverColor: keyboard ? Colors.transparent : null,
              icon: Icon(isFav ? Icons.star : Icons.star_border, color: isFav ? BMColors.mango : BMColors.dim, size: 20),
            ),
          ],
        ),
      ),
    );
      },
    );
  }
}

class _Logo extends StatelessWidget {
  final String url;
  final String name;
  const _Logo({required this.url, required this.name});

  @override
  Widget build(BuildContext context) {
    final t = name.trim();
    final initials = t.isEmpty ? '?' : t.substring(0, min(2, t.length)).toUpperCase();
    final fallback = Container(
      width: 44,
      height: 44,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: BMColors.surfaceHigh, borderRadius: BorderRadius.circular(8)),
      child: Text(initials, style: TextStyle(fontFamily: BMFonts.mono, fontSize: 12, color: BMColors.dim)),
    );
    if (!url.startsWith('http')) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.network(
        url,
        width: 44,
        height: 44,
        fit: BoxFit.contain,
        cacheWidth: 88,
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }
}
