/// Application-owned access to the installed MgRead package version.
///
/// Responsibilities:
/// - Read the platform package version once per application ProviderScope.
/// - Expose a presentation-safe fallback when package metadata is unavailable.
///
/// Notes:
/// - The displayed version is the platform version name; the build number is
///   intentionally not presented as part of the user-facing version label.
///
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:mgread_ohos_system/mgread_ohos_system.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:mg_read/platform/platform_capabilities.dart';

const String unavailableAppVersion = '--';

/// Loads the version name embedded in the currently running application.
final appVersionProvider = FutureProvider<String>((Ref ref) => loadAppVersion(isOhos: platformCapabilities.isOhos));

/// Reads the version from the package metadata exposed by the current host.
Future<String> loadAppVersion({required bool isOhos}) async {
  try {
    final version = isOhos ? (await OhosSystemClient.getPackageInfo())?.version : (await PackageInfo.fromPlatform()).version;
    final trimmed = version?.trim() ?? '';
    return trimmed.isEmpty ? unavailableAppVersion : trimmed;
  } on MissingPluginException {
    return unavailableAppVersion;
  } on PlatformException {
    return unavailableAppVersion;
  }
}
