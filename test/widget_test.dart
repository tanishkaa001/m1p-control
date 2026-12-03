import 'package:flutter_test/flutter_test.dart';
import 'package:m1p_control/tag_link.dart';

void main() {
  test('LED reminder bytes match the MOKO SDK', () {
    // 10 s, interval 5 x 100 ms -> EA 01 61 05 03 01F4 0064
    expect(
      Moko.reminder(Alert.led, 10, 5),
      [0xEA, 0x01, 0x61, 0x05, 0x03, 0x01, 0xF4, 0x00, 0x64],
    );
  });

  test('Buzzer reminder bytes match the MOKO SDK', () {
    // 5 s, interval 2 x 100 ms -> EA 01 62 05 0E 00C8 0032
    expect(
      Moko.reminder(Alert.buzzer, 5, 2),
      [0xEA, 0x01, 0x62, 0x05, 0x0E, 0x00, 0xC8, 0x00, 0x32],
    );
  });
}