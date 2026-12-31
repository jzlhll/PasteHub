const textOptions = {
  encoding: ['忽略编码及 BOM 差异', true],
  eol: ['忽略换行符格式差异', true],
  finalNewline: ['忽略文件末尾换行', true],
  trailing: ['忽略行尾空白', true],
  leading: ['忽略行首空白', false],
  blank: ['忽略空行', false],
  icase: ['忽略正文大小写', false],
}

function textRules(saved) {
  return Object.fromEntries(
    Object.entries(textOptions).map(([key, [, value]]) => [key, saved?.[key] ?? value]),
  )
}

const themes = { system: '跟随系统', light: '亮', dark: '暗' }

function applyTheme(theme) {
  document.documentElement.style.colorScheme = theme === 'light' || theme === 'dark' ? theme : ''
}

const displaySizes = [
  { label: '最小', root: 14 },
  { label: '较小', root: 16 },
  { label: '标准', root: 18 },
  { label: '较大', root: 20 },
  { label: '最大', root: 22 },
]

const icons = {
  branch: 'M6 3v12m0 3c0-5 12-2 12-10M21 5a3 3 0 1 1-6 0 3 3 0 1 1 6 0M9 18a3 3 0 1 1-6 0 3 3 0 1 1 6 0',
  folderOutline:
    'M3 6a1.5 1.5 0 0 1 1.5-1.5h5L12 7h7.5A1.5 1.5 0 0 1 21 8.5v9a1.5 1.5 0 0 1-1.5 1.5h-15A1.5 1.5 0 0 1 3 17.5Z',
  fileOutline:
    'M6 4.5A1.5 1.5 0 0 1 7.5 3H14l5 5v11.5a1.5 1.5 0 0 1-1.5 1.5h-10A1.5 1.5 0 0 1 6 19.5ZM14 3v5h5',
  home: 'M3 10l9-7 9 7v10H3zM9 20v-7h6v7',
  close: 'M6 6l12 12M18 6L6 18',
  right: 'M9 5l7 7-7 7',
  left: 'M15 5l-7 7 7 7',
  down: 'M5 9l7 7 7-7',
  up: 'M5 15l7-7 7 7',
  search: 'M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0M15 15l6 6',
  swap: 'M3 7h17l-4-4M21 17H4l4 4',
  filter: 'M3 5h18l-7 8v6l-4 2v-8z',
  copy: 'M9 8h10a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H9a2 2 0 0 1-2-2v-9a2 2 0 0 1 2-2ZM4 16H3a1 1 0 0 1-1-1V5a2 2 0 0 1 2-2h10a1 1 0 0 1 1 1v1',
  tick: 'M4 12l5 5L20 6',
  plus: 'M12 4v16M4 12h16',
  rules:
    'M3 6h7m5 0h6M3 18h12m5 0h1M3 12h2m5 0h11M15 6a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0M10 12a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0M20 18a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0',
  reload: 'M20 10a8.2 8.2 0 1 0-1 7M20 4v6h-6',
  gear: 'M9.5 3l.5-1h4l.8 2.4 2 .9 2.5-.9 2.1 3.3-1.6 2.1.1 3.4 1.6 2.4-2.3 3.6-2.4-.8-2.1 1.1-.7 2.5h-4l-.8-2.5-2.4-1.1-2.2.7-2.2-3.5L4 13.4v-3.2L2.4 8l2.1-3.4 2.5.7 2-.9zM15.5 12a3.5 3.5 0 1 1-7 0 3.5 3.5 0 0 1 7 0',
  list: 'M4 5h16M4 12h16M4 19h16',
  clock: 'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v5l3 2',
}
const ico = (id, n = 16) =>
  `<svg aria-hidden="true" style="width:${n / 16}rem;height:${n / 16}rem" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="${icons[id]}"/></svg>`
