import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mg_read/core/local_documents/local_document_disk_space.dart';
import 'package:mgread_ohos_system/mgread_ohos_system.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('reads Harmony sandbox free space and preserves unavailable results', () async {
    const channel = MethodChannel('mgread/ohos_system');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Object? requestedPath;
    num? bytes = 123456;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getFreeSpace');
      requestedPath = (call.arguments as Map)['path'];
      return bytes;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final directory = Directory.systemTemp;
    expect(await OhosSystemClient.getFreeSpace(directory), 123456);
    expect(requestedPath, directory.absolute.path);
    bytes = null;
    expect(await OhosSystemClient.getFreeSpace(directory), isNull);
  });

  test('queries available space for a directory with spaces and non-ASCII characters', () async {
    final directory = await Directory.systemTemp.createTemp('mg read 可用空间 ');
    addTearDown(() => directory.delete(recursive: true));

    final available = await availableLocalDocumentBytes(directory);

    expect(available, isNotNull);
    expect(available, greaterThan(0));
  });
}
