/// Flutter-owned system-default and custom proxy routing for app HTTP clients.
///
/// Responsibilities:
/// - inherit the platform proxy when a traffic class has no custom override;
/// - refresh the default Runtime route and global clients on Android proxy changes;
/// - expose the user-configured upstream endpoint without a loopback adapter;
/// - configure Dart HTTP clients directly for HTTP, HTTPS and SOCKS5;
/// - keep Runtime-owned loopback resources on a direct local connection.
///
/// This owner never starts a server, rewrites process environment variables or
/// forwards Node.js traffic. Runtime consumers receive only resolved endpoints.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mgread_plugin_runtime/mgread_plugin_runtime.dart';
import 'package:socks5_proxy/socks_client.dart';

import 'network_proxy_settings.dart';
import 'player_local_proxy_policy.dart';

typedef SystemProxyEnvironmentLoader = Future<Map<String, String>> Function();

final flutterNetworkProxyManagerProvider = Provider<FlutterNetworkProxyManager>((Ref ref) => FlutterNetworkProxyManager());

/// Android VPNs can replace their loopback listener without restarting MgRead.
/// Keep Runtime configuration dependent on the live route, including removal.
final systemProxyEnvironmentProvider = StreamProvider<Map<String, String>>(
  (ref) => Platform.isAndroid ? watchSystemProxyEnvironment() : const Stream.empty(),
);

/// Samples persisted settings and keeps direct client configuration current.
final configuredFlutterNetworkProxyManagerProvider = Provider<FlutterNetworkProxyManager>((Ref ref) {
  ref.watch(configuredPlayerLocalProxyPolicyProvider);
  final manager = ref.watch(flutterNetworkProxyManagerProvider);
  manager.update(ref.watch(networkProxySettingsProvider));
  return manager;
});

final class FlutterNetworkProxyManager {
  FlutterNetworkProxyManager({
    SystemProxyEnvironmentLoader? systemProxyEnvironmentLoader,
    String? operatingSystem,
    Future<void> Function(Uri?)? ohosProxyConfigurator,
  }) : _systemProxyEnvironmentLoader = systemProxyEnvironmentLoader ?? readSystemProxyEnvironment,
       _operatingSystem = operatingSystem ?? Platform.operatingSystem,
       _ohosProxyConfigurator = ohosProxyConfigurator ?? OhosBrowserSessionHost.configureProxy;

  final SystemProxyEnvironmentLoader _systemProxyEnvironmentLoader;
  final String _operatingSystem;
  final Future<void> Function(Uri?) _ohosProxyConfigurator;
  NetworkProxySettings _settings = NetworkProxySettings.defaults;

  bool get _isOhos => _operatingSystem == 'ohos';

  void update(NetworkProxySettings value) => _settings = value;

  /// Returns the actual user-configured upstream endpoint for [traffic].
  Uri? proxyUriFor(NetworkProxyTraffic traffic) {
    if (_isOhos && (traffic == NetworkProxyTraffic.video || traffic == NetworkProxyTraffic.audio)) {
      return null;
    }
    if (!_settings.isEnabled(traffic)) return null;
    return Uri(scheme: _settings.protocol.name, host: _settings.host, port: _settings.port);
  }

  /// Returns the HTTP-only endpoint understood by MediaKit/mpv.
  Uri? playerProxyUriFor(NetworkProxyTraffic traffic) {
    if (traffic != NetworkProxyTraffic.video && traffic != NetworkProxyTraffic.audio) {
      throw ArgumentError.value(traffic, 'traffic', 'A video or audio route is required.');
    }
    // OHOS AVPlayer has no supported per-session HTTP proxy API.  Returning
    // null here is paired with a disabled media-proxy control in the settings
    // page; the configured source proxy remains independent.
    if (_isOhos) return null;
    final proxy = proxyUriFor(traffic);
    return proxy?.scheme == 'http' ? proxy : null;
  }

  /// Resolves the platform proxy for an ordinary HTTP or HTTPS target.
  Future<Uri?> systemProxyUriFor(Uri target) async {
    final route = _systemProxyRoute(target, await _systemProxyEnvironmentLoader());
    return _proxyUriFromRoute(route);
  }

  /// Returns the Runtime source route together with the platform exclusion list.
  ///
  /// OHOS exposes the system proxy as a URI plus `exclusionList`; keeping both
  /// values until the Runtime boundary is required because an explicit proxy
  /// dispatcher otherwise bypasses non-loopback `NO_PROXY` entries.
  Future<({Uri? proxyUri, String? noProxy})> runtimeSourceProxyConfiguration({Map<String, String>? systemEnvironment}) async {
    final custom = proxyUriFor(NetworkProxyTraffic.sourceHttp);
    if (_isOhos) {
      await _ohosProxyConfigurator(custom);
    }
    if (custom != null) return (proxyUri: custom, noProxy: null);
    if (Platform.isAndroid || _isOhos) {
      final environment = systemEnvironment ?? await _systemProxyEnvironmentLoader();
      final target = Uri.parse('https://system-proxy.invalid');
      final route = _systemProxyRoute(target, environment);
      final endpoint = route.startsWith('PROXY ') ? route.substring('PROXY '.length).trim() : null;
      final uri = endpoint == null ? null : Uri.tryParse(endpoint.contains('://') ? endpoint : 'http://$endpoint');
      return (proxyUri: uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty ? null : uri, noProxy: environment['NO_PROXY']);
    }
    return (proxyUri: null, noProxy: null);
  }

