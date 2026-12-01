/// Shares a temporary pause across transitions of the same media session.
class PlaybackTransitionPause {
  int _sequence = 0;
  _PausedSession? _active;
  Future<void> _operation = Future<void>.value();

  /// A newer token takes over the original intent to resume this session.
  int begin({
    required Object session,
    required bool playing,
    required Future<void> Function() pause,
    required Future<void> Function() play,
    required bool Function() isCurrent,
  }) {
    var active = _active;
    var needsPause = true;
    if (active != null && active.session == session) {
      needsPause = active.resumePending || active.pauseFailed;
      active
        ..token = ++_sequence
        ..play = play
        ..isCurrent = isCurrent
        ..finishing = null
        ..resumePending = false;
    } else {
      active = _PausedSession(
        session: session,
        token: ++_sequence,
        wasPlaying: playing,
        play: play,
        isCurrent: isCurrent,
      );
      _active = active;
    }
    var current = active;
    if (needsPause) {
      current.pauseFailed = false;
      current.paused = _serialize(() async {
        if (!identical(_active, current) || !current.isCurrent()) return;
        try {
          await pause();
        } catch (_) {
          current.pauseFailed = true;
          rethrow;
        }
      });
    }
    return current.token;
  }

  Future<void> ready(int token) {
    var active = _active;
    return active?.token == token ? active!.paused : Future<void>.value();
  }

  Future<void> finish(int token, {bool resume = true}) {
    var active = _active;
    if (active == null || active.token != token) return Future<void>.value();
    return active.finishing ??= _finish(active, token, resume: resume);
  }

  Future<void> _finish(
    _PausedSession active,
    int token, {
    required bool resume,
  }) async {
    bool ownsPause() => identical(_active, active) && active.token == token;
    try {
      await active.paused;
      if (!ownsPause()) return;
      if (resume && active.wasPlaying) {
        // A takeover queues its next pause after this operation, including
        // when play() has started but has not yet completed.
        active.resumePending = true;
        await _serialize(() async {
          if (ownsPause() && active.isCurrent()) await active.play();
        });
      }
    } finally {
      if (ownsPause()) _active = null;
    }
  }

  /// Invalidates all tokens without resuming an abandoned media session.
  void cancel() => _active = null;

  Future<void> _serialize(Future<void> Function() action) {
    var operation = _operation.then<void>((_) => action());
    // One rejected callback must not poison later pause/play operations.
    _operation = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }
}

class _PausedSession {
  _PausedSession({
    required this.session,
    required this.token,
    required this.wasPlaying,
    required this.play,
    required this.isCurrent,
  });

  final Object session;
  final bool wasPlaying;
  int token;
  Future<void> Function() play;
  bool Function() isCurrent;
  late Future<void> paused;
  Future<void>? finishing;
  bool resumePending = false;
  bool pauseFailed = false;
}
