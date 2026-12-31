/// OHOS 客户端向 Windows 发起跨设备配对同步验收。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:mg_read/features/lan_sync/data/paired_sync_transport.dart';
import 'package:mg_read/features/lan_sync/domain/paired_device_models.dart';

import 'paired_sync_cross_device_support.dart';

const String _windowsAddress = String.fromEnvironment('MGREAD_CROSS_DEVICE_ADDRESS');
const int _windowsPort = int.fromEnvironment('MGREAD_CROSS_DEVICE_PORT');

void main() {
  test('OHOS completes bidirectional HTTP sync with Windows', () async {
    expect(_windowsAddress, isNotEmpty);
    expect(_windowsPort, inInclusiveRange(1, 65535));
    final gateway = CrossDeviceSyncGateway(side: 'ohos', pluginIds: const <String>['org.example.ohos.one']);
    final session = await PairedSyncClientSession.connectAny(
      endpoints: <PairedSyncEndpoint>[
        PairedSyncEndpoint(
          address: _windowsAddress,
          deviceId: crossDeviceWindowsIdentity.deviceId,
          expiresAtUtc: DateTime.now().toUtc().add(const Duration(minutes: 2)),
          label: crossDeviceWindowsIdentity.label,
          port: _windowsPort,
        ),
      ],
      identity: crossDeviceOhosIdentity,
      peer: crossDevicePeer(crossDeviceWindowsIdentity, PairedDevicePlatform.windows),
      sharedSecret: crossDeviceSecret(),
    );

    final summary = await session.run(gateway: gateway);

    expect(summary.receivedBooks, 1);
    expect(summary.receivedPlugins, 3);
    expect(summary.sentBooks, 1);
    expect(summary.sentPlugins, 1);
    expect(gateway.appliedShelfItems.single.remoteContentId, 'windows-book');
    expect(gateway.importedPluginIds, <String>{'org.example.windows.one', 'org.example.windows.two', 'org.example.windows.three'});
  }, skip: _windowsAddress.isEmpty && _windowsPort == 0 ? 'Requires a cross-device address and port' : false);
}
