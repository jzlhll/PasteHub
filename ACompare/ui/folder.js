const statusLabel = {
  pending: '等待比较',
  same: '属性相同',
  content: '文本内容不同',
  left: '仅左',
  right: '仅右',
  conflict: '冲突',
  error: '未比较',
  leftNew: '左新',
  rightNew: '右新',
  size: '大小不同',
  different: '子项有差异',
}

function entryError([left, right]) {
  const l = left?.error
  const r = right?.error
  if (!l && !r) return ''
  if (l === r) return '两侧 · ' + l
  if (l && r) return '左侧 · ' + l + '\n右侧 · ' + r
  return l ? '左侧 · ' + l : '右侧 · ' + r
}

function classify(row, p) {
  const [l, r] = row.sides
  if (l?.error || r?.error) return 'error'
  if (row.conflict) return 'conflict'
  if (row.content?.Err) return 'error'
  if (!l || !r) return l ? 'left' : 'right'
  if (row.folder) return 'same'
  if (p.smart) {
    if (row.content?.Ok === true) return 'same'
    return row.content?.Ok === false ? 'content' : 'error'
  }
  if (p.time && Math.abs(l.time - r.time) > 1000 * p.tolerance)
    return l.time > r.time ? 'leftNew' : 'rightNew'
  return p.size && l.bytes !== r.bytes ? 'size' : 'same'
}

// 行号按后端的逐层遍历顺序分配，显示时再按父子关系展开。
class FolderTree {
  rows = []
  roots = []
  compared = 0
  structureChanged = false

  constructor(rules) {
    this.rules = rules
    this.started = performance.now()
    this.finished = null
  }

  finish() {
    this.finished = {
      time: new Date().toTimeString().slice(0, 8),
      elapsed: performance.now() - this.started,
    }
  }

  append(entries) {
    for (const row of entries) {
      const parent = this.rows[row.parent]
      row.depth = parent ? parent.depth + 1 : 0
      row.key = JSON.stringify(row.sides.map((e) => e?.path).sort())
      row.folder = row.sides.some((e) => e?.kind === 'folder')
      row.status = 'pending'
      row.reason = entryError(row.sides) || statusLabel.pending
      row.remaining = 0
      row.excluded = row.context
      if (!row.excluded) this.revealParents(row)
      if (parent) {
        parent.branch = true
        parent.remaining++
        parent.children ??= []
        parent.children.push(row)
      } else this.roots.push(row)
      this.rows.push(row)
    }
    this.structureChanged = true
  }

  // 仅显示模式下，找到匹配项后才显示它的祖先，避免无关目录闪现。
  revealParents(row) {
    let parent = this.rows[row.parent]
    while (parent?.excluded) {
      parent.excluded = false
      this.structureChanged = true
      parent = this.rows[parent.parent]
    }
  }

  update(batch) {
    for (const { sides, content, binary } of batch) {
      const row = this.rows[this.compared++]
      row.content = content
      if (binary) {
        row.excluded = true
        this.structureChanged = true
      }
      for (const [k, attrs] of sides.entries()) {
        if (attrs) Object.assign(row.sides[k], attrs)
      }
      this.complete(row)
    }
  }

  // 一个目录的最后一个子项完成时才汇总。每个节点在一次比较中只结算一次。
  complete(row) {
    while (row && !row.remaining) {
      const children = row.children?.filter((child) => !child.excluded)
      row.branch = !!children?.length
      // 仅显示模式下，最后一个候选文件也被识别为二进制时收起空的祖先路径。
      if (row.context && !row.branch && !row.excluded && !row.sides.some((e) => e?.error)) {
        row.excluded = true
        this.structureChanged = true
      }
      if (row.excluded && row.sides.some((e) => e?.error)) {
        row.excluded = false
        this.revealParents(row)
        this.structureChanged = true
      }
      if (!row.excluded) this.evaluate(row, children)
      row = this.rows[row.parent]
      if (row) row.remaining--
    }
  }

  evaluate(row, children) {
    row.status = classify(row, this.rules)
    row.bytes = row.sides.map((e) => e?.bytes ?? 0)
    if (row.branch) {
      for (const child of children) {
        if (!child.conflict) {
          row.bytes[0] += child.bytes[0]
          row.bytes[1] += child.bytes[1]
        }
      }
      if (row.status === 'same') {
        if (children.some((child) => !['same', 'error'].includes(child.status))) row.status = 'different'
        else if (children.some((child) => child.status === 'error')) row.status = 'error'
      }
    }
    row.reason =
      row.content?.Err ||
      (this.rules.smart && row.status === 'same' ? '按当前规则文本相同' : '') ||
      entryError(row.sides) ||
      (row.conflict
        ? '同名类型冲突或存在多个匹配项'
        : row.status === 'error'
          ? row.branch
            ? '子项未能比较'
            : '类型待确认'
          : statusLabel[row.status])
    if (['leftNew', 'rightNew'].includes(row.status) && this.rules.size && row.bytes[0] !== row.bytes[1])
      row.reason += ' · 大小不同'
  }

  // 修改全局条件时仅重算已经收到属性的行，保留剩余行的等待状态。
  recalculate() {
    for (const row of this.rows) {
      row.remaining = row.children?.length || 0
      row.status = 'pending'
      row.reason = entryError(row.sides) || statusLabel.pending
    }
    for (let i = 0; i < this.compared; i++) this.complete(this.rows[i])
  }
}
