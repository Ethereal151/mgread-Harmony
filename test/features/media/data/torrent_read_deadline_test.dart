import 'package:flutter_test/flutter_test.dart';
import 'package:mg_read/features/media/data/torrent_range_server.dart';

void main() {
  test('incoming bytes extend the idle deadline until the total limit', () {
    final deadline = TorrentReadDeadline(
      initialProgress: 10,
      idleTimeout: const Duration(seconds: 75),
      maxTimeout: const Duration(minutes: 3),
    );
    expect(deadline.expired(const Duration(seconds: 60), 20), isFalse);
    expect(deadline.expired(const Duration(seconds: 120), 30), isFalse);
    expect(deadline.expired(const Duration(seconds: 179), 40), isFalse);
    expect(deadline.expired(const Duration(seconds: 180), 50), isTrue);
  });

  test('unchanged or decreasing counters do not extend the idle deadline', () {
    final deadline = TorrentReadDeadline(initialProgress: 10, idleTimeout: const Duration(seconds: 75));
    expect(deadline.expired(const Duration(seconds: 40), 9), isFalse);
    expect(deadline.expired(const Duration(seconds: 75), 10), isTrue);
  });
}
