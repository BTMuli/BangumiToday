// Package imports:
import 'package:path/path.dart' as path;

// Project imports:
import '../core/services/bt_engine/protocol.dart';

/// 单个文件在 BMF 下载目录中的展示状态。
class BtFileDownloadState {
  const BtFileDownloadState({
    this.isActive = false,
    this.isPaused = false,
    this.isFailed = false,
    this.isComplete = false,
    this.progress,
    this.fileSize,
    this.isStaleRemote = false,
    required this.statusLabel,
  });

  /// 正在下载 / 排队 / 校验 / 获取元数据。
  final bool isActive;

  /// 已暂停且未完成。
  final bool isPaused;

  /// 下载出错且未完成。
  final bool isFailed;

  /// 已下载完成（任务可用或该文件字节已完整），可打开。
  final bool isComplete;

  /// 单文件展示进度 0..1；未知时为 null（UI 显示为不确定动画）。
  final double? progress;

  /// 引擎或远端记录报告的文件总大小，不是磁盘预分配大小。
  final int? fileSize;

  final bool isStaleRemote;

  /// 状态文案（下载中 / 校验中 / 已暂停 / 下载失败 等）。
  final String statusLabel;

  /// 是否未完成（不可打开）。
  bool get isIncomplete => !isComplete;
}

/// 某个下载目录的整体状态。
class BtDirDownloadState {
  const BtDirDownloadState({
    required this.byName,
    required this.activeTaskCount,
    required this.incompleteFileCount,
  });

  /// 文件名 -> 状态；键保留引擎 / 目录中的原始大小写，
  /// 请通过 [stateFor] 做大小写不敏感查询。
  final Map<String, BtFileDownloadState> byName;

  /// 目录下尚未完成（含暂停 / 失败）的引擎任务数。
  final int activeTaskCount;

  /// 目录扫描列表中可见的未完成文件数。
  final int incompleteFileCount;

  bool get hasActiveTasks => activeTaskCount > 0;

  bool get hasIncompleteFiles => incompleteFileCount > 0;

