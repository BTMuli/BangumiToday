// Dart imports:
import 'dart:convert';

/// A preferred Windows producer backend, not a promise about its availability.
enum PlaybackRendererBackend {
  d3d11('D3D11'),
  angle('ANGLE');

  const PlaybackRendererBackend(this.label);
  final String label;

  static const settingKey = 'playbackRendererBackend';
  static const environmentKey = 'BANGUMI_PLAYBACK_RENDERER';
  static const preferredProperty = 'user-data/bangumi/preferred-renderer';
  static const activeProperty = 'user-data/bangumi/render-backend';

  static PlaybackRendererBackend? parse(String? value) =>
      values.where((backend) => backend.name == value).firstOrNull;

  /// A persisted choice always wins over the process-scoped benchmark override.
  /// Native D3D11 availability is checked when creating the video output.
  static PlaybackRendererBackend resolve(
    String? stored, {
    String? environmentOverride,
  }) => parse(stored) ?? parse(environmentOverride) ?? d3d11;

  static String? activeLabel(String? value) =>
      PlaybackActiveRenderer.parse(value)?.label;
}

/// The native renderer reports the actual backend, including software fallback.
enum PlaybackActiveRenderer {
  d3d11('D3D11'),
  angle('ANGLE'),
  software('软件渲染');

  const PlaybackActiveRenderer(this.label);
  final String label;

  /// libmpv may expose user-data strings as JSON or as their raw content.
  static PlaybackActiveRenderer? parse(String? value) {
    if (value == null || value.isEmpty) return null;
    Object? decoded = value;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      // A reader exposing the underlying string directly is also valid.
    }
    return values.where((backend) => backend.name == decoded).firstOrNull;
  }
}

/// Main-process configuration transaction. The startup choice never changes
/// within a process; [desired] is the last successfully persisted preference.
/// The lock covers persistence and explicit restart across settings mounts.
class PlaybackRendererSelection {
  PlaybackRendererSelection({
    required this.startup,
    required Future<void> Function(PlaybackRendererBackend) persist,
    required void Function() onChanged,
  }) : _desired = startup,
       _persist = persist,
       _onChanged = onChanged;

  final PlaybackRendererBackend startup;
  final Future<void> Function(PlaybackRendererBackend) _persist;
  final void Function() _onChanged;
  PlaybackRendererBackend _desired;
  PlaybackRendererBackend get desired => _desired;
  bool _busy = false;
  bool get busy => _busy;
  bool get pendingRestart => desired != startup;

  bool isFallback(PlaybackActiveRenderer? actual) =>
      actual != null && actual.name != startup.name;

  Future<void> select(PlaybackRendererBackend backend) async {
    if (_busy || backend == desired) return;
    await _run(() async {
      await _persist(backend);
      _desired = backend;
    });
  }

  /// Invoked exclusively by the inline restart action, never by selection.
  Future<void> restartPending({
    required Future<void> Function() restart,
  }) async {
    if (_busy || !pendingRestart) return;
    await _run(restart);
  }

  Future<void> _run(Future<void> Function() action) async {
    _busy = true;
    _onChanged();
    try {
      await action();
    } finally {
      _busy = false;
      _onChanged();
    }
  }
}

/// Host's sequenced renderer reports for one playback-window generation.
class PlaybackRendererStatus {
  int _sequence = 0;
  PlaybackActiveRenderer? _actual;
  PlaybackActiveRenderer? get actual => _actual;

  bool update(int sequence, PlaybackActiveRenderer? value) {
    if (sequence <= _sequence) return false;
    _sequence = sequence;
    var changed = _actual != value;
    _actual = value;
    return changed;
  }

  void clear(int sequence) {
    if (sequence > _sequence) _sequence = sequence;
    _actual = null;
  }
}
