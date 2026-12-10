// Package imports:
import 'package:path/path.dart' as path;

// Project imports:
import '../services/playback_subtitle_files.dart';
import 'playback_paths.dart';

/// File types shown in the subject detail's local resource list.
enum SubjectLocalFileFilter {
  all,
  video,
  subtitle,
  image,
  other;

  // These formats can be listed even when the player cannot load them.
  static const _extraSubtitles = {
    '.dfxp',
    '.idx',
    '.sami',
    '.smi',
    '.sup',
    '.ttml',
  };

  static const _images = {
    '.apng',
    '.avif',
    '.bmp',
    '.gif',
    '.heic',
    '.heif',
    '.ico',
    '.jpeg',
    '.jpg',
    '.jxl',
    '.png',
    '.svg',
    '.tif',
    '.tiff',
    '.webp',
  };

  static SubjectLocalFileFilter _typeOf(String file) {
    if (PlaybackPaths.isVideo(file)) return video;
    var extension = path.extension(file).toLowerCase();
    if (PlaybackSubtitleFiles.isSubtitle(file) ||
        _extraSubtitles.contains(extension)) {
      return subtitle;
    }
    return _images.contains(extension) ? image : other;
  }

  bool includes(String file) => this == all || this == _typeOf(file);
}
