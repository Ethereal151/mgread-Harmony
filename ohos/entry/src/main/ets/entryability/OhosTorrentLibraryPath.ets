import { MethodCall, MethodCallHandler, MethodResult } from '@ohos/flutter_ohos'

/** Exposes the application native library directory to the torrent worker. */
export class OhosTorrentLibraryPath implements MethodCallHandler {
  private readonly directory: string
  private readonly cacheDirectory: string

  constructor(directory: string, cacheDirectory: string) {
    this.directory = directory
    this.cacheDirectory = cacheDirectory
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'libraryPath') {
      result.success(`${this.directory}/libmg_torrent.so`)
    } else if (call.method === 'cacheDirectory') {
      result.success(this.cacheDirectory)
    } else {
      result.notImplemented()
    }
  }
}
