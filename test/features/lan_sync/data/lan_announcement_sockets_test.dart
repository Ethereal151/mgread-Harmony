/// Exercises real UDP sockets while simulating interface bind failures.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mg_read/features/lan_sync/data/lan_announcement_sockets.dart';

void main() {
  test('retries a failed interface while keeping other sockets and receives direct replies', () async {
    final attempts = <String, int>{};
    final sockets = <RawDatagramSocket>[];
    final received = Completer<List<int>>();
    final announcements = LanAnnouncementSockets(
      resolveAddresses: () async => ['10.1.2.3', '10.1.2.4', '127.0.0.1'],
      bind: (address) async {
        final key = address.address;
        attempts.update(key, (count) => count + 1, ifAbsent: () => 1);
        if (key == '10.1.2.3' && attempts[key] == 1) {
          throw const SocketException('Interface temporarily unavailable');
        }
        final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        sockets.add(socket);
        return socket;
      },
      onDatagram: (socket, event) {
        if (event != RawSocketEvent.read) return;
        final packet = socket.receive();
        if (packet != null && !received.isCompleted) received.complete(packet.data);
      },
    );
    addTearDown(announcements.close);
    await announcements.refresh();
    expect(attempts, {'10.1.2.3': 1, '10.1.2.4': 1});
    await announcements.refresh();
    expect(attempts, {'10.1.2.3': 2, '10.1.2.4': 1});
    final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(sender.close);
    sender.send([1, 2, 3], InternetAddress.loopbackIPv4, sockets.last.port);
    expect(await received.future.timeout(const Duration(seconds: 2)), [1, 2, 3]);
  });

  test('rebinds a socket after it closes', () async {
    final sockets = <RawDatagramSocket>[];
    final announcements = LanAnnouncementSockets(
      resolveAddresses: () async => ['192.168.1.1'],
      bind: (_) async {
        final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        sockets.add(socket);
        return socket;
      },
      onDatagram: (_, _) {},
    );
    addTearDown(announcements.close);
    await announcements.refresh();
    sockets.single.close();
    // The socket stream reports completion asynchronously.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await announcements.refresh();
    expect(sockets, hasLength(2));
  });
}
