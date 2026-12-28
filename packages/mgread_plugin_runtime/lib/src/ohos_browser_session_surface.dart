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
  final Set<String> _hybridSessions = <String>{};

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
      setState(() {
        _sessions.remove(pluginId);
        _hybridSessions.remove(pluginId);
      });
      return;
    }
    if (action == 'upsert' || action == 'visibility') {
      final visible = value['visible'];
      if (visible is! bool || !mounted) return;
      setState(() {
        if (action == 'upsert' && visible) _hybridSessions.add(pluginId);
        _sessions[pluginId] = visible;
      });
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
            hybrid: false,
            creationParams: const <String, Object?>{},
          ),
        for (final entry in _sessions.entries)
          _buildSessionView(
            pluginId: entry.key,
            visible: entry.value,
            hybrid: _hybridSessions.contains(entry.key),
            creationParams: <String, Object?>{'pluginId': entry.key},
          ),
      ],
    );
  }

  Widget _buildSessionView({
    required String pluginId,
    required bool visible,
    required bool hybrid,
    required Map<String, Object?> creationParams,
  }) {
    final Widget view = IgnorePointer(
      ignoring: !visible,
      child: hybrid
          ? _ArkWebPlatformView(
              key: ValueKey<String>(pluginId),
              creationParams: creationParams,
            )
          : OhosView(
              key: ValueKey<String>(pluginId),
              viewType: 'mgread_ohos_arkweb',
              creationParams: creationParams,
              creationParamsCodec: const StandardMessageCodec(),
              hitTestBehavior: PlatformViewHitTestBehavior.opaque,
            ),
    );
    // Keep the same widget hierarchy when visibility changes so the native
    // controller survives hiding and showing the session.
    return Positioned(
      left: visible ? 0 : -2,
      top: visible ? 0 : -2,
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
                // This surface is above the app's Navigator. A Tooltip here
                // requires an Overlay ancestor that does not exist at this level.
                child: Semantics(
                  label: '关闭网页',
                  child: IconButton.filledTonal(
                    icon: const Icon(Icons.close),
                    onPressed: () => unawaited(_dismiss(pluginId)),
                  ),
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

/// ArkWeb contains a native surface that can be absent from the texture
/// composition used by OhosView. Keep it in the native view hierarchy.
final class _ArkWebPlatformView extends StatefulWidget {
  const _ArkWebPlatformView({super.key, required this.creationParams});

  final Map<String, Object?> creationParams;

  @override
  State<_ArkWebPlatformView> createState() => _ArkWebPlatformViewState();
}

final class _ArkWebPlatformViewState extends State<_ArkWebPlatformView> {
  ExpensiveOhosViewController? _controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller != null) return;
    final controller = PlatformViewsService.initExpensiveOhosView(
      id: platformViewsRegistry.getNextPlatformViewId(),
      viewType: 'mgread_ohos_arkweb',
      layoutDirection: Directionality.of(context),
      creationParams: widget.creationParams,
      creationParamsCodec: const StandardMessageCodec(),
    );
    _controller = controller;
    unawaited(
      controller.create().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null || !controller.isCreated)
      return const SizedBox.expand();
    return OhosViewSurface(
      controller: controller,
      hitTestBehavior: PlatformViewHitTestBehavior.opaque,
      gestureRecognizers: const {},
    );
  }

  @override
  void dispose() {
    final controller = _controller;
    if (controller != null) unawaited(controller.dispose());
    super.dispose();
  }
}