  /// Returns the explicit Runtime source override, or the active mobile
  /// system route. Windows Runtime inherits its full environment map at
  /// process startup so per-scheme proxy and NO_PROXY behavior remain intact.
  Future<Uri?> runtimeSourceProxyUri({Map<String, String>? systemEnvironment}) async {
    return (await runtimeSourceProxyConfiguration(systemEnvironment: systemEnvironment)).proxyUri;
  }

  /// Creates an isolated Dart client using the custom route or system default.
  Future<HttpClient> createHttpClient(NetworkProxyTraffic traffic) async {
    final settings = _settings;
    if (!settings.isEnabled(traffic)) {
      return _createSystemProxyHttpClient(await _systemProxyEnvironmentLoader());
    }
    return switch (settings.protocol) {
      NetworkProxyProtocol.http => _createHttpProxyClient(settings),
      NetworkProxyProtocol.https => _createHttpsProxyClient(settings),
      NetworkProxyProtocol.socks5 => await _createSocks5ProxyClient(settings),
    };
  }
}

StreamSubscription<Map<String, String>>? _systemProxySubscription;

/// Installs a live platform baseline for otherwise-unowned Flutter clients.
/// The process owns the subscription; reinstalling first cancels the old one.
Future<void> installSystemProxyHttpOverrides({
  SystemProxyEnvironmentLoader loader = readSystemProxyEnvironment,
  Stream<Map<String, String>>? changes,
}) async {
  await _systemProxySubscription?.cancel();
  final overrides = _SystemProxyHttpOverrides(await loader());
  HttpOverrides.global = overrides;
  _systemProxySubscription = (changes ?? (Platform.isAndroid ? watchSystemProxyEnvironment() : null))?.listen(
    (environment) => overrides.environment = environment,
    onError: (Object _) {
      // Retain the last confirmed route if platform observation is unavailable.
    },
  );
}

final class _SystemProxyHttpOverrides extends HttpOverrides {
  _SystemProxyHttpOverrides(this.environment);

  Map<String, String> environment;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (target) => _systemProxyRoute(target, environment);
    return client;
  }
}

HttpClient _createSystemProxyHttpClient(Map<String, String> environment) =>
    HttpClient()..findProxy = (target) => _systemProxyRoute(target, environment);

String _systemProxyRoute(Uri target, Map<String, String> environment) =>
    _isLoopbackTarget(target) ? 'DIRECT' : HttpClient.findProxyFromEnvironment(target, environment: environment);

Uri? _proxyUriFromRoute(String route) {
  if (!route.startsWith('PROXY ')) return null;
  final endpoint = route.substring('PROXY '.length).trim();
  final uri = Uri.tryParse(endpoint.contains('://') ? endpoint : 'http://$endpoint');
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  return uri;
}

HttpClient _createHttpProxyClient(NetworkProxySettings settings) => HttpClient()
  ..connectionTimeout = const Duration(seconds: 15)
  ..findProxy = (target) => _isLoopbackTarget(target) ? 'DIRECT' : 'PROXY ${settings.host}:${settings.port}';

HttpClient _createHttpsProxyClient(NetworkProxySettings settings) {
  final client = _createHttpProxyClient(settings);
  client.connectionFactory = (target, proxyHost, proxyPort) {
    if (proxyHost == null) return Socket.startConnect(target.host, target.port);
    final connection = SecureSocket.connect(proxyHost, proxyPort ?? settings.port, timeout: const Duration(seconds: 15));
    return Future<ConnectionTask<Socket>>.value(ConnectionTask.fromSocket<Socket>(connection, () async => (await connection).destroy()));
  };
  return client;
}

Future<HttpClient> _createSocks5ProxyClient(NetworkProxySettings settings) async {
  final proxyAddress = await _resolve(settings.host);
  final proxies = <ProxySettings>[ProxySettings(proxyAddress, settings.port)];
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..findProxy = (_) => 'DIRECT';
  client.connectionFactory = (target, _, _) {
    if (_isLoopbackTarget(target)) return Socket.startConnect(target.host, target.port);
    final connection = SocksTCPClient.connect(proxies, InternetAddress(target.host, type: InternetAddressType.unix), target.port);
    return Future<ConnectionTask<Socket>>.value(ConnectionTask.fromSocket<Socket>(connection, () async => (await connection).destroy()));
  };
  return client;
}

bool _isLoopbackTarget(Uri target) {
  if (target.host.toLowerCase() == 'localhost') return true;
  return InternetAddress.tryParse(target.host)?.isLoopback ?? false;
}

Future<InternetAddress> _resolve(String host) async {
  final literal = InternetAddress.tryParse(host);
  if (literal != null) return literal;
  final addresses = await InternetAddress.lookup(host);
  if (addresses.isEmpty) throw SocketException('Proxy host could not be resolved: $host.');
  return addresses.first;
}