const gitTimeIcon = `<span class="git-time" hidden title="本次比较中有文件使用 Git 提交时间">
  <svg role="img" aria-label="使用 Git 提交时间" width="1rem" height="1rem" viewBox="0 0 24 24" fill="white">
    <rect x="3.5" y="3.5" width="17" height="17" rx="2" transform="rotate(45 12 12)" fill="#f05032"/>
    <path d="M7 4l10 10M10.5 7.5V17" stroke="white" stroke-width="2"/>
    <circle cx="10.5" cy="7.5" r="2.1"/><circle cx="17" cy="14" r="2.1"/><circle cx="10.5" cy="17" r="2.1"/>
  </svg>
</span>`
const logo =
  '<img class="logo" width="98" height="98" alt="" src="' +
  new URL('icon.png', document.currentScript.src).href +
  '">'
function glyph(folder, size = 32, pair = false, changed = false) {
  const a = folder
    ? '<path fill="#318bea" d="M2 9q0-3 3-3h8l3 3h11q3 0 3 3v13q0 3-3 3H5q-3 0-3-3Z"/><path fill="#a2e4ff" d="M3 12h26v7H3z"/><rect x="2" y="13" width="28" height="15" rx="2.6" fill="#59b8f6"/><path d="M4 14h24" stroke="#8bd7ff"/>'
    : '<path fill="#ede7ff" stroke="#9d80e7" d="M8 3h10l7 7v17q0 2-2 2H8q-2 0-2-2V5q0-2 2-2Z"/><path fill="#b19aef" d="M18 3v6q0 2 2 2h5Z"/><path d="M11 15h9m-9 4h9m-9 4h6" stroke="#8261d8" stroke-width="1.8" stroke-linecap="round"/>'
  return `<svg aria-hidden="true" style="width:${size / 16}rem;height:${size / 16}rem" viewBox="0 0 ${pair ? '39 39' : '32 32'}">${pair ? '<g opacity=".63" transform="translate(7 0)">' + a + '</g>' : ''}<g transform="translate(0 ${pair ? 6 : 0})">${a}</g>${changed ? '<circle cx="26" cy="25" r="5.5" fill="var(--red)" stroke="var(--paper)" stroke-width="1.7"/>' : ''}</svg>`
}

function escapeText(value) {
  const node = document.createElement('span')
  node.textContent = value
  return node.innerHTML
}
const attr = (s) => escapeText(String(s)).replaceAll('"', '&quot;')
const nameOf = (path) => path.replace(/\/+$/, '').split('/').pop() || '/'
const button = (id, label, cl = '') => `<button data-do="${id}" class="${cl}">${label}</button>`

function scanFooter(finished, count) {
  if (!finished)
    return `<footer class="scan-status">
      <div class="scan-track" role="progressbar" aria-label="文件夹比较进度"></div>
      <span class="grow"></span>${button('cancel', '取消')}
    </footer>`
  const duration = finished.elapsed < 100 ? '不足 0.1 秒' : (finished.elapsed / 1000).toFixed(1) + ' 秒'
  return `<footer class="scan-status">
    <span class="scan-done" role="status">${ico('tick', 15)}比较完成</span>
    <span>已处理 ${count.toLocaleString('zh-CN')} 项 · 用时 ${duration}</span>
    <span class="quiet" id="message" title="完成时间">${finished.time}</span>
  </footer>`
}

function updateScanProgress(footer, compared, total, waitingForGit = false) {
  const label = footer.querySelector('.grow')
  if (!compared) {
    label.textContent = '正在列出目录 · 已发现 ' + total.toLocaleString('zh-CN') + ' 项'
    return
  }
  const track = footer.querySelector('.scan-track')
  if (waitingForGit && compared === total) {
    track.removeAttribute('aria-valuenow')
    track.style.removeProperty('--progress')
    label.textContent = '正在查询 Git 提交时间 · 已处理 ' + compared.toLocaleString('zh-CN') + ' 项'
    return
  }
  track.setAttribute('aria-valuemax', total)
  track.setAttribute('aria-valuenow', compared)
  track.style.setProperty('--progress', compared / total)
  label.textContent =
    '正在校验文本 · ' +
    compared.toLocaleString('zh-CN') +
    ' / ' +
    total.toLocaleString('zh-CN') +
    ' 项'
}

