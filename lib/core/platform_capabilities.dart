// Dart imports:
import 'dart:io';

/// Bundled engine support is shared by startup, navigation and settings.
bool get supportsDownloadEngine => Platform.isWindows || Platform.isMacOS;

bool get supportsSystemProxy => Platform.isWindows || Platform.isMacOS;

/// Playback uses a separate Flutter engine and window on desktop platforms.
bool get supportsPlaybackWindow => Platform.isWindows || Platform.isMacOS;

/// Both desktop renderers accept the bundled Anime4K GLSL presets.
bool get supportsPlaybackUpscale => Platform.isWindows || Platform.isMacOS;

bool get supportsPlaybackAiUpscale => Platform.isWindows || Platform.isMacOS;

bool get supportsPlaybackUpscaleExport => Platform.isWindows;
