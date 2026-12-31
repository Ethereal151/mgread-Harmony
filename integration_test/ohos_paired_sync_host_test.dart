/// OHOS 端跨设备配对同步 Host，供 Android/Windows 发起方验收。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:mg_read/features/lan_sync/data/paired_sync_transport.dart';
import 'package:mg_read/features/lan_sync/data/lan_sync_transport.dart' show eligibleLanSyncAddresses;
import 'package:mg_read/features/lan_sync/domain/paired_device_models.dart';

import '../test/features/lan_sync/data/paired_sync_cross_device_support.dart';

const String _peerPlatform = String.fromEnvironment('MGREAD_CROSS_DEVICE_PEER', defaultValue: 'android');
const int _expectedRemotePlugins = int.fromEnvironment('MGREAD_CROSS_DEVICE_EXPECTED_REMOTE_PLUGINS', defaultValue: 1);
const bool _useRelay = bool.fromEnvironment('MGREAD_CROSS_DEVICE_RELAY');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS host completes bidirectional HTTP sync with the selected peer', (tester) async {
    final (peerIdentity, peerPlatform) = switch (_peerPlatform) {
      'android' => (crossDeviceAndroidIdentity, PairedDevicePlatform.android),
      'windows' => (crossDeviceWindowsIdentity, PairedDevicePlatform.windows),
      'ohos' => (crossDeviceOhosPeerIdentity, PairedDevicePlatform.ohos),
      _ => throw StateError('unsupported_cross_device_peer'),
    };
    final localIdentity = _peerPlatform == 'ohos' ? crossDeviceOhosPeerIdentity : crossDeviceOhosIdentity;
    final configuredPeerIdentity = _peerPlatform == 'ohos' ? crossDeviceOhosIdentity : peerIdentity;
    final gateway = CrossDeviceSyncGateway(side: 'ohos', pluginIds: const <String>['org.example.ohos.one']);
    final result = Completer<PairedSyncRunSummary>();
    final host = await PairedSyncHost.start(
      identity: localIdentity,
      devices: CrossDevicePairedRepository(crossDevicePeer(configuredPeerIdentity, peerPlatform)),
      identityStore: CrossDeviceIdentityStore(localIdentity, configuredPeerIdentity.deviceId),
      discoveryPort: 0,
      onIncoming: (session) async {
        try {
          result.complete(await session.run(gateway: gateway));
        } on Object catch (error, stackTrace) {
          result.completeError(error, stackTrace);
        }
      },
    );
    addTearDown(host.close);
    debugPrint('MGREAD_CROSS_DEVICE_PORT=${host.port}');
    if (_useRelay) {
      // HDC forwards to loopback. Relay through the device's private address
      // so the production host still enforces its private-peer policy.
      final addresses = await eligibleLanSyncAddresses();
      if (addresses.isEmpty) throw StateError('cross_device_relay_private_address_unavailable');
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final connections = <Socket>{};
      relay.listen((incoming) async {
        connections.add(incoming);
        Socket? outgoing;
        try {
          outgoing = await Socket.connect(addresses.first, host.port);
          connections.add(outgoing);
          await Future.wait<void>([
            incoming.cast<List<int>>().pipe(outgoing).then<void>((_) {}),
            outgoing.cast<List<int>>().pipe(incoming).then<void>((_) {}),
          ], eagerError: true);
        } on Object {
          // A disconnected test client can close either side first.
        } finally {
          incoming.destroy();
          connections.remove(incoming);
          outgoing?.destroy();
          connections.remove(outgoing);
        }
      });
      addTearDown(() async {
        await relay.close();
        for (final connection in connections) {
          connection.destroy();
        }
        connections.clear();
      });
      debugPrint('MGREAD_CROSS_DEVICE_RELAY_PORT=${relay.port}');
    }

    final summary = await result.future.timeout(const Duration(minutes: 6));

    expect(summary.receivedBooks, 1);
    expect(summary.receivedPlugins, _expectedRemotePlugins);
    expect(summary.sentBooks, 1);
    expect(summary.sentPlugins, 1);
    final peerPrefix = switch (_peerPlatform) {
      'android' => 'android',
      'windows' => 'windows',
      'ohos' => 'ohos',
      _ => throw StateError('unsupported_cross_device_peer'),
    };
    expect(gateway.appliedShelfItems.single.remoteContentId, '$peerPrefix-book');
    expect(gateway.importedPluginIds, hasLength(_expectedRemotePlugins));
    debugPrint('MGREAD_CROSS_DEVICE_OHOS_SUCCESS=true');
  }, timeout: const Timeout(Duration(minutes: 7)));
}
