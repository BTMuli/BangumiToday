part of 'playback_page.dart';

class _PlaybackSeekPreview extends StatelessWidget {
  const _PlaybackSeekPreview({
    required this.filePath,
    required this.time,
    required this.frameTime,
    required this.chapter,
    required this.onMarker,
    required this.status,
    required this.statusColor,
  });

  final String filePath;
  final Duration time;
  final Duration? frameTime;
  final PlaybackChapter? chapter;
  final bool onMarker;
  final String status;
  final Color statusColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: const Color(0xF21A1A1E),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: material.Colors.white24),
        boxShadow: const [
          BoxShadow(color: material.Colors.black38, blurRadius: 8),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (frameTime case var frameTime?)
            _SeekFrame(filePath: filePath, time: frameTime),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              children: [
                Text(
                  _playbackTime(time),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    fontFeatures: [ui.FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FittedBox(
                    alignment: Alignment.centerRight,
                    fit: BoxFit.scaleDown,
                    child: Row(
                      children: [
                        Icon(
                          material.Icons.circle,
                          size: 7,
                          color: statusColor,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          status,
                          style: const TextStyle(
                            fontSize: 12,
                            color: material.Colors.white70,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (chapter case var chapter?)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      chapter.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: Colors.white),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${onMarker ? '点击跳转' : '起点'} '
                    '${_playbackTime(chapter.start)}',
                    style: const TextStyle(
                      fontSize: 11,
                      color: material.Colors.white70,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Wait for the pointer to settle. While a frame is decoding, keep only the
/// newest request and never show a previous frame under a new timestamp.
class _SeekFrame extends StatefulWidget {
  const _SeekFrame({required this.filePath, required this.time});

  final String filePath;
  final Duration time;

  @override
  State<_SeekFrame> createState() => _SeekFrameState();
}

class _SeekFrameState extends State<_SeekFrame> {
  Timer? _timer;
  ui.Image? _image;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(_SeekFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.time == oldWidget.time &&
        widget.filePath == oldWidget.filePath) {
      return;
    }
    _image?.dispose();
    _image = null;
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 180), _load);
  }

  Future<void> _load() async {
    if (_busy) return;
    _busy = true;
    var file = widget.filePath;
    var time = widget.time;
    ui.Image? image;
    try {
      image = await PlaybackScreenshot.preview(file, time);
    } catch (_) {
      // Frame extraction is optional. Keep time and chapter navigation usable.
    } finally {
      _busy = false;
    }
    if (!mounted || file != widget.filePath || time != widget.time) {
      image?.dispose();
      if (mounted && !_timer!.isActive) unawaited(_load());
      return;
    }
    _timer?.cancel();
    if (image != null) setState(() => _image = image);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_image == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: RawImage(image: _image, height: 108, fit: BoxFit.contain),
      ),
    );
  }
}
