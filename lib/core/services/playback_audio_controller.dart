// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:media_kit/media_kit.dart';

// Project imports:
import '../../domain/repositories/playback_settings.dart';
import '../../models/playback/playback_audio_selection.dart';
import '../../models/playback/playback_hires.dart';
import '../../models/playback/playback_item.dart';
import '../utils/playback_audio_recovery.dart';
import 'playback_audio.dart';
import 'playback_audio_metadata.dart';
import 'playback_loudness.dart';

typedef PlaybackAudioSession = ({
  String id,
  PlaybackItem? item,
  bool completed,
});

/// Owns audio preferences, output recovery and per-media metadata.
/// Mutating commands run on the playback session's existing serial queue.
class PlaybackAudioController {
  PlaybackAudioController({
    required this.settingsStore,
    required this.readPlayer,
    required this.readSession,
    required this.isClosed,
    required this.serial,
    required this.onDiagnostic,
    required this.onChanged,
  });

  final PlaybackSettingsStore settingsStore;
  final Player? Function() readPlayer;
  final PlaybackAudioSession Function() readSession;
  final bool Function() isClosed;
  final Future<void> Function(Future<void> Function()) serial;
  final void Function(String) onDiagnostic;
  final void Function() onChanged;

  bool _loudnessEnabled = Platform.isWindows;
  PlaybackAudioOutputMode _outputMode = PlaybackAudioOutputMode.shared;
  bool _exclusiveConfigured = false;
  PlaybackAudioSource? _audioSource;
  PlaybackAudioOutput? _audioOutput;
  String? _outputFailure;
  String? _blockedSource;
  String? _lastAudioSourceKey;
  final _audioClock = Stopwatch()..start();
  final _audioRecovery = PlaybackAudioRecovery();
  Timer? _audioRefreshTimer;
  Timer? _audioWatchdog;
  final _audioMetadata = PlaybackAudioMetadata();
  PlaybackWasapiFormat? _wasapiFormat;
  PlaybackAudioSelection _trackSelection =
      const PlaybackAudioSelection.automatic();

  bool get automaticTracks => _trackSelection.automatic;
  bool get loudnessEnabled => _loudnessEnabled;
  PlaybackAudioOutputMode get audioOutputMode => _outputMode;
  bool get canSetAudioOutputMode => PlaybackAudio.supported;
  PlaybackAudioState get audio => PlaybackAudioState(
    source: _audioSource,
    output: _audioOutput,
    outputMode: _outputMode,
    configured: _exclusiveConfigured,
    supported: PlaybackAudio.supported,
    rate: readPlayer()?.state.rate ?? 1,
    failure: _outputFailure,
  );
  bool get loudnessActive => _loudnessEnabled && !_exclusiveConfigured;
  bool get loudnessPausedForExclusive => _exclusiveConfigured;

  Future<void> setLoudnessEnabled(bool enabled) async {
    if (isClosed() || _loudnessEnabled == enabled || !Platform.isWindows) {
      return;
    }
    var player = readPlayer();
    if (player != null && !_exclusiveConfigured) {
      await PlaybackLoudness.apply(player, enabled);
    }
    if (isClosed()) return;
    try {
      await settingsStore.write(PlaybackLoudness.settingKey, '$enabled');
    } catch (_) {
      if (!isClosed() && player != null && !_exclusiveConfigured) {
        await PlaybackLoudness.apply(player, loudnessActive);
      }
      rethrow;
    }
    if (isClosed()) return;
    _loudnessEnabled = enabled;
    onDiagnostic('音量标准化改变：enabled=$enabled');
    onChanged();
  }

  Future<void> setAudioTrack(AudioTrack track) async {
    var player = readPlayer();
    if (isClosed() || player == null || readSession().item == null) return;
    var selection = PlaybackAudioSelection.fromTrack(
      track,
      player.state.tracks.audio,
    );
    await settingsStore.write(
      PlaybackAudioSelection.settingKey,
      selection.encode(),
    );
    if (isClosed()) return;
    _trackSelection = selection;
    if (selection.automatic) {
      await selectTrack();
    } else {
      await _applyTrack(track);
    }
    onDiagnostic('音轨偏好改变：automatic=${selection.automatic}，track=${track.id}');
    onChanged();
  }

