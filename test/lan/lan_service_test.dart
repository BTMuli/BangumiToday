// Dart imports:
import 'dart:io';

// Package imports:
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/bt_lan/lan_authorization.dart';
import 'package:bangumi_today/core/services/bt_lan/lan_service.dart';
import 'package:bangumi_today/core/services/bt_lan/lan_share.dart';
import 'package:bangumi_today/core/services/bt_lan/windows_smb_connection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'SMB status reads the local redirector without opening a share',
    () async {
      var connections = await windowsSmbConnections();
      for (var path in connections) {
        expect(path, startsWith(r'\\'));
        expect(path, path.toLowerCase());
      }
    },
    skip: !Platform.isWindows,
  );

  test('failed share close releases the publisher lock for retry', () async {
    var service = BTLanService(executable: 'missing-bt-lan-service');
    addTearDown(service.dispose);
    var target = (directory: Directory.current.path, shareName: 'Anime');
    for (var attempt = 0; attempt < 2; attempt++) {
      var closing = service.closeSystemShare(target);
      expect(service.changingPublisher, isTrue);
      expect(service.closingShare, isTrue);
      await expectLater(closing, throwsA(isA<FileSystemException>()));
      expect(service.changingPublisher, isFalse);
      expect(service.closingShare, isFalse);
      expect(service.publisherStatus, isNull);
    }
    // Stopping discovery must never require the share-management helper.
    await service.stopPublishing();
  });

  test(
    'concurrent reconnects with no credential settle and allow retry',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      var auth = LanAuthorization(
        (_) async => throw StateError('unexpected SMB login'),
      );
      addTearDown(auth.dispose);
      var share = LanShare.fromJson({
        'deviceId': 'a' * 32,
        'deviceName': 'server',
        'shareId': 'b' * 32,
        'shareName': 'Anime',
        'mode': 'rw',
        'address': '192.168.1.5',
      });
      var results = await Future.wait([
        auth.restore(share),
        auth.restore(share),
      ]).timeout(const Duration(seconds: 2));
      expect(results, [false, false]);
      expect(await auth.restore(share), isFalse);
    },
  );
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
