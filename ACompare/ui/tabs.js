function sameComparison(item, page, paths) {
  const clean = (path) => path.replace(/\/+$/, '') || '/'
  return item.page === page && item.paths.every((path, i) => path && clean(path) === clean(paths[i]))
}

// 只挂载当前标签。其他标签保留自己的页面、表单和比较任务。
function createTabs(createPage, openSettings) {
  const host = document.querySelector('main')
  const bar = document.createElement('nav')
  bar.className = 'tabs'
  bar.setAttribute('aria-label', '打开的标签')
  const strip = document.createElement('div')
  strip.className = 'tab-strip'
  const settings = document.createElement('button')
  settings.className = 'tab tab-name'
  settings.innerHTML = ico('gear') + '设置'
  settings.onclick = openSettings
  bar.append(strip, settings)
  host.append(bar)
  const recent = []
  let nextId = 1
  const names = { home: '首页', folder: '文件夹比较', text: '文件比较', settings: '设置' }
  const active = () => recent.at(-1)

  function scrollArea(tab) {
    if (tab.page === 'home') return tab.app.querySelector('#records')
    if (tab.page === 'settings') return tab.app
    return tab.app.querySelector('.sheet')
  }

  function select(tab) {
    if (active() === tab) return
    const old = active()
    if (old) {
      old.scrollTop = scrollArea(old)?.scrollTop
      old.content.blur()
      old.element.removeAttribute('aria-current')
      old.app.remove()
    }
    const index = recent.indexOf(tab)
    if (index >= 0) recent.splice(index, 1)
    recent.push(tab)
    host.append(tab.app)
    tab.element.setAttribute('aria-current', 'page')
    tab.element.scrollIntoView({ block: 'nearest', inline: 'nearest' })
    if (tab.content) {
      tab.content.reattach()
      const area = scrollArea(tab)
      if (area && tab.scrollTop != null) area.scrollTop = tab.scrollTop
    }
  }

  function close(tab) {
    if (tab.page === 'home' || !recent.includes(tab)) return
    const current = tab === active()
    if (current) select(recent.at(-2))
    recent.splice(recent.indexOf(tab), 1)
    tab.closed = true
    tab.content.dispose?.()
    if (tab.page === 'settings') tab.element.replaceWith(settings)
    else tab.element.remove()
  }

  function openHistory(page, paths, options) {
    // 与历史记录的去重规则一致，按当前左右路径匹配，优先使用最近访问的标签。
    const existing = recent.findLast((tab) => sameComparison(tab, page, paths))
    if (existing) return select(existing)
    return open(page, paths, options)
  }

  function open(page, paths = [], options) {
    if (page === 'home' || page === 'settings') {
      const existing = recent.find((tab) => tab.page === page)
      if (existing) return select(existing)
    }
    const app = document.createElement('section')
    app.className = 'tab-page'
    app.dataset.page = page
    const element = document.createElement('div')
    element.className = 'tab'
    const tab = { id: nextId++, app, page, paths: [paths[0] || '', paths[1] || ''], element }
    tab.close = () => close(tab)
    const icon =
      page === 'home' || page === 'settings'
        ? ico(page === 'home' ? 'home' : 'gear')
        : glyph(page === 'folder', 17)
    const selectButton = document.createElement('button')
    selectButton.className = 'tab-name'
    selectButton.innerHTML = icon + '<span class="ell"></span>'
    element.onclick = (event) => {
      if (!event.target.closest('.tab-close')) select(tab)
    }
    element.append(selectButton)
    let closeButton
    if (page !== 'home') {
      closeButton = document.createElement('button')
      closeButton.className = 'tab-close'
      closeButton.innerHTML = ico('close', 13)
      closeButton.onclick = tab.close
      element.append(closeButton)
    }
    tab.rename = () => {
      const [left, right] = tab.paths.map((path) => path && nameOf(path))
      const title = left && right && left !== right ? left + ' ↔ ' + right : left || right || names[page]
      selectButton.lastChild.textContent = title
      selectButton.title = tab.paths.filter(Boolean).join('\n') || title
      closeButton?.setAttribute('aria-label', '关闭 ' + title)
    }
    tab.rename()
    if (page === 'home') bar.prepend(element)
    else if (page === 'settings') settings.replaceWith(element)
    else strip.append(element)
    select(tab)
    tab.content = createPage(tab, options)
    return tab
  }
  return { open, openHistory, active, recent }
}