  /// Clear a previous file's numeric aid before load; a disabled preference
  /// must stay silent even before the new file's track list arrives.
  Future<void> prepareMedia() async {
    if (isClosed()) return;
    await readPlayer()?.setAudioTrack(
      _trackSelection.disabled ? AudioTrack.no() : AudioTrack.auto(),
    );
  }

  /// Called on the session queue both after open and when tracks arrive later.
  Future<void> selectTrack() async {
    var player = readPlayer();
    var session = readSession();
    if (isClosed() ||
        player == null ||
        session.item == null ||
        session.completed) {
      return;
    }
    var track = _trackSelection.select(player.state.tracks.audio);
    if (track != null) await _applyTrack(track);
  }

  Future<void> _applyTrack(AudioTrack track) async {
    var player = readPlayer();
    if (isClosed() ||
        player == null ||
        player.state.track.audio.id == track.id) {
      return;
    }
    await reset();
    if (isClosed()) return;
    await player.setAudioTrack(track);
    scheduleRefresh();
  }

  Future<void> setAudioOutputMode(PlaybackAudioOutputMode mode) async {
    if (isClosed() ||
        (_outputMode == mode && _outputFailure == null) ||
        (mode == PlaybackAudioOutputMode.exclusive && !canSetAudioOutputMode)) {
      return;
    }
    await settingsStore.write(PlaybackAudio.outputModeSettingKey, mode.name);
    if (isClosed()) return;
    _outputMode = mode;
    _blockedSource = null;
    _outputFailure = null;
    await _refreshAudio();
    onDiagnostic('音频输出偏好改变：mode=${mode.name}，${audio.status}');
    onChanged();
  }

  void scheduleRefresh({Duration delay = const Duration(milliseconds: 150)}) {
    if (isClosed() ||
        readSession().item == null ||
        _audioRefreshTimer?.isActive == true) {
      return;
    }
    var sessionId = readSession().id;
    _audioRefreshTimer = Timer(delay, () {
      unawaited(
        serial(() async {
          if (readSession().id != sessionId || readSession().item == null) {
            return;
          }
          await _refreshAudio();
        }).catchError((Object _) {}),
      );
    });
  }

  Future<void> _configureOutput(bool exclusive) async {
    var player = readPlayer();
    if (player == null || _exclusiveConfigured == exclusive) return;
    var previousExclusive = _exclusiveConfigured;
    _wasapiFormat = null;
    onDiagnostic('音频输出配置开始：exclusive=$exclusive');
    try {
      if (Platform.isWindows) {
        await PlaybackLoudness.apply(player, _loudnessEnabled && !exclusive);
      }
      await PlaybackAudio.apply(player, exclusive);
    } catch (_) {
      if (!isClosed()) {
        await PlaybackAudio.apply(player, previousExclusive);
        if (Platform.isWindows) {
          await PlaybackLoudness.apply(
            player,
            _loudnessEnabled && !previousExclusive,
          );
        }
      }
      rethrow;
    }
    if (isClosed()) return;
    _exclusiveConfigured = exclusive;
    if (exclusive) {
      _audioRecovery.configured(_audioClock.elapsed);
      _audioWatchdog ??= Timer.periodic(const Duration(seconds: 5), (_) {
        if (readPlayer()?.state.playing == true && !readSession().completed) {
          scheduleRefresh();
        }
      });
    } else {
      _audioRecovery.reset();
      _audioWatchdog?.cancel();
      _audioWatchdog = null;
    }
    onDiagnostic('音频输出配置完成：exclusive=$exclusive');
  }

  String? _audioSourceKey(PlaybackAudioSource? source) => source == null
      ? null
      : '${source.id}/${source.codec}/${source.sampleRate}/'
            '${source.format}/${source.channels}';

