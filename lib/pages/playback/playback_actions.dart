// Package imports:
import 'package:file_selector/file_selector.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

// Project imports:
import '../../core/platform_capabilities.dart';
import '../../core/services/playback_subtitle_files.dart';
import '../../core/services/playback_window_service.dart';
import '../../models/playback/playback_item.dart';
import '../../providers/playback_window_providers.dart';
import '../../store/nav_store.dart';
import '../../store/playback_store.dart';
import '../../ui/bt_infobar.dart';
import 'playback_subtitle_match_dialog.dart';

Future<void> openLocalPlayback(
  BuildContext context,
  WidgetRef ref,
  String filePath, {
  int? subject,
}) async {
  try {
    await openLocalPlaybackFile(ref, filePath, subject: subject);
  } catch (error) {
    if (context.mounted) await reportPlaybackError(context, ref, error);
  }
}

/// Shared by file picking and window-wide drops, whose context is above the
/// Navigator and therefore presents operation failures outside its Overlay.
Future<void> openLocalPlaybackFile(
  WidgetRef ref,
  String filePath, {
  int? subject,
}) async {
  var child = ref.read(isPlaybackWindowProvider);
  if (supportsPlaybackWindow && !child) {
    await ref
        .read(playbackWindowServiceProvider)
        .open(filePath: filePath, subject: subject);
    return;
  }
  var store = ref.read(playbackStoreProvider);
  await store.openLocalFile(filePath, subject: subject);
  if (!child) ref.read(navStoreProvider.notifier).goToPlayback();
}

/// Consume the stored copy before showing an operation failure. Page listeners
/// handle unattended failures on the next frame, so the same error appears
/// once.
Future<void> reportPlaybackError(
  BuildContext context,
  WidgetRef ref,
  Object error,
) async {
  await BtInfobar.error(context, consumePlaybackError(ref, error));
}

String consumePlaybackError(WidgetRef ref, Object error) {
  var message = error.toString();
  var store = ref.read(playbackStoreProvider);
  if (store.error == message) store.clearError();
  if (supportsPlaybackWindow && !ref.read(isPlaybackWindowProvider)) {
    var windows = ref.read(playbackWindowServiceProvider);
    if (windows.error == message) windows.clearError();
  }
  return message;
}

Future<XFile?> pickPlaybackFile() => openFile(
  acceptedTypeGroups: [
    const XTypeGroup(
      label: '视频',
      extensions: [
        'mp4',
        'mkv',
        'avi',
        'mov',
        'webm',
        'm4v',
        'ts',
        'm2ts',
        'wmv',
        'flv',
        'mpg',
        'mpeg',
        'ogv',
      ],
    ),
  ],
);

Future<void> importPlaybackSubtitleDirectories(
  BuildContext context,
  PlaybackStore store,
  List<String> directories,
) async {
  var playlist = store.playlist;
  var result = await store.importSubtitleDirectories(directories);
  if (result == null || !context.mounted || store.isClosed) return;
  if (!identical(store.playlist, playlist)) {
    await BtInfobar.warn(context, '播放列表已切换，请重新导入字幕目录');
    return;
  }
  if (result.unmatchedFiles > 0) {
    var selected = await showDialog<Map<String, List<String>>>(
      context: context,
      barrierDismissible: true,
      builder: (_) => PlaybackSubtitleMatchDialog(
        files: result!.unmatchedPaths,
        items: playlist,
        matchedFiles: result.matchedFiles,
      ),
    );
    if (!context.mounted || store.isClosed) return;
    if (!identical(store.playlist, playlist)) {
      await BtInfobar.warn(context, '播放列表已切换，请重新导入字幕目录');
      return;
    }
    if (selected != null && selected.isNotEmpty) {
      await store.importSubtitleMatches(selected);
      if (!context.mounted || store.isClosed) return;
      result = PlaybackSubtitleImport(
        files: result.files,
        matches: {
          for (var key in {...result.matches.keys, ...selected.keys})
            key: [...?result.matches[key], ...?selected[key]],
        },
      );
    }
  }
  if (result.files.isEmpty) {
    await BtInfobar.warn(context, '所选目录及子目录中没有支持的字幕文件');
  } else if (result.matches.isEmpty) {
    await BtInfobar.warn(context, '未导入字幕');
  } else {
    var skipped = result.unmatchedFiles;
    await BtInfobar.success(
      context,
      '已导入 ${result.matchedFiles} 个字幕，匹配 ${result.matches.length} 个视频'
      '${skipped == 0 ? '' : '，跳过 $skipped 个未匹配字幕'}',
    );
  }
}

Future<void> resumeLocalPlayback(
  BuildContext context,
  WidgetRef ref,
  PlaybackItem item,
) async {
  await openLocalPlayback(context, ref, item.filePath, subject: item.subject);
}
