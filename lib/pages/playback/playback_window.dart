// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../../core/services/macos_desktop_service.dart';
import '../../core/services/playback_close_progress.dart';
import '../../core/services/playback_tensorrt_precompile.dart';
import '../../core/services/playback_window_protocol.dart';
import '../../core/utils/window_effect.dart';
import '../../data/repositories/playback_window_remote.dart';
import '../../models/app/bangumi_mirror.dart';
import '../../models/bangumi/bangumi_model_episode.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_episode_rule.dart';
import '../../models/playback/playback_on_top.dart';
import '../../models/playback/playback_renderer.dart';
import '../../providers/episode_mark_providers.dart';
import '../../providers/playback_episode_link_providers.dart';
import '../../providers/playback_window_providers.dart';
import '../../providers/subject_playback_providers.dart';
import '../../request/bangumi/bangumi_api.dart';
import '../../store/playback_store.dart';
import '../../widgets/common/bt_keyboard_policy.dart';
import '../../widgets/playback/playback_drop_target.dart';
import 'playback_page.dart';
import 'playback_taskbar_controller.dart';
import 'playback_window_mode.dart';

/// This entry never opens the application database, Hive, tray or downloads.
Future<void> startPlaybackWindow(WindowController window) async {
  PlaybackWindowIdentity? identity;
  _PlaybackWindow? child;
  try {
    identity = PlaybackWindowIdentity.decode(window.arguments);
    await BTLogTool.init(scope: 'playback-${window.windowId}');
    await windowManager.ensureInitialized();
    // 每个窗口有独立引擎和材质桥，按各自平台初始化。
    await initializeWindowMaterial();
    child = _PlaybackWindow(window, identity);
    await child.start();
  } catch (error, stackTrace) {
    BTLogTool.error(['播放器启动失败：$error', stackTrace.toString()]);
    if (child == null && identity != null) {
      // No Player has been constructed. Retire this generation even when the
      // logging/window plugin failed before the child handler was registered.
      var host = WindowMethodChannel(
        identity.hostChannel,
        mode: ChannelMode.unidirectional,
      );
      for (var entry in [
        ('failed', <String, Object?>{'message': error.toString()}),
        ('closed', <String, Object?>{}),
      ].indexed) {
        try {
          await host
              .invokeMethod<Object?>(
                entry.$2.$1,
                identity.request(entry.$1 + 1, entry.$2.$2),
              )
              .timeout(const Duration(seconds: 2));
        } catch (failure) {
          BTLogTool.warn('报告播放器启动失败状态失败：$failure');
        }
      }
      if (Platform.isMacOS) {
        await MacDesktopService.channel.invokeMethod<void>(
          'closeUnstartedWindow',
        );
      } else {
        await windowManager.setPreventClose(false);
        await windowManager.close();
      }
      return;
    }
    // A malformed role must never fall through into the main startup sequence.
    _runPlaybackApp(FluentApp(home: Center(child: Text('播放器启动失败：$error'))));
    await windowManager.setTitle('BangumiToday · 播放器启动失败');
    await windowManager.setPreventClose(false);
    await windowManager.show();
  }
}

void _runPlaybackApp(Widget child) {
  // 仅 Windows 排除语义树以规避引擎崩溃，macOS 保留可访问性。
  // 上游 workaround：https://github.com/flutter/flutter/issues/175041
  runApp(ExcludeSemantics(excluding: Platform.isWindows, child: child));
}

class _PlaybackWindow with WindowListener, WidgetsBindingObserver {
  _PlaybackWindow(this.window, this.identity)
    : host = WindowMethodChannel(
        identity.hostChannel,
        mode: ChannelMode.unidirectional,
      );
  final WindowController window;
  final PlaybackWindowIdentity identity;
  final WindowMethodChannel host;
  final presentation = ValueNotifier<Map<String, Object?>>({});
  final closing = ValueNotifier<String?>(null);
  late final PlaybackStore store;
  late final ProviderContainer container;
  late final RemoteEpisodeMarkController marking;
  late final PlaybackWindowMode mode;
  PlaybackTaskbarController? _taskbar;
  Future<void>? _closeFuture;
  Future<void>? _shutdownFuture;
  int _sequence = 0;
  int _commandSequence = 0;
  int _presentationRevision = -1;
  bool _closing = false;
  bool _hidden = false;
  bool _exiting = false;
  Timer? _boundsTimer;
  Rect? _normalBounds;
  StreamSubscription<bool>? _playing;
  Player? _observedPlayer;
  PlaybackActiveRenderer? _lastReportedRenderer;
  int _rendererReportRevision = 0;
  bool _rendererReportInFlight = false;
  bool _rendererReportDelivered = true;
  bool? _appliedMaterialDark;
  Future<void>? _materialFuture;
  AppLifecycleListener? _applicationLifecycle;
  Future<void>? _applicationExitRequest;
  final _startupSettled = Completer<void>();

