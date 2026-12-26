/** 会变化的一个值，流式接口从它产生：订阅时先给出当前的值，之后每变一次给一次。读得慢时只给最新的。 */
export class Cell<T> {
  #value: T
  #version = 0
  #waiting = new Set<() => void>()

  constructor(value: T) {
    this.#value = value
  }

  get value(): T {
    return this.#value
  }

  set(value: T): void {
    this.#value = value
    this.#version += 1
    for (const wake of [...this.#waiting]) wake()
  }

  async *watch(signal: AbortSignal): AsyncGenerator<T> {
    let seen = -1
    while (!signal.aborted) {
      if (seen !== this.#version) {
        seen = this.#version
        yield this.#value
        continue
      }
      await new Promise<void>((resolve) => {
        const wake = () => {
          this.#waiting.delete(wake)
          signal.removeEventListener('abort', wake)
          resolve()
        }
        this.#waiting.add(wake)
        signal.addEventListener('abort', wake)
      })
    }
  }
}
