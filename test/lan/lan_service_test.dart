// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/bt_lan/lan_service.dart';

void main() {
  test('invalid discovery addresses fail before launching a process', () async {
    var service = BTLanService(executable: 'missing-bt-lan-service');
    await expectLater(
      service.discover(host: '8.8.8.8'),
      throwsA(isA<FormatException>()),
    );
    expect(service.scanning, isFalse);
    expect(service.peers, isEmpty);
    service.dispose();
  });

  test('missing helper resets discovery state and allows retry', () async {
    var service = BTLanService(executable: 'missing-bt-lan-service');
    for (var attempt = 0; attempt < 2; attempt++) {
      await expectLater(service.discover(), throwsA(isA<Exception>()));
      expect(service.scanning, isFalse);
    }
    service.dispose();
  });

  test('shutdown rejects further process launches', () async {
    var service = BTLanService(executable: 'missing-bt-lan-service');
    await service.shutdown();
    await expectLater(service.discover(), throwsStateError);
    expect(service.scanning, isFalse);
    service.dispose();
  });
}
