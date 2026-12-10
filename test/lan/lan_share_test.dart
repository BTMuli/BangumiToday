// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/bt_lan/lan_share.dart';
import 'package:bangumi_today/core/services/bt_lan/mac_smb_mount.dart';
import 'package:bangumi_today/core/services/download_directory.dart';

Map<String, dynamic> announcement() => {
  'deviceId': 'a' * 32,
  'deviceName': '客厅电脑',
  'shareId': 'b' * 32,
  'shareName': '番剧 #1',
  'mode': 'ro',
  'address': '192.168.1.10',
};

void main() {
  test('macOS builds a password-free SMB URL with the Windows domain', () {
    var share = LanShare.fromJson(announcement());
    var uri = macSmbAccountUri(share.smbUri, r'MEDIA-PC\BTLan-1234');
    expect(uri.userInfo, 'MEDIA-PC;BTLan-1234');
    expect(uri.host, share.address);
    expect(uri.pathSegments, [share.shareName]);
    expect(
      () => macSmbAccountUri(share.smbUri, r'a\b\c'),
      throwsFormatException,
    );
  });

  test('only advertising SMB servers expose the invitation action', () {
    var old = LanShare.fromJson(announcement());
    var current = LanShare.fromJson({
      ...announcement(),
      'supportsInvitation': true,
    });
    expect(old.supportsInvitation, isFalse);
    expect(LanShare.fromJson(current.toJson()).supportsInvitation, isTrue);
  });
  test('SMB picker opens inside the selected share only', () {
    const root = r'\\192.168.1.10\Anime';
    for (var candidate in [
      null,
      r'C:\Downloads',
      r'\\192.168.1.10\Anime-old',
      r'\\192.168.1.10\Anime\..\Other',
    ]) {
      expect(
        lanPickerInitialDirectory(
          root: root,
          currentPath: candidate,
          windows: true,
        ),
        root,
      );
    }
    const folder = r'\\192.168.1.10\Anime\Season 2';
    expect(
      lanPickerInitialDirectory(root: root, currentPath: folder, windows: true),
      folder,
    );
    expect(
      lanPickerInitialDirectory(
        root: '/Volumes/Anime',
        currentPath: '/Volumes/Other',
        windows: false,
      ),
      '/Volumes/Anime',
    );
  });
  test('saved discovery metadata round trips without credentials', () {
    var share = LanShare.fromJson(announcement());
    expect(share.toJson(), announcement());
    expect(LanShare.fromJson(share.toJson()).key, share.key);
  });
  test(
    'discovery preserves identity and encodes the SMB share as one segment',
    () {
      var peer = LanShare.fromJson(announcement());
      expect(peer.key, ('a' * 32, 'b' * 32));
      expect(peer.writable, isFalse);
      expect(peer.uncPath, r'\\192.168.1.10\番剧 #1');
      expect(peer.smbUri.host, '192.168.1.10');
      expect(peer.smbUri.pathSegments, ['番剧 #1']);
      expect(peer.smbUri.fragment, isEmpty);
    },
  );

  test('rejects malformed or unsafe discovery metadata', () {
    for (var (field, value) in <(String, Object?)>[
      ('deviceId', 'A' * 32),
      ('shareId', '../share'),
      ('shareName', '../Anime'),
      ('shareName', r'Anime\secret'),
      ('shareName', '.'),
      ('shareName', 'Anime\u200b'),
      ('shareName', '番' * 22),
      ('deviceName', '电脑\n'),
      ('deviceName', '电脑\u00ad'),
      ('address', '8.8.8.8'),
      ('address', '::1'),
      ('mode', 'write'),
      ('mode', null),
    ]) {
      expect(
        () => LanShare.fromJson({...announcement(), field: value}),
        throwsA(anyOf(isA<FormatException>(), isA<TypeError>())),
        reason: '$field=$value',
      );
    }
  });

  test('LAN address boundaries match the Go protocol', () {
    for (var address in [
      '10.0.0.1',
      '172.16.0.1',
      '172.31.255.254',
      '192.168.0.1',
      '169.254.1.1',
      '127.0.0.1',
    ]) {
      expect(isLanAddress(address), isTrue, reason: address);
    }
    for (var address in [
      '0.0.0.0',
      '172.15.255.255',
      '172.32.0.1',
      '192.169.0.1',
      '255.255.255.255',
      'localhost',
    ]) {
      expect(isLanAddress(address), isFalse, reason: address);
    }
  });

  test(
    'macOS mount lookup verifies server and share instead of the folder name',
    () {
      var peer = LanShare.fromJson(announcement());
      const mounts = '''
//user@192.168.1.11/番剧%20%231 on /Volumes/番剧 (smbfs, nodev)
//user@192.168.1.10/Other on /Volumes/番剧-1 (smbfs, nodev)
//user@192.168.1.10/番剧%20%231 on /Volumes/番剧-2 (smbfs, nodev)
''';
      expect(macLanMountPoint(mounts, peer), '/Volumes/番剧-2');
      expect(macLanMountPoint('', peer), isNull);
    },
  );

  test('directory boundaries reject sibling shares and parent traversal', () {
    expect(
      lanDirectoryIsWithin(
        r'\\192.168.1.10\Anime',
        r'\\192.168.1.10\Anime\Season 1',
        windows: true,
      ),
      isTrue,
    );
    for (var candidate in [
      r'\\192.168.1.10\Anime2',
      r'\\192.168.1.10\Anime\..\Other',
      r'C:\Anime',
    ]) {
      expect(
        lanDirectoryIsWithin(r'\\192.168.1.10\Anime', candidate, windows: true),
        isFalse,
        reason: candidate,
      );
    }
    expect(normalizeWindowsLanPath(r'\\?\UNC\server\Anime'), r'\\server\Anime');
    expect(
      lanDirectoryIsWithin('/Volumes/Anime', '/Volumes/Anime2', windows: false),
      isFalse,
    );
  });

  test(
    'helper paths are resolved inside the shipped Windows and macOS bundle',
    () {
      expect(
        bundledLanExecutable(
          hostExecutablePath: r'C:\App\bangumi_today.exe',
          operatingSystem: 'windows',
        ),
        r'C:\App\bt_lan\bt_lan.exe',
      );
      expect(
        bundledLanExecutable(
          hostExecutablePath: '/App.app/Contents/MacOS/BangumiToday',
          operatingSystem: 'macos',
        ),
        '/App.app/Contents/Helpers/bt_lan',
      );
      expect(
        () => bundledLanExecutable(
          hostExecutablePath: '/tmp/BangumiToday',
          operatingSystem: 'macos',
        ),
        throwsStateError,
      );
    },
  );
}
