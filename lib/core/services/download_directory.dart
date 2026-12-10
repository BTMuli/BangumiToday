// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:file_selector/file_selector.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

// Project imports:
import '../../ui/bt_infobar.dart';
import 'bt_lan/lan_service.dart';
import 'bt_lan/lan_share.dart';

Future<String?> defaultDownloadDirectory() async =>
    (await getDownloadsDirectory())?.path;

/// Pick a local directory or a connected LAN share.
Future<String?> pickDownloadDirectory(
  BuildContext context, {
  String? currentPath,
  bool requireWrite = true,
}) async {
  var service = BTLanService.instance;
  var shares = await service.savedShares();
  if (!context.mounted) return null;
  if (shares.isEmpty) return _pickSystemDirectory(currentPath);

  var result = await showDialog<({LanShare? share})>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) => ContentDialog(
      title: const Text('选择目录'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 340),
        child: ListView(
          shrinkWrap: true,
          children: [
            for (var share in shares)
              ListTile(
                title: Text('${share.deviceName} · ${share.shareName}'),
                subtitle: Text(
                  '${share.address} · ${share.writable ? '可写' : '只读'}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: '打开系统 SMB 登录',
                      child: IconButton(
                        icon: const Icon(FluentIcons.link),
                        onPressed: () => openSmbShare(dialogContext, share),
                      ),
                    ),
                    Tooltip(
                      message: requireWrite && !share.writable
                          ? '只读共享不能用作下载目录'
                          : '选择共享目录',
                      child: IconButton(
                        icon: const Icon(FluentIcons.folder_open),
                        onPressed: requireWrite && !share.writable
                            ? null
                            : () => Navigator.of(
                                dialogContext,
                              ).pop((share: share)),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        Button(
          onPressed: () => Navigator.of(dialogContext).pop((share: null)),
          child: const Text('浏览本机'),
        ),
        Button(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  if (result == null || !context.mounted) return null;
  var share = result.share;
  if (share == null) return _pickSystemDirectory(currentPath);

  try {
    var root = await service.rootFor(share);
    var initial = lanPickerInitialDirectory(
      root: root,
      currentPath: currentPath,
      windows: Platform.isWindows,
    );
    if (!context.mounted) return null;
    var directory = await getDirectoryPath(initialDirectory: initial);
    if (directory == null) return null;
    return await service.validateDirectory(
      share,
      directory,
      requireWrite: requireWrite,
    );
  } catch (error) {
    if (context.mounted) await BtInfobar.error(context, error.toString());
    return null;
  }
}

/// Use a saved authorization if present; otherwise open system sign-in.
Future<void> openSmbShare(BuildContext context, LanShare share) async {
  try {
    var service = BTLanService.instance;
    await service.checkSmbConnection(share);
    String? mounted;
    if (await service.authorization.hasSavedCredential(share)) {
      try {
        mounted = await service.rootFor(share);
      } on StateError {
        // This explicit action can still open system sign-in if a saved
        // authorization expired. Directory selection itself fails closed.
      } on TimeoutException {
        // Allow the user to retry in the operating system.
      }
    }
    if (!context.mounted) return;
    if (Platform.isWindows) {
      await Process.start('explorer.exe', [
        share.windowsPath,
      ], mode: ProcessStartMode.detached);
    } else if (!await launchUrl(
      mounted == null ? share.smbUri : Uri.directory(mounted),
      mode: LaunchMode.externalApplication,
    )) {
      throw StateError('无法打开 Finder');
    }
  } catch (error) {
    if (context.mounted) await BtInfobar.error(context, '打开共享失败：$error');
  }
}

Future<String?> _pickSystemDirectory(String? currentPath) async {
  var initialDirectory = currentPath?.trim();
  if (initialDirectory == null ||
      initialDirectory.isEmpty ||
      !await Directory(initialDirectory).exists()) {
    initialDirectory = await defaultDownloadDirectory();
  }
  return getDirectoryPath(initialDirectory: initialDirectory);
}

/// Keep the current folder only when it belongs to the selected share.
String lanPickerInitialDirectory({
  required String root,
  required String? currentPath,
  required bool windows,
}) =>
    currentPath != null &&
        lanDirectoryIsWithin(root, currentPath, windows: windows)
    ? currentPath
    : root;
