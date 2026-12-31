import type media from '@ohos.multimedia.media'

interface StateWait {
  expected: media.AVPlayerState
  resolve: () => void
  reject: (error: Error) => void
  timer: number
}

// State changes can arrive before the caller starts waiting. Keep the latest
// event and settle all pending waits on errors or session disposal.
export default class OhosPlayerStateWaiter {
  private state: media.AVPlayerState = 'idle'
  private closed: boolean = false
  private waits: StateWait[] = []

  update(state: media.AVPlayerState): void {
    if (this.closed) return
    this.state = state
    const pending = this.waits
    this.waits = []
    for (const wait of pending) {
      if (state === 'error' || state === 'released') {
        clearTimeout(wait.timer)
        wait.reject(new Error(`avplayer_state_${state}`))
      } else if (state === wait.expected) {
        clearTimeout(wait.timer)
        wait.resolve()
      } else {
        this.waits.push(wait)
      }
    }
  }

  waitFor(expected: media.AVPlayerState, timeoutMs: number = 30000): Promise<void> {
    if (this.closed) return Promise.reject(new Error('avplayer_state_released'))
    if (this.state === 'error' || this.state === 'released') {
      return Promise.reject(new Error(`avplayer_state_${this.state}`))
    }
    if (this.state === expected) return Promise.resolve()
    return new Promise<void>((resolve, reject): void => {
      const wait: StateWait = { expected, resolve, reject, timer: 0 }
      wait.timer = setTimeout((): void => {
        this.waits = this.waits.filter((item: StateWait): boolean => item !== wait)
        reject(new Error(`avplayer_state_timeout_${expected}`))
      }, timeoutMs)
      this.waits.push(wait)
    })
  }

  close(): void {
    this.closed = true
    for (const wait of this.waits) {
      clearTimeout(wait.timer)
      wait.reject(new Error('avplayer_state_released'))
    }
    this.waits = []
  }

  cancel(expected: media.AVPlayerState): void {
    const pending = this.waits
    this.waits = []
    for (const wait of pending) {
      if (wait.expected === expected) {
        clearTimeout(wait.timer)
        wait.reject(new Error('avplayer_wait_cancelled'))
      } else {
        this.waits.push(wait)
      }
    }
  }

  current(): media.AVPlayerState {
    return this.state
  }
}
