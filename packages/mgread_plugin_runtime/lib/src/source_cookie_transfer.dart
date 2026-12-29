part of mgread_plugin_runtime;

/// Cookie transfer is a host action for the approved site, outside the source wire.
extension SourceCookieTransfer on PluginRuntime {
  static final _pending = <String>{};
  static bool allowsSite(InstalledPlugin source, Uri site) =>
      source.engine == PluginEngine.node &&
      source.enabled &&
      source.activeVersion != null &&
      !source.id.startsWith('mgaccount_') &&
      site.scheme == 'https' &&
      site.path == '/' &&
      !site.hasPort &&
      !site.hasQuery &&
      !site.hasFragment &&
      site.userInfo.isEmpty &&
      source.sourceUrl == site.toString();
  static const lifetime = WebViewCookieTransfer.lifetime;

  Future<void> _withCookies(
    String id,
    Uri site,
    Future<void> Function(WebViewCookieTransfer) action,
  ) async {
    if (!_pending.add(id)) throw CookieTransferFailure.busy;
    try {
      final plugins = await invoke(const InstalledPluginsInvocation());
      final source = plugins.where((p) => p.id == id).firstOrNull;
      if (Platform.operatingSystem != 'ohos' ||
          id != 'org.mgread.hgeme' ||
          site.toString() != 'https://www.hgeme.com/' ||
          source == null ||
          source.engine != PluginEngine.node ||
          !source.enabled ||
          source.activeVersion == null ||
          source.account != null ||
          source.sourceUrl != site.toString()) {
        throw CookieTransferFailure.unsupported;
      }
      const channel = MethodChannel(
        'mgread_plugin_runtime/ohos_browser_session',
      );
      final scope = <String, Object?>{'pluginId': id, 'url': site.toString()};
      await action(
        WebViewCookieTransfer(
          site,
          () async {
            final items = await channel.invokeListMethod<Object?>(
              'siteCookieInfo',
              scope,
            );
            if (items == null) throw CookieTransferFailure.unsupported;
            return [
              for (final item in items)
                if (item is Map) Map<String, Object?>.from(item),
            ];
          },
          (updates) async {
            final ok = await channel.invokeMethod<bool>('setSiteCookies', {
              ...scope,
              'updates': updates,
            });
            if (ok != true) throw CookieTransferFailure.unavailable;
          },
        ),
      );
    } on PlatformException catch (error) {
      throw error.code == 'busy'
          ? CookieTransferFailure.busy
          : CookieTransferFailure.unavailable;
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> copySiteCookies({
    required String pluginId,
    required Uri site,
    required bool Function() stillActive,
  }) => _withCookies(pluginId, site, (cookies) async {
    final header = await cookies.exportHeader();
    if (!stillActive()) throw CookieTransferFailure.busy;
    await Clipboard.setData(ClipboardData(text: header));
  });

  Future<void> importSiteCookies({
    required String pluginId,
    required Uri site,
    required String header,
    required Future<bool> Function() verify,
  }) => _withCookies(
    pluginId,
    site,
    (cookies) => cookies.importHeader(header, verify),
  );
}