  Future<Object?> call(String method, Map<String, Object?> body) {
    return host.invokeMethod<Object?>(
      method,
      identity.request(++_sequence, body),
    );
  }

  Future<void> start() async {
    if (Platform.isMacOS) {
      _applicationLifecycle = AppLifecycleListener(
        onExitRequested: () async {
          // Only the host may terminate this process. Do not await its cleanup:
          // the host must call prepareClose back into this engine first.
          if (!_exiting) {
            _applicationExitRequest ??= call('application.exit', {})
                .then<void>((_) {})
                .catchError((Object error) {
                  BTLogTool.error('请求主窗口退出失败：$error');
                })
                .whenComplete(() => _applicationExitRequest = null);
          }
          return AppExitResponse.cancel;
        },
      );
    }
    store = PlaybackStore(
      library: RemotePlaybackLibrary(call),
      historyStore: RemotePlaybackHistory(call),
      settingsStore: RemotePlaybackSettings(call),
      subjectResolver: RemotePlaybackSubjects(call),
      cover: RemotePlaybackCover(call),
      waitForNativeDestroy: true,
    );
    marking = RemoteEpisodeMarkController(call);
    mode = PlaybackWindowMode(
      onExportProgress: (running, fraction) =>
          _taskbar?.setExportProgress(running, fraction),
      persistOnTop: (value) =>
          store.settingsStore.write('playbackOnTop', value.name),
    );
    store.addListener(_onVideoChanged);
    container = ProviderContainer(
      overrides: [
        playbackStoreProvider.overrideWith((ref) => store),
        episodeMarkProvider.overrideWith(() => marking),
        subjectFileEpisodesProvider.overrideWith((ref, subject) async {
          var chapters = await call('episodes.chapters', {'subject': subject});
          return [
            for (var chapter in chapters as List)
              BangumiEpisode.fromJson(playbackMap(chapter)),
          ];
        }),
        playbackEpisodeLinkSnapshotProvider.overrideWith((ref) {
          return Stream<Map<String, PlaybackEpisodeLink>>.multi((controller) {
            void publishLinks() {
              var links = [
                for (var link in presentation.value['episodeLinks'] as List)
                  PlaybackEpisodeLink.fromJson(playbackMap(link)),
              ];
              controller.add({for (var link in links) link.key: link});
            }

            presentation.addListener(publishLinks);
            controller.onCancel = () =>
                presentation.removeListener(publishLinks);
            publishLinks();
          });
        }),
        playbackEpisodeRuleSnapshotProvider.overrideWith((ref) {
          // The child receives rules from the host and never opens Hive.
          return Stream<List<PlaybackEpisodeRule>>.multi((controller) {
            void publishRules() {
              controller.add([
                for (var rule in presentation.value['episodeRules'] as List)
                  PlaybackEpisodeRule.fromJson(playbackMap(rule)),
              ]);
            }

            presentation.addListener(publishRules);
            controller.onCancel = () =>
                presentation.removeListener(publishRules);
            publishRules();
          });
        }),
        isPlaybackWindowProvider.overrideWithValue(true),
        playbackSubjectNavigationProvider.overrideWithValue((subject) async {
          await call('subject.open', {'subject': subject});
        }),
      ],
    );
    container.read(episodeMarkProvider);
    if (Platform.isWindows) {
      _taskbar = PlaybackTaskbarController(
        store,
        container,
        () => !_closing && !_exiting,
      );
    }
    (Object, StackTrace)? startupFailure;
    try {
      await window.setWindowMethodHandler(_handle);
      _checkStartup();
      await call('attached', {'windowId': window.windowId});
      _checkStartup();
      windowManager.addListener(this);
      await windowManager.setPreventClose(true);
      _checkStartup();
      await mode.initializeWindowPresentation();
      _checkStartup();
      await windowManager.waitUntilReadyToShow(
        const WindowOptions(
          title: 'BangumiToday · 播放器',
          size: Size(1120, 720),
          minimumSize: PlaybackWindowMode.minimumSize,
          center: true,
        ),
      );
      _checkStartup();
      BTLogTool.info('播放器窗口握手：generation=${identity.generation}');
      _receive(await call('bootstrap', {'windowId': window.windowId}));
      _checkStartup();
      // 主题随 bootstrap 下发；材质要在窗口显示前落地，否则首帧会闪出未定义底色。
      WidgetsBinding.instance.addObserver(this);
      presentation.addListener(_syncWindowMaterial);
      await _applyWindowMaterial();
      _checkStartup();
      await _restoreSize();
      _checkStartup();
      var area = await _displayUnderCursor();
      _checkStartup();
      await mode.centerWindow(area: area);
      _checkStartup();
      await _rememberBounds();
      _checkStartup();
      await _restoreOnTop();
      _checkStartup();
      _runPlaybackApp(
        UncontrolledProviderScope(
          container: container,
          child: _PlaybackWindowApp(
            presentation: presentation,
            closing: closing,
            mode: mode,
            canRetryClose: () => !_closing && !_exiting,
            onRetryClose: onWindowClose,
          ),
        ),
      );
      // A hidden/minimized native window may stop producing frames. Make it
      // visible before waiting for the mounted page's first-frame handshake.
      await windowManager.show();
      _taskbar?.start();
      _checkStartup();
      await WidgetsBinding.instance.endOfFrame;
      _checkStartup();
      _receive(await call('ready', {'windowId': window.windowId}));
      _checkStartup();
      await mode.activateWindow();
    } catch (error, stackTrace) {
      if (!_closing && !_exiting) startupFailure = (error, stackTrace);
    } finally {
      _startupSettled.complete();
    }
    if (_closing || _exiting || startupFailure == null) return;
    _closing = _exiting = true;
    var failure = startupFailure;
    // A concurrent prepareClose shares this owner instead of racing cleanup.
    _shutdownFuture ??= _cleanupStartupFailure(failure.$1, failure.$2);
    await _shutdownFuture;
  }

