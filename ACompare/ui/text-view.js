// 折叠只改变显示行。原始对齐行、文件行号和行内差异仍用于复制、交换和重载。
function textView(rows, folded, expanded, newline) {
  const visible = folded ? [] : rows
  const blocks = []
  const context = 3
  const same = (i) => {
    const row = rows[i]
    return row && !row[2] && row[0] !== null && row[1] !== null && !(newline && i === rows.length - 1)
  }
  for (let i = 0; i < rows.length;) {
    if (rows[i][2] && !rows[i - 1]?.[2]) blocks.push(folded ? visible.length : i)
    if (!folded) {
      i++
      continue
    }
    if (!same(i)) {
      visible.push(rows[i++])
      continue
    }
    let end = i + 1
    while (same(end)) end++
    // 首尾只保留靠近差异的一端。全文相同时保留开头和结尾。
    const start = i + (i > 0 || end === rows.length ? context : 0)
    const stop = end - (end < rows.length || i === 0 ? context : 0)
    if (stop - start >= 2) {
      while (i < start) visible.push(rows[i++])
      const open = expanded.has(start)
      visible.push({ start, stop, open })
      if (!open) i = stop
    }
    while (i < end) visible.push(rows[i++])
  }
  if (newline && !rows.at(-1)?.[2]) blocks.push(Math.max(visible.length - 1, 0))
  return { visible, blocks }
}

function textFoldSwitch(folded) {
  return `<label class="row tool fold-switch">折叠<input class="switch" type="checkbox" role="switch" name="foldText" ${folded ? 'checked' : ''}></label>`
}

function textFold({ start, stop, open }, numbers) {
  const label = (open ? '收起 ' : '展开 ') + (stop - start).toLocaleString('zh-CN') + ' 行相同内容'
  const gutter = numbers ? '<span class="ln" aria-hidden="true"></span>' : ''
  return `<div class="fold-row"><div class="fold-controls">${gutter}<button class="text-fold" data-do="toggleText:${start}" aria-expanded="${open}">${ico(open ? 'down' : 'right', 13)}${label}</button></div></div>`
}
