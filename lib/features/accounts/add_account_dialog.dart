import 'dart:async';
import '../../app/skins.dart';
import '../../core/widgets/halloween.dart';
import '../../core/widgets/thanksgiving.dart';
import '../../core/widgets/christmas.dart';
import '../../core/widgets/new_year.dart';
import 'package:flutter/material.dart';
import '../../app/theme.dart';
import '../../core/services.dart';
import '../../core/accounts/account_parser.dart';
import '../../core/providers/stalker.dart';

/// Add Account: quick paste on top, the form underneath.
/// Paste fills the form; you can edit anything before saving.
class AddAccountDialog extends StatefulWidget {
  const AddAccountDialog({super.key});

  @override
  State<AddAccountDialog> createState() => _AddAccountDialogState();
}

class _AddAccountDialogState extends State<AddAccountDialog> {
  final _paste = TextEditingController();
  final _server = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _mac = TextEditingController();
  final _url = TextEditingController();
  final _name = TextEditingController();
  final _serial = TextEditingController(); // Stalker, optional: made from the MAC when blank
  final _deviceId = TextEditingController(); // Stalker, optional: made from the MAC when blank
  String _type = 'xtream';
  bool _showPass = false;
  bool _saving = false;
  List<String> _notes = [];
  String? _error;
  String? _testMsg;
  bool _testOk = false;
  bool _testing = false;
  ParsedAccount? _parsed; // what the last paste turned into (several MACs, an M3U login on the side...)
  Timer? _pasteTimer;

