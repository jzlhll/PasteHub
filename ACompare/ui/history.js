function historyLayout(folderAction = 'folder', textAction = 'text') {
  return `<div class="launch">
    <div class="launch-bar row">
      ${logo}<h1>ACompare</h1>
      <div class="launch-actions row">
        ${button(folderAction, glyph(true, 22, true) + '文件夹比较', 'new')}
        ${button(textAction, glyph(false, 22, true) + '文件比较', 'new')}
      </div>
    </div>
    <div class="home-banners" aria-live="polite"></div>
    <section class="recent">
      <div class="row"><h2 class="grow">最近比较</h2>
        <label class="search">${ico('search', 15)}<input type="search" placeholder="搜索记录" aria-label="搜索记录"></label>
      </div>
      <div id="records"></div>
    </section>
    <section class="history-preview" aria-label="比较详情" aria-live="polite"></section>
  </div>`
}

function emptyPreview(title, hint) {
  return `<div class="history-empty">
    <div class="compare-art" aria-hidden="true"></div>
    <h2>${title}</h2>
    <p>${hint}</p>
  </div>`
}

// 按路径分段，突出两端公共部分之间的差异。展示和复制都保留完整路径。
function historyPreview({ page, paths, time }) {
  const folder = page === 'folder'
  const [left, right] = paths.map(nameOf)
  const title = left === right ? left : left + ' <---> ' + right
  const parts = paths.map((path) => path.split('/'))
  const limit = Math.min(parts[0].length, parts[1].length)
  let start = 0,
    end = 0
  while (start < limit && parts[0][start] === parts[1][start]) start++
  while (end < limit - start && parts[0].at(-end - 1) === parts[1].at(-end - 1)) end++
  const rows = parts.map((segments, side) => {
    const label = side ? '右侧' : '左侧'
    const path = segments
      .map((part, i) =>
        i >= start && i < segments.length - end
          ? '<strong>' + escapeText(part) + '</strong>'
          : escapeText(part),
      )
      .join('/')
    return `<div class="history-path">
      <div class="row"><span class="grow">${label}</span>
        <button data-do="copyPath:${side}" title="复制完整路径" aria-label="复制${label}完整路径">${ico('copy', 15)}</button>
      </div>
      <div class="full-path">${path}</div>
    </div>`
  })
  return `<h2 class="row">${glyph(folder, 23)}<span>${escapeText(title)}</span></h2>
    <div class="history-time">${new Date(time).toLocaleString('zh-CN')}</div>
    <div class="history-paths">${rows.join('')}</div>
    ${button('openRecord', '打开比较', 'action primary')}`
}

function createHistory(app, collapsed = new Set()) {
  let records = [],
    selected
  const day = (d) => Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()) / 86400000
  function select(index) {
    const list = app.querySelector('#records')
    list.querySelector('[aria-current]')?.removeAttribute('aria-current')
    selected = records[index] ?? null
    const preview = app.querySelector('.history-preview')
    if (selected) {
      list.querySelector(`[data-do="record:${index}"]`).setAttribute('aria-current', 'true')
      preview.innerHTML = historyPreview(selected)
    } else if (list.querySelector('.group')) {
      preview.innerHTML = emptyPreview('选择比较记录', '单击预览完整路径，双击直接打开')
    } else {
      preview.innerHTML = emptyPreview('开始新的比较', '拖入两个文件夹或两个文本文件')
    }
    preview.scrollTop = 0
  }
  function update(items = records) {
    records = items
    const launch = app.querySelector('.launch')
    if (!records.length && launch.classList.contains('no-history')) return
    const search = launch.querySelector('[type=search]')
    const actions = launch.querySelector('.launch-actions')
    // 搜索无结果或日期分组全部收起时，仍保留左栏。
    launch.classList.toggle('no-history', !records.length)
    if (!records.length) {
      selected = undefined
      collapsed.clear()
      search.value = ''
      launch.querySelector('#records').replaceChildren()
      const preview = launch.querySelector('.history-preview')
      preview.innerHTML = emptyPreview('开始比较', '拖入两个文件夹或两个文本文件')
      preview.scrollTop = 0
      preview.querySelector('.history-empty').append(actions)
      return
    }
    if (!actions.closest('.launch-bar')) launch.querySelector('h1').after(actions)
    const query = search.value.toLowerCase()
    const days = ['今天', '昨天', '7天内', '更早'].map((title) => ({ title, rows: [] }))
    const today = day(new Date())
    let index = -1
    records.forEach(({ paths, time, page }, i) => {
      if (!paths.some((p) => p.toLowerCase().includes(query))) return
      const d = new Date(time)
      const age = today - day(d)
      const group = days[age <= 0 ? 0 : age === 1 ? 1 : age < 7 ? 2 : 3]
      group.rows.push(historyRecord('record:' + i, page === 'folder', paths, d.toLocaleString('zh-CN')))
      if (collapsed.has(group.title)) return
      // 后台任务完成后列表可能重排，按日期和有序路径找回选中项。
      if (selected === undefined && index === -1) index = i
      else if (selected && day(new Date(selected.time)) === day(d) && sameComparison(selected, page, paths))
        index = i
    })
    app.querySelector('#records').innerHTML =
      days
        .filter((g) => g.rows.length)
        .map(({ title, rows }) => {
          const closed = collapsed.has(title)
          return (
            button('group:' + title, ico(closed ? 'right' : 'down', 13) + title, 'group') +
            (closed ? '' : rows.join(''))
          )
        })
        .join('') || '<div class="empty">没有匹配的记录</div>'
    select(index)
  }
  return {
    update,
    select,
    toggleGroup(title) {
      toggle(collapsed, title)
      update()
    },
    get selected() {
      return selected
    },
    record(index) {
      return records[index]
    },
  }
}
