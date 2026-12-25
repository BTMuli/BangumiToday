// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

// Package imports:
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../../store/bt_dir_download_state.dart';
import '../bt_engine/protocol.dart';
import 'lan_share.dart';

const _prefix = '.bangumi-today-progress-';
const _maxBytes = 256 * 1024;
const smbProgressInterval = Duration(seconds: 4);
const smbProgressFreshness = Duration(seconds: 20);
final _markerPattern = RegExp(r'^\.bangumi-today-progress-[0-9a-f]{32}\.json$');

bool isSmbProgressArtifact(String file) =>
    path.basename(file).startsWith(_prefix);

String _key(String value) => path.normalize(value).toLowerCase();

bool _safeBasename(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !isSmbProgressArtifact(name) &&
    !RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name);

/// Read only the application sidecars from the supplied media listing.
Future<Map<String, BtFileDownloadState>> readSmbProgress(
  String root,
  Iterable<String> files, {
  DateTime? now,
  Map<String, int> verifiedSizes = const {},
}) async {
  var verified = {
    for (var entry in verifiedSizes.entries) _key(entry.key): entry.value,
  };
  var states = <String, BtFileDownloadState>{};
  for (var name
      in files
          .where((item) => _markerPattern.hasMatch(path.basename(item)))
          .take(256)) {
    var markerPath = path.join(root, name);
    if (!lanDirectoryIsWithin(root, markerPath, windows: Platform.isWindows)) {
      continue;
    }
    try {
      if (await FileSystemEntity.type(markerPath, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      var file = File(markerPath);
      var bytes = await file
          .openRead(0, _maxBytes + 1)
          .expand((chunk) => chunk)
          .toList();
      if (bytes.length > _maxBytes) continue;
      var data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, dynamic> ||
          data['version'] != 1 ||
          data['updated'] is! int ||
          data['files'] is! List) {
        continue;
      }
      var age =
          (now ?? DateTime.now()).millisecondsSinceEpoch -
          (data['updated'] as int);
      var stale = age.abs() > smbProgressFreshness.inMilliseconds;
      var expired = age > smbProgressFreshness.inMilliseconds;
      var dir = path.dirname(name);
      var rows = data['files'] as List;
      var verifiedRows = 0;
      for (var row in rows.take(2048)) {
        if (row is! List || row.length != 4) continue;
        var [fileName, done, total, state] = row;
        if (fileName is! String ||
            !_safeBasename(fileName) ||
            done is! int ||
            total is! int ||
            done < 0 ||
            total < 0 ||
            done > total) {
          continue;
        }
        var label = switch (state) {
          'checking' => '远端校验中',
          'paused' => '远端已暂停',
          'stopped' => '远端已停止',
          'error' => '远端下载失败',
          'skipped' => '远端已跳过',
          'downloading' => '远端下载中',
          _ => null,
        };
        if (label == null) continue;
        var key = _key(path.join(dir, fileName));
        if (stale && total > 0 && verified[key] == total) {
          verifiedRows++;
          continue;
        }
        var next = BtFileDownloadState(
          statusLabel: stale ? '远端进度未知' : label,
          isStaleRemote: stale,
          fileSize: total,
          progress: stale || total == 0 ? null : done / total,
          isActive: !stale && (state == 'downloading' || state == 'checking'),
          isPaused: !stale && (state == 'paused' || state == 'stopped'),
          isFailed: !stale && state == 'error',
        );
        var old = states[key];
        // A live record is more useful than an abandoned marker. Neither
        // is interpreted as completion, even if the allocated size matches.
        if (old == null ||
            old.isStaleRemote ||
            (next.progress != null &&
                old.progress != null &&
                next.progress! < old.progress!)) {
          states[key] = next;
        }
      }
      // Only remove a completely reconciled stale record. A mixed record may
      // contain unfinished or skipped files; leave it intact for other clients.
      if (expired && rows.isNotEmpty && verifiedRows == rows.length) {
        var current = await file
            .openRead(0, _maxBytes + 1)
            .expand((chunk) => chunk)
            .toList();
        if (current.length == bytes.length &&
            Iterable<int>.generate(
              bytes.length,
            ).every((i) => current[i] == bytes[i])) {
          await file.delete();
        }
      }
    } on FormatException {
      // Ignore unrelated or invalid metadata rather than treating it as data.
    } on FileSystemException {
      // A concurrent atomic rename or disconnect is retried on the next scan.
    }
  }
  return states;
}

/// Publishes engine snapshots alongside media using the existing SMB mount.
/// No transport, credentials, engine internals or absolute paths are exported.
class SmbProgressPublisher {
  SmbProgressPublisher({
    required this.roots,
    this.cleanupRoots,
    required this.writerId,
    required this.taskFiles,
  });

  final Future<List<String>> Function() roots;
  final Future<List<String>> Function()? cleanupRoots;
  final Future<String> Function() writerId;
  final Future<BtTaskFilesResult> Function(String id, int offset) taskFiles;
  final _settled = <(String, String), bool>{};
  final _lastFiles = <(String, String), List<BtTaskFileDetail>>{};
  bool _running = false;
  List<BtTaskSnapshot>? _pendingTasks;

  Future<void> publish(List<BtTaskSnapshot> tasks) async {
    if (_running) {
      _pendingTasks = List.of(tasks);
      return;
    }
    if (tasks.isEmpty) return;
    _running = true;
    try {
      var keys = {for (var task in tasks) (task.id, task.savePath)};
      _settled.removeWhere((key, _) => !keys.contains(key));
      for (var task in tasks) {
        if (!isTaskAvailable(task)) _settled.remove((task.id, task.savePath));
      }
      _lastFiles.removeWhere((key, _) => !keys.contains(key));
      var allowed = await roots();
      var cleanupAllowed = await cleanupRoots?.call() ?? const <String>[];
      if (allowed.isEmpty && cleanupAllowed.isEmpty) return;
      var id = await writerId();
      for (var task in tasks) {
        var root = allowed
            .where((root) => _within(root, task.savePath))
            .firstOrNull;
        var complete = isTaskAvailable(task);
        var cleanupOnly = root == null;
        if (cleanupOnly && complete) {
          root = cleanupAllowed
              .where((root) => _within(root, task.savePath))
              .firstOrNull;
        }
        if (root == null) continue;
        var key = (task.id, task.savePath);
        var settledMode = _settled[key];
        if (complete && settledMode != null && (!settledMode || cleanupOnly)) {
          continue;
        }
        _settled.remove(key);
        try {
          if (await _writeTask(id, root, task, cleanupOnly: cleanupOnly) &&
              complete) {
            _settled[key] = cleanupOnly;
            _lastFiles.remove(key);
          }
        } catch (_) {
          // Progress sharing must not interrupt native download processing.
        }
      }
    } catch (_) {
      // Configuration and network errors are retried on the next tick.
    } finally {
      _running = false;
      var pending = _pendingTasks;
      _pendingTasks = null;
      if (pending != null) await publish(pending);
    }
  }

  bool _within(String root, String target) =>
      lanDirectoryIsWithin(root, target, windows: Platform.isWindows);

  Future<bool> _writeTask(
    String writer,
    String root,
    BtTaskSnapshot task, {
    required bool cleanupOnly,
  }) async {
    var fingerprint = sha256.convert(utf8.encode('$writer:${task.id}'));
    var short = fingerprint.toString().substring(0, 32);
    var filename = '$_prefix$short.json';
    var complete = isTaskAvailable(task);
    var byDir = <String, List<List<Object>>>{};
    var verifiedByDir = <String, Map<String, int>>{};
    var key = (task.id, task.savePath);
    var files = <BtTaskFileDetail>[];
    var usedCachedFiles = false;
    try {
      var offset = 0;
      while (files.length < 4096) {
        var response = await taskFiles(task.id, offset);
        files.addAll(response.files);
        if (!response.truncated) break;
        var next = response.nextOffset;
        if (next == null || next <= offset) return false;
        offset = next;
      }
      if (files.isEmpty && complete && _lastFiles.containsKey(key)) {
        usedCachedFiles = true;
        files = _lastFiles[key]!;
      } else if (files.isNotEmpty) {
        _lastFiles[key] = files;
      }
    } catch (_) {
      // The engine can discard a completed manual torrent's file handle.
      // Only an authoritative completion may clear markers in that case.
      if (task.state != 'completed' || !_lastFiles.containsKey(key)) rethrow;
      usedCachedFiles = true;
      files = _lastFiles[key]!;
    }
    for (var entry in files) {
      var segments = entry.path.replaceAll(r'\', '/').split('/');
      if (entry.isPadding || !segments.every(_safeBasename)) continue;
      var parent = path.joinAll([
        task.savePath,
        ...segments.take(segments.length - 1),
      ]);
      var rows = byDir.putIfAbsent(parent, () => []);
      if (rows.length >= 2048) continue;
      var verified = entry.size > 0 && entry.completedBytes >= entry.size;
      if ((verified || usedCachedFiles) &&
          task.state != 'checking' &&
          !entry.isSkipped) {
        if (complete && verified && !usedCachedFiles) {
          verifiedByDir.putIfAbsent(parent, () => {})[segments.last] =
              entry.size;
        }
        continue;
      }
      var status = entry.isSkipped
          ? 'skipped'
          : switch (task.state) {
              'checking' || 'paused' || 'stopped' || 'error' => task.state,
              _ => complete ? 'stopped' : 'downloading',
            };
      var size = max(0, entry.size);
      rows.add([
        segments.last,
        entry.completedBytes.clamp(0, size),
        size,
        status,
      ]);
    }

    var rootReal = _canonical(await Directory(root).resolveSymbolicLinks());
    var finished = true;
    for (var entry in byDir.entries) {
      var parent = Directory(entry.key);
      if (!await parent.exists()) continue;
      var real = _canonical(await parent.resolveSymbolicLinks());
      if (!_within(rootReal, real)) continue;
      var verified = verifiedByDir[entry.key];
      if (verified != null) {
        // Reconcile old writer/task IDs too, using actual local verified files.
        var sizes = <String, int>{};
        for (var item in verified.entries) {
          var stat = await FileStat.stat(path.join(parent.path, item.key));
          if (stat.type == FileSystemEntityType.file &&
              stat.size == item.value) {
            sizes[item.key] = item.value;
          }
        }
        var markers = await parent
            .list(followLinks: false)
            .where(
              (entity) =>
                  entity is File &&
                  _markerPattern.hasMatch(path.basename(entity.path)),
            )
            .map((entity) => path.basename(entity.path))
            .take(256)
            .toList();
        await readSmbProgress(parent.path, markers, verifiedSizes: sizes);
      }
      var target = File(path.join(parent.path, filename));
      if (entry.value.isEmpty) {
        if (await FileSystemEntity.type(target.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await target.delete();
        }
        continue;
      }
      if (cleanupOnly) continue;
      var data = utf8.encode(
        jsonEncode({
          'version': 1,
          'updated': DateTime.now().millisecondsSinceEpoch,
          'files': entry.value,
        }),
      );
      if (data.length > _maxBytes) {
        finished = false;
        continue;
      }
      var random = Random.secure().nextInt(1 << 32).toRadixString(16);
      var temporary = File('${target.path}.$random.tmp');
      await temporary.create(exclusive: true);
      try {
        await temporary.writeAsBytes(data, flush: true);
        await temporary.rename(target.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    }
    return finished && byDir.isNotEmpty;
  }

  String _canonical(String value) =>
      Platform.isWindows ? normalizeWindowsLanPath(value) : value;
}

/// A verified local file may supersede an expired remote report, but a live
/// remote report or a merely preallocated file must remain protected.
BtDirDownloadState withSmbProgress(
  BtDirDownloadState local,
  Map<String, BtFileDownloadState> remote,
  Iterable<String> visibleFiles, {
  Map<String, int>? verifiedSizes,
}) {
  if (remote.isEmpty) return local;
  var states = Map<String, BtFileDownloadState>.of(local.byName);
  var seen = <String>{};
  var count = 0;
  for (var file in visibleFiles) {
    if (!seen.add(_key(file))) continue;
    var current = local.stateFor(file);
    var other = remote[_key(file)];
    if (other != null &&
        (current == null ||
            (current.isComplete &&
                !(other.isStaleRemote &&
                    current.fileSize != null &&
                    current.fileSize == other.fileSize &&
                    (verifiedSizes == null ||
                        verifiedSizes[file] == current.fileSize))))) {
      states[file] = other;
      count++;
    } else if (current?.isIncomplete ?? false) {
      count++;
    }
  }
  return BtDirDownloadState(
    byName: states,
    activeTaskCount: local.activeTaskCount,
    incompleteFileCount: count,
  );
}

bool remoteFileIncomplete(
  Map<String, BtFileDownloadState> states,
  String file,
) => states[_key(file)]?.isIncomplete ?? false;
