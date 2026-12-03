import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tag_link.dart';

/// Your tag: the code printed on the label (E406BFC1376A) is its Bluetooth address.
const defaultTagMac = '';

/// MOKO factory password.
const defaultPassword = '';

/// Lets any page show a snackbar.
final messengerKey = GlobalKey<ScaffoldMessengerState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  final session = TagSession(prefs);
  runApp(
    MaterialApp(
      title: 'My M1P',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: messengerKey,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF1E6FD9)),
      home: ConnectPage(session: session),
    ),
  );
}

void showSnack(String text) {
  messengerKey.currentState
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

// =====================================================================
// Connection + settings, shared by both pages
// =====================================================================

class TagSession extends ChangeNotifier {
  TagSession(this.prefs)
      : mac = prefs.getString('mac') ?? defaultTagMac,
        password = prefs.getString('pw') ?? defaultPassword,
        ledSeconds = prefs.getInt('led_s') ?? 10,
        ledSpeed = prefs.getInt('led_i') ?? 5,
        buzSeconds = prefs.getInt('buz_s') ?? 5,
        buzSpeed = prefs.getInt('buz_i') ?? 5;

  final SharedPreferences prefs;

  String mac;
  String password;
  int ledSeconds;
  int ledSpeed;
  int buzSeconds;
  int buzSpeed;
  int? tone;

  String status = 'Not connected';
  bool busy = false;
  bool ready = false;

  /// True while the app is reconnecting by itself after the tag dropped the link.
  bool reconnecting = false;
  String connectedName = '';

  final List<String> logs = [];
  final Map<Alert, DateTime> until = {};

  TagLink? _link;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  bool _userDisconnect = false;

  void save() {
    prefs.setString('mac', mac);
    prefs.setString('pw', password);
    prefs.setInt('led_s', ledSeconds);
    prefs.setInt('led_i', ledSpeed);
    prefs.setInt('buz_s', buzSeconds);
    prefs.setInt('buz_i', buzSpeed);
  }

  void update(void Function() change) {
    change();
    save();
    notifyListeners();
  }

  void log(String line) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    logs.insert(0, '$t  $line');
    if (logs.length > 200) logs.removeLast();
    notifyListeners();
  }

  void _set(String s, {bool? isReady}) {
    status = s;
    if (isReady != null) ready = isReady;
    notifyListeners();
  }

  /// Connects to [mac]. Pass [device] when it came from the scan list (skips the search).
  Future<bool> connect({BluetoothDevice? device, String? name}) async {
    if (busy) return false;
    busy = true;
    _userDisconnect = false;
    notifyListeners();
    try {
      await _closeLink();
      save();

      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        try {
          await FlutterBluePlus.turnOn();
        } catch (_) {
          // user said no
        }
      }

      var dev = device;
      if (dev == null) {
        _set('Looking for your tag…', isReady: false);
        log('Scanning for $mac only');
        final found = Completer<BluetoothDevice>();
        final sub = FlutterBluePlus.scanResults.listen((results) {
          for (final r in results) {
            if (r.device.remoteId.str.toUpperCase() == mac && !found.isCompleted) {
              log('Found your tag (signal ${r.rssi} dBm)');
              found.complete(r.device);
            }
          }
        });
        await FlutterBluePlus.startScan(
          androidUsesFineLocation: true,
          androidScanMode: AndroidScanMode.lowLatency,
          timeout: const Duration(seconds: 20),
        );
        try {
          dev = await found.future.timeout(const Duration(seconds: 20));
        } on TimeoutException {
          dev = null;
        }
        await sub.cancel();
        await FlutterBluePlus.stopScan();
      }
      if (dev == null) {
        _set('Tag not found. Make sure it is switched on, close the MOKO app, '
            'hold it next to the phone and try again.');
        return false;
      }

      TagLink? link;
      for (var attempt = 1; attempt <= 3 && link == null; attempt++) {
        if (!reconnecting) _set(attempt == 1 ? 'Connecting…' : 'Connecting… (try $attempt of 3)');
        final l = TagLink(dev, log);
        try {
          await l.open();
          link = l;
        } on NotAMokoTag catch (e) {
          await l.close();
          _set(e.message);
          return false;
        } catch (e) {
          log('Try $attempt failed: $e');
          await l.close();
          if (attempt < 3) await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      if (link == null) {
        _set('Found the tag but could not connect. Close the MOKO app and try again.');
        return false;
      }
      _link = link;

      if (await link.isPasswordRequired()) {
        if (!reconnecting) _set('Logging in…');
        if (!await link.login(password)) {
          await _closeLink();
          _set('Wrong password. Fix it in the Password box and try again.');
          return false;
        }
        log('Password accepted');
      }

      final connectedDevice = dev;
      _connSub = connectedDevice.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected && identical(_link, link)) {
          _link = null;
          if (_userDisconnect) {
            until.clear();
            _set('Disconnected', isReady: false);
          } else {
            // The tag dropped the link (some tags do this after an alert): reconnect by ourselves.
            _autoReconnect(connectedDevice);
          }
        }
      });

      try {
        tone = await link.readBuzzerFrequency();
      } catch (e) {
        log('Could not read buzzer tone: $e');
      }
      connectedName = (name == null || name.isEmpty) ? 'My tag' : name;
      _set('Connected ✓', isReady: true);
      return true;
    } catch (e) {
      await _closeLink();
      _set('Error: $e', isReady: false);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _autoReconnect(BluetoothDevice dev) async {
    if (reconnecting) return;
    reconnecting = true;
    log('Tag dropped the link - reconnecting in the background');
    _set('Connected ✓', isReady: false);
    var ok = false;
    for (var attempt = 1; attempt <= 3 && !ok && !_userDisconnect; attempt++) {
      await Future<void>.delayed(Duration(milliseconds: attempt == 1 ? 300 : 1000));
      if (_userDisconnect) break;
      ok = await connect(device: dev, name: connectedName);
    }
    reconnecting = false;
    if (!ok && !_userDisconnect) {
      _set('The tag disconnected', isReady: false);
      showSnack('The tag disconnected and could not reconnect');
    } else {
      notifyListeners();
    }
  }

  Future<void> _closeLink() async {
    await _connSub?.cancel();
    _connSub = null;
    final l = _link;
    _link = null;
    if (l != null) await l.close();
  }

  Future<void> disconnect() async {
    _userDisconnect = true;
    await _closeLink();
    until.clear();
    _set('Not connected', isReady: false);
  }

  /// The link to use; if a background reconnect is running, waits for it (up to 10 s).
  Future<TagLink?> _liveLink() async {
    for (var i = 0; i < 100; i++) {
      final l = _link;
      if (l != null && ready) return l;
      if (!reconnecting && !busy) return null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return null;
  }

  /// Shown as connected while a quick background reconnect is running.
  bool get looksConnected => ready || reconnecting;

  Future<void> remind(List<Alert> alerts) async {
    final link = await _liveLink();
    if (link == null) return;
    for (final a in alerts) {
      final seconds = a == Alert.led ? ledSeconds : buzSeconds;
      final speed = a == Alert.led ? ledSpeed : buzSpeed;
      until[a] = DateTime.now().add(Duration(seconds: seconds));
      notifyListeners();
      try {
        final ok = await link.remind(a, seconds, speed);
        if (!ok) {
          until.remove(a);
          notifyListeners();
          showSnack(a == Alert.buzzer
              ? 'The tag refused the buzzer (it may not have one)'
              : 'The tag refused the LED command');
        }
      } catch (e) {
        until.remove(a);
        notifyListeners();
        showSnack('$e');
      }
    }
  }

  Future<void> setTone(int hz) async {
    final link = await _liveLink();
    if (link == null) return;
    try {
      if (await link.setBuzzerFrequency(hz)) {
        tone = hz;
        notifyListeners();
        showSnack('Tone set to $hz Hz');
      } else {
        showSnack('The tag refused the tone change');
      }
    } catch (e) {
      showSnack('$e');
    }
  }

  int secondsLeft(Alert a) {
    final end = until[a];
    if (end == null) return 0;
    final ms = end.difference(DateTime.now()).inMilliseconds;
    return ms <= 0 ? 0 : (ms / 1000).ceil();
  }
}

// =====================================================================
// PAGE 1: connect (type the address, or scan and pick)
// =====================================================================

class _Nearby {
  _Nearby(this.device, this.name, this.rssi);
  final BluetoothDevice device;
  String name;
  double rssi; // smoothed, so the list doesn't jump around
}

class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key, required this.session});
  final TagSession session;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  TagSession get s => widget.session;

  late final TextEditingController _mac = TextEditingController(text: s.mac);
  late final TextEditingController _pw = TextEditingController(text: s.password);

  final Map<String, _Nearby> _nearby = {};
  StreamSubscription<List<ScanResult>>? _resultsSub;
  StreamSubscription<bool>? _scanningSub;
  bool _scanning = false;
  int? _minRssi = -70;

  @override
  void initState() {
    super.initState();
    s.addListener(_refresh);
    _scanningSub = FlutterBluePlus.isScanning.listen((v) {
      if (mounted) setState(() => _scanning = v);
    });
  }

  @override
  void dispose() {
    s.removeListener(_refresh);
    _resultsSub?.cancel();
    _scanningSub?.cancel();
    _mac.dispose();
    _pw.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  static bool _isBeacon(ScanResult r) {
    final ad = r.advertisementData;
    for (final id in ad.serviceData.keys) {
      final u = id.str128.toLowerCase();
      if (u.startsWith('0000ea01') || u.startsWith('0000feab') || u.startsWith('0000feaa')) return true;
    }
    final apple = ad.manufacturerData[0x004C];
    if (apple != null && apple.length >= 23) return true;
    return ad.advName.startsWith('MK');
  }

  Future<void> _scan() async {
    setState(_nearby.clear);
    _resultsSub ??= FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        if (!_isBeacon(r)) continue;
        final id = r.device.remoteId.str.toUpperCase();
        final old = _nearby[id];
        final name = r.advertisementData.advName.isNotEmpty
            ? r.advertisementData.advName
            : (old?.name ?? 'N/A');
        if (old == null) {
          _nearby[id] = _Nearby(r.device, name, r.rssi.toDouble());
        } else {
          old.name = name;
          old.rssi = old.rssi * 0.7 + r.rssi * 0.3;
        }
      }
      if (mounted) setState(() {});
    });
    try {
      await FlutterBluePlus.startScan(
        androidUsesFineLocation: true,
        androidScanMode: AndroidScanMode.lowLatency,
        continuousUpdates: true,
        timeout: const Duration(seconds: 30),
      );
    } catch (e) {
      showSnack('Could not scan: $e');
    }
  }

  /// Connect using the address typed in the box.
  Future<void> _connectTyped() async {
    final mac = _mac.text.trim().toUpperCase();
    if (!RegExp(r'^([0-9A-F]{2}:){5}[0-9A-F]{2}$').hasMatch(mac)) {
      showSnack('Tag address must look like E4:06:BF:C1:37:6A');
      return;
    }
    FocusScope.of(context).unfocus();
    await FlutterBluePlus.stopScan();
    s.mac = mac;
    s.password = _pw.text;
    final ok = await s.connect();
    if (ok) await _openControls();
  }

  /// Connect to a tag tapped in the scan list.
  Future<void> _connectTo(String mac, _Nearby n) async {
    await FlutterBluePlus.stopScan();
    _mac.text = mac;
    s.mac = mac;
    s.password = _pw.text;
    final ok = await s.connect(device: n.device, name: n.name);
    if (ok) await _openControls();
  }

  Future<void> _openControls() async {
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ControlPage(session: s)),
    );
    // Back from the controls page: always disconnect.
    await s.disconnect();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final list = _nearby.entries
        .where((e) => _minRssi == null || e.value.rssi >= _minRssi!)
        .toList()
      ..sort((a, b) => b.value.rssi.compareTo(a.value.rssi));

    return Scaffold(
      appBar: AppBar(title: const Text('Connect to tag', style: TextStyle(fontWeight: FontWeight.bold))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // ---------------- connect by address
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Your tag', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _mac,
                    enabled: !s.busy,
                    textCapitalization: TextCapitalization.characters,
                    decoration: const InputDecoration(
                      labelText: 'Tag address (on the label)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _pw,
                    enabled: !s.busy,
                    decoration: const InputDecoration(
                      labelText: 'Password',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Icon(
                        Icons.circle,
                        size: 12,
                        color: s.busy ? Colors.orange : (s.ready ? Colors.green : Colors.grey),
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: Text(s.status, style: theme.textTheme.bodyMedium)),
                      if (s.busy)
                        const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    height: 52,
                    child: FilledButton(
                      onPressed: s.busy ? null : _connectTyped,
                      child: Text(s.busy ? 'Connecting…' : 'Connect', style: const TextStyle(fontSize: 17)),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // ---------------- scan nearby
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('Scan nearby tags',
                            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                      ),
                      _scanning
                          ? OutlinedButton(onPressed: FlutterBluePlus.stopScan, child: const Text('Stop'))
                          : OutlinedButton(onPressed: s.busy ? null : _scan, child: const Text('Scan')),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final o in const [
                        (-60, 'Next to phone'),
                        (-70, 'Near me'),
                        (-80, 'Same room'),
                        (null, 'Any distance'),
                      ])
                        ChoiceChip(
                          label: Text(o.$2),
                          selected: _minRssi == o.$1,
                          onSelected: (_) => setState(() => _minRssi = o.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (list.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Text(
                        _scanning
                            ? 'Looking for tags… hold your tag next to the phone.'
                            : 'Tap Scan to see tags near you (closest first).',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  for (var i = 0; i < list.length; i++)
                    _NearbyTile(
                      mac: list[i].key,
                      nearby: list[i].value,
                      closest: i == 0,
                      isMine: list[i].key == s.mac,
                      enabled: !s.busy,
                      onConnect: () => _connectTo(list[i].key, list[i].value),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          _LogView(session: s),
        ],
      ),
    );
  }
}

class _NearbyTile extends StatelessWidget {
  const _NearbyTile({
    required this.mac,
    required this.nearby,
    required this.closest,
    required this.isMine,
    required this.enabled,
    required this.onConnect,
  });

  final String mac;
  final _Nearby nearby;
  final bool closest;
  final bool isMine;
  final bool enabled;
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.bluetooth, color: theme.colorScheme.primary),
          Text('${nearby.rssi.round()}', style: theme.textTheme.labelSmall),
        ],
      ),
      title: Row(
        children: [
          Flexible(child: Text(nearby.name, overflow: TextOverflow.ellipsis)),
          if (isMine) ...[const SizedBox(width: 6), const _Badge('YOUR TAG', Colors.green)],
          if (closest && !isMine) ...[const SizedBox(width: 6), const _Badge('CLOSEST', Colors.blueGrey)],
        ],
      ),
      subtitle: Text(mac),
      trailing: FilledButton(onPressed: enabled ? onConnect : null, child: const Text('Connect')),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.text, this.color);
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(6)),
      child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
    );
  }
}

