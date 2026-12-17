// 首页 Banner 统一放在操作栏下方。各提醒独立决定展示条件、文案和操作。
function homeBanner(id, icon, title, detail, actions) {
  return `<aside class="home-banner" aria-label="${attr(title)}">
    <span class="banner-icon">${ico(icon, 19)}</span>
    <div class="banner-copy"><strong>${escapeText(title)}</strong><p>${escapeText(detail)}</p></div>
    ${actions}
    <button class="banner-close" data-do="dismissHomeBanner:${id}" title="不再提醒"
      aria-label="不再提醒：${attr(title)}">${ico('close', 15)}</button>
  </aside>`
}

function gitTimeBanner(cfg, searching) {
  const enabled = cfg.prefs?.useGitTime === true
  if (cfg.gitPath) {
    if (enabled) return ''
    return homeBanner(
      'gitTime',
      'branch',
      '建议开启 Git 提交时间',
      '拉取代码可能改变文件修改时间。开启后，用提交时间判断未改动文件的新旧更准确。',
      button('enableGitTime', '立即开启', 'action primary') + button('gitSettings', '配置路径', 'banner-link'),
    )
  }
  if (searching && !cfg.gitSearchFailed) return ''
  if (enabled) {
    return homeBanner(
      'gitTime',
      'branch',
      '请配置 Git 路径',
      '已开启 Git 提交时间。配置可执行文件路径后生效，当前仍使用文件修改时间。',
      button('gitSettings', '配置路径', 'action primary'),
    )
  }
  return homeBanner(
    'gitTime',
    'branch',
    '建议开启 Git 提交时间',
    (cfg.gitSearchFailed ? '未找到 Git。' : '尚未配置 Git 路径。') +
      '安装 Git 或指定已有的可执行文件路径，即可用提交时间更准确地判断文件新旧。',
    button('enableGitTime', '开启并配置', 'action primary'),
  )
}

function updateHomeBanners(app, cfg, searching = false) {
  const slot = app.querySelector('.home-banners')
  const dismissed = cfg.dismissedHomeBanners || []
  slot.innerHTML = dismissed.includes('gitTime') ? '' : gitTimeBanner(cfg, searching)
}
