// 开发者菜单仅在桌面设置页挂载，测试参数不写入全局偏好。
function installDeveloperMenu(tab, state, stopJob) {
  const { app } = tab
  const trigger = document.createElement('button')
  trigger.className = 'dev-trigger'
  trigger.textContent = 'Dev'
  trigger.setAttribute('aria-haspopup', 'dialog')
  trigger.title = '开发者菜单'
  app.querySelector('.settings h2').append(trigger)

  const dialog = document.createElement('dialog')
  dialog.className = 'sheet dev-menu'
  dialog.setAttribute('aria-labelledby', 'dev-title')
  dialog.innerHTML = `<h2 id="dev-title">开发者菜单</h2>
    <p class="intro">按 Git 索引顺序选取已跟踪且无本地改动的普通文件，批量查询最近提交时间。</p>
    <form>
      <div class="box">
        <label><span class="grow">测试文件数</span>
          <input type="number" min="1" step="1" required value="250">
        </label>
        <div class="row">
          <button class="action primary" type="submit">${ico('clock')}测试 Git 提交时间</button>
          <span class="grow"></span>
          <button type="button" class="dev-choose">选择目录…</button>
        </div>
      </div>
      <p class="footnote dev-dir">首次测试时选择仓库或子目录。</p>
      <output aria-live="polite"></output>
    </form>
    <div class="actions"><button class="action" type="button">关闭</button></div>`
  app.append(dialog)
  const form = dialog.querySelector('form')
  const count = form.querySelector('input')
  const choose = form.querySelector('.dev-choose')
  const path = form.querySelector('.dev-dir')
  const result = form.querySelector('output')
  const close = dialog.querySelector('.actions button')
  let dir = ''

  function setBusy(busy) {
    for (const field of form.querySelectorAll('input, button')) field.disabled = busy
    close.textContent = busy ? '取消并关闭' : '关闭'
  }

  async function selectDir() {
    const selected = await invoke('choose', { folder: true })
    if (!selected || !dialog.open) return false
    dir = selected
    path.textContent = dir
    choose.textContent = '更换目录…'
    result.textContent = ''
    return true
  }

  function report(data, limit) {
    const ms = (value) => value.toFixed(1) + ' ms'
    const lines = [
      `总耗时 ${ms(data.totalMs)}　查到 ${data.resolved} / ${data.sampled} 个文件`,
      `仓库检查与取样 ${ms(data.setupMs)}　提交历史 ${ms(data.historyMs)}`,
    ]
    if (data.sampled < limit) lines.push(`符合条件的文件不足 ${limit} 个，已按实际数量测试。`)
    if (data.timedOut) lines.push('查询超时，以上为已完成的部分。')
    else if (data.resolved < data.sampled) lines.push('部分文件未找到提交记录。')
    return lines.join('\n')
  }

  trigger.onclick = () => dialog.showModal()
  close.onclick = () => dialog.close()
  dialog.onclose = () => {
    if (state.busy) {
      stopJob()
      result.textContent = '已取消测试。'
    }
    setBusy(false)
  }
  form.oninput = (event) => {
    event.stopPropagation()
    result.textContent = ''
  }
  choose.onclick = () => selectDir().catch((error) => {
    result.textContent = String(error)
  })
  form.onsubmit = async (event) => {
    event.preventDefault()
    if (state.busy) return
    if (!state.gitPath) {
      result.textContent = '请先在设置中配置 Git 可执行文件路径。'
      return
    }
    const limit = count.valueAsNumber
    if (!Number.isSafeInteger(limit)) {
      result.textContent = '请输入有效的文件数。'
      return
    }
    const output = new Channel()
    state.busy = output
    setBusy(true)
    try {
      if (!dir && !(await selectDir())) {
        if (state.busy === output) state.busy = null
        return
      }
      if (state.busy !== output) return
      result.textContent = '正在查询 Git 提交时间…'
      output.onmessage = ({ type, data }) => {
        if (state.busy !== output) return
        state.busy = null
        setBusy(false)
        result.textContent = type === 'error' ? data : report(data, limit)
      }
      await invoke('start', {
        tab: tab.id,
        git: state.gitPath,
        task: { type: 'gitBenchmark', dir, limit },
        output,
      })
    } catch (error) {
      if (state.busy !== output) return
      state.busy = null
      result.textContent = String(error)
    } finally {
      if (!state.busy) setBusy(false)
    }
  }
}
