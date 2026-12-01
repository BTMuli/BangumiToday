// Dart imports:
import 'dart:io';

/// Bundled engine support is shared by startup, navigation and settings.
bool get supportsDownloadEngine => Platform.isWindows || Platform.isMacOS;

bool get supportsSystemProxy => Platform.isWindows || Platform.isMacOS;
