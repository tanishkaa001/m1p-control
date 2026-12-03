import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:pointycastle/export.dart' as pc;

/// The two things the tag can do.
enum Alert { led, buzzer }

/// MOKO tag families this app can control.
enum TagFamily {
  /// M1P and other "MK Sensor" tags (service AA00).
  mkSensor,

  /// M7 card and other "BeaconX Pro" tags (service E62A0001).
  beaconXPro,
}

class TagException implements Exception {
  TagException(this.message);
  final String message;
  @override
  String toString() => message;
}

class NotAMokoTag extends TagException {
  NotAMokoTag()
      : super('This device is not a supported MOKO tag (no MK Sensor or BeaconX Pro service found).');
}

String hex(List<int> v) =>
    v.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');

/// MK Sensor protocol (M1P). Source: github.com/BeaconX-Pro/11-Android-MKSensor-SDK
///
/// Command: `EA <0=read|1=write> <key> <len> <data...>`
/// Reply:   `EB <flag> <key> <len> <result>` (result 0xAA = success), on the same characteristic.
class Moko {
  static final service = Guid('0000aa00-0000-1000-8000-00805f9b34fb');
  static final params = Guid('0000aa01-0000-1000-8000-00805f9b34fb');
  static final disconnect = Guid('0000aa02-0000-1000-8000-00805f9b34fb');
  static final password = Guid('0000aa04-0000-1000-8000-00805f9b34fb');

  static const keyPassword = 0x51;
  static const keyVerifyPasswordEnable = 0x53;
  static const keyLedReminder = 0x61;
  static const keyBuzzerReminder = 0x62;
  static const keyBuzzerFrequency = 0x63;
  static const resultOk = 0xAA;

  static List<int> read(int key) => [0xEA, 0x00, key, 0x00];

  static List<int> write(int key, List<int> data) => [0xEA, 0x01, key, data.length, ...data];

  static List<int> be16(int v) => [(v >> 8) & 0xFF, v & 0xFF];

  /// [seconds] 1..600, [intervalSteps] 1..100 (each step = 100 ms).
  /// On the wire: interval in ms (100..10000), duration in 100 ms units (10..6000).
  static List<int> reminder(Alert kind, int seconds, int intervalSteps) => write(
    kind == Alert.led ? keyLedReminder : keyBuzzerReminder,
    [kind == Alert.led ? 0x03 : 0x0E, ...be16(intervalSteps * 100), ...be16(seconds * 10)],
  );
}

/// BeaconX Pro protocol (M7). Source: github.com/BeaconX-Pro/01-Android-Nordic-SDK
///
/// Command: `EA <key> 00 <len> <data...>` written to E62A0002.
/// Reply (if the tag sends one) arrives on E62A0003: `EB <key> ...`, key 0x0D = error.
/// Login: read a 16-byte challenge, AES-128 encrypt it with the password, write it back.
class Bxp {
  static final service = Guid('e62a0001-1362-4f28-9327-f5b74e970801');
  static final params = Guid('e62a0002-1362-4f28-9327-f5b74e970801');
  static final reply = Guid('e62a0003-1362-4f28-9327-f5b74e970801');
  static final disconnect = Guid('e62a0007-1362-4f28-9327-f5b74e970801');
  static final lockState = Guid('a3c87506-8ed3-4bdf-8a39-a01bebede295');
  static final unlock = Guid('a3c87507-8ed3-4bdf-8a39-a01bebede295');

  static const keyLedAlarm = 0x71;
  static const keyBuzzerAlarm = 0x72;
  static const keyError = 0x0D;

  /// [seconds] 1..600, [intervalSteps] 1..100 (each step = 100 ms).
  static List<int> reminder(Alert kind, int seconds, int intervalSteps) {
    final interval = Moko.be16(intervalSteps);
    final duration = Moko.be16(seconds * 10);
    return kind == Alert.led
        ? [0xEA, keyLedAlarm, 0x00, 0x05, 0x03 /* red */, ...interval, ...duration]
        : [0xEA, keyBuzzerAlarm, 0x00, 0x06, 0x0F, 0xA0 /* 4000 Hz */, ...interval, ...duration];
  }

  /// Same as MOKO's app: key = password padded to 16 bytes with 0xFF, AES-128-ECB, first block.
  static Uint8List encryptChallenge(List<int> challenge, String password) {
    final pw = utf8.encode(password);
    final key = Uint8List(16)..fillRange(0, 16, 0xFF);
    key.setRange(0, pw.length, pw);
    final block = Uint8List(16);
    if (challenge.length >= 16) {
      block.setRange(0, 16, challenge);
    } else {
      // PKCS5 padding, as Java's "AES" cipher does for short input
      final pad = 16 - challenge.length;
      block.setRange(0, challenge.length, challenge);
      block.fillRange(challenge.length, 16, pad);
    }
    final aes = pc.AESEngine()..init(true, pc.KeyParameter(key));
    final out = Uint8List(16);
    aes.processBlock(block, 0, out, 0);
    return out;
  }
}

