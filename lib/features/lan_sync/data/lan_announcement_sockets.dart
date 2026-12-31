/// Owns the private IPv4 sockets used to announce LAN peers.
library;

import 'dart:io';

import 'package:mg_read/features/lan_sync/domain/lan_endpoint_policy.dart';

final class LanAnnouncementSockets {
  LanAnnouncementSockets({
    required this.resolveAddresses,
    required this.onDatagram,
    Future<RawDatagramSocket> Function(InternetAddress)? bind,
  }) : _bind = bind ?? _bindAddress;

  final Future<List<String>> Function() resolveAddresses;
  final void Function(RawDatagramSocket, RawSocketEvent) onDatagram;
  final Future<RawDatagramSocket> Function(InternetAddress) _bind;
  final _sockets = <String, RawDatagramSocket>{};
  DateTime? _lastRefresh;
  bool _closed = false;

  static Future<RawDatagramSocket> _bindAddress(InternetAddress address) => RawDatagramSocket.bind(address, 0);

  Future<void> refresh() async {
    if (_closed) return;
    final now = DateTime.now();
    if (_lastRefresh != null && now.difference(_lastRefresh!) < const Duration(seconds: 30)) return;
    final Set<String> addresses;
    try {
      addresses = (await resolveAddresses()).where(isLanSyncPrivateIpv4).toSet();
    } on Object {
      return;
    }
    if (_closed) return;
    for (final address in _sockets.keys.toList(growable: false)) {
      if (!addresses.contains(address)) _remove(address, _sockets[address]!);
    }
    var complete = true;
    for (final address in addresses) {
      if (_sockets.containsKey(address)) continue;
      RawDatagramSocket? socket;
      try {
        socket = await _bind(InternetAddress(address));
        if (_closed) {
          socket.close();
          return;
        }
        socket.broadcastEnabled = true;
        final bound = socket;
        _sockets[address] = bound;
        bound.listen((event) => onDatagram(bound, event), onError: (_) => _remove(address, bound), onDone: () => _remove(address, bound));
      } on Object {
        complete = false;
        if (socket != null) {
          if (identical(_sockets[address], socket)) _sockets.remove(address);
          socket.close();
        }
      }
    }
    // Failed interfaces retry on the next announcement.
    _lastRefresh = complete && addresses.every(_sockets.containsKey) ? now : null;
  }

  bool send(List<int> bytes, int port) {
    var sent = false;
    for (final entry in _sockets.entries.toList(growable: false)) {
      try {
        sent = entry.value.send(bytes, InternetAddress('255.255.255.255'), port) > 0 || sent;
      } on Object {
        _remove(entry.key, entry.value);
      }
    }
    return sent;
  }

  void _remove(String address, RawDatagramSocket socket) {
    if (!identical(_sockets[address], socket)) return;
    _sockets.remove(address);
    _lastRefresh = null;
    socket.close();
  }

  void close() {
    _closed = true;
    for (final socket in _sockets.values.toList(growable: false)) {
      socket.close();
    }
    _sockets.clear();
  }
}