  void _checkStartup() {
    if (_closing || _exiting) throw StateError('播放器启动已取消');
  }

  Future<void> _cleanupStartupFailure(
    Object error,
    StackTrace stackTrace,
  ) async {
    BTLogTool.error(['播放器窗口初始化失败：$error', stackTrace.toString()]);
    marking.invalidate();
    await _reportStartup('failed', {'message': error.toString()});
    await store.waitForShutdownSettlement();
    await _reportStartup('closed', {});
    _scheduleNativeClose();
  }

  void _scheduleNativeClose() {
    // Reply to prepareClose before shutting down its engine and method channel.
    Timer(const Duration(milliseconds: 100), () {
      unawaited(
        _nativeClose().catchError((Object error) async {
          await _showCloseFailure('关闭窗口失败：$error');
        }),
      );
    });
  }

  Future<void> _reportStartup(String method, Map<String, Object?> body) async {
    try {
      await call(method, body).timeout(const Duration(seconds: 2));
    } catch (error) {
      // The host may already have retired this channel. Local cleanup must
      // still run even when failure/closed notifications cannot be delivered.
      BTLogTool.warn(
        '播放器启动回报失败：method=$method '
        'generation=${identity.generation} error=$error',
      );
    }
  }

  void _receive(Object? value) {
    var data = playbackMap(value);
    var episodes = playbackMap(data['episodes']);
    var revision = playbackInt(episodes, 'revision');
    if (_closing || revision <= _presentationRevision) return;
    _presentationRevision = revision;
    if (Platform.isWindows) {
      var startup = PlaybackRendererBackend.parse(
        data['rendererStartup'] as String?,
      );
      if (startup == null) {
        throw StateError('Missing startup playback renderer');
      }
      store.bindRendererStartup(startup);
    }
    BtrBangumiApi.setBaseUrl(data['bangumiUrl'] as String);
    BtrBangumiApi.setUsePrivateApi(data['bangumiUsePrivateApi'] as bool);
    BtrBangumiApi.setSiteBaseUrl(data['bangumiSiteUrl'] as String);
    BtrBangumiApi.setImageBaseUrl(data['bangumiImageUrl'] as String);
    BtrBangumiApi.setMirrorCatalog(
      BangumiMirrorCatalog.fromJson(playbackMap(data['bangumiMirrorCatalog'])),
    );
    marking.receive(episodes);
    presentation.value = data;
  }

