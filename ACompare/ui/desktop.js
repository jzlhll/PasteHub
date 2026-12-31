const { invoke, Channel } = window.__TAURI__.core
const current = window.__TAURI__.webviewWindow.getCurrentWebviewWindow()
const config = (action = 'read', payload = {}) => invoke('config', { change: { action, ...payload } })
function toast(error) {
  document.getElementById('toast')?.remove()
  const node = document.createElement('div')
  node.id = 'toast'
  node.textContent = String(error)
  document.body.append(node)
  setTimeout(() => node.remove(), 5200)
}
window.addEventListener('unhandledrejection', (e) => toast(e.reason))

const tabs = createTabs(createPage, () => openTab('settings').catch(toast))
const homeStartup = new HomeStartup()

async function openTab(page, { paths = [], recordFirst = false } = {}) {
  tabs.open(page, paths, { cfg: await config(), recordFirst })
}

async function openRequests() {
  for (const [page, paths] of await invoke('take_requests')) {
    await openTab(page, { paths, recordFirst: true })
  }
}

async function init() {
  const initial = await config()
  applyTheme(initial.prefs?.display?.theme)
  const home = tabs.open('home', [], { cfg: initial })
  homeStartup.onHomeOpened()
  const listen = window.__TAURI__.event.listen
  await listen('history-changed', () => {
    home.content.refreshPreferences().catch(toast)
  })
  await listen('preferences-changed', async () => {
    const cfg = await config()
    for (const tab of tabs.recent) {
      tab.content.refreshPreferences(cfg).catch(toast)
    }
  })
  await current.onDragDropEvent(({ payload }) => tabs.active().content.drop(payload))
  await current.onFocusChanged(({ payload }) => {
    if (!payload) tabs.active().content.blur()
  })
  await listen('app-activated', () => {
    const page = tabs.active().content
    page.refreshPreferences().then(page.inspectChanges).catch(toast)
  })
  window.addEventListener('resize', () => tabs.active().resize?.())
  await listen('open-requests', openRequests)
  await openRequests()
}
init().catch(toast)
