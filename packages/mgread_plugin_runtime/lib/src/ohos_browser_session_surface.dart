import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Keeps native ArkWeb pages alive for Runtime browser.session.v1 requests.
///
/// The surface is intentionally mounted at the application shell. Hidden
/// sessions remain mounted so their Cookie/Profile state survives between
/// Runtime calls; the native host controls visibility through its event
/// channel. On non-OHOS platforms this is an empty widget.
final class OhosBrowserSessionSurface extends StatefulWidget {
  const OhosBrowserSessionSurface({super.key, this.prewarm = false});

  /// Creates one hidden native ArkWeb view before the first session event.
  /// This is useful for integration harnesses whose first frame is otherwise
  /// occupied waiting for the Runtime request to return.
  final bool prewarm;

  @override
  State<OhosBrowserSessionSurface> createState() =>
      _OhosBrowserSessionSurfaceState();
}

final class _OhosBrowserSessionSurfaceState
    extends State<OhosBrowserSessionSurface> {
  StreamSubscription<Object?>? _events;
  final Map<String, bool> _sessions = <String, bool>{};

  @override
  void initState() {
    super.initState();
    if (Platform.operatingSystem == 'ohos') {
      _events = const EventChannel(
        'mgread_plugin_runtime/ohos_browser_session/events',
      ).receiveBroadcastStream().listen(_onEvent);
    }
  }

  void _onEvent(Object? value) {
    if (value is! Map) return;
    final pluginId = value['pluginId'];
    final action = value['action'];
    if (pluginId is! String || pluginId.isEmpty || action is! String) return;
    if (action == 'remove') {
      if (!mounted) return;
      setState(() => _sessions.remove(pluginId));
      return;
    }
    if (action == 'upsert' || action == 'visibility') {
      final visible = value['visible'];
      if (visible is! bool || !mounted) return;
      setState(() => _sessions[pluginId] = visible);
    }
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (Platform.operatingSystem != 'ohos' ||
        (_sessions.isEmpty && !widget.prewarm)) {
      return const SizedBox.shrink();
    }
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        if (widget.prewarm)
          _buildSessionView(
            pluginId: 'mgread_ohos_arkweb_prewarm',
            visible: false,
            creationParams: const <String, Object?>{},
          ),
        for (final entry in _sessions.entries)
          _buildSessionView(
            pluginId: entry.key,
            visible: entry.value,
            creationParams: <String, Object?>{'pluginId': entry.key},
          ),
      ],
    );
  }

  Widget _buildSessionView({
    required String pluginId,
    required bool visible,
    required Map<String, Object?> creationParams,
  }) {
    final Widget view = Opacity(
      // OHOS may skip creating a platform view whose opacity is exactly zero.
      // Keep hidden ArkWeb sessions mounted with a negligible alpha so their
      // Cookie/Profile state and native controller survive between requests.
      opacity: visible ? 1 : 0.001,
      child: IgnorePointer(
        ignoring: !visible,
        child: OhosView(
          key: ValueKey<String>(pluginId),
          viewType: 'mgread_ohos_arkweb',
          creationParams: creationParams,
          creationParamsCodec: const StandardMessageCodec(),
          hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        ),
      ),
    );
    // Keep the same widget hierarchy when visibility changes so the native
    // controller survives hiding and showing the session.
    return Positioned(
      left: 0,
      top: 0,
      right: visible ? 0 : null,
      bottom: visible ? 0 : null,
      width: visible ? null : 1,
      height: visible ? null : 1,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          view,
          if (visible)
            Positioned(
              top: 0,
              right: 0,
              child: SafeArea(
                child: IconButton.filledTonal(
                  tooltip: '关闭网页',
                  icon: const Icon(Icons.close),
                  onPressed: () => unawaited(_dismiss(pluginId)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _dismiss(String pluginId) async {
    try {
      await const MethodChannel(
        'mgread_plugin_runtime/ohos_browser_session',
      ).invokeMethod<void>('dismiss', <String, Object?>{'pluginId': pluginId});
    } on MissingPluginException {
      // The native host may already have been disposed.
    } on PlatformException {
      // Visibility remains owned by the native host.
    }
  }
}