  void _onVideoChanged() {
    _observePlaying();
    _publishRendererStatus();
    if (_closing) return;
    mode.updateVideo(store.aspectRatio, store.videoSize);
    _taskbar?.refresh();
  }

  // Report only changes in the native active backend, not each playback tick.
  // The host validates both the window generation and the request sequence.
  void _publishRendererStatus({bool force = false}) {
    if (!Platform.isWindows || _exiting) return;
    var actual = _closing || _hidden ? null : store.actualRendererBackend;
    if (!force &&
        actual == _lastReportedRenderer &&
        (_rendererReportDelivered || _rendererReportInFlight)) {
      return;
    }
    _lastReportedRenderer = actual;
    _rendererReportInFlight = true;
    _rendererReportDelivered = false;
    var revision = ++_rendererReportRevision;
    unawaited(
      call('renderer.status', {'backend': actual?.name})
          .then<void>((_) {
            if (revision != _rendererReportRevision) return;
            _rendererReportInFlight = false;
            _rendererReportDelivered = true;
          })
          .catchError((Object error) {
            if (revision != _rendererReportRevision) return;
            _rendererReportInFlight = false;
            BTLogTool.warn('更新主窗口实际渲染后端失败：$error');
          }),
    );
  }

  /// 播放器窗口材质的深浅色跟随宿主主题，未下发时跟随系统。
  bool get _windowMaterialDark => switch (presentation.value['theme']) {
    'dark' => true,
    'light' => false,
    _ =>
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark,
  };

  /// 应用窗口材质，重复的深浅色不会重复下发。
  Future<void> _applyWindowMaterial() {
    var dark = _windowMaterialDark;
    if (_appliedMaterialDark == dark) {
      return _materialFuture ?? Future<void>.value();
    }
    _appliedMaterialDark = dark;
    return _materialFuture = applyWindowMaterial(dark: dark).catchError((
      Object error,
    ) {
      BTLogTool.warn('播放器窗口材质切换失败：$error');
    });
  }

  /// 宿主主题或系统深浅色变化时同步窗口材质，固定主题由应用结果去重。
  void _syncWindowMaterial() {
    if (_closing || _exiting) return;
    unawaited(_applyWindowMaterial());
  }

  @override
  void didChangePlatformBrightness() => _syncWindowMaterial();

  /// “播放时置顶”跟随 Player 的播放流；Player 被替换时旧订阅必须释放。
  void _observePlaying() {
    var player = store.player;
    if (identical(player, _observedPlayer)) return;
    _observedPlayer = player;
    unawaited(_playing?.cancel());
    _playing = null;
    if (player == null) {
      mode.updatePlaying(false);
      return;
    }
    _playing = player.stream.playing.listen(mode.updatePlaying);
    mode.updatePlaying(player.state.playing);
  }