  @override
  void dispose() {
    _pasteTimer?.cancel();
    for (final c in [_paste, _server, _user, _pass, _mac, _url, _name, _serial, _deviceId]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Reads the paste box as soon as you paste (Detect does the same on demand).
  void _onPasteChanged(String _) {
    _pasteTimer?.cancel();
    _pasteTimer = Timer(const Duration(milliseconds: 400), () {
      if (mounted && _paste.text.trim().isNotEmpty) _detect();
    });
  }

  void _detect() {
    // A skin code (from Settings > Skins) pasted here by mistake, or on purpose: offer to add it.
    final skin = SkinCode.find(_paste.text);
    if (skin != null) {
      _offerSkin(skin);
      return;
    }
    final p = parseAccountText(_paste.text);
    setState(() {
      _error = null;
      _parsed = p;
      if (p.isEmpty) {
        _notes = ['Nothing recognizable found. Fill in the form below.'];
        return;
      }
      _type = p.type;
      if (p.server.isNotEmpty) _server.text = p.server;
      if (p.username.isNotEmpty) _user.text = p.username;
      if (p.password.isNotEmpty) _pass.text = p.password;
      if (p.mac.isNotEmpty) _mac.text = p.mac;
      if (p.url.isNotEmpty) _url.text = p.url;
      if (_name.text.trim().isEmpty && p.suggestedName.isNotEmpty) _name.text = p.suggestedName;
      _notes = [
        if (p.summary.isNotEmpty) p.summary,
        if (p.macs.length > 1) 'Saving adds one account per MAC (you\'ll confirm first).',
        ...p.notes,
      ];
    });
  }

  bool _offering = false;

  /// The paste was a skin code, not an account: add it to My skins and switch to it?
  Future<void> _offerSkin(Skin skin) async {
    if (_offering) return;
    _offering = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('That\'s a skin code'),
        content: Text('It\'s "${skin.name}", a Black Mango skin, not an account. Add it to My skins and switch to it?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Add skin')),
        ],
      ),
    );
    _offering = false;
    if (!mounted) return;
    if (ok != true) {
      setState(() {
        _paste.clear();
        _notes = [];
      });
      return;
    }
    final named = skin.copyWith(name: Skins.uniqueName(skin.name));
    await Skins.save(named);
    await Skins.pick(named);
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    messenger.showSnackBar(SnackBar(content: Text('Added "${named.name}" to My skins. Find it in Settings > Skins.')));
  }

  /// The paste also had an Xtream / M3U login for the same provider: use that instead of the MAC.
  void _useAltLogin() {
    final p = _parsed;
    if (p == null || !p.hasAltLogin) return;
    setState(() {
      _type = 'xtream';
      _server.text = p.altServer;
      _user.text = p.altUsername;
      _pass.text = p.altPassword;
      _notes = ['Switched to the M3U login (Xtream). The whole catalog loads at once this way.'];
    });
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testMsg = null;
    });
    try {
      final msg = await Services.catalog.testInputs(
        type: _type,
        server: normalizeServer(_server.text),
        username: _user.text.trim(),
        password: _pass.text,
        url: _url.text.trim(),
        mac: _mac.text.trim(),
        serial: _serial.text.trim(),
        deviceId: _deviceId.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _testOk = true;
        _testMsg = msg;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testOk = false;
        _testMsg = 'Test failed: $e';
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    final server = normalizeServer(_server.text);
    final url = _url.text.trim();
    String? err;
    if (_type == 'xtream' && (server.isEmpty || _user.text.trim().isEmpty || _pass.text.isEmpty)) {
      err = 'Server, username, and password are required.';
    } else if (_type == 'stalker' && (server.isEmpty || _mac.text.trim().isEmpty)) {
      err = 'Portal URL and MAC address are required.';
    } else if (_type == 'm3u' && url.isEmpty) {
      err = 'Playlist URL is required.';
    }
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    // Several MACs in the paste (and you kept the first one in the form): one account each, after you confirm.
    final macs = _parsed?.macs ?? const <String>[];
    var allMacs = false;
    if (_type == 'stalker' && macs.length > 1 && StalkerIdentity.normMac(_mac.text) == macs.first) {
      final choice = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Add ${macs.length} accounts?'),
          content: Text('This paste has ${macs.length} MAC addresses for the same portal. '
              'Add one account for each, or just the one in the form?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Just this one')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text('Add ${macs.length} accounts')),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      allMacs = choice;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final displayServer = _type == 'm3u' ? normalizeServer(hostOf(url)) : server;
    final fallbackName = hostOf(displayServer);
    final name = _name.text.trim().isNotEmpty ? _name.text.trim() : (fallbackName.isNotEmpty ? fallbackName : 'My Provider');
    if (allMacs) {
      await _saveEach(name, displayServer, macs);
      return;
    }
    try {
      final id = await Services.accounts.add(
        type: _type,
        name: name,
        server: displayServer,
        username: _type == 'xtream' ? _user.text.trim() : '',
        password: _type == 'xtream' ? _pass.text : '',
        mac: _type == 'stalker' ? StalkerIdentity.normMac(_mac.text) : '',
        url: _type == 'm3u' ? url : '',
      );
      if (_type == 'stalker') {
        await StalkerSettings.write(id, {
          if (_serial.text.trim().isNotEmpty) 'serial': _serial.text.trim(),
          if (_deviceId.text.trim().isNotEmpty) 'deviceId': _deviceId.text.trim(),
        });
      }
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      final overlay = Overlay.of(context, rootOverlay: true);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(content: Text('Saved "$name". Loading...')));
      if (Skins.skin.halloween) Ghost.boo(overlay, name); // Halloween skins: a ghost says Boo!
      if (Skins.skin.holiday == 'thanksgiving') Turkey.gobble(overlay, name); // Thanksgiving: Gobble!
      if (Skins.skin.holiday == 'christmas') Present.open(overlay, name); // Christmas: Ho ho ho!
      if (Skins.skin.holiday == 'newyear') PartyPopper.open(overlay, name); // New Year's: Cheers!
      final account = await Services.accounts.get(id);
      if (account != null) {
        Services.catalog.load(account).then(
          (msg) => messenger.showSnackBar(SnackBar(content: Text('$name: $msg'))),
          onError: (e) => messenger.showSnackBar(SnackBar(content: Text('$name: load failed: $e'))),
        );
      }
    } catch (e) {
      setState(() {
        _saving = false;
        _error = 'Could not save: $e';
      });
    }
  }

  /// One Stalker account per MAC, named like "portal.example · AB:CD", then loaded one after another.
  Future<void> _saveEach(String baseName, String server, List<String> macs) async {
    final ids = <(String, String)>[];
    try {
      for (final mac in macs) {
        final name = '$baseName · ${macTail(mac)}';
        final id = await Services.accounts.add(type: 'stalker', name: name, server: server, mac: StalkerIdentity.normMac(mac));
        ids.add((id, name));
      }
    } catch (e) {
      setState(() {
        _saving = false;
        _error = 'Could not save: $e';
      });
      return;
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final overlay = Overlay.of(context, rootOverlay: true);
    Navigator.pop(context);
    messenger.showSnackBar(SnackBar(content: Text('Saved ${ids.length} accounts. Loading them one at a time...')));
    if (Skins.skin.halloween) Ghost.boo(overlay, ids.length == 1 ? ids.first.$2 : '${ids.length} accounts');
    if (Skins.skin.holiday == 'thanksgiving') Turkey.gobble(overlay, ids.length == 1 ? ids.first.$2 : '${ids.length} accounts');
    if (Skins.skin.holiday == 'christmas') Present.open(overlay, ids.length == 1 ? ids.first.$2 : '${ids.length} accounts');
    if (Skins.skin.holiday == 'newyear') PartyPopper.open(overlay, ids.length == 1 ? ids.first.$2 : '${ids.length} accounts');
    for (final (id, name) in ids) {
      final account = await Services.accounts.get(id);
      if (account == null) continue;
      try {
        final msg = await Services.catalog.load(account);
        messenger.showSnackBar(SnackBar(content: Text('$name: $msg')));
      } catch (e) {
        messenger.showSnackBar(SnackBar(content: Text('$name: load failed: $e')));
      }
    }
  }

  InputDecoration _dec(String hint, {Widget? suffix}) {
    OutlineInputBorder b(Color c) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c),
        );
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: BMColors.dim),
      filled: true,
      fillColor: BMColors.surfaceHigh,
      suffixIcon: suffix,
      border: b(BMColors.border),
      enabledBorder: b(BMColors.border),
      focusedBorder: b(BMColors.mango),
    );
  }

  List<Widget> _fields() {
    switch (_type) {
      case 'stalker':
        return [
          const _Label('PORTAL URL'),
          TextField(controller: _server, decoration: _dec('http://portal.com:8080/c/')),
          const SizedBox(height: 12),
          const _Label('MAC ADDRESS'),
          TextField(
            controller: _mac,
            decoration: _dec('00:1A:79:XX:XX:XX'),
            onChanged: (_) => setState(() {}), // refreshes the Advanced hints
          ),
          _advanced(),
        ];
      case 'm3u':
        return [
          const _Label('PLAYLIST URL'),
          TextField(controller: _url, decoration: _dec('https://...m3u')),
        ];
      default:
        return [
          const _Label('SERVER URL'),
          TextField(controller: _server, decoration: _dec('http://provider.com:8080')),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _Label('USERNAME'),
                    TextField(controller: _user, decoration: _dec('')),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _Label('PASSWORD'),
                    TextField(
                      controller: _pass,
                      obscureText: !_showPass,
                      decoration: _dec(
                        '',
                        suffix: IconButton(
                          tooltip: _showPass ? 'Hide' : 'Show',
                          icon: Icon(_showPass ? Icons.visibility_off : Icons.visibility, color: BMColors.dim),
                          onPressed: () => setState(() => _showPass = !_showPass),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ];
    }
  }

  /// Stalker extras, tucked away. Blank fields are made from the MAC, shown as the hint.
  Widget _advanced() {
    final mac = _mac.text.trim();
    final validMac = RegExp(r'^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}$').hasMatch(mac);
    final autoSerial = validMac ? StalkerIdentity.autoSerial(mac) : 'Made from the MAC';
    final autoDevice = validMac ? StalkerIdentity.autoDeviceId(mac) : 'Made from the MAC';
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 4),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        title: Text('Advanced', style: TextStyle(fontSize: 13, color: BMColors.dim)),
        subtitle: Text(
          'Serial and device ID are made from the MAC. Only fill these in if your provider gave you specific ones.',
          style: TextStyle(fontSize: 11, color: BMColors.dim),
        ),
        children: [
          const _Label('SERIAL NUMBER'),
          TextField(controller: _serial, decoration: _dec(autoSerial)),
          const SizedBox(height: 12),
          const _Label('DEVICE ID'),
          TextField(controller: _deviceId, decoration: _dec(autoDevice)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: BMColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: BMColors.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 780),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('Add Account', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: BMColors.text)),
                  const Spacer(),
                  IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close)),
                ],
              ),
              const SizedBox(height: 12),
              const _Label('QUICK PASTE'),
              TextField(
                controller: _paste,
                onChanged: _onPasteChanged,
                minLines: 3,
                maxLines: 6,
                decoration: _dec("Paste a link, login details, or your provider's welcome message"),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _detect,
                    icon: const Icon(Icons.auto_fix_high, size: 18),
                    label: const Text('Detect'),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(_notes.join('  '), style: TextStyle(color: BMColors.mango, fontSize: 12)),
                  ),
                ],
              ),
              if (_type == 'stalker' && (_parsed?.hasAltLogin ?? false))
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _useAltLogin,
                    icon: const Icon(Icons.swap_horiz, size: 18),
                    label: const Text('Use the M3U login instead (usually better: the whole catalog loads at once)'),
                  ),
                ),
              const SizedBox(height: 20),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'xtream', label: Text('Xtream API')),
                  ButtonSegment(value: 'stalker', label: Text('Stalker / MAG')),
                  ButtonSegment(value: 'm3u', label: Text('M3U URL')),
                ],
                selected: {_type},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() => _type = s.first),
              ),
              const SizedBox(height: 16),
              ..._fields(),
              const SizedBox(height: 12),
              const _Label('NAME (OPTIONAL)'),
              TextField(controller: _name, decoration: _dec('My Provider')),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: const TextStyle(color: Colors.redAccent)),
              ],
              if (_testMsg != null) ...[
                const SizedBox(height: 12),
                Text(_testMsg!, style: TextStyle(color: _testOk ? const Color(0xFF4CAF50) : Colors.redAccent)),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _testing ? null : _test,
                    child: Text(_testing ? 'Testing...' : 'Test'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: Text(_saving ? 'Saving...' : 'Save & Load'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Label extends StatelessWidget {
  final String text;
  const _Label(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text, style: TextStyle(fontFamily: BMFonts.mono, fontSize: 11, letterSpacing: 1.5, color: BMColors.dim)),
    );
  }
}
