// Package imports:
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

// Project imports:
import 'app_data_identity.dart';

/// macOS uses the login Keychain without a provisioning-dependent shared group.
/// Each build profile has a stable, application-specific credential service.
const appCredentialStorage = FlutterSecureStorage(
  mOptions: MacOsOptions(
    usesDataProtectionKeychain: false,
    accountName: 'ink.btmuli.app.bangumiToday.$appDataIdentity',
  ),
);
