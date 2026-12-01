// Dart imports:
import 'dart:io';

/// macOS engine bundling is implemented in P2; system proxy discovery in P3.
bool get supportsDownloadEngine => Platform.isWindows;

bool get supportsSystemProxy => Platform.isWindows;
