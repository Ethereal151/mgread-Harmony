import { MethodCall, MethodCallHandler, MethodChannel, MethodResult } from '@ohos/flutter_ohos'
import common from '@ohos.app.ability.common'
import Want from '@ohos.app.ability.Want'
import fileUri from '@ohos.file.fileuri'
import fs from '@ohos.file.fs'

/** Copies granted document URIs while the ability owns access to them. */
export class OhosLocalDocumentIngress implements MethodCallHandler {
  private channel?: MethodChannel
  private pending: Array<Map<string, Object>> = []
  private nextFile: number = 0
  private copying: number = 0

  attach(channel: MethodChannel): void {
    this.channel = channel
    channel.setMethodCallHandler(this)
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method !== 'drainPending') {
      result.notImplemented()
      return
    }
    const items = this.pending
    this.pending = []
    result.success(items)
  }

  async accept(want: Want, context: common.UIAbilityContext): Promise<void> {
    const uri = want.uri
    if (want.action !== 'ohos.want.action.viewData' || uri === undefined || !uri.startsWith('file://')) return
    if (this.pending.length + this.copying >= 100) return
    let path = ''
    this.copying++
    try {
      const name = new fileUri.FileUri(uri).name
      if (!/\.(txt|epub)$/i.test(name)) return
      path = `${context.cacheDir}/mgread-open-${Date.now()}-${this.nextFile++}`
      const source = await fs.open(uri, fs.OpenMode.READ_ONLY)
      try {
        if ((await fs.stat(source.fd)).size > 2147483648) throw new Error('local_file_too_large')
        const target = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        try {
          await fs.copyFile(source.fd, target.fd)
          if ((await fs.stat(target.fd)).size > 2147483648) throw new Error('local_file_too_large')
        } finally {
          await fs.close(target)
        }
      } finally {
        await fs.close(source)
      }
      const item = new Map<string, Object>()
      item.set('name', name)
      item.set('path', path)
      item.set('openId', path)
      item.set('temporaryCopy', true)
      this.pending.push(item)
      // Dart drains the backlog after installing its handler, including when
      // this notification arrives during a cold start.
      this.channel?.invokeMethod('filesOpened', null)
    } catch (_) {
      if (path.length > 0) {
        try { await fs.unlink(path) } catch (_) { /* no partial copy */ }
      }
      console.error('MgRead: unable to import the opened document')
    } finally {
      this.copying--
    }
  }
}
