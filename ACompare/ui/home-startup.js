// 首页首次打开后统一安排延迟任务。切换标签或刷新首页不会重新计时。
class HomeStartup {
  #started = false
  gitSearchPending = true

  onHomeOpened() {
    if (this.#started) return
    this.#started = true
    setTimeout(() => {
      this.#findGit().catch(toast).finally(() => {
        this.gitSearchPending = false
      })
    }, 2000)
  }

  async #findGit() {
    const { gitPath, gitSearchFailed } = await config()
    if (gitPath || gitSearchFailed) return
    const path = await invoke('resolve_git', { path: '' })
    await config('gitPath', { path: path || '', automatic: true })
  }
}
