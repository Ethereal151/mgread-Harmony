/// Exercises the real OHOS importer with a temporary host-owned inbox.
/// The channel simulates verification, restart and catalog reads, never file IO.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mgread_plugin_runtime/mgread_plugin_runtime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('mgread_plugin_runtime/ohos');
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
  late Directory root;
  late Directory inbox;
  late PluginRuntime runtime;
  late List<String> events;
  late bool verified;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mgread-ohos-batch-');
    inbox = await Directory.fromUri(root.uri.resolve('import-inbox/')).create();
    events = [];
    verified = true;
    runtime = PluginRuntime.ohosForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'runtimePaths') {
            return jsonEncode({
              'dataRoot': '${root.path}/data',
              'inboxRoot': inbox.path,
            });
          }
          if (call.method == 'restart') {
            events.add('restart');
            final batch = await inbox.list().single;
            expect(batch.uri.pathSegments, contains(startsWith('batch-')));
            expect(
              await File.fromUri(
                batch.uri.resolve('0.mgplugin.js'),
              ).readAsBytes(),
              [1, 2, 3],
            );
            return '{}';
          }
          if (call.method != 'invoke') return null;
          final args = call.arguments as Map;
          final method = args['method'] as String;
          events.add(method);
          Object result;
          switch (method) {
            case 'plugins.transfer.plan.v2':
              result = [
                {
                  'id': artifact.pluginId,
                  'version': artifact.version,
                  'action': 'upgrade',
                  'receiverVersion': '1.0.0',
                },
              ];
            case 'plugins.transfer.verify.v2':
              final id = (args['params'] as Map)['batchId'];
              final batch = inbox.uri.resolve('.batch-$id.part/');
              expect(
                await File.fromUri(
                  batch.resolve('0.mgplugin.js.part'),
                ).readAsBytes(),
                [1, 2, 3],
              );
              final manifest =
                  jsonDecode(
                        await File.fromUri(
                          batch.resolve('manifest.json'),
                        ).readAsString(),
                      )
                      as Map;
              expect(manifest['artifacts'].single['id'], artifact.pluginId);
              result = {'verified': verified};
            case 'plugins.list.v1':
              // The worker did not activate the requested version.
              result = <Object>[];
            default:
              fail('Unexpected invocation $method');
          }
          return jsonEncode({'ok': true, 'result': result});
        });
  });

  tearDown(() async {
    await runtime.debugDispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  test(
    'one verified restart checks the catalog instead of assuming success',
    () async {
      final results = await runtime.importPluginArtifacts([
        (artifact: artifact, bytes: Stream.value([1, 2, 3])),
      ]);
      expect(results.single.status, PluginTransferImportStatus.failed);
      expect(events, [
        'plugins.transfer.plan.v2',
        'plugins.transfer.verify.v2',
        'restart',
        'plugins.list.v1',
      ]);
      expect(await inbox.list().toList(), isEmpty);
    },
  );

  test(
    'unverified and truncated batches leave no files for the next start',
    () async {
      verified = false;
      for (final bytes in [
        [1, 2],
        [1, 2, 3],
      ]) {
        await expectLater(
          runtime.importPluginArtifacts([
            (artifact: artifact, bytes: Stream.value(bytes)),
          ]),
          throwsA(isA<PluginRuntimeException>()),
        );
        expect(await inbox.list().toList(), isEmpty);
      }
      expect(events, [
        'plugins.transfer.plan.v2',
        'plugins.transfer.plan.v2',
        'plugins.transfer.verify.v2',
      ]);
    },
  );

  test(
    'a deferred upgrade remains separate from immediate batches without restarting',
    () async {
      for (var i = 0; i < 2; i++) {
        await runtime.stagePluginUpdates([
          (artifact: artifact, bytes: Stream.value([1, 2, 3])),
        ]);
      }
      expect(events, [
        'plugins.transfer.plan.v2',
        'plugins.transfer.verify.v2',
      ]);
      final batch = await inbox.list().single;
      expect(batch.uri.pathSegments, contains(startsWith('update-')));
      final manifest =
          jsonDecode(
                await File.fromUri(
                  batch.uri.resolve('manifest.json'),
                ).readAsString(),
              )
              as Map;
      expect(manifest['updatesOnly'], isTrue);
    },
  );
}