function pathField(folder, path, side) {
  const label = path || (folder ? '选择或拖入文件夹' : '选择或拖入文件')
  const copy = path
    ? `<button class="path-copy" data-do="copyPath:${side}" title="复制完整路径" aria-label="复制完整路径">${ico('copy', 15)}</button>`
    : ''
  return `<div class="path" data-side="${side}">
    <button class="path-choose" data-do="choose:${side}" title="${attr(path)}">
      ${glyph(folder, 19)}<span class="ell">${escapeText(label)}</span>${ico('down', 14)}
    </button>${copy}
  </div>`
}

function markPathCopied(control) {
  clearTimeout(control.copyTimer)
  control.classList.add('copied')
  control.title = '已复制'
  control.innerHTML = ico('tick', 15)
  control.copyTimer = setTimeout(() => {
    control.classList.remove('copied')
    control.title = '复制完整路径'
    control.innerHTML = ico('copy', 15)
  }, 1200)
}

function directoryActions() {
  return button('compareNew', '在新标签页比较') + button('compareHere', '在当前标签页比较') + '<hr>'
}

function historyRecord(action, folder, [left, right], time) {
  const hint = attr([left, right, time].join('\n'))
  return `<button data-do="${action}" class="record" title="${hint}">
    ${glyph(folder, 16)}
    <span class="ell">${escapeText(nameOf(left))}</span>
    <span class="record-link">&lt;---&gt;</span>
    <span class="ell">${escapeText(nameOf(right))}</span>
  </button>`
}

function toggle(set, v) {
  if (set.has(v)) set.delete(v)
  else set.add(v)
}

