import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tag_link.dart';

/// A tag seen while scanning.
class TagInfo {
  TagInfo({
    required this.address,
    required this.name,
    required this.rssi,
    this.batteryMv,
    this.tagId,
    this.isMoko = false,
    this.isBeacon = false,
  });

  final String address;
  final String name;
  final int rssi;
  final int? batteryMv;
  final String? tagId;

  /// Advertises MOKO's own frames (Sensor info 0xEA01 or 0xFEAB).
  final bool isMoko;

  /// Advertises any beacon frame (MOKO, Eddystone or iBeacon).
  final bool isBeacon;

  /// Reads name, battery and tag ID from a scan result.
  /// [old] keeps details that only some advertising packets carry.
  static TagInfo fromScan(ScanResult r, TagInfo? old) {
    final ad = r.advertisementData;
    var isMoko = false;
    var isBeacon = false;
    int? battery;
    String? tagId;

    ad.serviceData.forEach((uuid, b) {
      final id = uuid.str128.toLowerCase();
      if (id.startsWith('0000ea01')) {
        // MOKO Sensor info frame: type 0x80, battery mV at 16..17, tag ID from 18
        isMoko = true;
        isBeacon = true;
        if (b.length >= 19 && b[0] == 0x80) {
          battery = (b[16] << 8) | b[17];
          tagId = b.sublist(18).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
        }
      } else if (id.startsWith('0000feab')) {
        isMoko = true;
        isBeacon = true;
      } else if (id.startsWith('0000feaa')) {
        // Eddystone; TLM frame (0x20) carries battery mV at 2..3
        isBeacon = true;
        if (b.length >= 4 && b[0] == 0x20 && battery == null) {
          final mv = (b[2] << 8) | b[3];
          if (mv > 0) battery = mv;
        }
      }
    });
    final apple = ad.manufacturerData[0x004C];
    if (apple != null && apple.length >= 23) isBeacon = true;

    final advName = ad.advName.isNotEmpty ? ad.advName : r.device.platformName;
    final looksMk = advName.startsWith('MK');

    return TagInfo(
      address: r.device.remoteId.str,
      name: advName.isNotEmpty ? advName : (old?.name ?? 'N/A'),
      rssi: r.rssi,
      batteryMv: battery ?? old?.batteryMv,
      tagId: tagId ?? old?.tagId,
      isMoko: isMoko || looksMk || (old?.isMoko ?? false),
      isBeacon: isBeacon || looksMk || (old?.isBeacon ?? false),
    );
  }
}

enum LinkState { offline, busy, needPassword, ready }

/// One running blink/ring, used to show the countdown.
class AlertRun {
  AlertRun(this.startedAt, this.duration);
  final DateTime startedAt;
  final Duration duration;

  double get progress {
    final p = DateTime.now().difference(startedAt).inMilliseconds / duration.inMilliseconds;
    return p.clamp(0.0, 1.0).toDouble();
  }

  int get secondsLeft {
    final left = duration - DateTime.now().difference(startedAt);
    return left.isNegative ? 0 : (left.inMilliseconds / 1000).ceil();
  }
}

/// Connection + commands for the tag shown on the control screen.
class TagController extends ChangeNotifier {
  TagController(this.tag, this.prefs) {
    ledSeconds = prefs.getInt('led_s') ?? 10;
    ledInterval = prefs.getInt('led_i') ?? 5;
    buzzerSeconds = prefs.getInt('buz_s') ?? 5;
    buzzerInterval = prefs.getInt('buz_i') ?? 5;
  }

  final TagInfo tag;
  final SharedPreferences prefs;

  LinkState state = LinkState.offline;
  String busyText = '';
  bool wrongPassword = false;
  int? buzzerHz;
  final Map<Alert, AlertRun> runs = {};
  final List<String> logs = [];

  late int ledSeconds;
  late int ledInterval;
  late int buzzerSeconds;
  late int buzzerInterval;

  final StreamController<String> _messages = StreamController<String>.broadcast();

  /// Short messages for the snackbar.
  Stream<String> get messages => _messages.stream;

  TagLink? _link;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<int>? _closingSub;
  int? _closingReason;
  Future<bool>? _connecting;
  final Map<Alert, int> _alertTokens = {};
  bool _disposed = false;

  String get _pwKey => 'pw_${tag.address}';

  // ------------------------------------------------------------ connection

  /// Connects and logs in. Calls made while connecting share the same attempt.
  Future<bool> connect({String? typedPassword}) {
    return _connecting ??= _connect(typedPassword).whenComplete(() => _connecting = null);
  }

  Future<bool> _connect(String? typedPassword) async {
    await _teardown();
    if (_disposed) return false;
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
      _setState(LinkState.offline);
      _say('Turn on Bluetooth first');
      return false;
    }

    final device = BluetoothDevice.fromId(tag.address);
    final link = TagLink(device, _log);
    _link = link;
    _closingReason = null;

