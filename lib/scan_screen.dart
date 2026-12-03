import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'control_screen.dart';
import 'tag_controller.dart';

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key, required this.prefs});
  final SharedPreferences prefs;

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  BluetoothAdapterState _adapter = BluetoothAdapterState.unknown;
  bool _scanning = false;
  bool _tagsOnly = true;
  String _query = '';
  bool _onControlScreen = false;

  /// Everything seen so far, in the order first seen.
  final Map<String, TagInfo> _seen = {};
  List<String> _visible = [];

  late final StreamSubscription<BluetoothAdapterState> _adapterSub;
  late final StreamSubscription<bool> _scanningSub;
  late final StreamSubscription<List<ScanResult>> _resultsSub;

  @override
  void initState() {
    super.initState();
    _adapterSub = FlutterBluePlus.adapterState.listen((s) {
      if (!mounted) return;
      setState(() => _adapter = s);
      if (s == BluetoothAdapterState.on && !_onControlScreen) _startScan();
    });
    _scanningSub = FlutterBluePlus.isScanning.listen((v) {
      if (mounted) setState(() => _scanning = v);
    });
    _resultsSub = FlutterBluePlus.scanResults.listen((results) {
      final visible = <String>[];
      for (final r in results) {
        final id = r.device.remoteId.str;
        _seen[id] = TagInfo.fromScan(r, _seen[id]);
        visible.add(id);
      }
      if (mounted) setState(() => _visible = visible);
    });
  }

  @override
  void dispose() {
    _adapterSub.cancel();
    _scanningSub.cancel();
    _resultsSub.cancel();
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  Future<void> _startScan() async {
    if (FlutterBluePlus.isScanningNow) return;
    try {
      await FlutterBluePlus.startScan(
        androidUsesFineLocation: true, // beacon tags are hidden without it
        androidCheckLocationServices: true, // tells us if Location is switched off
        androidScanMode: AndroidScanMode.lowLatency,
        continuousUpdates: true,
        removeIfGone: const Duration(seconds: 20),
      );
    } catch (e) {
      final text = '$e'.toLowerCase();
      _snack(text.contains('location')
          ? 'Turn on Location (GPS) - Android needs it to find Bluetooth tags.'
          : 'Could not start scan: $e');
    }
  }

  Future<void> _rescan() async {
    await FlutterBluePlus.stopScan();
    setState(() {
      _seen.clear();
      _visible = [];
    });
    await _startScan();
  }

  Future<void> _open(TagInfo tag) async {
    _onControlScreen = true;
    await FlutterBluePlus.stopScan(); // scanning while connecting makes connections unreliable
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ControlScreen(tag: tag, prefs: widget.prefs)),
    );
    _onControlScreen = false;
    if (mounted && _adapter == BluetoothAdapterState.on) _startScan();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  List<TagInfo> get _shown {
    final q = _query.trim().toLowerCase();
    final list = _visible
        .map((id) => _seen[id])
        .whereType<TagInfo>()
        .where((t) => !_tagsOnly || t.isBeacon)
        .where((t) =>
            q.isEmpty ||
            t.name.toLowerCase().contains(q) ||
            t.address.toLowerCase().contains(q) ||
            (t.tagId ?? '').contains(q))
        .toList();
    // MOKO tags first; otherwise keep first-seen order so the list doesn't jump around.
    final order = _seen.keys.toList();
    list.sort((a, b) {
      if (a.isMoko != b.isMoko) return a.isMoko ? -1 : 1;
      return order.indexOf(a.address).compareTo(order.indexOf(b.address));
    });
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final btOn = _adapter == BluetoothAdapterState.on;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('M1P Control', style: TextStyle(fontWeight: FontWeight.bold)),
            Text(
              _scanning ? 'Scanning · ${shown.length} found' : '${shown.length} found',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: !btOn ? null : (_scanning ? FlutterBluePlus.stopScan : _rescan),
            child: Text(_scanning ? 'Stop' : 'Scan'),
          ),
        ],
      ),
      body: !btOn ? _bluetoothOff() : _list(shown),
    );
  }

  Widget _bluetoothOff() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _adapter == BluetoothAdapterState.unauthorized ? 'Allow Bluetooth access' : 'Bluetooth is off',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                _adapter == BluetoothAdapterState.unauthorized
                    ? 'Allow "Nearby devices" and Location for this app in Android Settings.'
                    : 'Turn on Bluetooth to find and control your tag.',
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () async {
                  try {
                    await FlutterBluePlus.turnOn();
                  } catch (e) {
                    _snack('$e');
                  }
                },
                child: const Text('Turn on'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _list(List<TagInfo> shown) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: TextField(
            decoration: const InputDecoration(
              hintText: 'Search name, MAC or tag ID',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(
            children: [
              FilterChip(
                label: const Text('Beacon tags only'),
                selected: _tagsOnly,
                onSelected: (v) => setState(() => _tagsOnly = v),
              ),
            ],
          ),
        ),
        if (shown.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              _scanning
                  ? 'Looking for tags… keep the tag close to the phone.\nLocation must be turned on for tags to show up.'
                  : 'Tap Scan to search for tags.',
              textAlign: TextAlign.center,
            ),
          ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            itemCount: shown.length,
            separatorBuilder: (context, index) => const SizedBox(height: 10),
            itemBuilder: (_, i) => _TagCard(tag: shown[i], onTap: () => _open(shown[i])),
          ),
        ),
      ],
    );
  }
}

class _TagCard extends StatelessWidget {
  const _TagCard({required this.tag, required this.onTap});
  final TagInfo tag;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extra = [
      if (tag.batteryMv != null) 'Battery ${tag.batteryMv} mV',
      if (tag.tagId != null) 'ID ${tag.tagId}',
    ].join('  ·  ');
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              SizedBox(
                width: 56,
                child: Column(
                  children: [
                    SignalBars(rssi: tag.rssi),
                    const SizedBox(height: 4),
                    Text('${tag.rssi} dBm', style: theme.textTheme.labelSmall),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            tag.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        if (tag.isMoko) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primary,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'MOKO',
                              style: TextStyle(
                                color: theme.colorScheme.onPrimary,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    Text(tag.address, style: theme.textTheme.bodySmall),
                    if (extra.isNotEmpty) Text(extra, style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(onPressed: onTap, child: const Text('Connect')),
            ],
          ),
        ),
      ),
    );
  }
}

class SignalBars extends StatelessWidget {
  const SignalBars({super.key, required this.rssi});
  final int rssi;

  @override
  Widget build(BuildContext context) {
    final level = rssi >= -60
        ? 4
        : rssi >= -70
            ? 3
            : rssi >= -80
                ? 2
                : rssi >= -90
                    ? 1
                    : 0;
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 1; i <= 4; i++)
          Container(
            width: 5,
            height: 5.0 + i * 4,
            margin: const EdgeInsets.symmetric(horizontal: 1),
            decoration: BoxDecoration(
              color: i <= level ? scheme.primary : scheme.outlineVariant,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
      ],
    );
  }
}