import {
  Any,
  AbilityAware,
  AbilityPluginBinding,
  FlutterAssets,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  EventChannel,
} from '@ohos/flutter_ohos'
import fs from '@ohos.file.fs'
import fileUri from '@ohos.file.fileuri'
import common from '@ohos.app.ability.common'
import { picker } from '@kit.CoreFileKit'
import mgreadNodeHost from 'libmgread_node_host.so'
import OhosRuntimeProgressStreamHandler from './OhosRuntimeProgressStreamHandler'
import OhosArkWebHost from './OhosArkWebHost'

const RUNTIME_ASSET_PATH = 'packages/mgread_plugin_runtime/assets/runtime/ohos'
const RUNTIME_DIRECTORY = 'mgread-runtime/ohos'

/**
 * OHOS Runtime bridge.
 *
 * The bridge keeps all Node VM/process ownership inside the native host.
 */
export default class OhosRuntimePlugin implements FlutterPlugin, MethodCallHandler, AbilityAware {
  private channel?: MethodChannel
  private progressChannel?: EventChannel
  private browserChannel?: MethodChannel
  private browserEventChannel?: EventChannel
  private browserHost?: OhosArkWebHost
  private progressHandler = new OhosRuntimeProgressStreamHandler()
  private context?: common.UIAbilityContext
  private assets?: FlutterAssets
  private runtimeReady = false
  private runtimeInitialization?: Promise<void>
  private nextPluginPick: number = 0

