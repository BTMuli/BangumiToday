// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_riverpod/flutter_riverpod.dart';

// Project imports:
import '../../core/services/bt_engine_client.dart';
import '../../providers/window_visibility.dart';
import '../../store/bt_download_store.dart';
import 'download_rate_history.dart';
import 'download_task_helpers.dart';

/// 成员或状态变化立即重排；速率键最多按 [downloadRateSortSampleInterval] 采样。
final sortedDownloadIdsProvider = Provider.autoDispose
    .family<
      DownloadTaskOrder,
      ({DownloadTaskSortField field, bool descending})
    >((ref, key) {
      ref.watch(
        btDownloadStoreProvider.select(
          (state) => DownloadTaskMembership(state.activeTasks),
        ),
      );
      if (key.field != DownloadTaskSortField.defaultOrder &&
          ref.watch(windowVisibleProvider)) {
        // 有新快照时才安排下一次采样。成员改变会立即重建并取消旧定时器。
        Timer? pending;
        void cancel() {
          pending?.cancel();
          pending = null;
        }

        ref.listen(btDownloadStoreProvider.select((s) => s.activeTasks), (
          _,
          _,
        ) {
          if (ref.isPaused) return;
          pending ??= Timer(downloadRateSortSampleInterval, ref.invalidateSelf);
        });
        ref.onCancel(cancel);
        ref.onResume(() {
          scheduleMicrotask(() {
            if (ref.mounted && !ref.isPaused) ref.invalidateSelf();
          });
        });
        ref.onDispose(cancel);
      }
      var values = DownloadTaskSortValues(
        ref.read(btDownloadStoreProvider).activeTasks,
        key.field,
      );
      return DownloadTaskOrder(values.sortedIds(descending: key.descending));
    });

final downloadRateGraphsVisibleProvider =
    NotifierProvider<DownloadRateGraphsVisible, bool>(
      DownloadRateGraphsVisible.new,
    );

class DownloadRateGraphsVisible extends Notifier<bool> {
  @override
  bool build() => true;

  void toggle() => state = !state;
}

final downloadRateHistoryProvider = Provider.autoDispose<DownloadRateHistory>((
  ref,
) {
  var history = DownloadRateHistory();
  Timer? timer;

  void stop() {
    timer?.cancel();
    timer = null;
  }

  void sample() {
    var store = ref.read(btDownloadStoreProvider);
    history.record({
      if (store.engineState == BtEngineClientState.ready)
        for (var task in store.tasks)
          if (task.downloadRate != 0 || task.uploadRate != 0)
            task.id: (download: task.downloadRate, upload: task.uploadRate),
    }, history.elapsed);
    // 最后一个非零采样滚出视野后停表，等待引擎通知。
    if (!history.hasActivityFor(null)) stop();
  }

  void sync() {
    if (ref.isPaused ||
        !ref.read(windowVisibleProvider) ||
        !ref.read(downloadRateGraphsVisibleProvider)) {
      stop();
      return;
    }
    if (timer != null) return;
    timer = Timer.periodic(const Duration(seconds: 1), (_) => sample());
    sample();
  }

  ref.listen(windowVisibleProvider, (_, _) => sync());
  ref.listen(downloadRateGraphsVisibleProvider, (_, _) => sync());
  ref.listen(
    btDownloadStoreProvider.select(
      (s) =>
          s.engineState == BtEngineClientState.ready &&
          s.tasks.any((t) => t.downloadRate != 0 || t.uploadRate != 0),
    ),
    (_, active) {
      if (active) sync();
    },
  );
  ref.onCancel(stop);
  ref.onResume(() {
    // Riverpod 恢复订阅期间不能读取其他 provider，等所有依赖恢复后再采样。
    scheduleMicrotask(() {
      if (ref.mounted) sync();
    });
  });
  ref.onDispose(stop);
  ref.onDispose(history.dispose);
  sync();
  return history;
});
