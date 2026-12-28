import {
  AbilityAware,
  AbilityPluginBinding,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos'
import common from '@ohos.app.ability.common'
import fs from '@ohos.file.fs'
import fileUri from '@ohos.file.fileuri'
import { picker } from '@kit.CoreFileKit'
import nativeRuntime from 'libmgread_ohos_native_runtime.so'

/** Explicit test/rollout bridge; the application keeps Node Runtime as default. */
export default class OhosNativeRuntimePlugin implements FlutterPlugin, MethodCallHandler, AbilityAware {
  private channel?: MethodChannel
  private context?: common.UIAbilityContext
  private nextPick: number = 0

  getUniqueClassName(): string {
    return 'OhosNativeRuntimePlugin'
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'mgread_ohos_native_runtime')
    this.channel.setMethodCallHandler(this)
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.context = binding.getAbility().context as common.UIAbilityContext
  }

  onDetachedFromAbility(): void {
    this.context = undefined
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(null)
    this.channel = undefined
    this.context = undefined
    nativeRuntime.dispose()
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const args = call.args as Map<string, Object> | null
    switch (call.method) {
      case 'version':
        result.success(nativeRuntime.version())
        break
      case 'create':
        result.success(nativeRuntime.create(String(args?.get('configJson') ?? '')))
        break
      case 'start':
        result.success(nativeRuntime.start())
        break
      case 'invoke':
        nativeRuntime.invoke(String(args?.get('requestJson') ?? ''))
          .then((response: string): void => result.success(response))
          .catch((error: Object): void => result.error('native_runtime_invoke_failed', String(error), null))
        break
      case 'lastError':
        result.success(nativeRuntime.lastError())
        break
      case 'cancel':
        result.success(nativeRuntime.cancel(String(args?.get('requestId') ?? '')))
        break
      case 'stop':
        result.success(nativeRuntime.stop())
        break
      case 'restart':
        result.success(nativeRuntime.restart())
        break
      case 'hostStart':
        try {
          result.success(nativeRuntime.hostStart(
            `${this.context?.filesDir ?? ''}/mgread-native-runtime`,
            String(args?.get('token') ?? ''),
            this.context?.applicationInfo.nativeLibraryPath ?? '',
            Boolean(args?.get('testMode') ?? false),
          ))
        } catch (error) {
          result.error('native_runtime_start_failed', String(error), null)
        }
        break
      case 'hostStop':
        result.success(nativeRuntime.hostStop())
        break
      case 'pickPlugin':
        this.pickPlugin(result)
        break
      case 'dispose':
        nativeRuntime.dispose()
        result.success(null)
        break
      default:
        result.notImplemented()
        break
    }
  }

  private async pickPlugin(result: MethodResult): Promise<void> {
    const context = this.context
    if (context === undefined) {
      result.error('picker_unavailable', 'The OHOS file picker context is unavailable.', null)
      return
    }
    try {
      const options = new picker.DocumentSelectOptions()
      options.fileSuffixFilters = ['.so', '.mgplugin']
      options.maxSelectNumber = 1
      const pickerView = new picker.DocumentViewPicker(context as common.UIAbilityContext)
      const selected = await pickerView.select(options)
      if (selected.length === 0) {
        result.success(null)
        return
      }
      const sourceName = new fileUri.FileUri(selected[0]).name
      const lowerName = sourceName.toLowerCase()
      const suffix = lowerName.endsWith('.so') ? '.so' : lowerName.endsWith('.mgplugin') ? '.mgplugin' : ''
      if (suffix.length === 0) {
        result.error('file_name_invalid', '请选择原生 .so 或 .mgplugin 安装包。', null)
        return
      }
      // Preserve the library name for raw-source identification, without
      // allowing an external name to select a sandbox path.
      const stem = sourceName.substring(0, sourceName.length - suffix.length)
        .replace(/[^A-Za-z0-9._-]/g, '_').substring(0, 100)
      const directory = `${context.cacheDir}/mgread-native-pick-${Date.now()}-${this.nextPick++}`
      const target = `${directory}/${stem.length === 0 ? 'source' : stem}${suffix}`
      await fs.mkdir(directory)
      try {
        await this.copyFile(selected[0], target, suffix === '.so' ? 32 * 1024 * 1024 : 256 * 1024 * 1024)
        result.success({ path: target })
      } catch (error) {
        try {
          fs.unlinkSync(target)
        } catch (_) {
          // The destination may not have been created; preserve the copy error.
        }
        try { await fs.rmdir(directory) } catch (_) { /* directory may be absent */ }
        result.error('picker_failed', String(error), null)
      }
    } catch (error) {
      result.error('picker_failed', String(error), null)
    }
  }

  private async copyFile(sourcePath: string, targetPath: string, maxBytes: number): Promise<void> {
    let source: fs.File | undefined
    let target: fs.File | undefined
    try {
      source = await fs.open(sourcePath, fs.OpenMode.READ_ONLY)
      const size = (await fs.stat(source.fd)).size
      if (size <= 0 || size > maxBytes) throw new Error('native_source_size_invalid')
      target = await fs.open(targetPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      await fs.copyFile(source.fd, target.fd)
      if ((await fs.stat(target.fd)).size > maxBytes) throw new Error('native_source_size_invalid')
    } finally {
      if (source !== undefined) await fs.close(source.fd)
      if (target !== undefined) await fs.close(target.fd)
    }
  }
}
