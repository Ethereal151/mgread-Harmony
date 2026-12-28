import {
  Any,
  AbilityAware,
  AbilityPluginBinding,
  EventChannel,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos'
import common from '@ohos.app.ability.common'
import bundleManager from '@ohos.bundle.bundleManager'
import filePicker from '@ohos.file.picker'
import fileUri from '@ohos.file.fileuri'
import fs from '@ohos.file.fs'
import statfs from '@ohos.file.statvfs'
import connection from '@ohos.net.connection'
import deviceInfo from '@ohos.deviceInfo'
import wantConstant from '@ohos.ability.wantConstant'
import OhosNetworkEventStreamHandler from './OhosNetworkEventStreamHandler'

interface OhosCapabilityProbePayload {
  available: boolean
  reason: string
  apiVersion: string
  architecture: string
}

interface OhosCapabilitySnapshotPayload {
  supportsOhosRuntime: OhosCapabilityProbePayload
  supportsOhosWebView: OhosCapabilityProbePayload
  supportsOhosBackgroundAudio: OhosCapabilityProbePayload
  supportsOhosAppUpdate: OhosCapabilityProbePayload
  supportsOhosNetworkEvents: OhosCapabilityProbePayload
}

/** Owns file picker, package metadata, sharing, and external URI intents on OHOS. */
export default class MgReadOhosSystemPlugin implements FlutterPlugin, MethodCallHandler, AbilityAware {
  private channel?: MethodChannel
  private eventChannel?: EventChannel
  private context?: common.UIAbilityContext
  private readonly networkEvents = new OhosNetworkEventStreamHandler()
  private networkConnection?: connection.NetConnection

  getUniqueClassName(): string {
    return 'MgReadOhosSystemPlugin'
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'mgread/ohos_system')
    this.channel.setMethodCallHandler(this)
    this.eventChannel = new EventChannel(binding.getBinaryMessenger(), 'mgread/network_environment/events')
    this.eventChannel.setStreamHandler(this.networkEvents)
    this.attachNetworkEvents()
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.context = binding.getAbility().context as common.UIAbilityContext
  }

  onDetachedFromAbility(): void {
    this.context = undefined
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(null)
    this.eventChannel?.setStreamHandler(null)
    this.channel = undefined
    this.eventChannel = undefined
    this.context = undefined
    const network = this.networkConnection
    this.networkConnection = undefined
    if (network !== undefined) {
      network.unregister((_error: Object | undefined): void => {})
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'pickLocalFile':
        this.pickLocalFile(call.args as Map<string, Object> | null, result)
        return
      case 'pickImportFile':
        this.pickImportFile(result)
        break
      case 'pickDataSourceCollection':
        this.pickDataSourceCollection(result)
        break
      case 'exportFile':
        this.exportFile(call.args as Map<string, Object> | null, result)
        break
      case 'shareFile':
        this.shareFile(call.args as Map<string, Object> | null, result)
        break
      case 'openUri':
        this.openUri(call.args as Map<string, Object> | null, result)
        break
      case 'getPackageInfo':
        this.getPackageInfo(result)
        break
      case 'getDeviceInfo':
        this.getDeviceInfo(result)
        break
      case 'getFilesDirectory':
        this.getFilesDirectory(result)
        break
      case 'getFreeSpace':
        this.getFreeSpace(call.args as Map<string, Object> | null, result)
        break
      case 'isLocalNetworkAvailable':
        this.isLocalNetworkAvailable(result)
        break
      case 'getLocalNetworkAddresses':
        this.getLocalNetworkAddresses(result)
        break
      case 'getCapabilities':
        this.getCapabilities(result)
        break
      case 'getSystemProxyEnvironment':
        this.getSystemProxyEnvironment(result)
        break
      default:
        result.notImplemented()
        break
    }
  }

  private getFilesDirectory(result: MethodResult): void {
    const filesDir = this.context?.filesDir
    if (filesDir === undefined || filesDir.length === 0) {
      result.error('system_unavailable', 'The OHOS UIAbility context is not ready.', null)
      return
    }
    result.success(filesDir)
  }

  private async getFreeSpace(args: Map<string, Object> | null, result: MethodResult): Promise<void> {
    const path = args?.get('path')
    const context = this.context
    if (context === undefined || typeof path !== 'string' ||
      path.split('/').includes('..') ||
      !(path === context.filesDir || path.startsWith(context.filesDir + '/') ||
        path === context.cacheDir || path.startsWith(context.cacheDir + '/'))) {
      result.success(null)
      return
    }
    try {
      result.success(await statfs.getFreeSize(path))
    } catch (_) {
      result.success(null)
    }
  }

  private async isLocalNetworkAvailable(result: MethodResult): Promise<void> {
    try {
      result.success((await this.readLocalNetworkAddresses()).length > 0)
    } catch (error) {
      result.error('network_probe_failed', this.errorMessage(error), null)
    }
  }

  private async getLocalNetworkAddresses(result: MethodResult): Promise<void> {
    try {
      result.success(await this.readLocalNetworkAddresses())
    } catch (error) {
      result.error('network_address_probe_failed', this.errorMessage(error), null)
    }
  }

  private async readLocalNetworkAddresses(): Promise<string[]> {
    const addresses: string[] = []

    // The default network can be cellular while Wi-Fi is still up.  LAN sync
    // must inspect every active network and select only Wi-Fi/Ethernet
    // bearers; querying only getDefaultNet() made a connected device appear
    // to have no local address.
    let networkHandles: connection.NetHandle[] = []
    try {
      networkHandles = await connection.getAllNets()
    } catch (_) {
      // Keep compatibility with older Network Kit implementations where the
      // all-networks API may be unavailable.
      if (await connection.hasDefaultNet()) networkHandles = [await connection.getDefaultNet()]
    }

    for (const netHandle of networkHandles) {
      const capabilities = await connection.getNetCapabilities(netHandle)
      const lanBearer = capabilities.bearerTypes.some(
        (bearer: connection.NetBearType): boolean =>
          bearer === connection.NetBearType.BEARER_WIFI || bearer === connection.NetBearType.BEARER_ETHERNET,
      )
      if (!lanBearer) continue

      const properties = await connection.getConnectionProperties(netHandle)
      for (const linkAddress of properties.linkAddresses) {
        const address = linkAddress.address.address
        if (
          (linkAddress.address.family === 1 || linkAddress.address.family === undefined) &&
          this.isUsableIpv4(address) &&
          !addresses.includes(address)
        ) {
          addresses.push(address)
        }
      }
    }
    return addresses
  }

  private isUsableIpv4(address: string): boolean {
    const octets = address.split('.')
    if (octets.length !== 4 || octets.some((octet: string): boolean => !/^\d+$/.test(octet))) return false
    const values = octets.map((octet: string): number => Number(octet))
    if (values.some((value: number): boolean => value < 0 || value > 255)) return false
    const first = values[0]
    return first !== 0 && first !== 127 && first < 224 && !(first === 169 && values[1] === 254)
  }

  private async getCapabilities(result: MethodResult): Promise<void> {
    const architecture = deviceInfo.abiList.trim().length > 0 ? deviceInfo.abiList.trim() : 'unknown'
    const apiVersion = deviceInfo.sdkApiVersion > 0 ? `API ${deviceInfo.sdkApiVersion}` : 'unknown'
    const networkEventsAvailable = this.networkConnection !== undefined
    const snapshot: OhosCapabilitySnapshotPayload = {
      supportsOhosRuntime: this.probe(true, 'native_runtime', apiVersion, architecture),
      supportsOhosWebView: this.probe(true, 'arkweb_native_bridge_registered', apiVersion, architecture),
      supportsOhosBackgroundAudio: this.probe(true, 'avsession_native_bridge_registered', apiVersion, architecture),
      // BundleInstaller is a signature-level capability for ordinary HAPs.
      // Do not advertise a false positive; Flutter presents the app-market
      // fallback after the package has been downloaded and verified.
      supportsOhosAppUpdate: this.probe(false, 'app_update_market_fallback_required', apiVersion, architecture),
      supportsOhosNetworkEvents: this.probe(
        networkEventsAvailable,
        networkEventsAvailable ? 'network_kit' : 'network_kit_unavailable',
        apiVersion,
        architecture,
      ),
    }
    result.success(snapshot)
  }

  /**
   * Projects the active OHOS HTTP proxy into the bounded environment shape
   * consumed by Dart and the Runtime.  Credentials are intentionally omitted;
   * the network service exposes them separately and MgRead must not persist or
   * echo them through diagnostics.
   */
  private async getSystemProxyEnvironment(result: MethodResult): Promise<void> {
    try {
      const proxy = await connection.getDefaultHttpProxy()
      const environment: Record<string, Object> = {}
      if (proxy.host.length > 0 && proxy.port > 0) {
        const endpoint = `http://${proxy.host}:${proxy.port}`
        environment['HTTP_PROXY'] = endpoint
        environment['HTTPS_PROXY'] = endpoint
      }
      if (proxy.exclusionList.length > 0) {
        environment['NO_PROXY'] = proxy.exclusionList.join(',')
      }
      result.success(environment)
    } catch (_) {
      // A missing network or a permission/API error is a valid direct-connect
      // fallback.  Do not make application startup depend on this probe.
      result.success({})
    }
  }

  private probe(available: boolean, reason: string, apiVersion: string, architecture: string): OhosCapabilityProbePayload {
    return {available, reason, apiVersion, architecture}
  }

  private attachNetworkEvents(): void {
    try {
      const network = connection.createNetConnection()
      network.on('netAvailable', (_handle: connection.NetHandle): void => {
        this.emitLocalNetworkAvailability()
      })
      network.on('netLost', (_handle: connection.NetHandle): void => {
        this.emitLocalNetworkAvailability()
      })
      network.on('netUnavailable', (): void => this.networkEvents.emit(false))
      network.register((error: Object | undefined): void => {
        if (error !== undefined) {
          this.networkConnection = undefined
          this.networkEvents.emit(false)
          return
        }
        this.networkConnection = network
        this.emitLocalNetworkAvailability()
      })
    } catch (_) {
      this.networkConnection = undefined
    }
  }

  private async emitLocalNetworkAvailability(): Promise<void> {
    try {
      this.networkEvents.emit((await this.readLocalNetworkAddresses()).length > 0)
    } catch (_) {
      this.networkEvents.emit(false)
    }
  }

  private async pickLocalFile(args: Map<string, Object> | null, result: MethodResult): Promise<void> {
    const context = this.context
    const image = args?.get('image')
    const torrent = args?.get('torrent') === true
    const maxBytes = args?.get('maxBytes')
    if (context === undefined || typeof image !== 'boolean' || typeof maxBytes !== 'number' || maxBytes <= 0) {
      result.error('invalid_argument', 'A UIAbility context, content type and size limit are required.', null)
      return
    }
    try {
      const options = new filePicker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = torrent ? ['.torrent'] : image ? ['.jpg,.jpeg,.png,.webp'] : ['.txt,.epub']
      const selected = await new filePicker.DocumentViewPicker(context).select(options)
      if (selected.length === 0) {
        result.success(null)
        return
      }
      const name = new fileUri.FileUri(selected[0]).name
      const allowed = torrent ? /\.torrent$/i : image ? /\.(jpg|jpeg|png|webp)$/i : /\.(txt|epub)$/i
      if (!allowed.test(name)) throw new Error('unsupported_local_format')
      // Never use the external display name to form the sandbox path.
      const path = `${context.cacheDir}/mgread-local-${Date.now()}-${this.nextLocalFile++}`
      try {
        await this.copySelectedFile(selected[0], path, maxBytes)
      } catch (error) {
        try { await fs.unlink(path) } catch (_) { /* no partial file */ }
        result.error('pick_failed', this.errorMessage(error), null)
        return
      }
      const response = new Map<string, Object>()
      response.set('name', name)
      response.set('path', path)
      result.success(response)
    } catch (error) {
      result.error('pick_failed', this.errorMessage(error), null)
    }
  }

  private nextLocalFile: number = 0

  // Keep picker URI access inside the owning Ability. Use asynchronous I/O
  // for exports and check the import budget before allocating the cache copy.
  private async copySelectedFile(sourcePath: string, targetPath: string, maxBytes?: number): Promise<void> {
    const source = await fs.open(sourcePath, fs.OpenMode.READ_ONLY)
    try {
      if (maxBytes !== undefined && (await fs.stat(source.fd)).size > maxBytes) {
        throw new Error('local_file_too_large')
      }
      const target = await fs.open(targetPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        await fs.copyFile(source.fd, target.fd)
        if (maxBytes !== undefined && (await fs.stat(target.fd)).size > maxBytes) {
          throw new Error('local_file_too_large')
        }
      } finally {
        await fs.close(target)
      }
    } finally {
      await fs.close(source)
    }
  }

  private async pickImportFile(result: MethodResult): Promise<void> {
    if (this.context === undefined) {
      result.error('system_unavailable', 'The OHOS UIAbility context is not ready.', null)
      return
    }
    try {
      const options = new filePicker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['.mgread']
      const selected = await new filePicker.DocumentViewPicker(this.context).select(options)
      if (selected.length === 0) {
        result.success(null)
        return
      }
      const target = `${this.context.cacheDir}/mgread-import-${Date.now()}.mgread`
      try {
        this.copyFile(selected[0], target)
        result.success(target)
      } catch (error) {
        try {
          fs.unlinkSync(target)
        } catch (_) {
          // The destination may not have been created; preserve the copy error.
        }
        result.error('pick_failed', this.errorMessage(error), null)
      }
    } catch (error) {
      result.error('pick_failed', this.errorMessage(error), null)
    }
  }

  private async pickDataSourceCollection(result: MethodResult): Promise<void> {
    if (this.context === undefined) {
      result.error('system_unavailable', 'The OHOS UIAbility context is not ready.', null)
      return
    }
    try {
      const options = new filePicker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['.mgplugins']
      const selected = await new filePicker.DocumentViewPicker(this.context).select(options)
      if (selected.length === 0) {
        result.success(null)
        return
      }
      const target = `${this.context.cacheDir}/mgread-source-collection-${Date.now()}.mgplugins`
      try {
        this.copyFile(selected[0], target)
        result.success(target)
      } catch (error) {
        try {
          fs.unlinkSync(target)
        } catch (_) {
          // The destination may not have been created; preserve the copy error.
        }
        result.error('pick_failed', this.errorMessage(error), null)
      }
    } catch (error) {
      result.error('pick_failed', this.errorMessage(error), null)
    }
  }

  private async exportFile(args: Map<string, Object> | null, result: MethodResult): Promise<void> {
    if (this.context === undefined) {
      result.error('system_unavailable', 'The OHOS UIAbility context is not ready.', null)
      return
    }
    const path = args?.get('path')
    const suggestedName = args?.get('suggestedName')
    if (typeof path !== 'string' || typeof suggestedName !== 'string' || path.length === 0 || suggestedName.length === 0) {
      result.error('invalid_argument', 'path and suggestedName are required.', null)
      return
    }
    try {
      const options = new filePicker.DocumentSaveOptions()
      options.newFileNames = [suggestedName]
      const extension = suggestedName.lastIndexOf('.')
      if (extension > 0) options.fileSuffixChoices = [suggestedName.substring(extension)]
      const destinations = await new filePicker.DocumentViewPicker(this.context).save(options)
      if (destinations.length === 0) {
        result.success(false)
        return
      }
      await this.copySelectedFile(path, destinations[0])
      result.success(true)
    } catch (error) {
      result.error('export_failed', this.errorMessage(error), null)
    }
  }

  private async shareFile(args: Map<string, Object> | null, result: MethodResult): Promise<void> {
    const path = args?.get('path')
    if (this.context === undefined || typeof path !== 'string' || path.length === 0) {
      result.error('invalid_argument', 'A local file path and UIAbility context are required.', null)
      return
    }
    try {
      const uri = fileUri.getUriFromPath(path)
      const parameters: Record<string, Object> = {}
      parameters['ability.params.stream'] = [uri]
      await this.context.startAbility({
        action: wantConstant.Action.ACTION_SEND_DATA,
        type: 'application/octet-stream',
        uri,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        parameters,
      })
      result.success(true)
    } catch (error) {
      // OpenHarmony x64 emulator images may not ship a share target. Keep the
      // bool API predictable in that environment; HarmonyOS devices with a
      // registered ACTION_SEND_DATA target still complete the request above.
      const message = this.errorMessage(error)
      if (message.includes('No matching ability')) {
        result.success(false)
        return
      }
      result.error('share_failed', message, null)
    }
  }

  private async openUri(args: Map<string, Object> | null, result: MethodResult): Promise<void> {
    const uri = args?.get('uri')
    if (this.context === undefined || typeof uri !== 'string' || uri.length === 0) {
      result.error('invalid_argument', 'A URI and UIAbility context are required.', null)
      return
    }
    try {
      await this.context.startAbility({action: wantConstant.Action.ACTION_VIEW_DATA, uri})
      result.success(true)
    } catch (error) {
      result.error('open_uri_failed', this.errorMessage(error), null)
    }
  }

  private async getPackageInfo(result: MethodResult): Promise<void> {
    try {
      const info = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT | bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_HAP_MODULE,
      )
      let hapPath = ''
      const candidates: Array<string> = [`/data/app/el1/bundle/public/${info.name}/entry.hap`]
      for (const moduleInfo of info.hapModulesInfo) {
        candidates.push(`/data/app/el1/bundle/public/${info.name}/${moduleInfo.name}.hap`)
      }
      for (const candidate of candidates) {
        let handle: fs.File | undefined
        try {
          handle = fs.openSync(candidate, fs.OpenMode.READ_ONLY)
          hapPath = candidate
          break
        } catch (_) {
          // Ordinary applications may not be able to read the installed HAP.
        } finally {
          if (handle !== undefined) fs.closeSync(handle.fd)
        }
      }
      result.success({version: info.versionName, build: info.versionCode, packageName: info.name, hapPath})
    } catch (error) {
      result.error('package_info_failed', this.errorMessage(error), null)
    }
  }

  private getDeviceInfo(result: MethodResult): void {
    try {
      const model = deviceInfo.productModel
      const alias = deviceInfo.productModelAlias
      result.success({model, label: alias.length > 0 ? alias : model, deviceType: deviceInfo.deviceType})
    } catch (error) {
      result.error('device_info_failed', this.errorMessage(error), null)
    }
  }

  private copyFile(sourcePath: string, targetPath: string): void {
    let source: fs.File | undefined
    let target: fs.File | undefined
    try {
      source = fs.openSync(sourcePath, fs.OpenMode.READ_ONLY)
      target = fs.openSync(targetPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      const buffer = new ArrayBuffer(64 * 1024)
      let read = fs.readSync(source.fd, buffer)
      while (read > 0) {
        fs.writeSync(target.fd, buffer.slice(0, read))
        read = fs.readSync(source.fd, buffer)
      }
    } finally {
      if (source !== undefined) fs.closeSync(source.fd)
      if (target !== undefined) fs.closeSync(target.fd)
    }
  }

  private errorMessage(error: Object): string {
    return String((error as Record<string, Any>)['message'] ?? error)
  }
}