// =====================================================================
// PAGE 2: LED light + buzzer controls (only shown while connected)
// =====================================================================

class ControlPage extends StatefulWidget {
  const ControlPage({super.key, required this.session});
  final TagSession session;

  @override
  State<ControlPage> createState() => _ControlPageState();
}

class _ControlPageState extends State<ControlPage> {
  TagSession get s => widget.session;
  Timer? _ticker;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    s.addListener(_onChange);
    // Redraw the countdowns while something is blinking/ringing.
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (mounted && s.until.isNotEmpty) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    s.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    // Connection lost: go back to the connect page, but only if this page is
    // still the one on screen. (When you press back, this page is already
    // closing; popping again would also close page 1 and leave a black screen.)
    final onScreen = ModalRoute.of(context)?.isCurrent ?? false;
    if (!s.ready && !s.busy && !s.reconnecting && !_leaving && onScreen) {
      _leaving = true;
      Navigator.of(context).pop();
      return;
    }
    setState(() {});
  }

  void _leave() {
    if (_leaving) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) return;
    _leaving = true;
    Navigator.of(context).pop(); // the connect page disconnects
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(s.connectedName, style: const TextStyle(fontWeight: FontWeight.bold)),
            Text(s.mac, style: theme.textTheme.labelMedium),
          ],
        ),
        actions: [
          TextButton(onPressed: _leave, child: const Text('Disconnect')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Icon(Icons.circle, size: 12, color: s.looksConnected ? Colors.green : Colors.orange),
              const SizedBox(width: 8),
              Expanded(child: Text(s.looksConnected ? 'Connected' : s.status, style: theme.textTheme.titleSmall)),
            ],
          ),
          const SizedBox(height: 12),
          _AlertCard(
            title: 'LED light',
            color: Colors.red,
            action: 'Blink now',
            left: s.secondsLeft(Alert.led),
            seconds: s.ledSeconds,
            speed: s.ledSpeed,
            onSeconds: (v) => s.update(() => s.ledSeconds = v),
            onSpeed: (v) => s.update(() => s.ledSpeed = v),
            onGo: s.looksConnected ? () => s.remind([Alert.led]) : null,
          ),
          const SizedBox(height: 12),
          _AlertCard(
            title: 'Buzzer',
            color: Colors.orange,
            action: 'Ring now',
            left: s.secondsLeft(Alert.buzzer),
            seconds: s.buzSeconds,
            speed: s.buzSpeed,
            onSeconds: (v) => s.update(() => s.buzSeconds = v),
            onSpeed: (v) => s.update(() => s.buzSpeed = v),
            onGo: s.looksConnected ? () => s.remind([Alert.buzzer]) : null,
            // Only tags that report a tone (M1P / MK Sensor) can change it.
            extra: s.tone == null
                ? const []
                : [
              Text('Tone', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              _Chips<int>(
                options: const {4000: '4000 Hz', 4500: '4500 Hz'},
                selected: s.tone,
                onSelect: s.setTone,
              ),
              const SizedBox(height: 12),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 60,
            child: FilledButton(
              onPressed: s.looksConnected ? () => s.remind([Alert.led, Alert.buzzer]) : null,
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              child: const Text('Blink + Ring together', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ),
          ),
          const SizedBox(height: 16),
          _LogView(session: s),
        ],
      ),
    );
  }
}

