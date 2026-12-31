function createPage(tab, { cfg, recordFirst = false }) {
  const { app, page, paths } = tab
  const folder = page === 'folder'
  const state = {
    get gitCommand() {
      return this.useGitTime && this.gitPath ? this.gitPath : null
    },
    settings: { history: true, amount: 30, theme: 'system', displaySize: 3, numbers: true, overview: true },
    defaults: {
      folder: { ignore: true, tolerance: 2 },
      text: textRules(),
    },
    rules: { text: {} },
    filter: folder && cfg.frames[page]?.diffOnly === true,
    modal: '',
    activeGroup: folder ? cfg.groups.find((g) => g.id === cfg.selected) || null : null,
    groups: [],
    editingGroup: null,
    busy: null,
    data: null,
    visible: [],
    expanded: new Set(),
    selected: null,
    position: { top: 0, x: [0, 0] },
    ratio: cfg.frames[page]?.ratio || 0.5,
  }
  let confirmation = null,
    externalChange = '',
    dismissed = ''
  let historyView,
    inspection,
    contextPath = '',
    contextFolders = null,
    contextRecord = null,
    contextSelection = ''
  const {
    applyDisplaySize,
    groupTrigger,
    closeGroupMenu,
    showGroupMenu,
    filtersFromForm,
    addMask,
    rulesForm,
    changeSetting,
    updateFilterField,
    sharedDialog,
  } = createControls(app, state)
  const {
    prepareText,
    changeTextView,
    setupCompare,
    rowHeight,
    anchor,
    restoreAnchor,
    reverseComparison,
    selectedText,
  } = createComparison(tab, state, groupTrigger, showNotice)

  function setPreferences(cfg) {
    state.gitPath = cfg.gitPath
    const prefs = cfg.prefs || {}
    const display = prefs.display || {}
    for (const key of ['history', 'amount', 'theme', 'numbers', 'overview']) {
      if (key in display) state.settings[key] = display[key]
    }
    state.useGitTime = prefs.useGitTime === true
    state.defaults.folder.ignore = prefs.folder?.ignore ?? true
    state.defaults.folder.tolerance = prefs.folder?.tolerance ?? 2
    state.defaults.text = textRules(cfg.rules)
  }
  function showNotice() {
    const node = app.querySelector('#notice')
    if (!node) return
    const message =
      state.busy && !folder
        ? '<span class="grow">正在比较文本…</span>' + button('cancel', '取消')
        : externalChange
          ? '<span class="grow">' +
            escapeText(externalChange) +
            '</span>' +
            button('reload', '重载') +
            button('later', '暂不')
          : ''
    node.innerHTML = message ? '<div class="notice row">' + message + '</div>' : ''
  }
  function modal(name = '') {
    app.querySelector('.shade')?.remove()
    closeGroupMenu()
    state.modal = name
    if (name === 'large') {
      const rows = confirmation
        .map(
          (f, i) =>
            '<p class="row"><span class="grow ell" title="' +
            attr(paths[i]) +
            '">' +
            escapeText(nameOf(paths[i])) +
            '</span>' +
            byteLabel(f.size) +
            ' 字节</p>',
        )
        .join('')
      app.insertAdjacentHTML(
        'beforeend',
        '<div class="shade"><section class="sheet" role="dialog"><h2>文件超过 10 MB</h2>' +
          '<p class="intro">尚未读取正文。打开大文件可能需要较长时间。</p>' +
          rows +
          '<div class="actions">' +
          button('return', '返回', 'action') +
          button('approve', '仍然打开', 'action primary') +
          '</div></section></div>',
      )
    } else if (name) app.insertAdjacentHTML('beforeend', sharedDialog())
    for (const el of app.querySelectorAll(':scope > :not(.shade)')) el.inert = !!name
    if (name === 'editor') {
      rulesForm()
      app.querySelector('[name=groupName]').focus()
    }
  }
  let deferred = false
  function finishDialog() {
    modal()
    if (deferred) {
      deferred = false
      refreshPreferences().catch(toast)
    }
  }
  let folderTimer
  function discardScan() {
    clearTimeout(folderTimer)
    state.data = null
    state.visible = []
  }
  function stopJob() {
    if (!state.busy) return
    state.busy = null
    if (folder && !state.data?.finished) discardScan()
    invoke('cancel', { tab: tab.id }).catch(toast)
    showNotice()
  }
  function compare({ approved = false, newRules = null, refresh = false } = {}) {
    if (tab.closed) return
    tab.rename()
    const align = !!newRules
    const gitPath = state.gitCommand
    let prior = anchor()
    if (!align) externalChange = ''
    if (!paths.every(Boolean)) {
      stopJob()
      setupCompare()
      return
    }
    const task = folder
      ? {
          type: 'scan',
          paths,
          ignore: state.defaults.folder.ignore,
          group: state.activeGroup,
          rules: state.defaults.text,
        }
      : align
        ? {
            type: 'align',
            content: state.data.files.map((f) => f.content),
            encodings_differ: state.data.files[0].encoding !== state.data.files[1].encoding,
            rules: newRules,
          }
        : { type: 'text', paths, approved, rules: state.rules.text }
    // Channel 本身标识本次请求。已取消、被替换或跨标签的结果不会回写。
    const output = new Channel()
    state.busy = output
    // 应用回到前台后在独立的树中接收分批结果，用户可以继续浏览上次完成的比较。
    const tree = folder ? new FolderTree(state.defaults.folder, !!gitPath) : null
    if (folder) {
      clearTimeout(folderTimer)
      if (!refresh) state.data = tree
    }
    if (refresh) {
      showNotice()
      app.querySelector('.scan-status').outerHTML = scanFooter(null, 0)
    } else setupCompare()

    // 首批直接绘制。后续合并短时间内到达的消息，避免重复排版整棵树。
    function refreshTree() {
      if (output !== state.busy) return
      folderTimer = null
      if (!app.isConnected) return
      if (refresh) {
        const footer = app.querySelector('.scan-status')
        if (footer?.querySelector('.scan-track'))
          updateScanProgress(footer, tree.compared, tree.rows.length, tree.waitingForGit)
        return
      }
      if (tab.refreshFolder?.(prior) || state.position.top) prior = null
    }
    function fail(err) {
      if (state.busy !== output) return
      state.busy = null
      if (folder && !refresh) discardScan()
      setupCompare()
      if (app.isConnected) toast(err)
      else {
        externalChange = String(err)
        showNotice()
      }
    }
    output.onmessage = ({ type, data: result }) => {
      if (output !== state.busy) return
      if (type === 'gitTimes') {
        tree.applyGitTimes(result)
        if (!result.done) return
        clearTimeout(folderTimer)
        refreshTree()
        return
      }
      if (type === 'entries' || type === 'attributes') {
        const first = type === 'entries' ? !tree.rows.length : !tree.compared
        if (type === 'entries') tree.append(result)
        else tree.update(result)
        if (first) {
          clearTimeout(folderTimer)
          refreshTree()
        } else if (folderTimer == null) {
          folderTimer = setTimeout(refreshTree, 65)
        }
        return
      }
      if (type === 'error') return fail(result)
      state.busy = null
      if (type === 'text' && result.confirmation) {
        confirmation = result.confirmation
        setupCompare()
        modal('large')
        return
      }
      if (folder) {
        if (refresh) {
          // 使用检查结束时的阅读位置。目录清空时也必须移除旧行。
          prior = anchor()
          tree.structureChanged = true
          state.data = tree
        }
        tree.finish()
        clearTimeout(folderTimer)
        if (tab.refreshFolder && app.isConnected) tab.refreshFolder(prior)
        else {
          setupCompare()
          restoreAnchor(prior)
        }
      } else {
        if (align) {
          result.files = state.data.files
          state.rules.text = newRules
        }
        state.data = result
        state.expanded.clear()
        prepareText()
        if (!align) dismissed = ''
        restoreAnchor(prior)
        setupCompare()
        if (gitPath !== state.gitCommand) inspectChanges(true).catch(toast)
      }
      if (recordFirst) {
        recordFirst = false
        config('record', { page, paths }).catch(toast)
      }
    }
    invoke('start', { tab: tab.id, task, git: gitPath, output }).catch(fail)
  }
  async function receive(items, { side = 0, fromFolder = false } = {}) {
    // 单侧目录保留原来的左右位置，空侧等待用户选择。
    const kind = await invoke('check_paths', { paths: items.filter(Boolean) })
    if (tab.closed) return
    if (page === 'home') return openTab(kind, { paths: items, recordFirst: true })
    if (kind !== page) throw new Error(folder ? '请拖入文件夹' : '请拖入文本文件')
    // 首次扫描尚未完成时也可以从目录行进入子目录。
    if (fromFolder) recordFirst = false
    if (items.length === 2) paths.splice(0, 2, ...items)
    else paths[side] = items[0]
    stopJob()
    state.data = null
    state.visible = []
    state.selected = null
    state.expanded.clear()
    state.position = { top: 0, x: [0, 0] }
    compare()
  }
  async function refreshPreferences(cfg) {
    cfg ??= await config()
    if (tab.closed) return
    const level = cfg.prefs?.display?.displaySize ?? 3
    const resized = state.settings.displaySize !== level
    if (resized) {
      // 虚拟列表按像素定位。换档后让顶部原来的行留在同一位置。
      const oldHeight = rowHeight()
      applyDisplaySize(level)
      if (state.data) state.position.top = (state.position.top / oldHeight) * rowHeight()
    }
    if (page === 'settings') {
      const field = app.querySelector('[name=gitPath]')
      if (field.value === state.gitPath) field.value = cfg.gitPath
      state.gitPath = cfg.gitPath
      state.useGitTime = cfg.prefs?.useGitTime === true
      app.querySelector('[name=useGitTime]').checked = state.useGitTime
      return
    }
    if (state.modal) {
      deferred = true
      if (resized && state.data) setupCompare()
      return
    }
    if (page === 'home') {
      updateHomeBanners(app, cfg, homeStartup.gitSearchPending)
      historyView.update(cfg.history)
      return
    }
    const previousGit = state.gitCommand
    const before = { ...state.defaults.folder }
    const previousRules = state.defaults.text
    const { numbers, overview } = state.settings
    setPreferences(cfg)
    const gitChanged = previousGit !== state.gitCommand
    const rules = state.defaults.folder
    const rulesChanged = Object.keys(textOptions).some(
      (key) => previousRules[key] !== state.defaults.text[key],
    )
    if (folder && (before.ignore !== rules.ignore || rulesChanged)) {
      state.data = null
      compare()
      return
    }
    if (folder && gitChanged && state.data) {
      compare({ refresh: !!state.data.finished })
      return
    }
    const changed = folder
      ? before.tolerance !== rules.tolerance
      : numbers !== state.settings.numbers || overview !== state.settings.overview
    if (folder && changed && state.data) state.data.recalculate()
    if (changed || resized) setupCompare()
    if (!folder && gitChanged) await inspectChanges(true)
  }
  async function inspectChanges(updateTimeOnly = false) {
    if (tab.closed || (!updateTimeOnly && !app.isConnected) || !state.data || state.busy || state.modal) return
    if (folder) {
      if (state.data.finished) compare({ refresh: true })
      return
    }
    if (page !== 'text') return
    const previous = state.data.files.slice()
    const gitPath = state.gitCommand
    const request = invoke('inspect', { paths, git: gitPath })
    inspection = request
    const results = await request
    if (inspection !== request || tab.closed || state.busy || state.modal || gitPath !== state.gitCommand) return
    if (previous.some((f, i) => f !== state.data?.files[i])) return
    const changed = results
      .map((r, i) => {
        const side = i ? '右侧' : '左侧'
        if (r.Err) return side + '无法读取，' + r.Err
        const file = previous[i]
        if (['size', 'modified', 'changed', 'inode'].some((k) => file.stamp[k] !== r.Ok.stamp[k]))
          return side + '文件已在外部修改'
        // 提交后磁盘文件可能完全没变。只更新时间，保留正文、选择和滚动位置。
        if (file.time !== r.Ok.time) {
          file.time = r.Ok.time
          const time = app.querySelector(`.metadata [data-side="${i}"] time`)
          if (time) time.textContent = dateTime(file.time)
        }
        return ''
      })
      .filter(Boolean)
    if (updateTimeOnly) return
    const current = JSON.stringify(results.map((r) => r.Ok?.stamp ?? r.Err))
    if (dismissed === current) return
    externalChange = changed.join('，')
    dismissed = current
    showNotice()
  }
  async function fetchGroups() {
    // 刷新菜单不能改变当前标签正在使用的组合副本。
    const cfg = await config()
    state.groups = cfg.groups
  }
  function activate(cfg) {
    state.activeGroup = structuredClone(cfg.groups.find((g) => g.id === cfg.selected) || null)
    state.selected = null
    state.data = null
    state.visible = []
    finishDialog()
    compare()
  }
  async function saveGroup() {
    const input = app.querySelector('[name=groupName]')
    const name = input.value.trim().normalize('NFC')
    if (!name || !addMask()) return
    const original = state.editingGroup.copy ? null : state.editingGroup.source || null
    const group = { name, ...filtersFromForm() }
    const save = app.querySelector('[data-do=saveGroup]')
    save.disabled = true
    try {
      const cfg = await config('save', { original, group })
      state.groups = cfg.groups
      if (original) modal('manager')
      else activate(cfg)
    } finally {
      save.disabled = false
    }
  }
  async function saveGitPath(field) {
    const path = field.value.trim()
    const error = app.querySelector('#git-error')
    error.hidden = true
    if (path) {
      const valid = await invoke('resolve_git', { path })
      if (field.value.trim() !== path) return
      if (!valid) {
        error.textContent = '无法执行 Git，请检查完整路径和执行权限。原设置已保留。'
        error.hidden = false
        return
      }
    }
    field.value = path
    await config('gitPath', { path, automatic: false })
  }
  async function action(op, arg) {
    const n = Number(arg)
    switch (op) {
      case 'dismissHomeBanner': {
        const cfg = await config('dismissHomeBanner', { id: arg })
        return updateHomeBanners(app, cfg, homeStartup.gitSearchPending)
      }
      case 'enableGitTime':
      case 'gitSettings': {
        if (op === 'enableGitTime') {
          const cfg = await config('preferences', { prefs: { useGitTime: true } })
          if (cfg.gitPath || !app.isConnected) return
        }
        await openTab('settings')
        const field = tabs.active().app.querySelector('[name=gitPath]')
        field.scrollIntoView({ block: 'center' })
        field.focus()
        return
      }
      case 'chooseGit': {
        const path = await invoke('choose', { folder: false })
        if (!path || tab.closed) return
        const field = app.querySelector('[name=gitPath]')
        field.value = path
        return saveGitPath(field)
      }
      case 'folder':
      case 'text':
        return openTab(op, { recordFirst: true })
      case 'record':
        return historyView.select(n)
      case 'openRecord': {
        const record = historyView.selected
        if (!record) return
        return tabs.openHistory(record.page, record.paths, { cfg: await config() })
      }
      case 'group':
        return historyView.toggleGroup(arg)
      case 'forget':
        return config('forget', { record: contextRecord })
      case 'clear':
        return modal('clear')
      case 'erase':
        await config('forget', { record: null })
        return finishDialog()
      case 'close':
        return finishDialog()
      case 'choose': {
        const value = await invoke('choose', { folder })
        if (value) await receive([value], { side: n })
        return
      }
      case 'compareNew':
        return openTab('folder', { paths: contextFolders })
      case 'compareHere':
        return receive(contextFolders, { fromFolder: true })
      case 'copySelection':
        return invoke('external', { action: 'copy', path: contextSelection })
      case 'reveal':
      case 'copy':
      case 'open':
        return invoke('external', { action: op, path: contextPath })
      case 'toggleText':
        return changeTextView(true, n)
      case 'all':
      case 'diff': {
        const diffOnly = op === 'diff'
        if (state.filter !== diffOnly) {
          state.filter = diffOnly
          setupCompare()
        }
        // 其他标签可能改过默认值，点选当前选项也要保存。
        return config('frame', { page, frame: { diffOnly } })
      }
      case 'groups':
        if (app.querySelector('#filter-menu')) return closeGroupMenu()
        await fetchGroups()
        if (app.isConnected && !state.modal && !app.querySelector('#filter-menu')) showGroupMenu()
        return
      case 'useGroup': {
        closeGroupMenu()
        const id = n < 0 ? null : state.groups[n].id
        const cfg = await config('select', { id })
        return activate(cfg)
      }
      case 'manageGroups':
        await fetchGroups()
        return modal('manager')
      case 'newGroup':
      case 'editGroup':
      case 'copyGroup':
      case 'deleteGroup':
        state.editingGroup = { source: state.groups[n], copy: op === 'copyGroup', origin: state.modal }
        return modal(op === 'deleteGroup' ? 'deleteGroup' : 'editor')
      case 'confirmDelete':
        state.groups = (await config('delete', { original: state.editingGroup.source })).groups
        return modal('manager')
      case 'cancelGroup':
        return state.editingGroup.origin ? modal(state.editingGroup.origin) : finishDialog()
      case 'addMask':
        return addMask()
      case 'saveGroup':
        return saveGroup()
      case 'rules': {
        if (state.busy) return toast('请等待当前比较完成或先取消')
        const cfg = await config()
        state.defaults.text = textRules(cfg.rules)
        return modal('rules:text')
      }
      case 'reset':
        for (const [k, v] of Object.entries(state.defaults.text))
          app.querySelector('[name=' + k + ']').checked = v
        return
      case 'apply': {
        const rules = {}
        for (const k of Object.keys(state.defaults.text))
          rules[k] = app.querySelector('[name=' + k + ']').checked
        if (app.querySelector('[name=remember]').checked) {
          await config('rules', { rules })
          state.defaults.text = { ...rules }
        }
        finishDialog()
        if (state.data) compare({ newRules: rules })
        else {
          state.rules.text = rules
          if (paths.every(Boolean)) compare()
        }
        return
      }
      case 'swap':
        stopJob()
        reverseComparison()
        tab.rename()
        dismissed = ''
        externalChange = ''
        if (!state.data) return compare()
        return setupCompare()
      case 'reload':
        return compare()
      case 'cancel':
        stopJob()
        return setupCompare()
      case 'later':
        externalChange = ''
        return showNotice()
      case 'return':
        finishDialog()
        if (!state.data) return tab.close()
        return
      case 'approve':
        finishDialog()
        return compare({ approved: true })
      case 'fold':
        toggle(state.expanded, state.visible[n].key)
        return setupCompare()
    }
  }
  app.addEventListener('input', (e) => {
    if (page === 'settings') {
      if (e.target.name === 'gitPath') {
        app.querySelector('#git-error').hidden = true
        return
      }
      changeSetting(e.target)
      const prefs = e.target.name === 'useGitTime'
        ? { useGitTime: state.useGitTime }
        : { display: state.settings, folder: state.defaults.folder }
      config('preferences', { prefs }).catch(toast)
    } else if (e.target.type === 'search') historyView.update()
    else if (state.modal === 'editor') {
      updateFilterField(e)
      rulesForm()
    }
  })
  app.addEventListener('change', (e) => {
    if (e.target.name === 'gitPath') return saveGitPath(e.target).catch(toast)
    if (e.target.name === 'foldText') return changeTextView(e.target.checked)
    if (e.target.name === 'tolerance') e.target.value = state.defaults.folder.tolerance
  })
  app.addEventListener('keydown', (e) => {
    if (e.target.name === 'gitPath' && e.key === 'Enter' && !e.isComposing) e.target.blur()
  })
  app.addEventListener('pointerdown', (e) => {
    if (!e.target.closest('#context')) app.querySelector('#context')?.remove()
    if (!e.target.closest('#filter-menu,.group-trigger')) closeGroupMenu()
  })
  app.addEventListener('click', (e) => {
    const b = e.target.closest('[data-do]')
    if (b) {
      app.querySelector('#context')?.remove()
      const [op, arg] = b.dataset.do.split(':')
      if (op === 'copyPath') {
        const source = page === 'home' ? historyView.selected.paths : paths
        return invoke('external', { action: 'copy', path: source[Number(arg)] })
          .then(() => markPathCopied(b))
          .catch(toast)
      }
      if (op === 'removeMask') {
        b.closest('.mask-item').remove()
        return rulesForm()
      }
      return action(op, arg).catch(toast)
    }
    const line = e.target.closest('.tree')
    if (line) selectRow(line)
  })
  function selectRow(line) {
    const item = state.visible[Number(line.dataset.row)]
    state.selected = item.key
    for (const row of app.querySelectorAll('.tree'))
      row.classList.toggle('chosen', row.dataset.row === line.dataset.row)
  }
  app.addEventListener('dblclick', (e) => {
    if (e.target.closest('.record')) return action('openRecord').catch(toast)
    const line = e.target.closest('.tree')
    if (!line || e.target.closest('button')) return
    const row = state.visible[Number(line.dataset.row)]
    if (row.branch) return action('fold', line.dataset.row)
    if (row.conflict || row.sides.some((f) => f?.error)) return toast(row.reason)
    if (row.folder) return
    if (row.sides.includes(null)) return toast('仅一侧存在，无法比较正文')
    openTab('text', { paths: row.sides.map((e) => e.path) }).catch(toast)
  })
  app.addEventListener('contextmenu', (e) => {
    const history = e.target.closest('.record')
    const side = e.target.closest('[data-side]')
    if (!history && !side) {
      if (!e.target.closest('input')) e.preventDefault()
      return
    }
    e.preventDefault()
    app.querySelector('#context')?.remove()
    const node = document.createElement('div')
    node.id = 'context'
    if (history) {
      contextRecord = historyView.record(Number(history.dataset.do.split(':')[1]))
      node.innerHTML = button('forget', '移除此条记录') + button('clear', '清空历史记录…')
    } else {
      const k = Number(side.dataset.side)
      const line = e.target.closest('.tree')
      if (folder && side.classList.contains('pane') && !line) return
      const row = line && state.visible[Number(line.dataset.row)]
      contextPath = row ? row.sides[k]?.path : paths[k]
      if (!contextPath) return
      if (line) selectRow(line)
      // 打开菜单时记住实际路径，后台比较更新可见行后仍使用右键选中的目录。
      contextFolders =
        row?.folder && !row.conflict && !row.sides.some((entry) => entry?.error)
          ? row.sides.map((entry) => entry?.path || '')
          : null
      contextSelection = selectedText()
      const copySelection = contextSelection ? button('copySelection', '复制所选文本') : ''
      node.innerHTML =
        copySelection +
        '<small>' +
        escapeText(nameOf(contextPath)) +
        '</small>' +
        (contextFolders ? directoryActions() : '') +
        button('reveal', '在 Finder 中显示') +
        button('copy', '复制完整路径') +
        button('open', '使用默认应用打开')
    }
    app.append(node)
    node.style.left = Math.min(e.clientX, app.clientWidth - node.offsetWidth - 6) + 'px'
    node.style.top =
      Math.min(e.clientY - app.getBoundingClientRect().top, app.clientHeight - node.offsetHeight - 6) + 'px'
  })

  function blur() {
    closeGroupMenu()
    app.querySelector('#context')?.remove()
    app.querySelector('.dropping')?.remove()
  }
  function reattach() {
    if (state.data) setupCompare()
    refreshPreferences().catch(toast)
  }
  function drop(payload) {
    app.querySelector('.dropping')?.remove()
    if (state.modal || page === 'settings' || payload.type === 'leave' || !payload.position) return
    const side = payload.position.x / devicePixelRatio >= app.clientWidth * state.ratio ? 1 : 0
    if (payload.type === 'drop') return receive(payload.paths, { side }).catch(toast)
    const overlay = document.createElement('div')
    overlay.className = 'dropping'
    overlay.textContent = page === 'home' ? '松开以比较' : '松开以放到' + (side ? '右侧' : '左侧')
    if (page !== 'home')
      overlay.style[side ? 'left' : 'right'] = (side ? state.ratio : 1 - state.ratio) * 100 + '%'
    app.append(overlay)
  }
  setPreferences(cfg)
  applyDisplaySize(cfg.prefs?.display?.displaySize)
  state.rules.text = { ...state.defaults.text }
  if (page === 'settings') {
    state.modal = 'settings'
    app.innerHTML = sharedDialog()
    installDeveloperMenu(tab, state, stopJob)
  } else if (page === 'home') {
    app.innerHTML = historyLayout()
    updateHomeBanners(app, cfg, homeStartup.gitSearchPending)
    historyView = createHistory(app)
    historyView.update(cfg.history)
  } else compare()

  return { blur, reattach, drop, refreshPreferences, inspectChanges, dispose: stopJob }
}
