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

  Future<bool> request() => _pending ??= Future<bool>.sync(_cleanup).then(
    (exited) {
      if (!exited) {
        _pending = null;
        _onCancelled();
      }
      return exited;
    },
    onError: (Object error, StackTrace stackTrace) {
      _pending = null;
      _onCancelled();
      Error.throwWithStackTrace(error, stackTrace);
    },
  );
}