  getUniqueClassName(): string {
    return 'OhosRuntimePlugin'
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.assets = binding.getFlutterAssets()
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'mgread_plugin_runtime/ohos')
    this.channel.setMethodCallHandler(this)
    this.progressChannel = new EventChannel(binding.getBinaryMessenger(), 'mgread_plugin_runtime/ohos/progress')
    this.progressChannel.setStreamHandler(this.progressHandler)
    this.browserHost = new OhosArkWebHost()
    this.browserHost.register(binding.getPlatformViewRegistry())
    this.browserChannel = new MethodChannel(binding.getBinaryMessenger(), 'mgread_plugin_runtime/ohos_browser_session')
    this.browserChannel.setMethodCallHandler(this.browserHost)
    this.browserEventChannel = new EventChannel(binding.getBinaryMessenger(), 'mgread_plugin_runtime/ohos_browser_session/events')
    this.browserEventChannel.setStreamHandler(this.browserHost.getStreamHandler())
    mgreadNodeHost.setBrowserSessionCallback((requestId: string, payload: string): void => {
      this.forwardBrowserRequest(requestId, payload)
    })
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.context = binding.getAbility().context as common.UIAbilityContext
    this.browserHost?.setStorageDirectory(this.context.filesDir)
  }

  onDetachedFromAbility(): void {
    this.context = undefined
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(null)
    this.channel = undefined
    this.progressChannel?.setStreamHandler(null)
    this.progressChannel = undefined
    this.browserChannel?.setMethodCallHandler(null)
    this.browserChannel = undefined
    this.browserEventChannel?.setStreamHandler(null)
    this.browserEventChannel = undefined
    this.browserHost?.dispose()
    this.browserHost = undefined
    mgreadNodeHost.clearBrowserSessionCallback()
    if (this.runtimeReady) mgreadNodeHost.dispose()
    this.context = undefined
    this.assets = undefined
    this.runtimeReady = false
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'cancelInvocation':
        this.cancel(call.args as Map<string, Object> | null)
        result.success(null)
        break
      case 'dispose':
        if (this.runtimeReady) mgreadNodeHost.dispose()
        this.runtimeReady = false
        result.success(null)
        break
      case 'invoke':
        this.invoke(call.args as Map<string, Object> | null, result)
        break
      case 'runtimePaths':
        if (this.context === undefined) {
          result.error('runtime_start_failed', 'The OHOS Runtime context is unavailable.', null)
          break
        }
        // Resolving the inbox must not start Node. A local import can stage its
        // artifact first, so the first runtime startup installs it directly.
        result.success(JSON.stringify({
          dataRoot: `${this.context.filesDir}/mgread-runtime/data`,
          inboxRoot: `${this.context.filesDir}/mgread-runtime/import-inbox`,
        }))
        break
      case 'nativeNodeHostAvailable':
        result.success(mgreadNodeHost.nativeNodeHostAvailable())
        break
      case 'materializeTransfer':
        this.ensureRuntime()
          .then(() => {
          const args = call.args as Map<string, Object> | null
          result.success(mgreadNodeHost.materializeTransfer(
            String(args?.get('token') ?? ''),
            String(args?.get('destination') ?? ''),
          ))
          })
          .catch((error: Object) => result.error('runtime_transfer_failed', this.errorMessage(error), null))
        break
      case 'restart':
        try {
          if (!this.runtimeReady) {
            this.ensureRuntime()
              .then((): void => result.success('{}'))
              .catch((error: Object): void => result.error('runtime_restart_failed', this.errorMessage(error), null))
            break
          }
          mgreadNodeHost.restartAsync()
            .then((encoded: string): void => result.success(encoded))
            .catch((error: Object): void => result.error('runtime_restart_failed', this.errorMessage(error), null))
        } catch (error) {
          result.error('runtime_restart_failed', this.errorMessage(error), null)
        }
        break
      case 'pickLocalPlugin':
        this.pickLocalPlugin(result)
        break
      default:
        result.notImplemented()
        break
    }
  }

  private cancel(args: Map<string, Object> | null): void {
    mgreadNodeHost.cancelInvocation(String(args?.get('requestId') ?? ''))
  }

  private forwardBrowserRequest(requestId: string, payload: string): void {
    const host = this.browserHost
    if (host === undefined) {
      mgreadNodeHost.resolveBrowserSession(requestId, JSON.stringify({__mgreadBrowserSessionError: 'unsupported'}))
      return
    }
    host.requestJson(payload, requestId)
      .then((response: Any): void => {
        mgreadNodeHost.resolveBrowserSession(requestId, JSON.stringify(this.toJsonValue(response)))
      })
      .catch((error: Object): void => {
        mgreadNodeHost.resolveBrowserSession(requestId, JSON.stringify({
          __mgreadBrowserSessionError: this.browserErrorCode(error),
        }))
      })
  }

  private browserErrorCode(error: Object): string {
    const values = error as Record<string, Any>
    const code = String(values['code'] ?? values['message'] ?? '')
    switch (code) {
      case 'cancelled':
      case 'interaction_required':
      case 'overloaded':
      case 'plugin_execution_failed':
      case 'timeout':
      case 'unsupported':
        return code
      default:
        return 'plugin_execution_failed'
    }
  }

  private invoke(args: Map<string, Object> | null, result: MethodResult): void {
    const invokeNative = (): void => {
      try {
        const method = String(args?.get('method') ?? '')
        const pending: Promise<string> = mgreadNodeHost.invokeAsync(
          String(args?.get('requestId') ?? ''),
          method,
          this.encodeParams(args?.get('params')),
          Number(args?.get('deadlineUnixMs') ?? 0),
        )
        pending
          .then((encoded: string): void => result.success(encoded))
          .catch((error: Object): void => result.error('runtime_invocation_failed', this.errorMessage(error), null))
      } catch (error) {
        result.error('runtime_invocation_failed', this.errorMessage(error), null)
      }
    }
    if (this.runtimeReady) {
      invokeNative()
      return
    }
    this.ensureRuntime()
      .then(invokeNative)
      .catch((error: Object) => result.error('runtime_invocation_failed', this.errorMessage(error), null))
  }

  private async pickLocalPlugin(result: MethodResult): Promise<void> {
    const context = this.context
    if (context === undefined) {
      result.error('picker_unavailable', 'The OHOS file picker context is unavailable.', null)
      return
    }
    try {
      const options = new picker.DocumentSelectOptions()
      // HarmonyOS 7 on API 26 treats a multi-dot suffix such as
      // ".mgplugin.js" as a plain ".js" filter. Request both accepted final
      // suffixes explicitly, then enforce the complete artifact name below.
      options.fileSuffixFilters = ['.js', '.mgplugin']
      options.maxSelectNumber = 1
      const pickerView = new picker.DocumentViewPicker(context as common.UIAbilityContext)
      let selected: Array<string>
      try {
        selected = await pickerView.select(options)
      } catch (error) {
        result.error('picker_failed', this.errorMessage(error), null)
        return
      }
      if (selected.length === 0) {
        result.success('')
        return
      }
      const selectedUri = selected[0]
      const lowerName = new fileUri.FileUri(selectedUri).name.toLowerCase()
      let suffix: string
      if (lowerName.endsWith('.mgplugin.js')) {
        suffix = '.mgplugin.js'
      } else if (lowerName.endsWith('.mgplugin')) {
        suffix = '.mgplugin'
      } else {
        result.error('file_name_invalid', 'The selected file is not a MgRead plugin artifact.', null)
        return
      }
      const target = `${context.cacheDir}/mgread-plugin-import-${Date.now()}-${this.nextPluginPick++}${suffix}`
      try {
        await this.copyFile(selectedUri, target)
      } catch (error) {
        try { await fs.unlink(target) } catch (_) { /* no partial copy */ }
        result.error('file_read_failed', this.errorMessage(error), null)
        return
      }
      result.success(target)
    } catch (error) {
      result.error('picker_failed', this.errorMessage(error), null)
    }
  }

  private ensureRuntime(): Promise<void> {
    if (this.runtimeReady) return Promise.resolve()
    const pending = this.runtimeInitialization
    if (pending !== undefined) return pending
    const initialization = Promise.resolve().then(() => this.startRuntime())
    this.runtimeInitialization = initialization
    initialization.then(
      () => {
        if (this.runtimeInitialization === initialization) this.runtimeInitialization = undefined
      },
      () => {
        if (this.runtimeInitialization === initialization) this.runtimeInitialization = undefined
      },
    )
    return initialization
  }

  private async startRuntime(): Promise<void> {
    if (this.runtimeReady) return
    const context = this.context
    const assets = this.assets
    if (context === undefined || assets === undefined) throw new Error('The OHOS Runtime context is not ready.')
    const runtimeRoot = `${context.filesDir}/${RUNTIME_DIRECTORY}`
    await this.prepareRuntimeAssets(assets.getAssetFilePathBySubpath(RUNTIME_ASSET_PATH), runtimeRoot)
    if (mgreadNodeHost.runtimeVersion() !== '26.10.0') {
      throw new Error('The OHOS Node host version is not supported.')
    }
    const dataRoot = `${context.filesDir}/mgread-runtime/data`
    const inboxRoot = `${context.filesDir}/mgread-runtime/import-inbox`
    this.makeDirectory(dataRoot)
    this.makeDirectory(inboxRoot)
    // Promote deferred updates only on a cold VM start. Core restarts leave
    // them queued until the next launch.
    const entries: Array<string> = fs.listFileSync(inboxRoot)
    for (const name of entries) {
      if (!/^update-[a-f0-9]{32}$/.test(name)) continue
      const batchName = `batch-${name.substring(7)}`
      if (entries.includes(batchName)) continue
      const path = `${inboxRoot}/${name}`
      try {
        if (fs.statSync(path).isDirectory()) fs.renameSync(path, `${inboxRoot}/${batchName}`)
      } catch (_) {
        // A single damaged update must not prevent installed sources loading.
        // Keep it for the next launch, without publishing a partial batch.
        console.warn('MgRead: deferred source update could not be promoted')
      }
    }
    mgreadNodeHost.setProgressCallback((payload: string): void => {
      try { this.progressHandler.emit(JSON.parse(payload) as Any) } catch (_) { /* diagnostic only */ }
    })
    await mgreadNodeHost.initializeAsync(runtimeRoot, dataRoot, inboxRoot)
    this.runtimeReady = true
  }

  private async prepareRuntimeAssets(sourceRoot: string, destinationRoot: string): Promise<void> {
    const resources = this.context?.resourceManager
    if (resources === undefined) throw new Error('runtime_assets_unavailable')
    const marker = await resources.getRawFileContent(`${sourceRoot}/runtime-version.txt`)
    const version = String.fromCharCode(...marker)
    const markerPath = `${destinationRoot}/runtime-version.txt`
    try {
      if (await fs.readText(markerPath) === version &&
          (await fs.stat(`${destinationRoot}/dist/desktop-runtime.js`)).isFile()) {
        this.progressHandler.emit({ stage: 'assets_reused', completedBytes: 0, totalBytes: 0 } as Any)
        return
      }
    } catch (_) {
      // Missing or incomplete runtime assets require a fresh copy.
    }
    this.makeDirectory(destinationRoot)
    this.progressHandler.emit({ stage: 'assets_copying', completedBytes: 0, totalBytes: 0 } as Any)
    try { await fs.unlink(markerPath) } catch (_) { /* no previous marker */ }
    await this.copyRuntimeAssets(sourceRoot, destinationRoot)
    // Publish the fingerprint only after every asset has been copied.
    const file = await fs.open(markerPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    try { await fs.write(file.fd, version) } finally { await fs.close(file.fd) }
    this.progressHandler.emit({ stage: 'assets_copied', completedBytes: 0, totalBytes: 0 } as Any)
  }

  private async copyRuntimeAssets(sourceRoot: string, destinationRoot: string): Promise<void> {
    this.makeDirectory(destinationRoot)
    const resources = this.context?.resourceManager
    if (resources === undefined) throw new Error('runtime_assets_unavailable')
    const entries = await resources.getRawFileList(sourceRoot)
    for (const entry of entries) {
      if (entry === 'runtime-version.txt') continue
      const source = `${sourceRoot}/${entry}`
      const destination = `${destinationRoot}/${entry}`
      let content: Uint8Array
      try {
        content = await resources.getRawFileContent(source)
      } catch (_) {
        await this.copyRuntimeAssets(source, destination)
        continue
      }
      this.makeDirectory(destination.substring(0, destination.lastIndexOf('/')))
      const file = await fs.open(destination, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try { await fs.write(file.fd, content.buffer) } finally { await fs.close(file.fd) }
    }
  }

  private makeDirectory(path: string): void {
    if (path.length === 0) return
    try { fs.mkdirSync(path, true) } catch (_) { /* already exists */ }
  }

  private encodeParams(value: Any | undefined): string {
    return JSON.stringify(this.toJsonValue(value ?? {}))
  }

  /**
   * StandardMethodCodec preserves nested Dart maps as ArkTS Map instances.
   * JSON.stringify serializes those maps as `{}`, so normalize the complete
   * request tree before handing it to the embedded Node Runtime.
   */
  private toJsonValue(value: Any): Any {
    if (value instanceof Map) {
      const object: Record<string, Any> = {}
      value.forEach((entry: Any, key: string): void => {
        object[key] = this.toJsonValue(entry)
      })
      return object
    }
    if (Array.isArray(value)) {
      return value.map((entry: Any): Any => this.toJsonValue(entry))
    }
    return value
  }

  private async copyFile(sourcePath: string, targetPath: string): Promise<void> {
    let source: fs.File | undefined
    let target: fs.File | undefined
    try {
      source = await fs.open(sourcePath, fs.OpenMode.READ_ONLY)
      const size = (await fs.stat(source.fd)).size
      if (size <= 0 || size > 256 * 1024 * 1024) throw new Error('plugin_size_invalid')
      target = await fs.open(targetPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      await fs.copyFile(source.fd, target.fd)
      if ((await fs.stat(target.fd)).size > 256 * 1024 * 1024) throw new Error('plugin_size_invalid')
    } finally {
      if (source !== undefined) await fs.close(source.fd)
      if (target !== undefined) await fs.close(target.fd)
    }
  }

  private errorMessage(error: Object): string {
    return String((error as Record<string, Any>)['message'] ?? error)
  }
}
