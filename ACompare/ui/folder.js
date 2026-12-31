const statusLabel = {
  pending: '等待比较',
  same: '按当前规则文本相同',
  content: '文本内容不同',
  left: '仅左',
  right: '仅右',
  conflict: '冲突',
  error: '未比较',
  leftNew: '左新',
  rightNew: '右新',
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

function classify(row, p, waitingForGit = false) {
  const [l, r] = row.sides
  if (l?.error || r?.error) return 'error'
  if (row.conflict) return 'conflict'
  if (row.content?.Err) return 'error'
  if (!l || !r) return l ? 'left' : 'right'
  if (row.folder) return 'same'
  if (row.content?.Ok === true) return 'same'
  if (row.content?.Ok !== false) return 'error'
  // 只有正文不同才区分新旧。
  if (!waitingForGit && Number.isFinite(l.time) && Number.isFinite(r.time)) {
    const delta = l.time - r.time
    if (Math.abs(delta) > 1000 * p.tolerance) return delta > 0 ? 'leftNew' : 'rightNew'
  }
  return 'content'
}

function folderSideColor(status, side) {
  if (status === 'pending' || status === 'same') return status
  if (status === 'error' || status === 'conflict') return 'warn'
  if (status === 'left' || status === 'right') return 'lone'
  if (status === 'leftNew') return side === 0 ? 'hot' : 'old'
  if (status === 'rightNew') return side === 1 ? 'hot' : 'old'
  return 'hot'
}

// 行号按后端的逐层遍历顺序分配，显示时再按父子关系展开。
class FolderTree {
  rows = []
  roots = []
  compared = 0
  hasGitTime = false
  structureChanged = false

  constructor(rules, waitingForGit) {
    this.rules = rules
    this.waitingForGit = waitingForGit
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
        if (!attrs) continue
        Object.assign(row.sides[k], attrs)
        if (attrs.git && !row.excluded) this.hasGitTime = true
      }
      this.complete(row)
    }
  }

  applyGitTimes({ updates, done }) {
    for (const [index, times] of updates) {
      const row = this.rows[index]
      for (const [side, time] of times.entries()) {
        if (time == null) continue
        row.sides[side].time = time
        if (!row.excluded && !row.sides[side].error) this.hasGitTime = true
      }
    }
    if (!done) return
    this.waitingForGit = false
    // 正文差异已经汇总到目录，只补充有差异的文件的新旧方向。
    for (let i = 0; i < this.compared; i++) {
      const row = this.rows[i]
      if (row.status === 'content') this.evaluate(row)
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
    row.status = classify(row, this.rules, this.waitingForGit)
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
      (row.folder && row.status === 'same' ? '子项相同' : '') ||
      entryError(row.sides) ||
      (row.conflict
        ? '同名类型冲突或存在多个匹配项'
        : row.status === 'error'
          ? row.branch
            ? '子项未能比较'
            : '类型待确认'
          : statusLabel[row.status])
    if (row.status === 'leftNew' || row.status === 'rightNew') {
      row.reason = statusLabel.content + ' · ' + row.reason
    }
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