  Future<Object?> _handle(MethodCall call) async {
    var request = identity.read(call.arguments);
    // Main-to-child operations are ordered by the owner. Never execute a
    // delayed open or an old presentation after a more recent command.
    if (request.sequence <= _commandSequence) throw StateError('播放器命令已经失效');
    _commandSequence = request.sequence;
    if (call.method == 'prepareClose') {
      await _beginShutdown();
      return null;
    }
    if (call.method == 'tensorRt.isPrecompiling') {
      return PlaybackTensorRtPrecompile.isRunning;
    }
    if (call.method == 'activate') {
      await _startupSettled.future;
      await _closeFuture;
      if (_exiting) throw StateError('应用正在退出');
      _closing = false;
      closing.value = null;
      marking.resume();
      var value = await this.call('activated', {});
      if (_exiting || _closing) throw StateError('播放器正在关闭');
      _receive(value);
      await store.refreshTensorRtEnabled();
      await store.refreshHistory();
      if (await windowManager.isMinimized()) await windowManager.restore();
      await mode.centerWindow();
      if (_exiting || _closing) throw StateError('播放器正在关闭');
      _hidden = false;
      _publishRendererStatus(force: true);
      await windowManager.show();
      _taskbar?.start();
      if (_exiting || _closing) throw StateError('播放器正在关闭');
      _receive(await this.call('ready', {'windowId': window.windowId}));
      if (_exiting || _closing) throw StateError('播放器正在关闭');
      await mode.activateWindow();
      return null;
    }
    if (_closing) throw StateError('播放器正在关闭');
    switch (call.method) {
      case 'presentation':
        _receive(request.body);
      case 'tensorRt.refresh':
        await store.refreshTensorRtEnabled();
      case 'open':
        await store.openLocalFile(
          playbackString(request.body, 'filePath'),
          subject: playbackSubject(request.body),
        );
        // 视频参数可能刚改变窗口尺寸；以适配后的最终尺寸重新居中。
        if (!_closing) await mode.centerWindow();
      default:
        throw FormatException('不支持的播放器命令：${call.method}');
    }
    return null;
  }

  @override
  void onWindowClose() {
    unawaited(
      _beginClose().catchError((Object error, StackTrace stackTrace) {
        BTLogTool.error(['关闭播放器失败：$error', stackTrace.toString()]);
      }),
    );
  }

  Future<void> _beginClose() {
    if (_exiting) return _shutdownFuture ?? Future.value();
    _closing = true;
    return _closeFuture ??= _startupSettled.future
        .then((_) async {
          if (!_exiting) await _close();
        })
        .whenComplete(() => _closeFuture = null);
  }

  Future<void> _close() async {
    if (_hidden) return;
    BTLogTool.info('播放器窗口保存并隐藏：${identity.generation}');
    _closing = true;
    _boundsTimer?.cancel();
    closing.value = '正在准备关闭播放器…';
    marking.suspend();
    try {
      var progress = _closeProgress();
      await progress.run('通知主窗口', () => call('closing', {}));
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      var savedBounds = await _savedBounds();
      await store.clearCurrentPlayback(progress: progress);
      await progress.run('保存窗口尺寸', () => _saveBounds(savedBounds));
      // Remove the stopped video's widget while frames are still available.
      await progress.run('等待画面更新', () => WidgetsBinding.instance.endOfFrame);
      await _taskbar?.stop();
      await windowManager.hide();
      _hidden = true;
      await call('hidden', {});
      BTLogTool.info('播放器窗口已隐藏，mpv 最多保留 2 小时等待下次播放');
    } catch (error) {
      if (!_exiting) {
        _closing = false;
        marking.resume();
      }
      var message = '保存或停止播放失败：$error';
      await _showCloseFailure(message);
      try {
        _receive(await call('closeFailed', {'message': message}));
        _publishRendererStatus(force: true);
      } catch (failure) {
        BTLogTool.error('报告播放器关闭失败：$failure');
      }
      rethrow;
    }
  }

  PlaybackCloseProgress _closeProgress() => PlaybackCloseProgress(
    onChanged: (stage, slow) {
      closing.value = slow ? '$stage 耗时较长，仍在等待完成…' : '$stage…';
    },
    onLog: (message) =>
        BTLogTool.info('播放器关闭 generation=${identity.generation} $message'),
  );

  Future<void> _saveBounds(Rect? bounds) async {
    if (bounds == null) return;
    await store.settingsStore.write(
      'playbackWindowBounds',
      jsonEncode({
        'x': bounds.left,
        'y': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
      }),
    );
  }

  Future<void> _beginShutdown() => _shutdownFuture ??= _shutdown();