/// One Bluetooth connection to one tag. Works out the tag family by itself.
class TagLink {
  TagLink(this.device, this.log);

  final BluetoothDevice device;
  final void Function(String) log;

  TagFamily? family;

  // MK Sensor
  BluetoothCharacteristic? _params;
  BluetoothCharacteristic? _password;
  BluetoothCharacteristic? _disconnect;

  // BeaconX Pro
  BluetoothCharacteristic? _bxpParams;
  BluetoothCharacteristic? _bxpReply;
  BluetoothCharacteristic? _bxpDisconnect;
  BluetoothCharacteristic? _bxpLock;
  BluetoothCharacteristic? _bxpUnlock;
  Completer<List<int>>? _bxpWaiter;

  final List<StreamSubscription<List<int>>> _subs = [];
  final Map<String, Completer<List<int>>> _replies = {};
  final StreamController<int> _closing = StreamController<int>.broadcast();

  /// Reason the tag gives just before it disconnects.
  Stream<int> get closingReasons => _closing.stream;

  bool get isConnected => device.isConnected;

  /// Connects, detects the tag family and turns on notifications. Throws on failure.
  Future<void> open() async {
    log('Connecting to ${device.remoteId.str}');
    // MTU 247 = what MOKO's own app uses (a larger MTU makes some tags drop the link).
    await device.connect(timeout: const Duration(seconds: 12), autoConnect: false, mtu: 247);
    // Fast, steady link: stops the tag timing out while it blinks / buzzes.
    if (Platform.isAndroid) {
      try {
        await device.requestConnectionPriority(connectionPriorityRequest: ConnectionPriority.high);
        log('Connection priority: high');
      } catch (e) {
        log('Could not set high priority: $e');
      }
    }
    // Let the link settle; avoids failures on many Android phones.
    await Future<void>.delayed(const Duration(milliseconds: 400));

    final services = await device.discoverServices();
    for (final s in services) {
      for (final c in s.characteristics) {
        final id = c.characteristicUuid;
        if (id == Moko.params) _params = c;
        if (id == Moko.password) _password = c;
        if (id == Moko.disconnect) _disconnect = c;
        if (id == Bxp.params) _bxpParams = c;
        if (id == Bxp.reply) _bxpReply = c;
        if (id == Bxp.disconnect) _bxpDisconnect = c;
        if (id == Bxp.lockState) _bxpLock = c;
        if (id == Bxp.unlock) _bxpUnlock = c;
      }
    }

    final p = _params;
    final pw = _password;
    if (p != null && pw != null) {
      family = TagFamily.mkSensor;
      log('Tag type: MK Sensor (M1P family)');
      // Replies arrive as notifications, so turn them on before sending anything.
      await _listen(pw);
      await _listen(p);
      await _listenOptional(_disconnect);
    } else if (_bxpParams != null && _bxpLock != null && _bxpUnlock != null) {
      family = TagFamily.beaconXPro;
      log('Tag type: BeaconX Pro (M7 family)');
      await _listenOptional(_bxpReply);
      await _listenOptional(_bxpDisconnect);
    } else {
      throw NotAMokoTag();
    }
    log('Link ready');
  }

  Future<void> _listen(BluetoothCharacteristic c) async {
    final sub = c.onValueReceived.listen((v) => _onNotify(c, v));
    device.cancelWhenDisconnected(sub);
    _subs.add(sub);
    await c.setNotifyValue(true);
  }

  Future<void> _listenOptional(BluetoothCharacteristic? c) async {
    if (c == null) return;
    try {
      await _listen(c);
    } catch (e) {
      log('Optional notify ${_short(c)} not available: $e');
    }
  }