function createControls(app, state) {
  function applyDisplaySize(level) {
    const size = Number.isInteger(level) && displaySizes[level - 1] ? level : 3
    state.settings.displaySize = size
    document.documentElement.style.fontSize = displaySizes[size - 1].root + 'px'
    const radio = app.querySelector(`[name="displaySize"][value="${size}"]`)
    if (radio) radio.checked = true
  }

  function displaySizeOptions() {
    const options = displaySizes.map(
      ({ label }, index) =>
        `<label><input type="radio" name="displaySize" value="${index + 1}" ${state.settings.displaySize === index + 1 ? 'checked' : ''}>${label}</label>`,
    )
    return (
      '<h3>界面大小</h3><div class="seg display-size" role="radiogroup" aria-label="界面大小">' +
      options.join('') +
      '</div>'
    )
  }

  function groupTrigger() {
    const title = state.activeGroup ? escapeText(state.activeGroup.name) : '不过滤'
    return (
      '<button class="group-trigger" data-do="groups" aria-expanded="false" aria-description="切换名称过滤组合">' +
      ico('filter', 16) +
      '<span class="ell">' +
      title +
      '</span>' +
      ico('down', 13) +
      '</button>'
    )
  }

  const check = (key, name, on, toggle = false) =>
    `<label>${toggle ? name + '<span class="grow"></span>' : ''}<input type="checkbox" name="${key}" ${on ? 'checked' : ''} class="${toggle ? 'switch' : ''}">${toggle ? '' : name}</label>`
  function select(key, name, options) {
    const choices = options.map(
      ([value, label]) =>
        `<option value="${value}" ${state.settings[key] === value ? 'selected' : ''}>${label}</option>`,
    )
    return `<label>${name}<span class="grow"></span><select name="${key}">${choices.join('')}</select></label>`
  }
  function describeGroup(group) {
    const mode = group.mode === 'include' ? '仅显示' : '排除'
    const detail = group.entries.map((p) => p.name + (p.kind === 'folder' ? '/' : '')).join('、')
    return (
      '<span class="group-description"><b>' +
      escapeText(group.name) +
      '</b><small>' +
      mode +
      ' · ' +
      escapeText(detail) +
      '</small></span>'
    )
  }
  function closeGroupMenu() {
    app.querySelector('#filter-menu')?.remove()
    app.querySelector('.group-trigger')?.setAttribute('aria-expanded', 'false')
  }
  function showGroupMenu() {
    const trigger = app.querySelector('.group-trigger')
    const menu = document.createElement('div')
    menu.id = 'filter-menu'
    const pick = (group, i) =>
      button(
        'useGroup:' + i,
        '<span class="tick">' +
          (state.activeGroup?.id === group?.id ? ico('tick', 16) : '') +
          '</span>' +
          (group ? describeGroup(group) : '不过滤'),
        state.activeGroup?.id === group?.id ? 'picked' : '',
      )
    menu.innerHTML =
      '<div class="caption">选择过滤组合</div>' +
      pick(null, -1) +
      state.groups.map(pick).join('') +
      '<hr>' +
      button('newGroup', ico('plus') + '新建组合…') +
      button('manageGroups', ico('rules') + '管理组合…')
    app.append(menu)
    const rect = trigger.getBoundingClientRect(),
      frame = app.getBoundingClientRect()
    menu.style.left =
      Math.min(frame.width - menu.offsetWidth - 8, Math.max(8, rect.right - frame.left - menu.offsetWidth)) +
      'px'
    menu.style.top = rect.bottom - frame.top + 6 + 'px'
    trigger.setAttribute('aria-expanded', 'true')
  }
  function groupManager() {
    const rows = state.groups.map(
      (g, i) =>
        '<div class="row">' +
        describeGroup(g) +
        button('editGroup:' + i, '编辑') +
        button('copyGroup:' + i, '复制') +
        button('deleteGroup:' + i, '删除', 'remove-group') +
        '</div>',
    )
    return (
      '<h2>名称过滤组合</h2><p class="intro">保存常用的目录和文件规则，在不同仓库间复用。</p>' +
      (rows.length ? '<div class="box">' + rows.join('') + '</div>' : '<div class="masks"></div>') +
      '<div class="actions">' +
      button('newGroup', ico('plus', 14) + '新建组合', 'action') +
      button('close', '完成', 'action primary') +
      '</div>'
    )
  }
  function editor() {
    const { source, copy } = state.editingGroup
    const value = source ? source.name + (copy ? ' 副本' : '') : ''
    const name = escapeText(value).replaceAll('"', '&quot;')
    const isNew = !source || copy
    const filters = source || { mode: 'exclude', entries: [] }
    const saveLabel = isNew ? '保存并使用' : '保存'
    return (
      '<h2>' +
      (isNew ? '新建过滤组合' : '编辑过滤组合') +
      '</h2><p class="intro">' +
      (isNew ? '为一组目录和文件规则命名，方便在文件夹比较时切换。' : '保存后请重新选择该组合以应用修改。') +
      '</p>' +
      '<label class="group-name">组合名称<input name="groupName" value="' +
      name +
      '" placeholder="例如 Kotlin 源码"></label>' +
      filterPanel(filters) +
      '<div class="actions">' +
      button('cancelGroup', '取消', 'action') +
      button('saveGroup', saveLabel, 'action primary') +
      '</div>'
    )
  }
  function textChecks(rules) {
    return Object.entries(textOptions)
      .map(([key, [label]]) => check(key, label, rules[key]))
      .join('')
  }

  function folderSettings() {
    const d = state.defaults.folder
    return `<h3>文件夹比较</h3>
      <div class="box">
        ${check('ignore', '忽略名称大小写', d.ignore, true)}
        <label>时间容差<span class="grow"></span><input type="number" name="tolerance" min="0" step="1" value="${Number(d.tolerance)}"> 秒</label>
      </div>
      <p class="footnote">按文本内容判断差异。正文不同时，时间差超过容差则标红较新侧，否则两侧标红。超过 10 MB 的文件跳过自动校验。</p>`
  }

  function filterPanel(filters) {
    const choices = [
      ['exclude', '排除'],
      ['include', '仅显示'],
    ]
    return `<div class="filters">
      <div class="filter-title"><strong>过滤方式</strong><div class="seg" role="radiogroup" aria-label="名称过滤方式">
        ${choices.map(([mode, title]) => '<label><input type="radio" name="filterMode" value="' + mode + '" ' + (filters.mode === mode ? 'checked' : '') + '>' + title + '</label>').join('')}
      </div></div>
      <fieldset>
        <div class="masks">${maskOptions(filters)}</div>
        <div class="row add-pattern">
          <label class="mask-kind">
            ${glyph(true, 18)}<span aria-hidden="true">目录</span>${ico('down', 13)}
            <select name="maskKind" aria-label="规则类型"><option value="folder">目录</option><option value="file">文件</option></select>
          </label>
          <input name="mask" placeholder="目录名称或通配符，例如 build" aria-label="名称或通配符">
          ${button('addMask', '添加', 'action')}
        </div>
      </fieldset>
      <p class="footnote" aria-live="polite">${filterHint(filters)}</p>
    </div>`
  }
  function filterHint({ mode, entries }) {
    if (!entries.length) return '先选择目录或文件，再添加名称或通配符。'
    return (
      '共 ' +
      entries.length +
      ' 项 · ' +
      (mode === 'exclude'
        ? '跳过匹配的文件和整个文件夹。'
        : '显示任一规则匹配的文件和文件夹内容，保留父路径。')
    )
  }
  function maskOptions({ entries }) {
    return entries
      .map(({ kind, name }) => {
        const dir = kind === 'folder'
        const type = dir ? '目录' : '文件'
        return `<div class="mask-item" data-kind="${attr(kind)}">
          ${glyph(dir, 17)}<span title="${attr(name)}">${escapeText(name)}</span>
          <button class="remove" data-do="removeMask" aria-label="移除${type}规则 ${attr(name)}">
            <svg aria-hidden="true" width="14" height="14" viewBox="0 0 10 10"><path d="M2 2L8 8M8 2L2 8" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>
          </button>
        </div>`
      })
      .join('')
  }
  function filtersFromForm() {
    const mode = app.querySelector('[name=filterMode]:checked').value
    const entries = Array.from(app.querySelectorAll('.mask-item'), (item) => ({
      kind: item.dataset.kind,
      name: item.querySelector('span').textContent,
    }))
    return { mode, entries }
  }
  function addMask() {
    const input = app.querySelector('[name=mask]')
    if (!input || input.matches(':disabled')) return true
    const value = input.value.trim()
    if (!value) return true
    if (value.includes('/')) {
      input.setCustomValidity('请填写单个名称，不含路径分隔符')
      input.reportValidity()
      return false
    }
    const filters = filtersFromForm()
    const kind = app.querySelector('[name=maskKind]').value
    const name = value.normalize('NFC')
    let entry = filters.entries.find((item) => item.kind === kind && item.name.normalize('NFC') === name)
    if (!entry) {
      entry = { kind, name: value }
      filters.entries.push(entry)
    }
    const list = app.querySelector('.masks')
    list.innerHTML = maskOptions(filters)
    list.children[filters.entries.indexOf(entry)].scrollIntoView({ block: 'nearest' })
    input.value = ''
    rulesForm()
    return true
  }

  function rulesForm() {
    if (state.modal !== 'editor') return
    const filters = filtersFromForm()
    app.querySelector('.filters .footnote').textContent = filterHint(filters)
    const missing = !filters.entries.length && !app.querySelector('[name=mask]').value.trim()
    app.querySelector('[data-do=saveGroup]').disabled =
      missing || !app.querySelector('[name=groupName]').value.trim()
  }
  function changeSetting(field) {
    const { name, type, checked } = field
    if (name === 'theme') {
      state.settings.theme = field.value
      return applyTheme(field.value)
    }
    if (name === 'displaySize') return applyDisplaySize(Number(field.value))
    const d = state.defaults.folder
    if (name === 'useGitTime') state.useGitTime = checked
    else if (name === 'ignore') d.ignore = checked
    else if (name === 'tolerance') {
      if (field.value && field.validity.valid) d.tolerance = field.valueAsNumber
    } else state.settings[name] = type === 'checkbox' ? checked : Number(field.value)
  }

  function updateFilterField(e) {
    if (['mask', 'groupName'].includes(e.target.name)) e.target.setCustomValidity('')
    if (e.target.name === 'maskKind') {
      const dir = e.target.value === 'folder'
      const kind = e.target.closest('.mask-kind')
      kind.querySelector('svg').outerHTML = glyph(dir, 18)
      kind.querySelector('span').textContent = e.target.selectedOptions[0].textContent
      app.querySelector('[name=mask]').placeholder = dir
        ? '目录名称或通配符，例如 build'
        : '文件名或通配符，例如 *.log'
    }
  }

  function sharedDialog() {
    const mode = state.modal
    if (!mode) return ''
    let content = ''
    if (mode === 'settings') {
      const s = state.settings
      const amounts = [10, 30, 50, 100].map((n) => [n, n + ' 条'])
      content = `<h2>设置</h2>
      <div class="box">${select('theme', '外观', Object.entries(themes))}</div>
      ${displaySizeOptions()}
      <h3>最近比较</h3><div class="box">${check('history', '记录最近比较', s.history, true)}${select('amount', '最多保留', amounts)}</div>
      <p class="footnote">仅在本机保存路径和比较时间，不保存文件内容。</p>
      <h3>Git</h3>
      <div class="box">
        ${check('useGitTime', '使用 Git 提交时间', state.useGitTime, true)}
        <div class="row git-path">
          <label for="git-path">可执行文件路径</label>
          <input class="grow" id="git-path" name="gitPath" type="text" spellcheck="false"
            value="${attr(state.gitPath || '')}" placeholder="输入 Git 的完整路径" aria-describedby="git-help">
          ${button('chooseGit', '选择…', 'action')}
        </div>
      </div>
      <p class="footnote" id="git-help">开启后，无本地改动的已跟踪文件使用提交时间，其余文件使用磁盘时间。</p>
      <p class="footnote hot" id="git-error" role="alert" hidden></p>
      ${folderSettings()}
      <h3>文本显示</h3><div class="box">${check('numbers', '显示行号', s.numbers, true)}${check('overview', '显示差异概览', s.overview, true)}</div>`
    } else if (mode === 'manager') {
      content = groupManager()
    } else if (mode === 'editor') {
      content = editor()
    } else if (mode === 'deleteGroup') {
      content =
        '<h2>删除过滤组合？</h2><p class="intro">将从列表移除「' +
        escapeText(state.editingGroup.source.name) +
        '」，保留所有源文件。</p><div class="actions">' +
        button('manageGroups', '取消', 'action') +
        button('confirmDelete', '删除', 'action primary') +
        '</div>'
    } else if (mode === 'clear') {
      content =
        '<h2>清空历史记录？</h2><p class="intro">仅移除最近比较记录，原文件和文件夹会保留。</p><div class="actions">' +
        button('close', '取消', 'action') +
        button('erase', '清空记录', 'action primary') +
        '</div>'
    } else {
      content = `<div class="row">${glyph(false, 31, true)}<h2>文本比较规则</h2></div>
      <p class="intro">仅影响差异标记，显示和复制时保留原文。</p>
      <div class="box">${textChecks(state.rules.text)}</div>
      <label class="row remember"><input name="remember" type="checkbox">同时设为默认规则，更新文件夹比较</label>
      <div class="actions">${button('reset', '恢复默认', 'plain')}<span class="grow"></span>${button('close', '取消', 'action')}${button('apply', '应用', 'action primary')}</div>`
    }
    if (mode === 'settings') return `<section class="sheet settings">${content}</section>`
    return `<div class="shade"><section role="dialog" aria-modal="true" class="sheet ${mode === 'manager' ? mode : ''}">${content}</section></div>`
  }

  return {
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
  }
}
