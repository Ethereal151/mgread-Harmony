import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mgread_plugin_runtime/mgread_plugin_runtime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('mgread_plugin_runtime/ohos');
  late PluginRuntime runtime;

  setUp(() {
    runtime = PluginRuntime.ohosForTesting();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await runtime.debugDispose();
  });

  test(
    'records OHOS invoke lifecycle and exposes a bounded immutable snapshot',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'invoke');
            return jsonEncode(<String, Object?>{
              'ok': true,
              'result': <String, Object?>{
                'ok': true,
                'nodeVersion': 'v26.10.0',
                'runtimeVersion': 'test',
              },
            });
          });

      final result = await runtime.invoke(const RuntimePingInvocation());

      expect(result.isHealthy, isTrue);
      expect(
        runtime.latestDiagnostics.map((diagnostic) => diagnostic.code),
        <String>[
          'runtime_facade_invoke_started',
          'runtime_facade_invoke_completed',
        ],
      );
      expect(
        () => runtime.latestDiagnostics.add(runtime.latestDiagnostics.first),
        throwsUnsupportedError,
      );
    },
  );

  test('records stable rejection and bridge-failure diagnostics', () async {
    var bridgeFailure = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (bridgeFailure) throw PlatformException(code: 'bridge_failed');
          return jsonEncode(<String, Object?>{
            'ok': false,
            'error': <String, Object?>{
              'code': 'unsupported',
              'message': 'unsupported in test',
            },
          });
        });

    await expectLater(
      runtime.invoke(const RuntimePingInvocation()),
      throwsA(isA<PluginRuntimeException>()),
    );
    bridgeFailure = true;
    await expectLater(
      runtime.invoke(const RuntimePingInvocation()),
      throwsA(isA<PluginRuntimeException>()),
    );

    expect(
      runtime.latestDiagnostics.map((diagnostic) => diagnostic.code),
      <String>[
        'runtime_facade_invoke_started',
        'runtime_facade_invoke_rejected',
        'runtime_facade_invoke_started',
        'runtime_facade_invoke_bridge_failed',
      ],
    );
  });

  test('stages a local artifact before starting or restarting the runtime', () async {
    final root = await Directory.systemTemp.createTemp('mgread-ohos-local-import-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final source = File('${root.path}/source.mgplugin.js');
    await source.writeAsBytes([1, 2, 3]);
    final inbox = Directory('${root.path}/inbox');
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'runtimePaths':
          return jsonEncode({'dataRoot': '${root.path}/data', 'inboxRoot': inbox.path});
        case 'restart':
          final files = await inbox.list().where((entry) => entry.path.endsWith('.mgplugin.js')).toList();
          expect(files, hasLength(1));
          expect(await File(files.single.path).readAsBytes(), [1, 2, 3]);
          return '{}';
        case 'invoke':
          return jsonEncode({
            'ok': true,
            'result': {'ok': true, 'nodeVersion': 'v26.10.0', 'runtimeVersion': 'test'},
          });
        default:
          throw StateError('Unexpected call ${call.method}');
      }
    });
    await runtime.importLocalPluginForTesting(source.path);
    expect(calls, ['runtimePaths', 'restart', 'invoke']);
    expect(await source.readAsBytes(), [1, 2, 3]);
  }, skip: !const bool.fromEnvironment('MGREAD_NATIVE_RUNTIME'));

  test(
    'waits for an admitted invocation before restarting the OHOS VM',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'mgread-ohos-supervisor-',
      );
      final inbox = Directory('${root.path}${Platform.pathSeparator}inbox');
      await inbox.create(recursive: true);
      const artifact = PluginTransferArtifact(
        bytes: 3,
        checksum: '55bc801d',
        format: PluginArtifactFormat.singleFile,
        pluginId: 'org.test.ohos',
        version: '2.0.0',
        provenance: PluginArtifactProvenance.installed,
        developmentFingerprint: null,
        developmentRevision: null,
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      final invokeStarted = Completer<void>();
      final releaseInvoke = Completer<void>();
      var restartCalled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'invoke':
                final method = (call.arguments as Map)['method'];
                if (method == 'plugins.transfer.plan.v2') {
                  return jsonEncode({
                    'ok': true,
                    'result': [
                      {
                        'id': artifact.pluginId,
                        'version': artifact.version,
                        'action': 'upgrade',
                        'receiverVersion': '1.0.0',
                      },
                    ],
                  });
                }
                if (method == 'plugins.transfer.verify.v2') {
                  return jsonEncode({
                    'ok': true,
                    'result': {'verified': true},
                  });
                }
                if (method == 'plugins.list.v1') {
                  return jsonEncode({'ok': true, 'result': []});
                }
                if (!invokeStarted.isCompleted) {
                  invokeStarted.complete();
                  await releaseInvoke.future;
                }
                return jsonEncode(<String, Object?>{
                  'ok': true,
                  'result': <String, Object?>{
                    'ok': true,
                    'nodeVersion': 'v26.10.0',
                    'runtimeVersion': 'test',
                  },
                });
              case 'runtimePaths':
                return jsonEncode(<String, Object?>{
                  'dataRoot': root.path,
                  'inboxRoot': inbox.path,
                });
              case 'restart':
                restartCalled = true;
                return '{}';
              default:
                return null;
            }
          });

      final inFlight = runtime.invoke(const RuntimePingInvocation());
      await invokeStarted.future;
      final importing = runtime.importPluginArtifacts([
        (artifact: artifact, bytes: Stream.value([1, 2, 3])),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(restartCalled, isFalse);

      releaseInvoke.complete();
      await inFlight;
      await importing;
      expect(restartCalled, isTrue);
    },
  );
}