  Future<void> _shutdown() async {
    _exiting = true;
    _closing = true;
    await _startupSettled.future;
    var precompileStopped = PlaybackTensorRtPrecompile.stopForExit();
    // A user close may already be saving and unloading media. Let it finish
    // before the app exit takes ownership of native destruction.
    try {
      await _closeFuture;
    } catch (_) {
      // The close error was reported; exit must still release the Player.
    }
    _closing = true;
    _boundsTimer?.cancel();
    closing.value = '正在退出并释放播放器…';
    marking.invalidate();
    BTLogTool.info('应用退出，开始销毁播放器：${identity.generation}');
    try {
      var progress = _closeProgress();
      await progress.run('停止 TensorRT 预编译', () => precompileStopped);
      await progress.run('通知主窗口', () => call('closing', {}));
      if (!_hidden) {
        if (await windowManager.isMinimized()) await windowManager.restore();
        await windowManager.show();
        await progress.run(
          '保存窗口尺寸',
          () async => _saveBounds(await _savedBounds()),
        );
      }
      await progress.run('释放播放器', store.shutdown);
      await progress.run('等待保存与清理完成', store.waitForShutdownWork);
      await _taskbar?.stop();
      await windowManager.hide();
      _hidden = true;
      await progress.run('等待原生播放器销毁', store.waitForShutdownSettlement);
      await progress.run('确认播放器已关闭', () => call('closed', {}));
      _scheduleNativeClose();
    } catch (error) {
      await _showCloseFailure('保存或清理失败：$error。请保留此窗口并从主窗口退出应用。');
      rethrow;
    }
  }

  Future<void> _showCloseFailure(String message) async {
    closing.value = message;
    BTLogTool.error(message);
    try {
      await windowManager.show();
      _taskbar?.start();
      _hidden = false;
      await windowManager.focus();
    } catch (error) {
      BTLogTool.error('重新显示播放器清理错误失败：$error');
    }
  }

  Future<void> _nativeClose() async {
    BTLogTool.info('播放器窗口原生清理已完成，关闭窗口');
    store.removeListener(_onVideoChanged);
    presentation.removeListener(_syncWindowMaterial);
    WidgetsBinding.instance.removeObserver(this);
    await _playing?.cancel();
    _playing = null;
    await _taskbar?.dispose();
    mode.dispose();
    _applicationLifecycle?.dispose();
    _applicationLifecycle = null;
    windowManager.removeListener(this);
    await windowManager.setPreventClose(false);
    // destroy() terminates the entire application; only the root may use it.
    await windowManager.close();
  }

  @override
  void onWindowMoved() => _scheduleBounds(movedByUser: true);
  @override
  void onWindowResized() => _scheduleBounds(movedByUser: true);
  @override
  void onWindowEnterFullScreen() => mode.updateNativeFullscreen(true);
  @override
  void onWindowLeaveFullScreen() {
    mode.updateNativeFullscreen(false);
    _scheduleBounds();
  }

