/// Runs the device-only, offline smoke checks in one OHOS HAP.
/// Individual tests remain available for isolated diagnosis. The comic test
/// disposes the embedded Node host, so it runs after the other runtime checks.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'ohos_browser_proxy_smoke_test.dart' as browser_proxy;
import 'ohos_browser_session_smoke_test.dart' as browser_session;
import 'ohos_comic_resource_idle_test.dart' as comic;
import 'ohos_native_facade_smoke_test.dart' as native_facade;
import 'ohos_native_runtime_smoke_test.dart' as native_runtime;
import 'ohos_runtime_lifecycle_test.dart' as lifecycle;
import 'ohos_runtime_smoke_test.dart' as runtime;
import 'ohos_x64_runtime_smoke_test.dart' as x64;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  group('Runtime capabilities', runtime.main);
  group('Runtime x64', x64.main);
  group('Runtime lifecycle', lifecycle.main);
  group('Native runtime', native_runtime.main);
  group('Hybrid facade', native_facade.main);
  group('Browser session', browser_session.main);
  group('Browser proxy', browser_proxy.main);
  group('Comic resources', comic.main);
}