  /// 按文件名（大小写不敏感）查询状态；无引擎信息返回 null。
  BtFileDownloadState? stateFor(String fileName) {
    var direct = byName[fileName];
    if (direct != null) return direct;
    var lower = fileName.toLowerCase();
    for (var entry in byName.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }
}

/// 任务是否已完成（文件可用）：做种 / 完成 / 已校验字节达到总量。
///
/// 语义与 `BtDownloadStore` 的“文件可用”判定保持一致。
bool isTaskAvailable(BtTaskSnapshot task) {
  if (task.state == 'checking') return false;
  return task.state == 'seeding' ||
      task.state == 'completed' ||
      (task.totalBytes > 0 && task.verifiedBytes >= task.totalBytes);
}

/// 计算 BMF 下载目录的下载状态（纯函数，无 IO）。
///
/// [dir] 可以是任务保存目录、其上级或下级；文件名相对于 [dir]。
/// [fileDetailsByTaskId] 为任务 id -> 引擎文件详情（来自 `taskFiles` RPC，可能为空），
/// 用于判定单个文件是否已完成并显示该文件的字节进度；
/// [dirFileNames] 为当前目录扫描到的文件名，用于统计可见未完成数。
BtDirDownloadState computeDirDownloadState({
  required String dir,
  required List<BtTaskSnapshot> tasks,
  required Map<String, List<BtTaskFileDetail>> fileDetailsByTaskId,
  Iterable<String> dirFileNames = const [],
}) {
  var normalizedDir = path.normalize(path.absolute(dir));
  var visibleNames = dirFileNames.map((name) => name.toLowerCase()).toSet();
  var byName = <String, BtFileDownloadState>{};
  var activeTaskCount = 0;

  for (var task in tasks) {
    var taskRoot = path.normalize(path.absolute(task.savePath));
    var sameRoot = path.equals(taskRoot, normalizedDir);
    if (!sameRoot &&
        !path.isWithin(normalizedDir, taskRoot) &&
        !path.isWithin(taskRoot, normalizedDir)) {
      continue;
    }
    var files = fileDetailsByTaskId[task.id] ?? const <BtTaskFileDetail>[];
    var available = isTaskAvailable(task);
    if (files.isEmpty) {
      if (!available && sameRoot) {
        activeTaskCount++;
        _markByDisplayName(byName, task, visibleNames);
      }
      continue;
    }
    var matched = false;
    for (var file in files) {
      if (file.isPadding || file.path.isEmpty || path.isAbsolute(file.path)) {
        continue;
      }
      var absolute = path.normalize(path.join(taskRoot, file.path));
      if (!path.isWithin(taskRoot, absolute) ||
          !path.isWithin(normalizedDir, absolute)) {
        continue;
      }
      matched = true;
      var name = path.relative(absolute, from: normalizedDir);
      _mergeFileState(
        byName,
        name,
        available &&
                (file.isSkipped ||
                    file.size <= 0 ||
                    file.completedBytes < file.size)
            ? const BtFileDownloadState(statusLabel: '未下载完成')
            : _fileStateForFile(task, file),
      );
    }
    if (!available && (matched || sameRoot)) activeTaskCount++;
  }

  var incompleteFileCount = byName.entries.where((entry) {
    if (entry.value.isComplete) return false;
    return visibleNames.contains(entry.key.toLowerCase());
  }).length;

  return BtDirDownloadState(
    byName: byName,
    activeTaskCount: activeTaskCount,
    incompleteFileCount: incompleteFileCount,
  );
}

void _markByDisplayName(
  Map<String, BtFileDownloadState> byName,
  BtTaskSnapshot task,
  Set<String> visibleNames,
) {
  var displayName = path.basename(task.displayName);
  if (displayName.isEmpty) return;
  if (visibleNames.isNotEmpty &&
      !visibleNames.contains(displayName.toLowerCase())) {
    return;
  }
  _mergeFileState(
    byName,
    displayName,
    _fileStateForTask(task, progress: task.progress),
  );
}

BtFileDownloadState _fileStateForFile(
  BtTaskSnapshot task,
  BtTaskFileDetail file,
) {
  if (file.isSkipped) {
    return BtFileDownloadState(progress: file.progress, statusLabel: '已跳过');
  }
  if (task.state != 'checking' && file.size > 0 && file.progress >= 1.0) {
    return BtFileDownloadState(
      isComplete: true,
      fileSize: file.size,
      statusLabel: '已完成',
    );
  }
  return _fileStateForTask(task, progress: file.progress);
}

BtFileDownloadState _fileStateForTask(BtTaskSnapshot task, {double? progress}) {
  if (isTaskAvailable(task)) {
    return const BtFileDownloadState(
      isActive: false,
      isPaused: false,
      isFailed: false,
      isComplete: true,
      statusLabel: '已完成',
    );
  }
  return switch (task.state) {
    'stopped' => BtFileDownloadState(
      isPaused: true,
      progress: progress,
      statusLabel: '已停止',
    ),
    'paused' => BtFileDownloadState(
      isPaused: true,
      progress: progress,
      statusLabel: '已暂停',
    ),
    'error' => BtFileDownloadState(
      isFailed: true,
      progress: progress,
      statusLabel: '下载失败',
    ),
    'metadata' => BtFileDownloadState(
      isActive: true,
      progress: progress,
      statusLabel: '获取元数据',
    ),
    'checking' => BtFileDownloadState(
      isActive: true,
      progress: progress,
      statusLabel: '校验中',
    ),
    'queued' => BtFileDownloadState(
      isActive: true,
      progress: progress,
      statusLabel: '排队中',
    ),
    _ => BtFileDownloadState(
      isActive: true,
      progress: progress,
      statusLabel: '下载中',
    ),
  };
}

/// 同名文件来自多个任务时，优先保留“更未完成”的状态（安全侧）。
void _mergeFileState(
  Map<String, BtFileDownloadState> byName,
  String name,
  BtFileDownloadState state,
) {
  var existing = byName[name];
  if (existing == null) {
    byName[name] = state;
    return;
  }
  if (existing.isComplete && !state.isComplete) {
    byName[name] = state;
  }
}
