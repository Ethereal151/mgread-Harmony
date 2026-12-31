// Owns one completed offline video's descriptor for one AVPlayer. Only
// app-published video files are accepted, never a plugin-supplied file path.
import fs from '@ohos.file.fs'
import media from '@ohos.multimedia.media'

export default class OhosCachedVideoSource {
  private file?: fs.File
  private closed: boolean = false

  async attach(player: media.AVPlayer, filesDir: string, url: string): Promise<void> {
    const root = filesDir + '/video-downloads/'
    const prefix = 'file://' + root
    if (this.closed || this.file !== undefined || filesDir.length === 0 || !url.startsWith(prefix)) {
      throw new Error('video_cache_unavailable')
    }
    const relative = url.substring(prefix.length)
    if (!/^[a-f0-9]{64}\/video\.[a-z0-9]+$/.test(relative)) throw new Error('video_cache_invalid')
    const file = await fs.open(root + relative, fs.OpenMode.READ_ONLY)
    if (this.closed) {
      await fs.close(file)
      throw new Error('video_cache_cancelled')
    }
    this.file = file
    // The caller sets this while idle and waits for initialized before
    // binding the XComponent surface. The entire file is one media resource.
    const size = (await fs.stat(file.fd)).size
    if (this.closed || size <= 0) throw new Error('video_cache_unavailable')
    const descriptor: media.AVFileDescriptor = { fd: file.fd, offset: 0, length: size }
    player.fdSrc = descriptor
  }

  async close(): Promise<void> {
    this.closed = true
    const file = this.file
    this.file = undefined
    if (file !== undefined) {
      try { await fs.close(file) } catch (_) { /* already released */ }
    }
  }
}
