/// Coalesces concurrent exit requests; cancellation permits another attempt.
class ApplicationExitCoordinator {
  ApplicationExitCoordinator({
    required Future<bool> Function() cleanup,
    required void Function() onCancelled,
  }) : _cleanup = cleanup,
       _onCancelled = onCancelled;

  final Future<bool> Function() _cleanup;
  final void Function() _onCancelled;
  Future<bool>? _pending;
  bool _restartRequested = false;
  bool get restartRequested => _restartRequested;

  static ApplicationExitCoordinator? _main;

  /// The settings page belongs to the main engine, which owns graceful exit.
  static void bindMain(ApplicationExitCoordinator coordinator) {
    _main = coordinator;
  }

  static Future<bool> restartMain() {
    var coordinator = _main;
    if (coordinator == null) {
      return Future.error(StateError('Application exit is unavailable'));
    }
    return coordinator.request(restart: true);
  }

  Future<bool> request({bool restart = false}) {
    var pending = _pending;
    if (pending != null) return pending;
    // A normal exit already in progress cannot be silently turned into a
    // relaunch. Only a new, explicit restart request arms it.
    _restartRequested = restart;
    return _pending = Future<bool>.sync(_cleanup).then(
      (exited) {
        if (!exited) {
          _pending = null;
          _restartRequested = false;
          _onCancelled();
        }
        return exited;
      },
      onError: (Object error, StackTrace stackTrace) {
        _pending = null;
        _restartRequested = false;
        _onCancelled();
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }
}