  Future<void> _refreshAudio() async {
    var player = readPlayer();
    if (isClosed() || player == null || readSession().item == null) return;
    var sessionId = readSession().id;
    var before = '${audio.sourceTooltip}\n${audio.tooltip}';
    var params = await PlaybackAudio.read(
      player,
      filePath: readSession().item!.filePath,
      metadata: _audioMetadata,
      deviceFormat: _wasapiFormat,
    );
    if (isClosed() || sessionId != readSession().id) return;
    _audioSource = params.source;
    _audioOutput = params.output;
    var key = _audioSourceKey(params.source) ?? _lastAudioSourceKey;
    _lastAudioSourceKey = key;
    if (_blockedSource != key) _outputFailure = null;
    var desired =
        _outputMode == PlaybackAudioOutputMode.exclusive &&
        PlaybackAudio.supported &&
        (params.source != null || _exclusiveConfigured) &&
        (_blockedSource == null || _blockedSource != key);
    try {
      await _configureOutput(desired);
      if (isClosed()) return;
      if (_exclusiveConfigured) {
        var recovery = _audioRecovery.check(_audioClock.elapsed, audio);
        if (recovery.retry) {
          scheduleRefresh(delay: const Duration(milliseconds: 500));
        } else if (recovery.failure != null) {
          _outputFailure = recovery.failure;
          _blockedSource = key;
          await _configureOutput(false);
          if (isClosed()) return;
          await PlaybackAudio.reopenOutput(player);
          onDiagnostic('音频回退共享输出：$_outputFailure');
          scheduleRefresh(delay: const Duration(milliseconds: 500));
        }
      }
    } catch (failure) {
      _outputFailure = failure.toString();
      _blockedSource = key;
      onDiagnostic('音频输出配置失败：$failure');
    }
    if (before != '${audio.sourceTooltip}\n${audio.tooltip}') onChanged();
  }

  Future<void> reset() async {
    _audioRefreshTimer?.cancel();
    _audioWatchdog?.cancel();
    _audioWatchdog = null;
    _audioRecovery.reset();
    _lastAudioSourceKey = null;
    _audioMetadata.clear();
    _audioSource = null;
    _audioOutput = null;
    _outputFailure = null;
    _blockedSource = null;
    await _configureOutput(false);
    onChanged();
  }

  bool get exclusiveConfigured => _exclusiveConfigured;

  Future<void> loadPreferences() async {
    _trackSelection = PlaybackAudioSelection.parse(
      await settingsStore.read(PlaybackAudioSelection.settingKey),
    );
    var storedMode = await settingsStore.read(
      PlaybackAudio.outputModeSettingKey,
    );
    if (storedMode != null) {
      _outputMode = PlaybackAudioOutputMode.parse(storedMode);
    } else {
      // Preserve the old effective mode, including a disabled HiRes switch
      // with a remembered exclusive preference.
      var hiRes = await settingsStore.read(PlaybackAudio.legacyHiResSettingKey);
      var exclusive = await settingsStore.read(
        PlaybackAudio.legacyExclusiveSettingKey,
      );
      _outputMode = hiRes == 'true' && exclusive == 'true'
          ? PlaybackAudioOutputMode.exclusive
          : PlaybackAudioOutputMode.shared;
    }
  }

  Future<void> loadLoudnessPreference() async {
    _loudnessEnabled = PlaybackLoudness.parse(
      await settingsStore.read(PlaybackLoudness.settingKey),
    );
  }

  void log(PlayerLog value) {
    if (value.prefix != 'ao/wasapi') return;
    var format = PlaybackWasapiFormat.parse(value.text);
    if (format == null) return;
    _wasapiFormat = format;
    scheduleRefresh();
  }

  void deviceChanged() {
    _blockedSource = null;
    _outputFailure = null;
    scheduleRefresh();
  }

  /// Stop callbacks before the Player is detached or the session closes.
  void releasePlayer() {
    _audioRefreshTimer?.cancel();
    _audioRefreshTimer = null;
    _audioWatchdog?.cancel();
    _audioWatchdog = null;
    _wasapiFormat = null;
  }
}
