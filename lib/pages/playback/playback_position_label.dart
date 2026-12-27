/// Only the two displayed seconds participate in equality, including on seek.
typedef PlaybackPositionLabel = ({int positionSeconds, int durationSeconds});

PlaybackPositionLabel playbackPositionLabel(
  Duration position,
  Duration duration,
) => (
  positionSeconds: position.inSeconds.abs(),
  durationSeconds: duration.inSeconds.abs(),
);

extension PlaybackPositionText on PlaybackPositionLabel {
  String get text {
    // Keep both sides the same width even before the first hour elapses.
    var longest = positionSeconds > durationSeconds
        ? positionSeconds
        : durationSeconds;
    String two(int value) => value.toString().padLeft(2, '0');
    String format(int seconds) {
      var time = '${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}';
      if (longest < Duration.secondsPerHour) return time;
      var hours = seconds ~/ Duration.secondsPerHour;
      if (longest < Duration.secondsPerDay) return '${two(hours)}:$time';
      var days = (hours ~/ 24).toString().padLeft(3, '0');
      return '$days:${two(hours % 24)}:$time';
    }

    return '${format(positionSeconds)} / ${format(durationSeconds)}';
  }
}
