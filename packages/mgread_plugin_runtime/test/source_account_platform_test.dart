import 'package:flutter_test/flutter_test.dart';
import 'package:mgread_plugin_runtime/src/source_account_platform.dart';

void main() {
  test('enables source accounts on all supported browser hosts', () {
    for (final platform in ['android', 'windows', 'ohos']) {
      expect(supportsSourceAccountPlatform(platform), isTrue, reason: platform);
    }
    for (final platform in ['linux', 'macos', 'ios']) {
      expect(
        supportsSourceAccountPlatform(platform),
        isFalse,
        reason: platform,
      );
    }
  });
}
