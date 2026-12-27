/// Only compare painted edges. Seeking and preview still use media time.
typedef PlaybackSeekPixels = ({int position, int buffer});

PlaybackSeekPixels playbackSeekPixels({
  required int positionMs,
  required int durationMs,
  required int bufferMs,
  required double widthPx,
}) {
  if (durationMs <= 0 || widthPx <= 0) return (position: 0, buffer: 0);
  int pixel(int ms) => (ms.clamp(0, durationMs) / durationMs * widthPx).floor();
  var position = pixel(positionMs);
  return (
    position: position,
    buffer: bufferMs > positionMs ? pixel(bufferMs) : position,
  );
}