    var opened = false;
    for (var attempt = 1; attempt <= 3; attempt++) {
      _setState(LinkState.busy, attempt == 1 ? 'Connecting…' : 'Retrying… ($attempt/3)');
      try {
        await link.open();
        opened = true;
        break;
      } on NotAMokoTag catch (e) {
        await link.close();
        _setState(LinkState.offline);
        _say(e.message);
        return false;
      } catch (e) {
        _log('Attempt $attempt failed: $e');
        try {
          await device.disconnect();
        } catch (_) {
          // already disconnected
        }
        if (_disposed) return false;
        if (attempt < 3) await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    }
    if (!opened) {
      await link.close();
      _setState(LinkState.offline);
      _say("Couldn't connect. Bring the phone closer and close the MOKO app if it's connected to the tag.");
      return false;
    }

    _closingSub = link.closingReasons.listen((r) {
      _closingReason = r;
      _log('Tag is closing the link (reason $r)');
    });
    _connSub = device.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected) _onDisconnected(link);
    });

    try {
      _setState(LinkState.busy, 'Logging in…');
      if (await link.isPasswordRequired()) {
        final pw = typedPassword ?? prefs.getString(_pwKey);
        if (pw == null) {
          wrongPassword = false;
          _setState(LinkState.needPassword);
          return false;
        }
        if (!await link.login(pw)) {
          await prefs.remove(_pwKey);
          await _teardown();
          wrongPassword = true;
          _setState(LinkState.needPassword);
          return false;
        }
        await prefs.setString(_pwKey, pw);
        _log('Password accepted');
      }
      _setState(LinkState.ready);
      try {
        buzzerHz = await link.readBuzzerFrequency();
        _notify();
      } catch (e) {
        _log('Could not read buzzer tone: $e');
      }
      return true;
    } catch (e) {
      await _teardown();
      _setState(LinkState.offline);
      _say('Login failed: $e');
      return false;
    }
  }

  void _onDisconnected(TagLink link) {
    if (!identical(link, _link) || _disposed) return;
    link.failPending();
    runs.clear();
    if (state == LinkState.needPassword) {
      _notify(); // keep the password dialog open
      return;
    }
    final wasReady = state == LinkState.ready;
    _setState(LinkState.offline);
    switch (_closingReason) {
      case 1:
        _say('Password entry timed out. Try again.');
      case 2:
        _say("The tag's password was changed. Connect again.");
      case 3:
        _say('The tag was reset.');
      default:
        if (wasReady) {
          _say('Tag disconnected. Reconnecting…');
          connect();
        }
    }
  }

  Future<void> _teardown() async {
    await _connSub?.cancel();
    _connSub = null;
    await _closingSub?.cancel();
    _closingSub = null;
    final l = _link;
    _link = null;
    if (l != null) await l.close();
  }

  /// Returns a ready link, reconnecting first if needed.
  Future<TagLink?> _ensureReady() async {
    final l = _link;
    if (l != null && state == LinkState.ready && l.isConnected) return l;
    await connect();
    final l2 = _link;
    return (l2 != null && state == LinkState.ready) ? l2 : null;
  }

  // ------------------------------------------------------------ alerts

  Future<void> remind(Alert kind) async {
    final seconds = kind == Alert.led ? ledSeconds : buzzerSeconds;
    final interval = kind == Alert.led ? ledInterval : buzzerInterval;
    final token = (_alertTokens[kind] ?? 0) + 1;
    _alertTokens[kind] = token;

    final link = await _ensureReady();
    if (link == null || _alertTokens[kind] != token || _disposed) return;

    final run = AlertRun(DateTime.now(), Duration(seconds: seconds));
    runs[kind] = run; // show it as running straight away
    _notify();
    try {
      final ok = await link.remind(kind, seconds, interval);
      if (!ok) {
        _say(kind == Alert.led
            ? 'The tag rejected the LED command'
            : 'The tag rejected the buzzer command (it may not have a buzzer)');
        return;
      }
      final left = run.duration - DateTime.now().difference(run.startedAt);
      if (!left.isNegative) await Future<void>.delayed(left);
    } catch (e) {
      _say('$e');
    } finally {
      if (identical(runs[kind], run)) {
        runs.remove(kind);
        _notify();
      }
    }
  }

  /// Light and sound together.
  void findTag() {
    remind(Alert.led);
    remind(Alert.buzzer);
  }

  Future<void> setBuzzerHz(int hz) async {
    final link = await _ensureReady();
    if (link == null) return;
    try {
      if (await link.setBuzzerFrequency(hz)) {
        buzzerHz = hz;
        _notify();
      } else {
        _say('The tag rejected the tone change');
      }
    } catch (e) {
      _say('$e');
    }
  }

  void setLed({int? seconds, int? interval}) {
    if (seconds != null) ledSeconds = seconds;
    if (interval != null) ledInterval = interval;
    prefs.setInt('led_s', ledSeconds);
    prefs.setInt('led_i', ledInterval);
    _notify();
  }

  void setBuzzer({int? seconds, int? interval}) {
    if (seconds != null) buzzerSeconds = seconds;
    if (interval != null) buzzerInterval = interval;
    prefs.setInt('buz_s', buzzerSeconds);
    prefs.setInt('buz_i', buzzerInterval);
    _notify();
  }

  // ------------------------------------------------------------ helpers

  void _setState(LinkState s, [String text = '']) {
    state = s;
    busyText = text;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _say(String text) {
    if (!_messages.isClosed) _messages.add(text);
  }

  void _log(String line) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    logs.add('$t  $line');
    if (logs.length > 200) logs.removeAt(0);
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _teardown();
    _messages.close();
    super.dispose();
  }
}