const byteLabel = (n) => n.toLocaleString('zh-CN')
const pad = (n) => String(n).padStart(2, '0')
function dateTime(time) {
  const d = new Date(time)
  return (
    pad(d.getMonth() + 1) +
    '-' +
    pad(d.getDate()) +
    ' ' +
    pad(d.getHours()) +
    ':' +
    pad(d.getMinutes()) +
    ':' +
    pad(d.getSeconds())
  )
}
// 每个标签保留独立的比较结果、选中行和滚动位置。
function createComparison(tab, state, groupTrigger, showNotice) {
  const { app, paths } = tab
  const folder = tab.page === 'folder'
  let blocks = []
  function filterRows() {
    state.visible = []
    function visit(children) {
      for (const row of children) {
        if (row.excluded || (state.filter && row.status === 'same')) continue
        state.visible.push(row)
        if (row.branch && state.expanded.has(row.key)) visit(row.children)
      }
    }
    visit(state.data.roots)
    state.data.structureChanged = false
  }
  function prepareText() {
    for (const f of state.data.files) {
      if (f.lines) continue
      const lines = f.content.split(/(\r\n|\r|\n)/)
      f.lines = []
      f.ends = []
      const formats = new Set()
      for (let i = 0; i < lines.length; i += 2) {
        if (lines[i + 1] === undefined && !lines[i]) break
        f.lines.push(lines[i])
        f.ends.push(lines[i + 1] || '')
        if (lines[i + 1]) formats.add({ '\n': 'LF', '\r\n': 'CRLF', '\r': 'CR' }[lines[i + 1]])
      }
      f.format = Array.from(formats).join('/') || '无换行'
    }
    const view = textView(state.data.rows, state.filter, state.expanded, state.data.newline)
    blocks = view.blocks
    state.visible = view.visible
  }
  function changeTextView(folded, start) {
    const prior = anchor()
    if (start != null) toggle(state.expanded, start)
    else {
      state.filter = folded
      state.expanded.clear()
    }
    if (state.data) {
      prepareText()
      restoreAnchor(prior)
    }
    setupCompare()
  }
  function folderCell(row, k, i) {
    const entry = row.sides[k]
    if (!entry) return ''
    const s = row.status
    const color =
      s === 'pending' || s === 'same'
        ? s
        : s === 'error' || s === 'conflict'
          ? 'warn'
          : s === 'left' || s === 'right'
            ? 'lone'
            : s === 'leftNew' || s === 'rightNew'
              ? k === Number(s === 'rightNew')
                ? 'hot'
                : 'old'
              : s === 'content' || s === 'size' || s === 'different'
                ? 'hot'
                : ''
    const directory = entry.kind === 'folder'
    const icon =
      s === 'same'
        ? ico(directory ? 'folderOutline' : 'fileOutline', 17)
        : glyph(directory, 17, false, row.folder && s !== 'pending' && s !== 'error')
    const arrow = row.branch
      ? button('fold:' + i, ico(state.expanded.has(row.key) ? 'down' : 'right', 13), 'arrow')
      : '<i class="arrow"></i>'
    return (
      '<div class="side ' +
      color +
      '" title="' +
      attr(entry.path + (entry.target ? ' → ' + entry.target : '') + ' · ' + row.reason) +
      '">' +
      '<span class="name" style="padding-left:' +
      row.depth +
      'rem">' +
      arrow +
      icon +
      '<span>' +
      escapeText(entry.name) +
      '</span></span><span>' +
      (s === 'pending' ? '' : entry.error ? '—' : byteLabel(row.bytes[k])) +
      '</span><span>' +
      (s === 'pending' ? '' : entry.time ? dateTime(entry.time) : '—') +
      '</span></div>'
    )
  }
  function syntax(s) {
    return escapeText(s).replace(
      /\b(const|let|var|fun|func|fn|class|import|export|return|if|else|for|while|in|of|val|def|pub|struct|type|interface|private|public|async|await|from|use|true|false|null|[A-Z][a-zA-Z0-9_]+)\b/g,
      (word) => '<span class="' + (/^[A-Z]/.test(word) ? 'type' : 'kw') + '">' + word + '</span>',
    )
  }
  function textCell(row, k) {
    if (row.start != null) return textFold(row, state.settings.numbers)
    const n = row[k]
    const number = state.settings.numbers ? '<span class="ln">' + (n === null ? '' : n + 1) + '</span>' : ''
    if (n === null) return '<div class="blank">' + number + '</div>'
    const text = state.data.files[k].lines[n]
    const changed = row[2]
    const spans = row[3]?.[k]
    let html = ''
    if (!changed) html = text.length > 8192 ? escapeText(text) : syntax(text)
    else if (!spans) html = '<span class="single">' + escapeText(text) + '</span>'
    else {
      let start = 0
      for (const [a, b] of spans) {
        html += syntax(text.slice(start, a)) + '<mark>' + escapeText(text.slice(a, b)) + '</mark>'
        start = b
      }
      html += syntax(text.slice(start))
    }
    const file = state.data.files[k]
    const ending = file.ends[n]
    if (state.data.newline && n === file.lines.length - 1 && !ending)
      html += '<small class="eof">无末尾换行</small>'
    if (!state.rules.text.eol && ending && (changed || (state.data.newline && n === file.lines.length - 1))) {
      const other = state.data.files[1 - k].ends[row[1 - k]]
      if (other && other !== ending)
        html += '<small class="eof">' + { '\n': 'LF', '\r': 'CR', '\r\n': 'CRLF' }[ending] + '</small>'
    }
    return (
      '<div class="' +
      (changed ? 'edit' : '') +
      '">' +
      number +
      '<span class="source" data-line="' +
      n +
      '">' +
      html +
      '</span></div>'
    )
  }
  function textStatusBar() {
    return (
      '<footer><span class="' +
      (blocks.length || state.data.encoding_diff ? 'hot' : '') +
      '">' +
      (blocks.length ? blocks.length + ' 处差异' : state.data.encoding_diff ? '' : '按当前规则文本相同') +
      (state.data.encoding_diff ? (blocks.length ? ' · ' : '') + '编码不同' : '') +
      '</span>' +
      '<span>左侧 ' +
      state.data.files[0].lines.length +
      ' 行</span><span>右侧 ' +
      state.data.files[1].lines.length +
      ' 行</span><span>只读</span></footer>'
    )
  }
  function refreshScanProgress() {
    const footer = app.querySelector('.scan-status')
    const { compared, rows, rules, finished } = state.data
    if (!finished) {
      updateScanProgress(footer, compared, rows.length, rules.smart)
    } else if (footer.querySelector('.scan-track')) {
      footer.outerHTML = scanFooter(finished, compared)
      app.querySelector('.scan-status').classList.add('just-finished')
    }
  }
  function pathBar() {
    return (
      '<div class="paths pair">' +
      paths.map((path, side) => pathField(folder, path, side)).join('') +
      '</div>'
    )
  }
  function metadata() {
    if (folder)
      return (
        '<div class="pair columns">' +
        [0, 1]
          .map(
            () => '<div class="side"><span>名称</span><span>大小（字节）</span><span>修改时间</span></div>',
          )
          .join('') +
        '</div>'
      )
    return (
      '<div class="metadata pair">' +
      state.data.files
        .map(
          (f, k) =>
            '<div class="row" data-side="' +
            k +
            '">' +
            dateTime(f.stamp.time) +
            '　' +
            byteLabel(f.stamp.size) +
            ' 字节<span class="grow"></span>' +
            (state.data.encoding_diff ? '<span class="hot">' + f.encoding + '</span>' : f.encoding) +
            '　' +
            f.format +
            '</div>',
        )
        .join('') +
      '</div>'
    )
  }
  function setupCompare() {
    const mode = folder
      ? '<div class="seg">' +
        button('all', '全部', state.filter ? '' : 'on') +
        button('diff', '仅差异', state.filter ? 'on' : '') +
        '</div>' +
        groupTrigger()
      : textFoldSwitch(state.filter) + button('rules', ico('rules') + '规则')
    const toolbar =
      '<header>' +
      '<h1>' +
      (folder ? (state.defaults.folder.smart ? '智能文本比较' : '快速比较') : '文件比较') +
      '</h1>' +
      mode +
      button('swap', ico('swap') + '交换') +
      button('reload', ico('reload') + '重载') +
      '</header>'
    let body =
      '<div class="wait">' +
      (state.busy
        ? '正在比较…'
        : paths.every(Boolean)
          ? '点击重载重新比较'
          : '选择或拖入' + (folder ? '文件夹' : '文件')) +
      '</div>'
    if (state.data) {
      if (folder) filterRows()
      const pane = (k) => '<div class="pane" data-side="' + k + '"><div class="space"></div></div>'
      body =
        metadata() +
        '<div class="workspace ' +
        (folder ? 'directory' : 'code') +
        '">' +
        pane(0) +
        '<div class="gutter" role="separator" aria-orientation="vertical" aria-label="调整左右宽度"></div>' +
        pane(1) +
        (!folder && state.settings.overview
          ? '<canvas class="overview" title="点击定位差异"></canvas>'
          : '') +
        '</div>' +
        (folder ? scanFooter(state.busy ? null : state.data.finished, state.data.compared) : textStatusBar())
    }
    const overlay = app.querySelector('.shade')
    tab.resize = null
    tab.refreshFolder = null
    app.innerHTML = toolbar + pathBar() + '<div id="notice"></div>' + body
    if (overlay) {
      for (const el of app.children) el.inert = true
      app.append(overlay)
    }
    setRatio()
    if (folder && state.data && !state.data.finished) refreshScanProgress()
    if (state.data && app.isConnected) mountPanes()
    showNotice()
  }
  function setRatio() {
    app.style.setProperty('--left', state.ratio * 100 + '%')
  }
  function rowHeight() {
    return Math.round(((folder ? 29 : 23) * displaySizes[state.settings.displaySize - 1].root) / 16)
  }
  function anchor() {
    const i = Math.floor(state.position.top / rowHeight())
    const offset = state.position.top % rowHeight()
    const row = state.visible[i]
    if (!row) return
    if (folder) return { key: row.key, offset }
    const line = row.start == null ? row : state.data.rows[row.start]
    const side = line[0] == null ? 1 : 0
    return { key: line[side], side, offset, marker: row.start != null }
  }
  function restoreAnchor(a) {
    if (!a || a.key == null) return
    const i = state.visible.findIndex((row) => {
      if (folder) return row.key === a.key
      if (row.start == null) return row[a.side] === a.key
      if (row.open && !a.marker) return false
      const rows = state.data.rows
      return rows[row.start][a.side] <= a.key && a.key <= rows[row.stop - 1][a.side]
    })
    if (i >= 0) state.position.top = i * rowHeight() + a.offset
    return i >= 0
  }
  function mountPanes() {
    const workspace = app.querySelector('.workspace')
    const panes = Array.from(workspace.querySelectorAll('.pane'))
    const gutter = workspace.querySelector('.gutter')
    const height = rowHeight()
    let count = state.visible.length
    workspace.style.setProperty('--lh', height + 'px')
    if (!folder) {
      const lines = Math.max(...state.data.files.map((file) => file.lines.length))
      workspace.style.setProperty('--digits', String(lines).length)
    }
    let first = -1,
      end = 0
    function draw() {
      const start = Math.max(0, Math.floor(state.position.top / height) - 12)
      const limit = Math.min(count, Math.ceil((state.position.top + workspace.clientHeight) / height) + 12)
      if (first === start && end === limit) return
      first = start
      end = limit
      const rows = state.visible.slice(start, limit)
      for (const [k, p] of panes.entries()) {
        const space = p.firstChild
        space.style.paddingTop = start * height + 'px'
        if (folder) {
          // 保留未变化的行节点，后台进度更新不会打断双击或点按展开箭头。
          while (space.childElementCount > rows.length) space.lastElementChild.remove()
          rows.forEach((row, j) => {
            const i = start + j
            let node = space.children[j]
            if (!node) {
              node = document.createElement('div')
              space.append(node)
            }
            const old = node.rendered
            if (old?.row === row && old.index === i && old.status === row.status && old.branch === row.branch)
              return
            node.rendered = { row, index: i, status: row.status, branch: row.branch }
            node.dataset.row = i
            node.className = state.selected === row.key ? 'tree chosen' : 'tree'
            node.innerHTML = folderCell(row, k, i)
          })
        } else {
          space.innerHTML = rows
            .map(
              (row, j) => '<div data-row="' + (start + j) + '" class="line">' + textCell(row, k) + '</div>',
            )
            .join('')
        }
        if (!count && !state.busy)
          space.innerHTML = '<div class="empty">' + (folder ? '无匹配条目' : '空文件') + '</div>'
        space.style.minWidth = Math.max(space.scrollWidth, space.clientWidth) + 'px'
      }
    }
    for (const [k, p] of panes.entries()) {
      p.firstChild.style.height = count * height + 'px'
      p.scrollTop = state.position.top
      p.addEventListener('scroll', () => {
        if (!workspace.isConnected) return
        state.position.x[k] = p.scrollLeft
        if (Math.abs(state.position.top - p.scrollTop) < 0.5) return
        state.position.top = p.scrollTop
        panes[1 - k].scrollTop = state.position.top
        draw()
      })
    }
    state.position.top = panes[0].scrollTop
    draw()
    panes.forEach((p, k) => (p.scrollLeft = state.position.x[k]))
    gutter.onpointerdown = (e) => {
      gutter.setPointerCapture(e.pointerId)
      gutter.onpointermove = (m) => {
        state.ratio = Math.max(0.25, Math.min(0.75, m.clientX / workspace.clientWidth))
        setRatio()
      }
      gutter.onlostpointercapture = () => {
        gutter.onpointermove = null
        config('frame', { page: tab.page, frame: { ratio: state.ratio } }).catch(toast)
        setupCompare()
      }
    }
    if (folder) {
      // 增量更新虚拟列表，保留工具栏、弹窗以及正在操作的滚动容器。
      tab.refreshFolder = (prior) => {
        const current = anchor()
        if (state.data.structureChanged || state.filter) {
          filterRows()
          if (state.position.top || !prior) restoreAnchor(current)
        }
        const restored = prior && !state.position.top && restoreAnchor(prior)
        count = state.visible.length
        for (const pane of panes) {
          pane.firstChild.style.height = count * height + 'px'
          pane.scrollTop = state.position.top
        }
        state.position.top = panes[0].scrollTop
        first = -1
        draw()
        refreshScanProgress()
        return restored
      }
    }
    const rail = workspace.querySelector('canvas')
    function drawOverview() {
      if (!rail || rail.height === workspace.clientHeight) return
      rail.height = workspace.clientHeight
      const ctx = rail.getContext('2d')
      ctx.fillStyle = '#ed4957'
      for (const i of blocks) ctx.fillRect(2, Math.floor((i * rail.height) / count), 9, 3)
    }
    if (rail) {
      rail.width = 13
      rail.height = 0
      drawOverview()
      rail.onclick = (e) => {
        if (!blocks.length) return
        const target = (e.offsetY * count) / rail.clientHeight
        const index = blocks.reduce((a, b) => (Math.abs(b - target) < Math.abs(a - target) ? b : a))
        panes[0].scrollTop = Math.max(0, index * height - workspace.clientHeight / 3)
      }
    }
    tab.resize = () => {
      if (!workspace.isConnected) return
      draw()
      drawOverview()
    }
  }
  function reverseComparison() {
    paths.reverse()
    state.position.x.reverse()
    if (!state.data) return
    if (folder) {
      for (const row of state.data.rows) row.sides.reverse()
      state.data.recalculate()
    } else {
      state.data.files.reverse()
      for (const row of state.data.rows) {
        const left = row[0]
        row[0] = row[1]
        row[1] = left
        row[3]?.reverse()
      }
      prepareText()
    }
  }

  // 使用原始行范围重建选区，去掉行号、斜纹占位和末尾换行提示。
  function selectedText() {
    const selection = window.getSelection()
    if (!selection?.rangeCount || !state.data?.files) return ''
    const range = selection.getRangeAt(0)
    const parent =
      range.startContainer.nodeType === Node.ELEMENT_NODE
        ? range.startContainer
        : range.startContainer.parentElement
    const pane = parent?.closest('.pane')
    if (!pane || !pane.contains(range.endContainer)) return ''
    const file = state.data.files[Number(pane.dataset.side)]
    const sources = Array.from(pane.querySelectorAll('.source')).filter((el) => range.intersectsNode(el))
    if (!sources.length) return ''
    const start = sources[0],
      end = sources.at(-1)
    const first = Number(start.dataset.line),
      last = Number(end.dataset.line)
    function offset(el, node, col, fallback) {
      if (!el.contains(node)) return fallback
      const prefix = document.createRange()
      prefix.selectNodeContents(el)
      prefix.setEnd(node, col)
      return prefix.toString().length
    }
    const a = offset(start, range.startContainer, range.startOffset, 0)
    const b = offset(end, range.endContainer, range.endOffset, file.lines[last].length)
    if (first === last) return file.lines[first].slice(a, b)
    let value = file.lines[first].slice(a) + file.ends[first]
    for (let i = first + 1; i < last; i++) value += file.lines[i] + file.ends[i]
    return value + file.lines[last].slice(0, b)
  }
  app.addEventListener('copy', (e) => {
    const value = selectedText()
    if (!value) return
    e.preventDefault()
    e.clipboardData.setData('text/plain', value)
  })

  return {
    prepareText,
    changeTextView,
    setupCompare,
    rowHeight,
    anchor,
    restoreAnchor,
    reverseComparison,
    selectedText,
  }
}
