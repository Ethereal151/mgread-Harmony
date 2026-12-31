import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mgread_plugin_runtime/mgread_plugin_runtime.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS hybrid Runtime starts with no installed data sources', (tester) async {
    if (Platform.operatingSystem != 'ohos') return;

    final runtime = PluginRuntime();

    final ping = await _invokeWithFrames(tester, runtime.invoke(const RuntimePingInvocation()).timeout(const Duration(seconds: 10)));
    expect(ping.isHealthy, isTrue);
    final runtimeStatus = await _invokeWithFrames(
      tester,
      runtime.invoke(const RuntimeStatusInvocation()).timeout(const Duration(seconds: 10)),
    );
    expect(runtimeStatus.isHealthy, isTrue);
    // An empty native catalog has no worker version, so the hybrid status
    // intentionally omits nativeStatus until a native source is installed.
    expect(runtimeStatus.nativeStatus, isNull);
    final nativeVersion = await const MethodChannel('mgread_ohos_native_runtime').invokeMethod<String>('version');
    expect(nativeVersion, startsWith('mgread-ohos-native-runtime/0.1.0 abi=1'));

    final plugins = await _invokeWithFrames(
      tester,
      runtime.invoke(const InstalledPluginsInvocation()).timeout(const Duration(seconds: 10)),
    );
    expect(plugins, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}

Future<T> _invokeWithFrames<T>(WidgetTester tester, Future<T> invocation) async {
  var completed = false;
  T? value;
  Object? failure;
  StackTrace? failureStack;
  invocation.then<void>(
    (result) {
      value = result;
      completed = true;
    },
    onError: (Object error, StackTrace stackTrace) {
      failure = error;
      failureStack = stackTrace;
      completed = true;
    },
  );
  while (!completed) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  return value as T;
}
