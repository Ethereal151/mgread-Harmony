// Validates browser request payloads before the host allocates a session.
part of 'windows_browser_session_host.dart';

final class _WindowsBrowserRequest {
  const _WindowsBrowserRequest({
    required this.action,
    required this.body,
    required this.headers,
    required this.interaction,
    required this.maxResponseBytes,
    required this.method,
    required this.pluginId,
    required this.presentation,
    required this.sessionKey,
    required this.timeoutMs,
    required this.transport,
    required this.url,
    required this.origin,
    required this.operation,
    required this.selector,
    required this.text,
  });

  final String action;
  final String? body;
  final Map<String, String> headers;
  final String interaction;
  final int maxResponseBytes;
  final String method;
  final String pluginId;
  final String presentation;
  final String sessionKey;
  final int timeoutMs;
  final String transport;
  final String url;
  final String origin;
  final String operation;
  final String selector;
  final String? text;

  factory _WindowsBrowserRequest.pagePlaceholder(_WindowsPageRequest request) =>
      _WindowsBrowserRequest(
        action: '',
        body: null,
        headers: const <String, String>{},
        interaction: 'silent',
        maxResponseBytes: _maximumResponseBytes,
        method: 'GET',
        pluginId: request.pluginId,
        presentation: 'hidden',
        sessionKey: '',
        timeoutMs: request.timeoutMs,
        transport: 'webview',
        url: request.url ?? 'https://invalid.example/',
        origin: 'https://invalid.example',
        operation: request.operation,
        selector: '',
        text: request.text,
      );

  static _WindowsBrowserRequest parse(Map<String, Object?> value) {
    if (utf8.encode(jsonEncode(value)).length > _maximumRequestBytes ||
        value['version'] != 1)
      _invalid();
    final pluginId = _required(value, 'pluginId', 160);
    final sessionKey = _required(value, 'sessionKey', 64);
    if (!RegExp(r'^[a-z0-9]+(?:[._-][a-z0-9]+)+$').hasMatch(pluginId) ||
        !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(sessionKey))
      _invalid();
    final url = _required(
      value,
      'url',
      RuntimeContentLimits.upstreamUrlCharacters,
    );
    final origin = _origin(url);
    final operation = value['operation'] is String
        ? value['operation']! as String
        : 'request';
    if (operation == 'interaction') {
      final action = _required(value, 'action', 16);
      final presentation = _required(value, 'presentation', 7);
      final timeoutMs = value['timeoutMs'];
      final selector = _required(value, 'selector', 512);
      final text = value['text'];
      if (!const <String>{
            'coordinates',
            'native-input',
            'control-click',
          }.contains(action) ||
          !const <String>{'hidden', 'visible'}.contains(presentation) ||
          timeoutMs is! int ||
          timeoutMs < 1 ||
          timeoutMs > _maximumTimeoutMs ||
          (action == 'native-input' &&
              (text is! String || text.length > 16 * 1024)) ||
          (action != 'native-input' && text != null))
        _invalid();
      return _WindowsBrowserRequest(
        action: action,
        body: null,
        headers: <String, String>{},
        interaction: 'allow',
        maxResponseBytes: 1,
        method: 'GET',
        operation: operation,
        pluginId: pluginId,
        presentation: presentation,
        selector: selector,
        sessionKey: sessionKey,
        text: text as String?,
        timeoutMs: timeoutMs,
        transport: 'webview',
        url: url,
        origin: origin,
      );
    }
    if (operation != 'request') _invalid();
    final method = _required(value, 'method', 4);
    final interaction = _required(value, 'interaction', 8);
    final presentation = _required(value, 'presentation', 7);
    final transport = _required(value, 'transport', 7);
    final timeoutMs = value['timeoutMs'];
    final maxResponseBytes = value['maxResponseBytes'];
    final body = value['body'];
    if (!const <String>{'GET', 'POST'}.contains(method) ||
        !const <String>{'allow', 'silent'}.contains(interaction) ||
        !const <String>{'hidden', 'visible'}.contains(presentation) ||
        !const <String>{'html', 'http', 'webview'}.contains(transport) ||
        timeoutMs is! int ||
        timeoutMs < 1 ||
        timeoutMs > _maximumTimeoutMs ||
        maxResponseBytes is! int ||
        maxResponseBytes < 1 ||
        maxResponseBytes > _maximumResponseBytes ||
        (body != null && body is! String) ||
        (method == 'GET' && body != null))
      _invalid();
    final headers = _headers(value['headers'], origin);
    return _WindowsBrowserRequest(
      action: '',
      body: body as String?,
      headers: headers,
      interaction: interaction,
      maxResponseBytes: maxResponseBytes,
      method: method,
      pluginId: pluginId,
      presentation: presentation,
      sessionKey: sessionKey,
      timeoutMs: timeoutMs,
      transport: transport,
      url: url,
      origin: origin,
      operation: operation,
      selector: '',
      text: null,
    );
  }

  static Map<String, String> _headers(Object? raw, String origin) {
    if (raw is! Map<Object?, Object?> || raw.length > 16) _invalid();
    final result = <String, String>{};
    for (final entry in raw.entries) {
      final name = entry.key is String
          ? (entry.key! as String).toLowerCase()
          : '';
      final value = entry.value;
      if (!const <String>{
            'accept',
            'accept-language',
            'content-type',
            'origin',
            'referer',
          }.contains(name) ||
          value is! String ||
          value.length > 1024)
        _invalid();
      if ((name == 'origin' || name == 'referer') &&
          _origin(Uri.parse(origin).resolve(value).toString()) != origin)
        _invalid();
      result[name] = value;
    }
    return result;
  }
}