class _AlertCard extends StatelessWidget {
  const _AlertCard({
    required this.title,
    required this.color,
    required this.action,
    required this.left,
    required this.seconds,
    required this.speed,
    required this.onSeconds,
    required this.onSpeed,
    required this.onGo,
    this.extra = const [],
  });

  final String title;
  final Color color;
  final String action;
  final int left;
  final int seconds;
  final int speed;
  final ValueChanged<int> onSeconds;
  final ValueChanged<int> onSpeed;
  final VoidCallback? onGo;
  final List<Widget> extra;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.circle, size: 14, color: color),
                const SizedBox(width: 10),
                Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                const Spacer(),
                if (left > 0) Text('$left s left', style: TextStyle(color: color, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 12),
            Text('How long', style: theme.textTheme.labelLarge),
            const SizedBox(height: 6),
            _Chips<int>(options: const {5: '5 s', 10: '10 s', 30: '30 s', 60: '1 min'}, selected: seconds, onSelect: onSeconds),
            const SizedBox(height: 8),
            _NumberBox(label: 'Seconds (1–600)', value: seconds, min: 1, max: 600, onChanged: onSeconds),
            const SizedBox(height: 12),
            Text('Speed', style: theme.textTheme.labelLarge),
            const SizedBox(height: 6),
            _Chips<int>(options: const {2: 'Fast', 5: 'Normal', 10: 'Slow'}, selected: speed, onSelect: onSpeed),
            const SizedBox(height: 8),
            _NumberBox(
              label: 'Every × 100 ms (1–100) = ${speed * 100} ms',
              value: speed,
              min: 1,
              max: 100,
              onChanged: onSpeed,
            ),
            const SizedBox(height: 12),
            ...extra,
            if (left > 0) ...[
              LinearProgressIndicator(value: (1 - left / seconds).clamp(0.0, 1.0).toDouble(), color: color),
              const SizedBox(height: 12),
            ],
            SizedBox(
              height: 54,
              child: FilledButton(
                onPressed: onGo,
                style: FilledButton.styleFrom(
                  backgroundColor: color,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                child: Text(action, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// =====================================================================
// Small shared widgets
// =====================================================================

class _Chips<T> extends StatelessWidget {
  const _Chips({required this.options, required this.selected, required this.onSelect});
  final Map<T, String> options;
  final T? selected;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final e in options.entries)
          ChoiceChip(
            label: Text(e.value),
            selected: e.key == selected,
            onSelected: (_) => onSelect(e.key),
          ),
      ],
    );
  }
}

/// Number box that only accepts values inside [min]..[max].
class _NumberBox extends StatefulWidget {
  const _NumberBox({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  State<_NumberBox> createState() => _NumberBoxState();
}

class _NumberBoxState extends State<_NumberBox> {
  late final TextEditingController _c = TextEditingController(text: '${widget.value}');

  @override
  void didUpdateWidget(covariant _NumberBox old) {
    super.didUpdateWidget(old);
    // A preset chip was tapped: show the new number.
    if (widget.value != old.value && int.tryParse(_c.text) != widget.value) {
      _c.text = '${widget.value}';
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = int.tryParse(_c.text);
    final bad = n == null || n < widget.min || n > widget.max;
    return TextField(
      controller: _c,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)],
      decoration: InputDecoration(
        labelText: widget.label,
        errorText: bad ? 'Enter ${widget.min}–${widget.max}' : null,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      onChanged: (t) {
        setState(() {});
        final v = int.tryParse(t);
        if (v != null && v >= widget.min && v <= widget.max) widget.onChanged(v);
      },
    );
  }
}

class _LogView extends StatelessWidget {
  const _LogView({required this.session});
  final TagSession session;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ExpansionTile(
      title: const Text('Bluetooth log'),
      tilePadding: EdgeInsets.zero,
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: session.logs.reversed.join('\n')));
              showSnack('Log copied');
            },
            child: const Text('Copy log'),
          ),
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: SelectableText(
            session.logs.isEmpty ? '(empty)' : session.logs.take(80).join('\n'),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
          ),
        ),
      ],
    );
  }
}