  /// 拖动、缩放或吸附后的尺寸由用户决定，不再按视频分辨率自动开窗。
  void _scheduleBounds({bool movedByUser = false}) {
    if (_closing || mode.transitioning) return;
    if (movedByUser) {
      mode.markUserSized();
      unawaited(mode.settleAfterUserBoundsChange().catchError((Object _) {}));
    }
    _boundsTimer?.cancel();
    _boundsTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(
        _rememberBounds().catchError((Object error) {
          BTLogTool.warn('读取播放器位置失败：$error');
        }),
      );
    });
  }

  Future<void> _rememberBounds() async {
    if (_closing ||
        mode.transitioning ||
        mode.screenFullscreen ||
        await windowManager.isFullScreen() ||
        await windowManager.isMaximized() ||
        await windowManager.isMinimized()) {
      return;
    }
    _normalBounds = await windowManager.getBounds();
  }

  /// 无边框窗口的尺寸由视频与倍率决定；关闭时保存当前边界，下次只沿用其中的
  /// 尺寸——窗口每次创建都重新居中，不再回到上次拖动留下的位置。
  Future<Rect?> _savedBounds() async {
    if (mode.screenFullscreen ||
        await windowManager.isFullScreen() ||
        await windowManager.isMaximized() ||
        await windowManager.isMinimized()) {
      return _normalBounds;
    }
    try {
      return await windowManager.getBounds();
    } catch (error) {
      BTLogTool.warn('读取播放器窗口位置失败：$error');
      return _normalBounds;
    }
  }

  /// 播放器窗口每次创建都居中显示，只沿用上次的窗口尺寸；位置不再还原，
  /// 避免新窗口出现在上次拖动留下的角落。
  Future<void> _restoreSize() async {
    try {
      var saved = await store.settingsStore.read('playbackWindowBounds');
      if (saved != null) {
        var data = playbackMap(jsonDecode(saved));
        var width = (data['width'] as num?)?.toDouble();
        var height = (data['height'] as num?)?.toDouble();
        if (width == null ||
            height == null ||
            !width.isFinite ||
            !height.isFinite ||
            width < PlaybackWindowMode.minimumSize.width ||
            height < PlaybackWindowMode.minimumSize.height) {
          return;
        }
        var area = await _displayUnderCursor();
        if (area.width < PlaybackWindowMode.minimumSize.width ||
            area.height < PlaybackWindowMode.minimumSize.height) {
          return;
        }
        // 恢复尺寸后由 start 统一居中，包括没有保存尺寸的首次启动。
        await windowManager.setSize(
          Size(
            width.clamp(PlaybackWindowMode.minimumSize.width, area.width),
            height.clamp(PlaybackWindowMode.minimumSize.height, area.height),
          ),
        );
        // 上次的窗口尺寸优先于按视频像素自动适配。
        mode.markUserSized();
      }
    } catch (error) {
      BTLogTool.warn('恢复播放器尺寸失败：$error');
    }
  }

  /// 光标所在屏幕的可用区域；恢复尺寸与窗口居中都以它为准。
  Future<Rect> _displayUnderCursor() async {
    var displays = await screenRetriever.getAllDisplays();
    var cursor = await screenRetriever.getCursorScreenPoint();
    for (var display in displays) {
      var area =
          (display.visiblePosition ?? Offset.zero) &
          (display.visibleSize ?? display.size);
      if (area.contains(cursor)) return area;
    }
    var primary = await screenRetriever.getPrimaryDisplay();
    return (primary.visiblePosition ?? Offset.zero) &
        (primary.visibleSize ?? primary.size);
  }

  /// 置顶偏好只影响播放器窗口；读取失败保持默认的“不置顶”。
  Future<void> _restoreOnTop() async {
    try {
      var saved = await store.settingsStore.read('playbackOnTop');
      mode.restoreOnTop(PlaybackOnTop.parse(saved));
    } catch (error) {
      BTLogTool.warn('恢复播放器置顶偏好失败：$error');
    }
  }
}

class _PlaybackWindowApp extends StatelessWidget {
  _PlaybackWindowApp({
    required this.presentation,
    required this.closing,
    required this.mode,
    required this.canRetryClose,
    required this.onRetryClose,
  });
  final ValueNotifier<Map<String, Object?>> presentation;
  final ValueNotifier<String?> closing;
  final PlaybackWindowMode mode;
  final bool Function() canRetryClose;
  final VoidCallback onRetryClose;
  final _playbackPageKey = GlobalKey();
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, Object?>>(
      valueListenable: presentation,
      builder: (context, value, _) {
        var themeMode = ThemeMode.values.byName(
          value['theme'] as String? ?? 'system',
        );
        var accent = Color(
          value['accent'] as int? ?? 0xff0078d4,
        ).toAccentColor();
        return FluentApp(
          debugShowCheckedModeBanner: false,
          themeMode: themeMode,
          theme: FluentThemeData(
            brightness: Brightness.light,
            accentColor: accent,
            fontFamily: 'SMonoSC',
          ),
          darkTheme: FluentThemeData(
            brightness: Brightness.dark,
            accentColor: accent,
            fontFamily: 'SMonoSC',
          ),
          builder: (context, child) => ValueListenableBuilder<String?>(
            valueListenable: closing,
            builder: (context, message, _) => PlaybackDropTarget(
              enabled: message == null,
              playbackPageKey: _playbackPageKey,
              child: BTKeyboardPolicy(child: child!),
            ),
          ),
          home: ValueListenableBuilder<String?>(
            valueListenable: closing,
            builder: (context, message, _) => Stack(
              children: [
                IgnorePointer(
                  ignoring: message != null,
                  child: PlaybackPage(
                    key: _playbackPageKey,
                    independent: true,
                    windowMode: mode,
                  ),
                ),
                if (message != null)
                  Positioned.fill(
                    child: ColoredBox(
                      color: FluentTheme.of(
                        context,
                      ).micaBackgroundColor.withValues(alpha: 0.96),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(message),
                              if (canRetryClose()) ...[
                                const SizedBox(height: 16),
                                Button(
                                  onPressed: onRetryClose,
                                  child: const Text('重试关闭'),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
