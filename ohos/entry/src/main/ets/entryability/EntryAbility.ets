
import window from '@ohos.window';
import { FlutterAbility, FlutterEngine, MethodChannel } from '@ohos/flutter_ohos';
import Want from '@ohos.app.ability.Want';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import common from '@ohos.app.ability.common';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { OhosLocalDocumentIngress } from './OhosLocalDocumentIngress';
import { OhosTorrentLibraryPath } from './OhosTorrentLibraryPath';

export default class EntryAbility extends FlutterAbility {
  private readonly documentIngress = new OhosLocalDocumentIngress();

  override onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    super.onCreate(want, launchParam);
    this.documentIngress.accept(want, this.context as common.UIAbilityContext);
  }

  override onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    super.onNewWant(want, launchParam);
    this.documentIngress.accept(want, this.context as common.UIAbilityContext);
  }

  /**
   * The FlutterAbility base class applies its default full-screen layout after
   * loading the Flutter page. That changes the XComponent window after the
   * raster surface has been created; on API 26 the old EGL surface then keeps
   * returning false from eglSwapBuffers, so every SurfaceFrame submission
   * fails. Apply the layout before Flutter creates the XComponent and disable
   * the base class's late second transition.
   */
  override isDefaultFullScreen(): boolean {
    return false;
  }

  override onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.getMainWindowSync().setWindowLayoutFullScreen(true);
    super.onWindowStageCreate(windowStage);
  }

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    GeneratedPluginRegistrant.registerWith(flutterEngine)
    this.documentIngress.attach(new MethodChannel(
      flutterEngine.getDartExecutor().getBinaryMessenger(), 'mg_read/local_import'));
    const torrentChannel = new MethodChannel(
      flutterEngine.getDartExecutor().getBinaryMessenger(), 'mg_read/torrent_library');
    torrentChannel.setMethodCallHandler(new OhosTorrentLibraryPath(this.context.applicationInfo.nativeLibraryPath, this.context.cacheDir));
  }
}