  Future<void> close() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    failPending();
    try {
      await device.disconnect();
    } catch (_) {
      // already disconnected
    }
    if (!_closing.isClosed) await _closing.close();
  }

  /// Fails every command still waiting for a reply (used when the link drops).
  void failPending() {
    final pending = _replies.values.toList();
    _replies.clear();
    for (final c in pending) {
      if (!c.isCompleted) c.completeError(TagException('Tag disconnected'));
    }
    final w = _bxpWaiter;
    _bxpWaiter = null;
    if (w != null && !w.isCompleted) w.completeError(TagException('Tag disconnected'));
  }

  // ------------------------------------------------------------------ commands

  Future<bool> isPasswordRequired() async {
    if (family == TagFamily.beaconXPro) {
      final state = await _need(_bxpLock).read();
      log('Lock state: ${hex(state)}');
      return state.isNotEmpty && state[0] == 0x00; // 00 = locked
    }
    final r = await _request(_need(_password), Moko.read(Moko.keyVerifyPasswordEnable));
    return r.length >= 5 && r[4] == 1;
  }

  Future<bool> login(String password) async {
    final bytes = utf8.encode(password);
    if (bytes.isEmpty || bytes.length > 16) return false;

    if (family == TagFamily.beaconXPro) {
      final unlock = _need(_bxpUnlock);
      final challenge = await unlock.read();
      log('<- ${_short(unlock)}  challenge ${hex(challenge)}');
      final answer = Bxp.encryptChallenge(challenge, password);
      log('-> ${_short(unlock)}  ${hex(answer)}');
      await unlock.write(answer, withoutResponse: false);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final state = await _need(_bxpLock).read();
      log('Lock state: ${hex(state)}');
      return state.isNotEmpty && state[0] != 0x00;
    }

    return _ok(await _request(_need(_password), Moko.write(Moko.keyPassword, bytes)));
  }

  /// Starts blinking / ringing. The tag reacts as soon as the packet arrives.
  Future<bool> remind(Alert kind, int seconds, int intervalSteps) async {
    if (family == TagFamily.beaconXPro) {
      final c = _need(_bxpParams);
      final data = Bxp.reminder(kind, seconds, intervalSteps);
      final waiter = Completer<List<int>>();
      _bxpWaiter = waiter;
      log('-> ${_short(c)}  ${hex(data)}');
      await c.write(data, withoutResponse: c.properties.writeWithoutResponse);
      try {
        final r = await waiter.future.timeout(const Duration(seconds: 2));
        return !(r.length >= 2 && r[1] == Bxp.keyError);
      } on TimeoutException {
        // Some BeaconX Pro firmware doesn't send replies; the command was delivered.
        log('No reply (normal for some firmware) - command sent');
        return true;
      } finally {
        if (identical(_bxpWaiter, waiter)) _bxpWaiter = null;
      }
    }
    return _ok(await _request(_need(_params), Moko.reminder(kind, seconds, intervalSteps)));
  }

  /// Buzzer tone. Only MK Sensor tags support changing it; returns null otherwise.
  Future<int?> readBuzzerFrequency() async {
    if (family != TagFamily.mkSensor) return null;
    final r = await _request(_need(_params), Moko.read(Moko.keyBuzzerFrequency));
    return r.length >= 6 ? (r[4] << 8) | r[5] : null;
  }

  Future<bool> setBuzzerFrequency(int hz) async {
    if (family != TagFamily.mkSensor) return false;
    return _ok(await _request(_need(_params), Moko.write(Moko.keyBuzzerFrequency, Moko.be16(hz))));
  }

  // ------------------------------------------------------------------ internals

  BluetoothCharacteristic _need(BluetoothCharacteristic? c) {
    if (c == null) throw TagException('Not connected');
    return c;
  }

  bool _ok(List<int> r) => r.length >= 5 && r[4] == Moko.resultOk;

  String _short(BluetoothCharacteristic c) =>
      c.characteristicUuid.str128.substring(4, 8).toUpperCase();

  String _key(BluetoothCharacteristic c, int flag, int key) =>
      '${c.characteristicUuid.str128.toLowerCase()}/$flag/$key';

  void _onNotify(BluetoothCharacteristic c, List<int> v) {
    log('<- ${_short(c)}  ${hex(v)}');
    final id = c.characteristicUuid;
    if (id == Moko.disconnect || id == Bxp.disconnect) {
      if (v.isNotEmpty && !_closing.isClosed) _closing.add(v.length >= 5 ? v[4] : v.last);
      return;
    }
    if (id == Bxp.reply) {
      final w = _bxpWaiter;
      if (w != null && !w.isCompleted && v.isNotEmpty && v[0] == 0xEB) w.complete(v);
      return;
    }
    if (v.length >= 4 && v[0] == 0xEB) {
      final waiter = _replies.remove(_key(c, v[1], v[2]));
      if (waiter != null && !waiter.isCompleted) waiter.complete(v);
    }
  }

  /// MK Sensor: writes a command and waits for the EB reply on the same characteristic.
  Future<List<int>> _request(
      BluetoothCharacteristic c,
      List<int> data, {
        Duration timeout = const Duration(seconds: 4),
      }) async {
    final key = _key(c, data[1], data[2]);
    final done = Completer<List<int>>();
    _replies[key] = done;
    log('-> ${_short(c)}  ${hex(data)}');
    try {
      await c.write(data, withoutResponse: c.properties.writeWithoutResponse);
      return await done.future.timeout(timeout);
    } on TimeoutException {
      throw TagException('No reply from the tag');
    } finally {
      if (identical(_replies[key], done)) _replies.remove(key);
    }
  }
}