// Flutter imports:
import 'package:flutter/foundation.dart';

/// Stable identities within the directories returned by path_provider.
/// Profile shares development data; production data is used only by Release.
const appDataIdentity = kReleaseMode ? 'production' : 'development';
