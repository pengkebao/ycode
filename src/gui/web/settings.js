// Settings page (zcode-style): full-screen takeover over the workspace.
// Left: grouped menu + search filter. Right: the active section, rendered
// from ONE get_settings round-trip (cached while the page is open). Every
// control saves IMMEDIATELY (set_setting / set_theme RPC) — no Save button,
// no dirty state; a failed save paints a red toast and the control reverts.
//
// The workspace (state.js / render.js) is untouched underneath: opening the
// page just hides #settings-page, so an in-flight turn keeps streaming and
// re-paints on the way back.

import { escapeHtml, confirmDialog } from './dialog.js';

const SECTIONS = [
  // [group, id, title, keywords, render(data, el, api)]
  { group: '基础设置', id: 'general', title: '常规', kw: '默认 模型 思考 压缩 记忆 审批 搜索 工具 消息', render: renderGeneral },
  { group: '基础设置', id: 'appearance', title: '外观', kw: '主题 颜色 深色 浅色 dark light theme', render: renderAppearance },
  { group: 'Agent 能力', id: 'models', title: '模型设置', kw: '供应商 provider apikey 模型 自定义 baseurl', render: renderModels },
  { group: 'Agent 能力', id: 'memory', title: '记忆', kw: 'memory 记忆 全局 项目 长记忆', render: renderMemory },
  { group: 'Agent 能力', id: 'tools', title: '工具', kw: 'tools 工具 defaulttools 权限 permission 命令', render: renderTools },
  { group: 'Agent 能力', id: 'mcp', title: 'MCP 服务器', kw: 'mcp server 服务器 工具', render: renderMcp },
  { group: 'Agent 能力', id: 'skills', title: '技能', kw: 'skills 技能 插件', render: renderSkills },
  { group: 'Agent 能力', id: 'subagents', title: '子代理', kw: 'subagent 子代理 代理 agent 委派 审查', render: renderSubagents },
  { group: '项目', id: 'project', title: '项目设置', kw: 'project 项目 当前 覆盖', render: renderProject },
  { group: '其他', id: 'trash', title: '回收站', kw: 'trash 回收站 删除 还原 恢复 restore purge', render: renderTrash },
  { group: '其他', id: 'about', title: '关于', kw: 'about 版本 version 信息', render: renderAbout },
];

// ---- module state -----------------------------------------------------------
// Local escape (app.js's escapeHtml is in that module's scope; settings.js
// is a separate ES module and cannot see it).
function esc(s) { return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }
let open = false;
let data = null;        // last get_settings payload (cached while open)
let activeId = 'general';
let api = null;         // { rpc, state, applyTheme, toast }
let themes = null;      // list_themes payload (appearance only)
// Project switcher: null = follow the active session's project (the default);
// a fixed cwd = the user pinned another project from the dropdown.
let targetCwd = null;
// The mobile ☰ toggle, built once in initSettings and kept detached; render()
// re-inserts it at the top of the content after each wipe.
let burgerEl = null;

/// The project the settings page currently targets: the pinned cwd, else the
/// active session's project, else the boot cwd (the backend default).
function targetProjectCwd() {
  if (targetCwd) return targetCwd;
  if (api && api.state && api.state.session && api.state.session.cwd) return api.state.session.cwd;
  return null; // backend falls back to its boot cwd
}

/// The sidebar switched the active session: if the page is following (not
/// pinned) and open, re-fetch for the new project.
export function settingsOnSessionChanged() {
  if (!open || targetCwd) return;
  ensureLoaded().then(() => render());
}

// ---- open / close ------------------------------------------------------------
// Mobile drawer state (nav). The nav is always in the DOM; on ≤900px it's a
// fixed off-canvas drawer (CSS), toggled by the ☰ affordance on the back row.
let navOpen = false;
function openNav() {
  navOpen = true;
  document.querySelector('.settings-nav')?.classList.add('open');
  document.getElementById('settings-backdrop')?.classList.add('show');
}
function closeNav() {
  if (!navOpen) return;
  navOpen = false;
  document.querySelector('.settings-nav')?.classList.remove('open');
  document.getElementById('settings-backdrop')?.classList.remove('show');
}

export function openSettings(section) {
  if (api) {
    api.el.hidden = false; // re-show the page (el is the settings container)
    open = true;
    closeNav(); // a fresh visit always starts with the content, not the drawer
    activeId = section || activeId;
    history.replaceState(null, '', '#settings/' + activeId);
    // Paint immediately (menu + "loading"): the deep-link path can open the
    // page BEFORE the app's SSE stream is up, and data may be null for a
    // while — a blank page read as "broken" (it used to be: render() bailed
    // on !data and nothing was painted).
    render();
    ensureLoaded().then(() => render());
  }
}

export function closeSettings() {
  if (!open) return;
  open = false;
  if (api) api.el.hidden = true;
  history.replaceState(null, '', location.pathname + location.search);
}

export function settingsOpen() { return open; }

let toastTimer = 0;
function toast(msg, isError) {
  let t = document.getElementById('settings-toast');
  if (!t) {
    t = document.createElement('div');
    t.id = 'settings-toast';
    document.getElementById('settings-page').appendChild(t);
  }
  t.textContent = msg;
  t.className = 'show' + (isError ? ' err' : '');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.className = ''; }, 3000);
}

export function initSettings(opts) {
  api = {
    rpc: opts.rpc,
    state: opts.state,
    applyTheme: opts.applyTheme,
    toast,
    el: document.getElementById('settings-page'),
  };
  document.getElementById('settings-btn').addEventListener('click', () => openSettings());
  // Mobile drawer toggle: a real ☰ button, inserted at the TOP of the content
  // (.settings-scroll) by render() — the nav drawer is off-canvas, so the
  // toggle has to live on the content side to be tappable.
  burgerEl = document.createElement('button');
  burgerEl.id = 'settings-burger';
  burgerEl.className = 'settings-burger';
  burgerEl.textContent = '☰';
  burgerEl.title = '设置菜单';
  burgerEl.setAttribute('aria-label', '设置菜单');
  burgerEl.addEventListener('click', () => { navOpen ? closeNav() : openNav(); });
  document.getElementById('settings-back').addEventListener('click', () => closeSettings());
  // Backdrop tap closes the drawer (created lazily with the nav state).
  let bd = document.getElementById('settings-backdrop');
  if (!bd) {
    bd = document.createElement('div');
    bd.id = 'settings-backdrop';
    bd.className = 'settings-backdrop';
    document.getElementById('settings-page').appendChild(bd);
    bd.addEventListener('click', closeNav);
  }
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && open) { e.preventDefault(); closeSettings(); }
  });
  // Deep link: #settings/<section> survives reloads and is shareable.
  const m = location.hash.match(/^#settings\/([a-z]+)$/);
  if (m && SECTIONS.some((s) => s.id === m[1])) openSettings(m[1]);
  window.addEventListener('hashchange', () => {
    const mm = location.hash.match(/^#settings\/([a-z]+)$/);
    if (mm && SECTIONS.some((s) => s.id === mm[1])) {
      // Same-document navigation (address bar / in-app link to #settings/…
      // while the app is already loaded): open the page, not just re-render.
      if (!open) openSettings(mm[1]);
      else { activeId = mm[1]; render(); }
    }
    else if (!location.hash.startsWith('#settings/') && open) closeSettings();
  });
  document.getElementById('settings-search').addEventListener('input', (e) => {
    filterMenu(e.target.value.trim().toLowerCase());
  });
}

// ---- data --------------------------------------------------------------------
async function ensureLoaded() {
  // Retry loop: the deep-link path opens the page BEFORE the app's SSE
  // stream is up (boot() awaits /api/health before connect()), and the
  // get_settings response comes back ON that stream — a POST sent while the
  // stream is down (or in a reconnect gap) broadcasts to zero subscribers
  // and would hang forever. api.rpc now guards against both (waits for the
  // connection, then bounds the round-trip), so a failed attempt resolves
  // with an error and we simply retry. Each attempt is bounded, so the page
  // always either renders or shows an error — it never sits on "加载中…"
  // forever.
  const cwd = targetProjectCwd();
  for (let attempt = 0; attempt < 3; attempt++) {
    const r = await api.rpc('get_settings', cwd ? { cwd } : {});
    if (r.success) {
      data = r.data || {};
      return data;
    }
    // Lost or failed: brief pause, then retry.
    await new Promise((res) => setTimeout(res, 1000));
  }
  api.toast('加载设置失败，请刷新页面重试', true);
  return;
}

// Save one settings.json key. Optimistic: apply locally, then persist.
async function saveSetting(key, value, scope, onDone) {
  const r = await api.rpc('set_setting', { key, value, scope: scope || 'global' });
  if (!r.success) {
    api.toast(r.error || '保存失败', true);
    return false;
  }
  if (onDone) onDone();
  // Invalidate the cached snapshot: `data` was fetched when the page opened,
  // so leaving and re-entering a section would re-render the PRE-save values
  // (the save itself succeeded — the stale view made it look like it didn't).
  // Re-fetch and repaint so the UI always matches what is on disk.
  data = null;
  ensureLoaded().then(() => render());
  return true;
}

// ---- menu --------------------------------------------------------------------
function renderMenu() {
  const menu = document.getElementById('settings-menu');
  menu.textContent = '';
  let lastGroup = null;
  for (const s of SECTIONS) {
    if (s.group !== lastGroup) {
      lastGroup = s.group;
      const g = document.createElement('div');
      g.className = 'sm-group';
      g.textContent = s.group;
      menu.appendChild(g);
    }
    const b = document.createElement('button');
    b.className = 'sm-item' + (s.id === activeId ? ' active' : '');
    b.dataset.section = s.id;
    b.dataset.kw = (s.title + ' ' + s.kw + ' ' + s.group).toLowerCase();
    b.textContent = s.title;
    b.addEventListener('click', () => { activeId = s.id; render(); closeNav(); });
    menu.appendChild(b);
  }
  const foot = document.getElementById('settings-nav-foot');
  foot.textContent = data ? data.version + ' · ' + (data.projectCwd || '') : '';
  foot.title = data ? data.agentDir : '';
}

// Project switcher bar at the top of the settings content: "follow the
// active session" (default) or pin any known project. Switching re-fetches
// get_settings for that project — the backend answers with THAT project's
// overlay/memory/mcp/skills/trust.
function renderProjectSwitcher(content) {
  const wrap = document.createElement('div');
  wrap.className = 'proj-switch';
  const label = document.createElement('span');
  label.className = 'proj-switch-label';
  label.textContent = '项目';
  const sel = document.createElement('select');
  sel.className = 'select sfield proj-switch-sel';
  const follow = document.createElement('option');
  follow.value = '';
  const sess = api.state && api.state.session && api.state.session.cwd;
  follow.textContent = '跟随当前会话' + (sess ? '（' + sess.split(/[\\/]/).filter(Boolean).pop() + '）' : '');
  sel.appendChild(follow);
  const projects = (api.state && api.state.projects) || [];
  const seen = new Set();
  for (const p of projects) {
    if (seen.has(p.cwd)) continue; // the sidebar can list a cwd twice
    seen.add(p.cwd);
    const o = document.createElement('option');
    o.value = p.cwd;
    o.textContent = (p.name || p.cwd) + ' · ' + p.cwd;
    sel.appendChild(o);
  }
  sel.value = targetCwd || '';
  if (sel.value !== (targetCwd || '')) {
    // The followed/pinned project is not in the sidebar list yet (e.g. the
    // session's project is unknown): still show it so the UI matches state.
    const o = document.createElement('option');
    o.value = targetCwd || '';
    o.textContent = targetCwd || '（未知）';
    sel.appendChild(o);
    sel.value = targetCwd || '';
  }
  sel.addEventListener('change', () => {
    targetCwd = sel.value || null;
    data = null;
    ensureLoaded().then(() => render());
  });
  wrap.append(label, sel);
  content.appendChild(wrap);
}

function filterMenu(q) {
  const items = [...document.querySelectorAll('#settings-menu .sm-item')];
  const groups = [...document.querySelectorAll('#settings-menu .sm-group')];
  if (!q) { items.forEach((i) => (i.hidden = false)); groups.forEach((g) => (g.hidden = false)); return; }
  // Hide groups whose items are all hidden.
  const visibleByGroup = new Map();
  for (const i of items) {
    const show = i.dataset.kw.includes(q);
    i.hidden = !show;
    if (show) {
      const g = i.previousElementSibling;
      const group = g && g.classList.contains('sm-group') ? g.textContent : '';
      visibleByGroup.set(group, true);
    }
  }
  for (const g of groups) g.hidden = !visibleByGroup.has(g.textContent);
}

// ---- dispatch -----------------------------------------------------------------
function render() {
  if (!open) return;
  renderMenu(); // menu is static data — paint it even before data arrives
  const content = document.getElementById('settings-content');
  content.textContent = '';
  // ☰ toggle first (mobile only; CSS hides it ≥900px — the nav is always
  // visible on desktop, so the button would be dead weight there).
  if (burgerEl) content.appendChild(burgerEl);
  renderProjectSwitcher(content);
  if (!data) {
    const p = document.createElement('p');
    p.className = 'smsg';
    p.textContent = '加载中…';
    content.appendChild(p);
    return;
  }
  const sec = SECTIONS.find((s) => s.id === activeId) || SECTIONS[0];
  const head = document.createElement('div');
  head.className = 'settings-head';
  const h = document.createElement('h1');
  h.textContent = sec.title;
  head.appendChild(h);
  const desc = document.createElement('p');
  desc.className = 'settings-desc';
  desc.textContent = sectionDesc(sec.id);
  head.appendChild(desc);
  content.appendChild(head);
  const body = document.createElement('div');
  body.className = 'settings-section';
  sec.render(data, body, { rpc: api.rpc, saveSetting, toast: api.toast, state: api.state, data: () => data });
  content.appendChild(body);
  // Scroll the active menu item into view (long lists walk off-screen).
  const activeEl = document.querySelector(`#settings-menu .sm-item[data-section="${sec.id}"]`);
  if (activeEl) activeEl.scrollIntoView({ block: 'nearest' });
}

function sectionDesc(id) {
  switch (id) {
    case 'general': return '全局默认行为。改动即时保存到 ~/.ycode/settings.json 并热生效。';
    case 'appearance': return '主题作用于 Web 与 TUI（同一个 settings.json 键）。';
    case 'models': return '管理自定义模型供应商，配置后可在聊天时选择使用。';
    case 'memory': return '全局与项目的长记忆（MEMORY.md）。';
    case 'tools': return '模型可用工具、审批与权限规则。';
    case 'mcp': return 'MCP 服务器（~/.ycode/mcp.json + 项目 .ycode/mcp.json）。';
    case 'skills': return '已发现的技能（/skill:name 可调用）。';
    case 'project': return `当前项目的覆盖设置（${(data && data.projectCwd) || ''}）。`;
    case 'trash': return '已删除项目的会话记录（~/.ycode/trash/）。可还原，也可彻底删除。项目文件不受影响。';
    case 'about': return '版本与运行信息。';
    default: return '';
  }
}

// ---- shared form bits ----------------------------------------------------------
function row(parent, label, control, hint) {
  const d = document.createElement('div');
  d.className = 'srow';
  const l = document.createElement('span');
  l.className = 'srow-label';
  l.textContent = label;
  d.appendChild(l);
  const c = document.createElement('span');
  c.className = 'srow-control';
  if (control) c.appendChild(control);
  if (hint) {
    const h = document.createElement('span');
    h.className = 'srow-hint';
    h.textContent = hint;
    c.appendChild(h);
  }
  d.appendChild(c);
  parent.appendChild(d);
  return d;
}

function toggle(parent, label, checked, onChange, hint) {
  const i = document.createElement('input');
  i.type = 'checkbox';
  i.className = 'switch-input';
  i.checked = checked;
  i.addEventListener('change', () => onChange(i.checked));
  const track = document.createElement('span');
  track.className = 'switch-track';
  // Only the switch itself lives in .srow-control (right-aligned); the
  // label and hint go into .srow-label so every row reads name-first,
  // control-last, like the select rows.
  const wrap = document.createElement('label');
  wrap.className = 'switch';
  wrap.appendChild(i);
  wrap.appendChild(track);
  const d = document.createElement('div');
  d.className = 'srow';
  const l = document.createElement('span');
  l.className = 'srow-label';
  const t = document.createElement('span');
  t.className = 'switch-label';
  t.textContent = label;
  l.appendChild(t);
  if (hint) {
    const h = document.createElement('span');
    h.className = 'srow-hint';
    h.textContent = hint;
    l.appendChild(h);
  }
  d.appendChild(l);
  const c = document.createElement('span');
  c.className = 'srow-control';
  c.appendChild(wrap);
  d.appendChild(c);
  parent.appendChild(d);
  return i;
}

// ---- sections ------------------------------------------------------------------
function renderGeneral(d, el, api2) {
  const s = d.settings || {};
  const models = api2.rpc; // reuse for get_available_models on first paint
  // Default model: provider/model combo (one select, "provider/id" values).
  models('get_available_models').then((r) => {
    if (!r.success || !open) return;
    const sel = document.createElement('select');
    sel.className = 'select sfield';
    const opts = (r.data && r.data.models) || [];
    for (const m of opts) {
      const o = document.createElement('option');
      o.value = m.provider + '/' + m.id;
      o.textContent = m.provider + ' · ' + m.name;
      sel.appendChild(o);
    }
    const cur = (s.defaultProvider && s.defaultModel) ? s.defaultProvider + '/' + s.defaultModel : '';
    sel.value = cur;
    if (sel.value !== cur && cur) {
      const o = document.createElement('option');
      o.value = cur; o.textContent = cur;
      sel.appendChild(o); sel.value = cur;
    }
    sel.addEventListener('change', async () => {
      const slash = sel.value.indexOf('/');
      if (slash < 0) return;
      const p = sel.value.slice(0, slash);
      const m = sel.value.slice(slash + 1);
      const ok = await api2.saveSetting('defaultProvider', p, 'global');
      if (!ok) return;
      await api2.saveSetting('defaultModel', m, 'global');
      data.settings.defaultProvider = p;
      data.settings.defaultModel = m;
    });
    row(el, '默认模型', sel, '新会话使用的模型');
  });
  // Default thinking level.
  const tl = document.createElement('select');
  tl.className = 'select sfield';
  for (const [v, label] of [['', '默认'], ['off', '关闭'], ['low', '低'], ['medium', '中'], ['high', '高'], ['xhigh', '极高'], ['max', '最大']]) {
    const o = document.createElement('option');
    o.value = v; o.textContent = label;
    tl.appendChild(o);
  }
  tl.value = s.defaultThinkingLevel || '';
  tl.addEventListener('change', () => {
    if (tl.value) api2.saveSetting('defaultThinkingLevel', tl.value, 'global');
    else api2.saveSetting('defaultThinkingLevel', null, 'global');
  });
  row(el, '默认思考等级', tl);
  // Auto compaction.
  toggle(el, '自动压缩上下文', !!s.autoCompaction, async (v) => {
    const ok = await api2.saveSetting('compaction', { enabled: v, reserveTokens: s.compactionReserveTokens || 24000, keepRecentTokens: s.compactionKeepRecentTokens || 20000 }, 'global');
    if (ok) data.settings.autoCompaction = v;
  }, '上下文接近窗口上限时自动摘要');
  // Memory.
  toggle(el, '记忆工具', !!s.memoryEnabled, async (v) => {
    const ok = await api2.saveSetting('memory', { enabled: v, useGlobal: s.memoryUseGlobal !== false, useProject: !!s.memoryUseProject, allowSecret: !!s.memoryAllowSecret }, 'global');
    if (ok) data.settings.memoryEnabled = v;
  });
  toggle(el, '项目记忆', !!s.memoryUseProject, async (v) => {
    const ok = await api2.saveSetting('memory', { enabled: s.memoryEnabled !== false, useGlobal: s.memoryUseGlobal !== false, useProject: v, allowSecret: !!s.memoryAllowSecret }, 'global');
    if (ok) data.settings.memoryUseProject = v;
  }, '读写 <项目>/.ycode/memory/');
  toggle(el, '凭据豁免', !!s.memoryAllowSecret, async (v) => {
    const ok = await api2.saveSetting('memory', { enabled: s.memoryEnabled !== false, useGlobal: s.memoryUseGlobal !== false, useProject: !!s.memoryUseProject, allowSecret: v }, 'global');
    if (ok) data.settings.memoryAllowSecret = v;
  }, '开启后记忆可直接存 token/密钥（默认拒绝，需 [allow-secret] 前缀）——注意会随记忆注入每轮提示词');
  // Context files.
  toggle(el, '注入上下文文件', s.contextFiles !== false, async (v) => {
    const ok = await api2.saveSetting('contextFiles', v, 'global');
    if (ok) data.settings.contextFiles = v;
  }, 'AGENTS.md / CLAUDE.md 注入');
  // Images.
  toggle(el, '显示工具结果图片', s.showImages !== false, async (v) => {
    const ok = await api2.saveSetting('showImages', v, 'global');
    if (ok) data.settings.showImages = v;
  });
  // Web search: enable + engine + API key (masked in get_settings; a
  // placeholder value keeps the existing key, empty string clears it).
  toggle(el, 'Web 搜索工具', s.webSearchEnabled !== false, async (v) => {
    const ok = await api2.saveSetting('webSearch', { enabled: v, provider: s.webSearchProvider || 'auto' }, 'global');
    if (ok) data.settings.webSearchEnabled = v;
  });
  // Key'd engines only: auto + free engines (bing/360) hide the key row —
  // auto falls back to the free engines anyway, and bing/so need no key.
  const wsProviders = [
    ['auto', 'auto（tavily → brave → bocha → bing → 360 依次尝试）', false],
    ['tavily', 'tavily', true],
    ['brave', 'brave', true],
    ['bocha', 'bocha', true],
    ['bing', 'bing（免费，cn.bing.com）', false],
    ['so', '360 搜索（免费，so.com）', false],
  ];
  const wsSel = document.createElement('select');
  wsSel.className = 'select sfield';
  wsSel.innerHTML = wsProviders.map(([v, l]) => `<option value="${v}"${(s.webSearchProvider || 'auto') === v ? ' selected' : ''}>${l}</option>`).join('');
  const wsKey = document.createElement('input');
  wsKey.className = 'select sfield';
  wsKey.type = 'text';
  wsKey.placeholder = '••••（留空保留原密钥，填 __CLEAR__ 清除）';
  wsKey.value = s.webSearchApiKey || '';
  wsKey.addEventListener('change', () => {
    const v = wsKey.value.trim();
    if (!v || v === s.webSearchApiKey) return; // placeholder/unchanged: keep
    api2.saveSetting('webSearch', { apiKey: v === '__CLEAR__' ? '' : v }, 'global');
  });
  const wsKeyRow = row(el, '搜索 API Key', wsKey, '与所选引擎对应；留空 = 保留已存密钥');
  const syncKeyRow = () => {
    const need = wsProviders.find(([v]) => v === wsSel.value)[2];
    wsKeyRow.style.display = need ? '' : 'none';
  };
  wsSel.addEventListener('change', async () => {
    await api2.saveSetting('webSearch', { provider: wsSel.value }, 'global');
    syncKeyRow();
  });
  syncKeyRow();
  row(el, '搜索引擎', wsSel, 'auto = 按顺序尝试已配置密钥的引擎，免费引擎兜底');
  // Steering / follow-up mode.
  const sm = document.createElement('select');
  sm.className = 'select sfield';
  sm.innerHTML = '<option value="0">逐条（one-at-a-time）</option><option value="1">全部（all）</option>';
  sm.value = s.steeringModeAll ? '1' : '0';
  sm.addEventListener('change', () => api2.saveSetting('steeringMode', sm.value === '1' ? 'all' : 'one-at-a-time', 'global'));
  row(el, 'Steering 投递', sm);
  const fm = document.createElement('select');
  fm.className = 'select sfield';
  fm.innerHTML = '<option value="0">逐条（one-at-a-time）</option><option value="1">合并（all）</option>';
  fm.value = s.followUpModeAll ? '1' : '0';
  fm.addEventListener('change', () => api2.saveSetting('followUpMode', fm.value === '1' ? 'all' : 'one-at-a-time', 'global'));
  row(el, 'Follow-up 投递', fm);
}

async function renderAppearance(d, el, api2) {
  const r = await api2.rpc('list_themes');
  if (!r.success || !open) return;
  themes = r.data || {};
  const list = themes.themes || [];
  const cur = (d.settings || {}).theme || 'dark';
  const grid = document.createElement('div');
  grid.className = 'theme-grid';
  for (const t of list) {
    const b = document.createElement('button');
    b.className = 'theme-card' + (t.active || t.name === cur ? ' active' : '');
    const sw = document.createElement('span');
    sw.className = 'sw';
    const acc = t.accent || (t.tokens && t.tokens.accent);
    const bg = t.bg || (t.tokens && t.tokens.bg);
    sw.style.background = acc ? `linear-gradient(135deg, ${acc} 50%, ${bg || '#0f1113'} 50%)` : (bg || 'transparent');
    const nm = document.createElement('span');
    nm.className = 'tname';
    nm.textContent = t.name;
    const ck = document.createElement('span');
    ck.className = 'ck';
    ck.textContent = '✓';
    b.append(sw, nm, ck);
    b.addEventListener('click', async () => {
      if (t.active) return;
      const rr = await api2.rpc('set_theme', { theme: t.name });
      if (!rr.success) { api2.toast(rr.error || '切换主题失败', true); return; }
      if (rr.data && rr.data.theme && api.applyTheme) api.applyTheme(rr.data.theme);
      data.settings.theme = t.name;
      render();
    });
    grid.appendChild(b);
  }
  el.appendChild(grid);
}

// ---- models / providers editor -----------------------------------------------
// Two-pane: provider list (left) + detail editor (right). Selecting a provider
// loads its fields into the form; "保存" issues set_provider (update) with the
// full model list, and the backend hot-reloads the model list. "＋ 添加供应商"
// issues set_provider (add). The API key is masked (••••tail); leaving it empty
// on save keeps the persisted value (backend shallow-merge). "删除" issues
// set_provider (remove). After any change we re-fetch get_settings so the list
// and the chat model dropdown stay in sync.
let modelsSel = null; // currently selected provider id in the editor
let presetSel = null; // catalog provider id being added as a new custom one
let catalogCache = null; // built-in provider catalog (catalog_json, cached)
const API_KINDS = ['openai-completions', 'anthropic-messages', 'openai-responses', 'google-generative-ai'];

// Built-in catalog (35 providers / ~1300 models): the "系统预设" section of
// the models editor. Fetched once per page session.
async function ensureCatalog(api2) {
  if (catalogCache) return catalogCache;
  const r = await api2.rpc('catalog_json');
  if (r.success && r.data && r.data.catalog) {
    catalogCache = r.data.catalog.providers || [];
  }
  return catalogCache;
}

function renderModels(d, el, api2) {
  const wrap = document.createElement('div');
  wrap.className = 'models-editor';
  el.appendChild(wrap);

  const addBtn = document.createElement('button');
  addBtn.className = 'btn ghost models-add';
  addBtn.textContent = '＋ 添加供应商';
  addBtn.addEventListener('click', () => { modelsSel = '__new__'; paintModels(d, wrap, api2); });
  wrap.appendChild(addBtn);

  const panes = document.createElement('div');
  panes.className = 'models-panes';
  const list = document.createElement('div');
  list.className = 'models-list';
  const detail = document.createElement('div');
  detail.className = 'models-detail';
  panes.append(list, detail);
  wrap.appendChild(panes);

  // provider list rows
  const providers = d.providers || [];
  if (!providers.length) {
    const empty = document.createElement('div');
    empty.className = 'smsg';
    empty.textContent = '还没有自定义供应商。点上方「＋ 添加供应商」，或从下方系统预设一键创建。';
    list.appendChild(empty);
  }
  for (const p of providers) {
    const b = document.createElement('button');
    b.className = 'models-row' + (modelsSel === p.id && !presetSel ? ' active' : '');
    const nm = document.createElement('span');
    nm.className = 'prov-name';
    nm.textContent = p.name || p.id;
    const ct = document.createElement('span');
    ct.className = 'prov-count';
    ct.textContent = String((p.models || []).length);
    ct.title = '模型数';
    const dot = document.createElement('span');
    dot.className = 'prov-dot' + (p.hasApiKey ? ' on' : '');
    dot.title = p.hasApiKey ? '已配置 API Key' : '未配置 API Key';
    b.append(nm, ct, dot);
    b.addEventListener('click', () => { modelsSel = p.id; presetSel = null; paintModels(d, wrap, api2); });
    list.appendChild(b);
  }

  // 系统预设 (built-in catalog): one click pre-fills the add form (name /
  // baseUrl / 协议 / 全部模型含 ctx·max), the user only supplies an API key.
  const catHead = document.createElement('div');
  catHead.className = 'sm-group models-cat-head';
  catHead.textContent = catalogCache ? `系统预设（${catalogCache.length}，点选预填）` : '系统预设（加载中…）';
  list.appendChild(catHead);
  for (const cp of catalogCache || []) {
    const b = document.createElement('button');
    b.className = 'models-row preset' + (presetSel === cp.id ? ' active' : '');
    const nm = document.createElement('span');
    nm.className = 'prov-name';
    nm.textContent = cp.name || cp.id;
    const ct = document.createElement('span');
    ct.className = 'prov-count';
    ct.textContent = String((cp.models || []).length);
    ct.title = '内置模型数（添加时全部预填）';
    b.append(nm, ct);
    b.title = (cp.baseUrl || '') + ' · 环境变量 ' + (cp.env || '—');
    b.addEventListener('click', () => { presetSel = cp.id; modelsSel = null; paintModels(d, wrap, api2); });
    list.appendChild(b);
  }
  if (!catalogCache) {
    // First paint: fetch the catalog, then re-render this section.
    ensureCatalog(api2).then(() => { if (open && activeId === 'models') render(); });
  }
  paintModelsDetail(d, detail, api2);
}

function paintModels(d, wrap, api2) {
  // Re-render the whole editor (list + detail) after a selection change.
  wrap.textContent = '';
  renderModels(d, wrap, api2);
}

function paintModelsDetail(d, detail, api2) {
  detail.textContent = '';
  const providers = d.providers || [];
  const preset = presetSel ? (catalogCache || []).find((x) => x.id === presetSel) : null;
  const isNew = modelsSel === '__new__' || !!preset;
  const p = (!isNew && !preset) ? providers.find((x) => x.id === modelsSel) : null;
  if (!p && !isNew) return;

  const form = document.createElement('div');
  form.className = 'prov-form';
  detail.appendChild(form);

  if (preset) {
    const note = document.createElement('div');
    note.className = 'smsg preset-note';
    note.innerHTML = '系统预设 <b>' + esc(preset.name) + '</b>：名称、Base URL、协议和全部 ' +
      String((preset.models || []).length) + ' 个模型已预填，填好 API Key 即可添加。' +
      (preset.env ? '（也可用环境变量 <code>' + esc(preset.env) + '</code>）' : '');
    form.appendChild(note);
  }

  const field = (label, key, placeholder, value) => {
    const r = row(form, label, null);
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = placeholder || '';
    inp.value = value || '';
    inp.dataset.key = key;
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };

  const nameInp = field('名称', 'name', '显示名（如 My Provider）',
    preset ? preset.name : (p ? p.name : ''));
  const idInp = field('ID', 'id', 'provider id（如 my-provider）',
    preset ? preset.id : (p ? p.id : ''));
  idInp.disabled = !isNew; // id is the map key; immutable after add
  const baseInp = field('Base URL', 'baseUrl', 'https://api.example.com/v1',
    preset ? preset.baseUrl : (p ? p.baseUrl : ''));

  // API 协议: dropdown of the four wire protocols ycode implements.
  const apiRow = row(form, 'API 协议', null);
  const apiSel = document.createElement('select');
  apiSel.className = 'sfield text api-select';
  for (const k of API_KINDS) {
    const op = document.createElement('option');
    op.value = k;
    op.textContent = k;
    apiSel.appendChild(op);
  }
  const curApi = preset ? (preset.api || 'openai-completions') : (p ? (p.api || 'openai-completions') : 'openai-completions');
  if (!API_KINDS.includes(curApi)) {
    const op = document.createElement('option');
    op.value = curApi;
    op.textContent = curApi + '（自定义）';
    apiSel.appendChild(op);
  }
  apiSel.value = curApi;
  apiRow.querySelector('.srow-control').appendChild(apiSel);

  // API key: masked by default; the eye toggle switches to the full value
  // (get_settings returns it — the GUI is loopback + token-authenticated).
  // Typing anything clears the revealed state and edits a new key.
  const realKey = p ? (p.apiKey || '') : '';
  let keyShown = false;
  const keyRow = row(form, 'API Key', null);
  const keyWrap = document.createElement('span');
  keyWrap.className = 'key-wrap';
  const keyInp = document.createElement('input');
  keyInp.className = 'sfield text';
  keyInp.type = 'password';
  keyInp.placeholder = realKey ? '（已配置，留空保留）' : 'sk-…';
  keyInp.value = '';
  const eye = document.createElement('button');
  eye.className = 'btn ghost icon key-eye';
  eye.textContent = '👁';
  eye.title = '显示/隐藏 API Key';
  eye.addEventListener('click', () => {
    if (!realKey) { api2.toast('该供应商还没有保存 API Key', true); return; }
    keyShown = !keyShown;
    keyInp.type = keyShown ? 'text' : 'password';
    keyInp.value = keyShown ? realKey : '';
    keyInp.placeholder = keyShown ? '' : '（已配置，留空保留）';
    eye.classList.toggle('on', keyShown);
  });
  keyInp.addEventListener('input', () => {
    if (keyShown) { keyShown = false; eye.classList.remove('on'); keyInp.type = 'password'; }
  });
  keyWrap.append(keyInp, eye);
  keyRow.querySelector('.srow-control').appendChild(keyWrap);

  // Models editor
  const mh = document.createElement('h3');
  mh.className = 'sub-h';
  mh.textContent = '模型（' + ((preset && preset.models) || (p && p.models) || []).length + '）';
  form.appendChild(mh);

  const modelRows = (preset && preset.models)
    ? preset.models.map((m) => ({ id: m.id, name: m.name || m.id, contextWindow: m.ctx || m.contextWindow || 0, maxTokens: m.max || m.maxTokens || 0, reasoning: !!m.reasoning, input: m.input || ['text'] }))
    : ((p && p.models) ? p.models.slice() : []);
  // Vision = the model accepts image blocks. models.json stores it as the
  // `input` array; absent field = unknown (pi behavior: permissive default),
  // so an absent `input` reads as capable until the user unchecks it.
  const visionEnabled = (m) => !m.input || m.input.includes('image');

  const tools = document.createElement('div');
  tools.className = 'models-tools';
  const addModelBtn = document.createElement('button');
  addModelBtn.className = 'btn ghost models-add';
  addModelBtn.textContent = '＋ 添加模型';
  addModelBtn.addEventListener('click', () => { modelRows.push({ id: '', name: '', contextWindow: 128000, maxTokens: 16384, reasoning: false, input: ['text'] }); paintModelRows(); mh.textContent = '模型（' + modelRows.length + '）'; });
  tools.appendChild(addModelBtn);

  // 从厂商获取: pull the live list from the provider's OpenAI-compatible
  // /models endpoint (backend fetch_models). Replaces the rows; the user
  // still has to save.
  const fetchBtn = document.createElement('button');
  fetchBtn.className = 'btn ghost models-add';
  fetchBtn.textContent = '⟳ 从厂商获取模型列表';
  fetchBtn.title = 'GET {baseUrl}/v1/models（仅 OpenAI 兼容协议）';
  fetchBtn.addEventListener('click', async () => {
    const id = idInp.value.trim();
    const base = baseInp.value.trim();
    const api = apiSel.value;
    if (!id || !base) { api2.toast('先填好 ID 和 Base URL 再拉取', true); return; }
    if (api !== 'openai-completions') { api2.toast('仅 OpenAI 兼容协议支持拉取模型列表', true); return; }
    fetchBtn.disabled = true;
    fetchBtn.textContent = '拉取中…';
    const r = await api2.rpc('fetch_models', { providerId: id, baseUrl: base, apiKey: keyInp.value.trim() || undefined });
    fetchBtn.disabled = false;
    fetchBtn.textContent = '⟳ 从厂商获取模型列表';
    if (!r.success) { api2.toast('拉取失败：' + (r.error || ''), true); return; }
    const got = (r.data && r.data.models) || [];
    if (!got.length) { api2.toast('厂商没有返回任何模型', true); return; }
    // Merge: existing rows are kept as-is (user-edited ctx/max/reasoning
    // survive); vendor models are appended only when their id is not
    // already present. Duplicates WITHIN the vendor list are dropped too.
    const have = new Set(modelRows.map((m) => m.id.trim()).filter(Boolean));
    let added = 0;
    for (const m of got) {
      const mid = (m.id || '').trim();
      if (!mid || have.has(mid)) continue;
      have.add(mid);
      modelRows.push(m);
      added += 1;
    }
    paintModelRows();
    mh.textContent = '模型（' + modelRows.length + '）';
    api2.toast(added > 0 ? '新增 ' + added + ' 个模型（已有 ' + (modelRows.length - added) + ' 个保留），记得点「保存」' : '厂商的 ' + got.length + ' 个模型都已存在，无新增', false);
  });
  tools.appendChild(fetchBtn);
  form.appendChild(tools);

  const modelsBox = document.createElement('div');
  modelsBox.className = 'models-edit';
  form.appendChild(modelsBox);

  function paintModelRows() {
    modelsBox.textContent = '';
    // Column header: the grid below is id / 显示名 / ctx / max / 识图 / 推理 / (删除).
    // `input` decides whether the model accepts image blocks (models.json
    // "input": ["text","image"]); without the column the capability was set
    // by hand in the JSON file and invisible in the UI.
    const head = document.createElement('div');
    head.className = 'model-row model-head';
    const cols = [
      ['模型 ID', 'h-id', ''],
      ['显示名', 'h-name', ''],
      ['ctx', 'h-ctx', '上下文窗口（token 数，如 1M 模型填 1000000）'],
      ['max', 'h-max', '单次回复最大输出 token（如 16384）'],
      ['识图', 'h-vision', '识图能力（对应 models.json 的 input:["text","image"]；不勾选则模型只收文本，粘贴图片会报错或被忽略）'],
      ['推理', 'h-reason', '推理/思考模型（勾选后支持思考级别）'],
      ['', 'h-rmv', ''],
    ];
    for (const [txt, cls, tip] of cols) {
      const c = document.createElement('span');
      c.className = cls;
      c.textContent = txt;
      if (tip) c.title = tip;
      head.appendChild(c);
    }
    modelsBox.appendChild(head);
    for (let i = 0; i < modelRows.length; i++) {
      const m = modelRows[i];
      const mr = document.createElement('div');
      mr.className = 'model-row';
      const mk = document.createElement('input'); mk.className = 'sfield text m-id'; mk.placeholder = 'id'; mk.value = m.id || '';
      mk.addEventListener('input', () => { m.id = mk.value; });
      const mn = document.createElement('input'); mn.className = 'sfield text m-name'; mn.placeholder = '显示名'; mn.value = m.name || '';
      mn.addEventListener('input', () => { m.name = mn.value; });
      const mc = document.createElement('input'); mc.className = 'sfield text m-ctx'; mc.placeholder = 'ctx'; mc.value = m.contextWindow || '';
      mc.addEventListener('input', () => { m.contextWindow = parseInt(mc.value, 10) || 0; });
      const mt = document.createElement('input'); mt.className = 'sfield text m-max'; mt.placeholder = 'max'; mt.value = m.maxTokens || '';
      mt.addEventListener('input', () => { m.maxTokens = parseInt(mt.value, 10) || 0; });
      // Vision capability: keep `input` in sync with the checkbox. Saved
      // verbatim via set_provider, so toggling here writes models.json.
      const mvis = document.createElement('input'); mvis.type = 'checkbox'; mvis.className = 'm-vision'; mvis.checked = visionEnabled(m); mvis.title = '识图';
      mvis.addEventListener('change', () => {
        m.input = mvis.checked ? ['text', 'image'] : ['text'];
      });
      const mz = document.createElement('input'); mz.type = 'checkbox'; mz.className = 'm-reason'; mz.checked = !!m.reasoning; mz.title = '推理';
      mz.addEventListener('change', () => { m.reasoning = mz.checked; });
      const rmv = document.createElement('button'); rmv.className = 'btn ghost icon'; rmv.textContent = '✕'; rmv.title = '删除模型';
      rmv.addEventListener('click', () => { modelRows.splice(i, 1); paintModelRows(); mh.textContent = '模型（' + modelRows.length + '）'; });
      mr.append(mk, mn, mc, mt, mvis, mz, rmv);
      modelsBox.appendChild(mr);
    }
    // Long preset lists: cap the visible rows and scroll inside the box.
    if (modelRows.length > 40) modelsBox.classList.add('long');
  }
  paintModelRows();

  // Save / delete actions
  const actions = document.createElement('div');
  actions.className = 'prov-actions';
  const saveBtn = document.createElement('button');
  saveBtn.className = 'btn primary';
  saveBtn.textContent = isNew ? '添加' : '保存';
  const delBtn = document.createElement('button');
  delBtn.className = 'btn danger';
  delBtn.textContent = '删除';
  delBtn.disabled = isNew;
  actions.append(saveBtn, delBtn);
  form.appendChild(actions);

  saveBtn.addEventListener('click', async () => {
    const id = idInp.value.trim();
    if (!id) { api2.toast('ID 不能为空', true); return; }
    const provObj = {
      name: nameInp.value.trim() || id,
      baseUrl: baseInp.value.trim(),
      api: apiSel.value,
      models: modelRows.filter((m) => m.id.trim()),
    };
    if (!provObj.models.length) { api2.toast('至少需要一个模型', true); return; }
    // Only send apiKey when the user typed a new one (empty = keep existing).
    if (keyInp.value.trim()) provObj.apiKey = keyInp.value.trim();
    saveBtn.disabled = true;
    // providerId (NOT id): the RPC envelope already carries a top-level id
    // (response correlation); a duplicate key makes the server's dynamic JSON
    // parser reject the whole command.
    const r = await api2.rpc('set_provider', { action: isNew ? 'add' : 'update', providerId: id, provider: provObj });
    saveBtn.disabled = false;
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast(isNew ? '供应商已添加' : '供应商已保存', false);
    modelsSel = id;
    presetSel = null;
    // The backend hot-reloaded cfg.models; re-fetch so the chat model dropdown
    // picks up the new list (app.js reduce consumes get_available_models).
    api2.rpc('get_available_models');
    await refreshSettings(api2);
    render();
  });

  delBtn.addEventListener('click', async () => {
    if (!p) return;
    if (!(await confirmDialog({ title: '删除供应商', message: '删除供应商 <b>' + escapeHtml(p.name || p.id) + '</b>？其下的自定义模型将一并消失。', okText: '删除', danger: true, icon: '×' }))) return;
    delBtn.disabled = true;
    const r = await api2.rpc('set_provider', { action: 'remove', providerId: p.id });
    delBtn.disabled = false;
    if (!r.success) { api2.toast(r.error || '删除失败', true); return; }
    api2.toast('供应商已删除', false);
    modelsSel = null;
    api2.rpc('get_available_models');
    await refreshSettings(api2);
    render();
  });
}

// Re-fetch get_settings and update the module-level `data` + re-render.
async function refreshSettings(api2) {
  const cwd = targetProjectCwd();
  const r = await api2.rpc('get_settings', cwd ? { cwd } : {});
  if (!r.success) return;
  data = r.data || {};
  if (open) render();
}

// Parse MEMORY.md raw text into entries. Each long-term entry is
// "<!-- stamp -->\n<text>\n"; we surface the text and keep the stamp for the
// forget-needle. Blank lines separate entries.
function parseMemEntries(raw) {
  const entries = [];
  let cur = { stamp: '', lines: [] };
  for (const line of (raw || '').split('\n')) {
    const cm = line.match(/^<!--\s*(.*?)\s*-->$/);
    if (cm) {
      if (cur.lines.length) { cur.text = cur.lines.join(' '); entries.push(cur); }
      cur = { stamp: cm[1], lines: [] };
    } else if (line.trim()) {
      cur.lines.push(line.trim());
    }
  }
  if (cur.lines.length) { cur.text = cur.lines.join(' '); entries.push(cur); }
  return entries;
}

function renderMemory(d, el, api2) {
  const mem = d.memory || {};
  for (const [scope, label] of [['global', '全局记忆'], ['project', '项目记忆（' + (d.projectCwd || '') + '）']]) {
    const h = document.createElement('h3');
    h.className = 'sub-h';
    h.textContent = label;
    el.appendChild(h);
    if (scope === 'project' && !d.projectTrusted) {
      el.appendChild(elMsg('该项目未信任，项目记忆不可用（在「项目设置」页信任后刷新）。'));
      continue;
    }
    const raw = (mem[scope] || '').trim();
    const entries = parseMemEntries(raw);
    if (!entries.length) {
      el.appendChild(elMsg('（空）'));
    }
    const list = document.createElement('div');
    list.className = 'mem-list';
    for (const e of entries) {
      const item = document.createElement('div');
      item.className = 'mem-item';
      const body = document.createElement('div');
      body.className = 'mem-text';
      body.textContent = e.text;
      body.title = e.stamp ? ('记录于 ' + e.stamp) : '';
      const rm = document.createElement('button');
      rm.className = 'btn ghost icon mem-del';
      rm.textContent = '✕';
      rm.title = '删除这条记忆';
      rm.addEventListener('click', async () => {
        if (!(await confirmDialog({ title: '删除这条记忆', message: escapeHtml(e.text.slice(0, 200)), okText: '删除', danger: true, icon: '×' }))) return;
        const r = await api2.rpc('set_memory', { action: 'forget', scope, target: 'long_term', needle: e.text, cwd: targetProjectCwd() });
        if (!r.success) { api2.toast(r.error || '删除失败', true); return; }
        api2.toast('已删除', false);
        await refreshSettings(api2);
      });
      item.append(body, rm);
      list.appendChild(item);
    }
    el.appendChild(list);
    // Add-entry box for this scope.
    const addBox = document.createElement('div');
    addBox.className = 'mem-add';
    const ta = document.createElement('textarea');
    ta.className = 'sfield text';
    ta.rows = 2;
    ta.placeholder = '新记忆（一句话，持久事实/偏好/决策）';
    const targetSel = document.createElement('select');
    targetSel.className = 'select sfield';
    targetSel.innerHTML = '<option value="long_term">长期记忆</option><option value="daily">今日日志</option><option value="scratchpad">待办便签</option>';
    const addBtn = document.createElement('button');
    addBtn.className = 'btn primary';
    addBtn.textContent = '添加';
    addBtn.addEventListener('click', async () => {
      const text = ta.value.trim();
      if (!text) { api2.toast('内容不能为空', true); return; }
      addBtn.disabled = true;
      const r = await api2.rpc('set_memory', { action: 'write', scope, target: targetSel.value, text, cwd: targetProjectCwd() });
      addBtn.disabled = false;
      if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
      api2.toast('已添加', false);
      await refreshSettings(api2);
    });
    addBox.append(ta, targetSel, addBtn);
    el.appendChild(addBox);
  }
  const note = document.createElement('p');
  note.className = 'srow-hint';
  note.textContent = '记忆与 TUI 的 memory 工具共享同一批文件，这里改完 TUI 立即可见。';
  el.appendChild(note);
}

function renderTools(d, el, api2) {
  const s = d.settings || {};
  const reg = s.registryTools || [];
  const defaultSet = s.defaultToolSet || [];
  // The modifier list is diffed against the BUILT-IN set, not the resolved
  // one: defaultToolSet already absorbs earlier customizations, so diffing
  // against it made saving one tool drop another's modifier (only one
  // non-default tool could ever be on).
  const builtinSet = s.builtinDefaultTools || [];
  const builtin = reg.filter((t) => !t.mcp);
  const mcpTools = reg.filter((t) => t.mcp);

  // ---- 1. permission mode -------------------------------------------
  const pm = document.createElement('select');
  pm.className = 'select sfield';
  pm.innerHTML = '<option value="off">关闭（off）— 不做权限检查</option><option value="strict">严格（strict）— ask 降级为 deny</option><option value="custom">自定义（custom）— 按下方规则</option>';
  pm.value = s.permissionMode || 'off';
  pm.addEventListener('change', () => api2.saveSetting('permissionMode', pm.value, 'global'));
  row(el, '权限模式', pm, 'custom = 按下方规则逐条判定；strict = 所有 ask 直接 deny（无头安全）');

  // ---- 2. builtin tool switches -------------------------------------
  // defaultTools semantics (selection.zig): plain names REPLACE the default
  // set; +name/-name MODIFIERS adjust it. The page shows one switch per
  // builtin tool; saving diffs the switches against the resolved default
  // set and writes the modifier list (empty diff = null = back to default).
  const h1 = document.createElement('h3');
  h1.className = 'sub-h';
  h1.textContent = '内置工具（' + builtin.length + '）';
  el.appendChild(h1);
  const note1 = document.createElement('div');
  note1.className = 'smsg';
  note1.textContent = '开关控制声明给模型的工具集（defaultTools）。拨动即保存并热生效；取消默认集里的工具记为 -name，开启默认集外的记为 +name，全部与默认一致则恢复默认。MCP 工具不受影响。';
  el.appendChild(note1);
  const switches = new Map(); // name -> checkbox
  // Immediate save (like every other section): flip a switch and it is
  // persisted + hot-applied right away. No separate apply button — the
  // button made it look like the toggle alone was a no-op.
  const saveToolSwitches = async () => {
    const mods = [];
    for (const [name, cb] of switches) {
      const base = builtinSet.includes(name);
      if (!base && cb.checked) mods.push('+' + name);
      else if (base && !cb.checked) mods.push('-' + name);
    }
    const ok = await api2.saveSetting('defaultTools', mods.length ? mods : null, 'global');
    if (ok) api2.toast(mods.length ? '已保存：' + mods.join(' ') : '已恢复默认工具集', false);
  };
  for (const t of builtin) {
    const def = defaultSet.includes(t.name);
    // Initial state comes from the SETTING (defaultToolSet), not the live
    // registry: tool_search flips `active` at runtime, and saving an
    // untouched switch must not write a modifier for it.
    const cb = toggle(el, t.name, def, () => saveToolSwitches(), '');
    // toggle() now renders name-first / switch-last natively; just make the
    // tool name monospace like the other list rows.
    cb.closest('.srow').querySelector('.switch-label').style.fontFamily = 'var(--mono)';
    cb.title = '默认集：' + (def ? '是' : '否') + (t.active !== def ? '（运行中已变更）' : '');
    switches.set(t.name, cb);
  }

  // ---- 3. permission rules ------------------------------------------
  // permissionGlobal is the RAW global-file object (project rules live in
  // the project file and are NOT edited here).
  const pg = s.permissionGlobal || { tools: {}, bash: {}, default: 'allow' };
  const h2 = document.createElement('h3');
  h2.className = 'sub-h';
  h2.textContent = '权限规则（全局 settings.json）';
  el.appendChild(h2);
  const note2 = document.createElement('div');
  note2.className = 'smsg';
  note2.textContent = '格式：模式 → 动作（allow / ask / deny），支持 * 通配；最后匹配的规则生效。工具规则按工具名匹配，bash 规则按命令前缀匹配（如 "git push*"）。';
  el.appendChild(note2);
  const rulesBox = document.createElement('div');
  rulesBox.className = 'perm-rules';
  el.appendChild(rulesBox);
  const ruleState = { tools: Object.entries(pg.tools || {}), bash: Object.entries(pg.bash || {}) };
  const paintRules = () => {
    rulesBox.textContent = '';
    for (const kind of ['tools', 'bash']) {
      const kh = document.createElement('div');
      kh.className = 'perm-kind';
      kh.textContent = kind === 'tools' ? '工具（按工具名）' : 'bash（按命令模式）';
      rulesBox.appendChild(kh);
      const rows = [];
      ruleState[kind].forEach(([pattern, action], idx) => {
        const r = document.createElement('div');
        r.className = 'perm-row';
        const pin = document.createElement('input');
        pin.className = 'sfield text perm-pattern';
        pin.value = pattern;
        pin.placeholder = kind === 'tools' ? '如 read / mcp__*' : '如 git push*';
        pin.addEventListener('input', () => { ruleState[kind][idx][0] = pin.value; });
        const sel = document.createElement('select');
        sel.className = 'sfield select perm-action';
        sel.innerHTML = '<option value="allow">allow</option><option value="ask">ask</option><option value="deny">deny</option>';
        sel.value = action;
        sel.addEventListener('change', () => { ruleState[kind][idx][1] = sel.value; });
        const del = document.createElement('button');
        del.className = 'btn ghost icon perm-del';
        del.textContent = '✕';
        del.title = '删除规则';
        del.addEventListener('click', () => { ruleState[kind].splice(idx, 1); paintRules(); });
        r.append(pin, sel, del);
        rulesBox.appendChild(r);
        rows.push(r);
      });
      const add = document.createElement('button');
      add.className = 'btn ghost perm-add';
      add.textContent = '+ 添加规则';
      add.addEventListener('click', () => { ruleState[kind].push(['', 'deny']); paintRules(); });
      rulesBox.appendChild(add);
    }
  };
  paintRules();
  const defSel = document.createElement('select');
  defSel.className = 'select sfield';
  defSel.innerHTML = '<option value="allow">allow（默认放行）</option><option value="ask">ask（默认询问）</option><option value="deny">deny（默认拒绝）</option>';
  defSel.value = pg.default || 'allow';
  // Save the whole permission object (rules + default). Shared by the
  // 未匹配时 select (immediate, like every other control) and the button.
  const persistPermission = async () => {
    const obj = {
      tools: Object.fromEntries(ruleState.tools.filter(([p]) => p.trim())),
      bash: Object.fromEntries(ruleState.bash.filter(([p]) => p.trim())),
      default: defSel.value,
    };
    const ok = await api2.saveSetting('permission', obj, 'global');
    if (ok) api2.toast('权限规则已保存', false);
  };
  defSel.addEventListener('change', () => persistPermission());
  row(el, '未匹配时', defSel, '没有任何规则命中时的动作（permission.default），即改即存');
  const savePerm = document.createElement('button');
  savePerm.className = 'btn primary';
  savePerm.textContent = '保存权限规则';
  savePerm.addEventListener('click', () => persistPermission());
  el.appendChild(savePerm);

  // ---- 4. command tools ---------------------------------------------
  const h3 = document.createElement('h3');
  h3.className = 'sub-h';
  h3.textContent = '命令工具（commandTools）';
  el.appendChild(h3);
  const note3 = document.createElement('div');
  note3.className = 'smsg';
  note3.textContent = '把 shell 命令绑定为模型可调用的工具。argsStyle：stdin = JSON 参数整体写入 stdin；argv = 命令是模板，${key} 占位符用 schema 声明的属性替换。';
  el.appendChild(note3);
  const ct = s.commandTools || [];
  const ctBox = document.createElement('div');
  ctBox.className = 'ct-list';
  el.appendChild(ctBox);
  const ctState = ct.map((t) => ({ ...t }));
  const paintCt = () => {
    ctBox.textContent = '';
    ctState.forEach((t, idx) => {
      const card = document.createElement('div');
      card.className = 'ct-card';
      const name = document.createElement('input');
      name.className = 'sfield text ct-name';
      name.value = t.name || '';
      name.placeholder = '工具名';
      name.addEventListener('input', () => { t.name = name.value; });
      const cmd = document.createElement('input');
      cmd.className = 'sfield text ct-cmd';
      cmd.value = t.command || '';
      cmd.placeholder = '命令，如 ./scripts/deploy.sh ${target}';
      cmd.addEventListener('input', () => { t.command = cmd.value; });
      const desc = document.createElement('input');
      desc.className = 'sfield text ct-desc';
      desc.value = t.description || '';
      desc.placeholder = '描述（给模型看的用途说明）';
      desc.addEventListener('input', () => { t.description = desc.value; });
      const style = document.createElement('select');
      style.className = 'sfield select ct-style';
      style.innerHTML = '<option value="stdin">stdin</option><option value="argv">argv（模板）</option>';
      style.value = t.argsStyle || 'stdin';
      style.addEventListener('change', () => { t.argsStyle = style.value; });
      const timeout = document.createElement('input');
      timeout.className = 'sfield text ct-timeout';
      timeout.value = t.timeoutSec || '';
      timeout.placeholder = '超时秒（默认 120）';
      timeout.addEventListener('input', () => { t.timeoutSec = parseInt(timeout.value, 10) || 0; });
      const del = document.createElement('button');
      del.className = 'btn ghost icon ct-del';
      del.textContent = '✕';
      del.title = '删除';
      del.addEventListener('click', () => { ctState.splice(idx, 1); paintCt(); });
      card.append(name, cmd, desc, style, timeout, del);
      ctBox.appendChild(card);
    });
  };
  paintCt();
  const addCt = document.createElement('button');
  addCt.className = 'btn ghost';
  addCt.textContent = '+ 添加命令工具';
  addCt.addEventListener('click', () => { ctState.push({ name: '', command: '', description: '', argsStyle: 'stdin', timeoutSec: 0, maxOutputBytes: 0 }); paintCt(); });
  const saveCt = document.createElement('button');
  saveCt.className = 'btn primary';
  saveCt.textContent = '保存命令工具';
  saveCt.addEventListener('click', async () => {
    const list = ctState
      .filter((t) => t.name.trim() && t.command.trim())
      .map((t) => {
        const o = { name: t.name.trim(), command: t.command.trim() };
        if (t.description.trim()) o.description = t.description.trim();
        if (t.argsStyle && t.argsStyle !== 'stdin') o.argsStyle = t.argsStyle;
        if (t.timeoutSec) o.timeoutSec = t.timeoutSec;
        if (t.maxOutputBytes) o.maxOutputBytes = t.maxOutputBytes;
        return o;
      });
    const ok = await api2.saveSetting('commandTools', list, 'global');
    if (ok) api2.toast('命令工具已保存（' + list.length + '）', false);
  });
  el.append(addCt, saveCt);

  // ---- 5. MCP tools (read-only) -------------------------------------
  if (mcpTools.length) {
    const h4 = document.createElement('h3');
    h4.className = 'sub-h';
    h4.textContent = 'MCP 工具（' + mcpTools.length + '，只读）';
    el.appendChild(h4);
    const note4 = document.createElement('div');
    note4.className = 'smsg';
    note4.textContent = '由 MCP 服务器注册（见「MCP 服务器」页），此处仅展示。';
    el.appendChild(note4);
    for (const t of mcpTools) {
      const line = document.createElement('div');
      line.className = 'ct-line' + (t.active ? '' : ' off');
      line.textContent = t.name + (t.active ? '' : '（未激活）');
      el.appendChild(line);
    }
  }
}

function renderMcp(d, el, api2) {
  const users = d.mcpUser || [];
  const projs = d.mcpProject || [];
  // Project entries that shadow a same-name global one (merged view would
  // hide the global entry; the badge makes the override visible).
  const userNames = new Set(users.map((s) => s.name));

  const section = (title, list, scope) => {
    if (!list.length) return;
    const h = document.createElement('h3');
    h.className = 'sub-h';
    h.textContent = title + '（' + list.length + '）';
    el.appendChild(h);
    for (const s of list) {
      const card = document.createElement('div');
      card.className = 'prov-card mcp-card';
      const head = document.createElement('div');
      head.className = 'prov-head';
      const nm = document.createElement('span');
      nm.className = 'prov-name';
      nm.textContent = s.name;
      const st = document.createElement('span');
      st.className = 'prov-dot' + (s.enabled ? ' on' : '');
      st.title = s.enabled ? '已启用（点击禁用）' : '已禁用（点击启用）';
      st.style.cursor = 'pointer';
      st.addEventListener('click', async (ev) => {
        ev.stopPropagation();
        const r = await api2.rpc('set_mcp', {
          action: 'add', name: s.name, scope, cwd: targetProjectCwd(),
          server: mcpServerPayload(s, !s.enabled),
        });
        if (!r.success) { api2.toast(r.error || '切换失败', true); return; }
        api2.toast(s.name + (s.enabled ? ' 已禁用' : ' 已启用'), false);
        await refreshSettings(api2);
      });
      head.append(nm, st);
      if (scope === 'project' && userNames.has(s.name)) {
        const ov = document.createElement('span');
        ov.className = 'prov-ovr';
        ov.textContent = '覆盖全局';
        ov.title = '存在同名全局服务器，运行时以本条（项目）为准';
        head.appendChild(ov);
      }
      const srcTag = document.createElement('span');
      srcTag.className = 'prov-src';
      srcTag.textContent = scope === 'project' ? '项目' : '全局';
      const del = document.createElement('button');
      del.className = 'btn ghost icon mcp-del';
      del.textContent = '✕';
      del.title = '删除';
      del.addEventListener('click', async () => {
        if (!(await confirmDialog({ title: '删除 MCP 服务器', message: '删除 <b>' + escapeHtml(s.name) + '</b>（' + (scope === 'project' ? '项目' : '全局') + '）？', okText: '删除', danger: true, icon: '×' }))) return;
        const r = await api2.rpc('set_mcp', { action: 'remove', name: s.name, scope, cwd: targetProjectCwd() });
        if (!r.success) { api2.toast(r.error || '删除失败', true); return; }
        api2.toast('已删除', false);
        await refreshSettings(api2);
      });
      head.append(srcTag, del);
      card.appendChild(head);
      const cmd = document.createElement('div');
      cmd.className = 'prov-meta';
      cmd.textContent = s.command ? [s.command, ...(s.args || [])].join(' ') : (s.url || s.kind);
      card.appendChild(cmd);
      // Click the card → inline edit form (add with the same name IS an
      // update: mcp.addServer replaces the entry in place).
      const edit = document.createElement('button');
      edit.className = 'btn ghost icon mcp-edit';
      edit.title = '编辑';
      // Inline SVG (lucide "settings" gear) — a text glyph varies by font.
      edit.innerHTML = '<svg class="mcp-gear" viewBox="0 0 24 24" fill="currentColor"><path d="M19.14 12.94c.04-.3.06-.61.06-.94 0-.32-.02-.64-.07-.94l2.03-1.58a.49.49 0 0 0 .12-.61l-1.92-3.32a.49.49 0 0 0-.59-.22l-2.39.96c-.5-.38-1.03-.7-1.62-.94l-.36-2.54a.49.49 0 0 0-.48-.41h-3.84a.49.49 0 0 0-.47.41l-.36 2.54c-.59.24-1.13.57-1.62.94l-2.39-.96a.49.49 0 0 0-.59.22L2.74 9.37c-.12.21-.08.47.12.61l2.03 1.58c-.05.3-.09.63-.09.94s.02.64.07.94l-2.03 1.58a.49.49 0 0 0-.12.61l1.92 3.32c.12.22.37.29.59.22l2.39-.96c.5.38 1.03.7 1.62.94l.36 2.54c.05.24.24.41.48.41h3.84c.24 0 .44-.17.47-.41l.36-2.54c.59-.24 1.13-.56 1.62-.94l2.39.96c.22.08.47 0 .59-.22l1.92-3.32c.12-.22.07-.47-.12-.61l-2.01-1.58zM12 15.6A3.6 3.6 0 1 1 12 8.4a3.6 3.6 0 0 1 0 7.2z"/></svg>';
      edit.addEventListener('click', () => {
        const box = document.createElement('div');
        box.className = 'mcp-edit-box';
        card.appendChild(box);
        paintMcpForm(box, s, scope, api2, () => { edit.style.display = 'none'; box.remove(); });
      });
      card.appendChild(edit);
      el.appendChild(card);
    }
  };
  section('全局服务器（~/.ycode/mcp.json）', users, 'global');
  section('项目服务器（.ycode/mcp.json）', projs, 'project');
  if (!users.length && !projs.length) {
    el.appendChild(elMsg('还没有 MCP 服务器。在下方添加，或直接编辑 ~/.ycode/mcp.json / 项目 .ycode/mcp.json 的 mcpServers。'));
  }

  // ---- add form ------------------------------------------------------
  const h = document.createElement('h3');
  h.className = 'sub-h';
  h.textContent = '添加 MCP 服务器';
  el.appendChild(h);
  const form = document.createElement('div');
  form.className = 'mcp-add';
  const f = (label, ph) => {
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph || '';
    const r = row(form, label, null);
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  // kind: stdio / http
  const kindRow = row(form, '类型', null);
  const kindSel = document.createElement('select');
  kindSel.className = 'sfield text';
  for (const [v, t] of [['stdio', 'stdio（本地命令）'], ['http', 'http（远程 URL）']]) {
    const op = document.createElement('option');
    op.value = v; op.textContent = t;
    kindSel.appendChild(op);
  }
  kindRow.querySelector('.srow-control').appendChild(kindSel);
  // scope: global / project
  const scopeRow = row(form, '作用域', null);
  const scopeSel = document.createElement('select');
  scopeSel.className = 'sfield text';
  for (const [v, t] of [['global', '全局（~/.ycode/mcp.json）'], ['project', '项目（.ycode/mcp.json）']]) {
    const op = document.createElement('option');
    op.value = v; op.textContent = t;
    scopeSel.appendChild(op);
  }
  scopeRow.querySelector('.srow-control').appendChild(scopeSel);
  const nInp = f('名称', 'server name');
  const cInp = f('命令', 'command，如 npx');
  const aInp = f('参数', 'args，空格分隔，如 -y @modelcontextprotocol/server-filesystem /path');
  const uInp = f('URL', 'https://…（http 类型必填）');
  const eInp = f('环境变量', 'KEY=VALUE 空格分隔（可选）');
  // Hide the WHOLE row (label + input) for the inactive kind — hiding the
  // input alone left a dangling "URL" label under stdio.
  const syncKind = () => {
    const isHttp = kindSel.value === 'http';
    uInp.closest('.srow').style.display = isHttp ? '' : 'none';
    cInp.closest('.srow').style.display = isHttp ? 'none' : '';
    aInp.closest('.srow').style.display = isHttp ? 'none' : '';
  };
  kindSel.addEventListener('change', syncKind);
  syncKind();
  const addBtn = document.createElement('button');
  addBtn.className = 'btn primary';
  addBtn.textContent = '添加';
  addBtn.addEventListener('click', async () => {
    const name = nInp.value.trim();
    if (!name) { api2.toast('名称必填', true); return; }
    const server = {};
    if (kindSel.value === 'http') {
      const url = uInp.value.trim();
      if (!url) { api2.toast('http 类型需要 URL', true); return; }
      server.url = url;
    } else {
      const cmd = cInp.value.trim();
      if (!cmd) { api2.toast('stdio 类型需要命令', true); return; }
      server.command = cmd;
      const args = aInp.value.trim() ? aInp.value.trim().split(/\s+/) : [];
      if (args.length) server.args = args;
    }
    const env = parseKv(eInp.value.trim());
    if (env.length) server.env = kvToObj(env);
    server.enabled = true;
    const r = await api2.rpc('set_mcp', { action: 'add', name, scope: scopeSel.value, server, cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '添加失败', true); return; }
    api2.toast('已添加（' + (scopeSel.value === 'project' ? '项目' : '全局') + '）', false);
    await refreshSettings(api2);
  });
  form.appendChild(addBtn);
  el.appendChild(form);
}

// "KEY=VALUE KEY2=V2" → [{key, value}] (the mcp.json env shape).
function parseKv(s) {
  const out = [];
  for (const part of (s || '').split(/\s+/)) {
    if (!part) continue;
    const i = part.indexOf('=');
    if (i <= 0) continue;
    out.push({ key: part.slice(0, i), value: part.slice(i + 1) });
  }
  return out;
}

// The mcp.json entry shape for a server (used by the edit form's save).
// env / headers are OBJECTS in mcp.json ({"KEY":"VALUE"}) — the settings
// payload carries them as [{key,value}] arrays, so convert on the way in.
function mcpServerPayload(s, enabled) {
  const out = { enabled: enabled !== false };
  if (s.kind === 'http') {
    if (s.url) out.url = s.url;
    const h = kvFromObj(s.headers);
    if (h.length) out.headers = kvToObj(h);
  } else {
    if (s.command) out.command = s.command;
    if (s.args && s.args.length) out.args = s.args;
    const e = kvFromObj(s.env);
    if (e.length) out.env = kvToObj(e);
  }
  if (s.exposure) out.exposure = s.exposure;
  return out;
}

function kvToObj(arr) {
  const o = {};
  for (const x of arr) o[x.key] = x.value;
  return o;
}

// get_settings carries env/headers as OBJECTS (the mcp.json shape); the
// forms edit them as [{key, value}] arrays.
function kvFromObj(o) {
  if (Array.isArray(o)) return o;
  if (!o) return [];
  return Object.entries(o).map(([key, value]) => ({ key, value }));
}

// Inline edit form inside a card. Saves via set_mcp add (same name =
// replace-in-place), so one path covers add + update.
function paintMcpForm(box, s, scope, api2, onDone) {
  const kvInp = (label, ph, arr) => {
    const r = row(box, label, null);
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph || '';
    inp.value = (arr || []).map((x) => [x.key, x.value].join('=')).join(' ');
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  const nameEl = document.createElement('div');
  nameEl.className = 'prov-meta';
  nameEl.textContent = s.name;
  box.appendChild(nameEl);
  let urlInp = null, cmdInp = null, argsInp = null, hdrInp = null, envInp = null;
  const f = (label, ph, val) => {
    const r = row(box, label, null);
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph || '';
    inp.value = val || '';
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  if (s.kind === 'http') {
    urlInp = f('URL', 'https://…', s.url || '');
    hdrInp = kvInp('请求头', 'Authorization=Bearer …', kvFromObj(s.headers));
  } else {
    cmdInp = f('命令', 'npx', s.command || '');
    argsInp = f('参数', (s.args || []).join(' '), (s.args || []).join(' '));
    envInp = kvInp('环境变量', 'KEY=VALUE', kvFromObj(s.env));
  }
  const expInp = f('工具暴露', 'codemode / deferred / direct / hidden（留空默认）', s.exposure || '');
  const btns = document.createElement('div');
  btns.className = 'prov-actions';
  const save = document.createElement('button');
  save.className = 'btn primary';
  save.textContent = '保存';
  const cancel = document.createElement('button');
  cancel.className = 'btn ghost';
  cancel.textContent = '取消';
  btns.append(save, cancel);
  box.appendChild(btns);
  cancel.addEventListener('click', onDone);
  save.addEventListener('click', async () => {
    const server = { enabled: s.enabled };
    if (s.kind === 'http') {
      const url = urlInp.value.trim();
      if (!url) { api2.toast('URL 必填', true); return; }
      server.url = url;
      const h = parseKv(hdrInp.value);
      if (h.length) server.headers = kvToObj(h);
    } else {
      const cmd = cmdInp.value.trim();
      if (!cmd) { api2.toast('命令必填', true); return; }
      server.command = cmd;
      const a = argsInp.value.trim() ? argsInp.value.trim().split(/\s+/) : [];
      if (a.length) server.args = a;
      const e = parseKv(envInp.value);
      if (e.length) server.env = kvToObj(e);
    }
    const ex = expInp.value.trim();
    if (ex) server.exposure = ex;
    const r = await api2.rpc('set_mcp', { action: 'add', name: s.name, scope, server, cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('已保存', false);
    onDone();
    await refreshSettings(api2);
  });
}

function renderSubagents(d, el, api2) {
  const users = d.agentUser || [];
  const projs = d.agentProject || [];
  const userNames = new Set(users.map((s) => s.name));

  const section = (title, list, scope) => {
    if (!list.length) return;
    const h = document.createElement('h3');
    h.className = 'sub-h';
    h.textContent = title + '（' + list.length + '）';
    el.appendChild(h);
    for (const s of list) {
      const card = document.createElement('div');
      card.className = 'prov-card mcp-card';
      const head = document.createElement('div');
      head.className = 'prov-head';
      const nm = document.createElement('span');
      nm.className = 'prov-name';
      nm.textContent = s.name;
      head.appendChild(nm);
      if (scope === 'project' && userNames.has(s.name)) {
        const ov = document.createElement('span');
        ov.className = 'prov-ovr';
        ov.textContent = '覆盖全局';
        ov.title = '存在同名全局代理，运行时以本条（项目）为准';
        head.appendChild(ov);
      }
      const srcTag = document.createElement('span');
      srcTag.className = 'prov-src';
      srcTag.textContent = scope === 'project' ? '项目' : '全局';
      const del = document.createElement('button');
      del.className = 'btn ghost icon mcp-del';
      del.textContent = '✕';
      del.title = '删除';
      del.addEventListener('click', async () => {
        if (!(await confirmDialog({ title: '删除子代理', message: '删除 <b>' + escapeHtml(s.name) + '</b>（' + (scope === 'project' ? '项目' : '全局') + '）？', okText: '删除', danger: true, icon: '×' }))) return;
        const r = await api2.rpc('set_agent', { action: 'remove', name: s.name, scope, cwd: targetProjectCwd() });
        if (!r.success) { api2.toast(r.error || '删除失败', true); return; }
        api2.toast('已删除', false);
        await refreshSettings(api2);
      });
      head.append(srcTag, del);
      card.appendChild(head);
      if (s.description) {
        const ds = document.createElement('div');
        ds.className = 'prov-meta';
        ds.textContent = s.description;
        card.appendChild(ds);
      }
      // tool / model / thinking meta line
      const metaBits = [];
      if (s.tools && s.tools.length) metaBits.push('工具: ' + s.tools.join(', '));
      if (s.model) metaBits.push('模型: ' + s.model);
      if (s.thinking) metaBits.push('思考: ' + s.thinking);
      if (metaBits.length) {
        const mt = document.createElement('div');
        mt.className = 'prov-meta';
        mt.textContent = metaBits.join(' · ');
        card.appendChild(mt);
      }
      // Click the card → inline edit form (add with the same name IS an
      // update: the file is replaced in place).
      const edit = document.createElement('button');
      edit.className = 'btn ghost icon mcp-edit';
      edit.title = '编辑';
      edit.innerHTML = '<svg class="mcp-gear" viewBox="0 0 24 24" fill="currentColor"><path d="M19.14 12.94c.04-.3.06-.61.06-.94 0-.32-.02-.64-.07-.94l2.03-1.58a.49.49 0 0 0 .12-.61l-1.92-3.32a.49.49 0 0 0-.59-.22l-2.39.96c-.5-.38-1.03-.7-1.62-.94l-.36-2.54a.49.49 0 0 0-.48-.41h-3.84a.49.49 0 0 0-.47.41l-.36 2.54c-.59.24-1.13.57-1.62.94l-2.39-.96a.49.49 0 0 0-.59.22L2.74 9.37c-.12.21-.08.47.12.61l2.03 1.58c-.05.3-.09.63-.09.94s.02.64.07.94l-2.03 1.58a.49.49 0 0 0-.12.61l1.92 3.32c.12.22.37.29.59.22l2.39-.96c.5.38 1.03.7 1.62.94l.36 2.54c.05.24.24.41.48.41h3.84c.24 0 .44-.17.47-.41l.36-2.54c.59-.24 1.13-.56 1.62-.94l2.39.96c.22.08.47 0 .59-.22l1.92-3.32c.12-.22.07-.47-.12-.61l-2.01-1.58zM12 15.6A3.6 3.6 0 1 1 12 8.4a3.6 3.6 0 0 1 0 7.2z"/></svg>';
      edit.addEventListener('click', () => {
        const box = document.createElement('div');
        box.className = 'mcp-edit-box';
        card.appendChild(box);
        paintAgentForm(box, s, scope, api2, () => { edit.style.display = 'none'; box.remove(); });
      });
      card.appendChild(edit);
      el.appendChild(card);
    }
  };
  section('全局代理（~/.ycode/agents/）', users, 'global');
  section('项目代理（.ycode/agents/）', projs, 'project');
  if (!users.length && !projs.length) {
    el.appendChild(elMsg('还没有子代理定义。把带 frontmatter 的 .md 放进 ~/.ycode/agents/ 或 <项目>/.ycode/agents/，或在下方添加。'));
  }

  // ---- add form ------------------------------------------------------
  const h = document.createElement('h3');
  h.className = 'sub-h';
  h.textContent = '添加子代理';
  el.appendChild(h);
  const form = document.createElement('div');
  form.className = 'mcp-add';
  const f = (label, ph) => {
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph || '';
    const r = row(form, label, null);
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  // scope: global / project
  const scopeRow = row(form, '作用域', null);
  const scopeSel = document.createElement('select');
  scopeSel.className = 'sfield text';
  for (const [v, t] of [['global', '全局（~/.ycode/agents/）'], ['project', '项目（.ycode/agents/）']]) {
    const op = document.createElement('option');
    op.value = v; op.textContent = t;
    scopeSel.appendChild(op);
  }
  scopeRow.querySelector('.srow-control').appendChild(scopeSel);
  const nInp = f('名称', 'agent name（如 reviewer）');
  const dInp = f('描述', '一句话描述（模型据此选择代理）');
  const tInp = f('工具', '逗号分隔，留空=默认工具集，如 read, grep, find, ls');
  const mInp = f('模型', '模型 id（可选，覆盖会话模型）');
  const thInp = f('思考', 'off / low / medium / high / max（可选）');
  // system prompt: textarea
  const pRow = row(form, '系统提示词', null);
  const pTa = document.createElement('textarea');
  pTa.className = 'sfield text';
  pTa.rows = 5;
  pTa.placeholder = '子代理的系统提示词（正文）…';
  pRow.querySelector('.srow-control').appendChild(pTa);
  const addBtn = document.createElement('button');
  addBtn.className = 'btn primary';
  addBtn.textContent = '添加';
  addBtn.addEventListener('click', async () => {
    const name = nInp.value.trim();
    if (!name) { api2.toast('名称必填', true); return; }
    const payload = agentPayload(name, scopeSel.value, dInp.value, tInp.value, mInp.value, thInp.value, pTa.value);
    const r = await api2.rpc('set_agent', { action: 'add', ...payload, cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '添加失败', true); return; }
    api2.toast('已添加（' + (scopeSel.value === 'project' ? '项目' : '全局') + '）', false);
    await refreshSettings(api2);
  });
  form.appendChild(addBtn);
  el.appendChild(form);
}

// Build the set_agent payload from form fields (shared by add + edit).
function agentPayload(name, scope, description, tools, model, thinking, prompt) {
  const out = { name, scope };
  if (description && description.trim()) out.description = description.trim();
  if (tools && tools.trim()) {
    out.tools = tools.split(/[,，\s]+/).map((x) => x.trim()).filter(Boolean);
  }
  if (model && model.trim()) out.model = model.trim();
  if (thinking && thinking.trim()) out.thinking = thinking.trim();
  if (prompt && prompt.trim()) out.prompt = prompt;
  return out;
}

// Inline edit form inside a subagent card. Saves via set_agent add
// (same name = replace-in-place).
function paintAgentForm(box, s, scope, api2, onDone) {
  const f = (label, ph, val) => {
    const r = row(box, label, null);
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph || '';
    inp.value = val || '';
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  const nameEl = document.createElement('div');
  nameEl.className = 'prov-meta';
  nameEl.textContent = s.name;
  box.appendChild(nameEl);
  const dInp = f('描述', '一句话描述', s.description || '');
  const tInp = f('工具', '逗号分隔', (s.tools || []).join(', '));
  const mInp = f('模型', '模型 id（可选）', s.model || '');
  const thInp = f('思考', 'off / low / medium / high / max（可选）', s.thinking || '');
  const pRow = row(box, '系统提示词', null);
  const pTa = document.createElement('textarea');
  pTa.className = 'sfield text';
  pTa.rows = 6;
  pTa.value = s.prompt || '';
  pRow.querySelector('.srow-control').appendChild(pTa);
  const btns = document.createElement('div');
  btns.className = 'prov-actions';
  const save = document.createElement('button');
  save.className = 'btn primary';
  save.textContent = '保存';
  const cancel = document.createElement('button');
  cancel.className = 'btn ghost';
  cancel.textContent = '取消';
  btns.append(save, cancel);
  box.appendChild(btns);
  cancel.addEventListener('click', onDone);
  save.addEventListener('click', async () => {
    const payload = agentPayload(s.name, scope, dInp.value, tInp.value, mInp.value, thInp.value, pTa.value);
    const r = await api2.rpc('set_agent', { action: 'add', ...payload, cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('已保存', false);
    onDone();
    await refreshSettings(api2);
  });
}

function renderSkills(d, el, api2) {
  const skills = d.skills || [];
  if (!skills.length) {
    el.appendChild(elMsg('没有发现技能。把 SKILL.md 放进 ~/.ycode/skills/ 或 <项目>/.ycode/skills/。'));
    return;
  }
  for (const sk of skills) {
    const card = document.createElement('div');
    card.className = 'prov-card';
    const nm = document.createElement('div');
    nm.className = 'prov-name';
    nm.textContent = '/' + sk.name;
    card.appendChild(nm);
    if (sk.description) {
      const ds = document.createElement('div');
      ds.className = 'prov-meta';
      ds.textContent = sk.description;
      card.appendChild(ds);
    }
    const p = document.createElement('div');
    p.className = 'prov-src';
    p.textContent = sk.path;
    p.title = sk.path;
    card.appendChild(p);
    el.appendChild(card);
  }
}

function renderProject(d, el, api2) {
  const h = document.createElement('p');
  h.className = 'srow-hint';
  h.textContent = '当前项目：' + (d.projectCwd || '(未知)') + (d.projectTrusted ? '' : '（未信任——项目设置被跳过）');
  el.appendChild(h);
  // Trust row: decision buttons (pi's five /trust options) shown when the
  // project is untrusted, plus a compact status + re-decide entry when it
  // is trusted. set_trust persists through the trust store; the page then
  // re-reads get_settings so every section reflects the new state.
  {
    const row = document.createElement('div');
    row.className = 'trust-row';
    const cur = document.createElement('span');
    cur.className = 'srow-hint';
    cur.textContent = d.projectTrusted ? '当前：已信任' : '当前：未信任';
    row.appendChild(cur);
    const acts = document.createElement('div');
    acts.className = 'trust-acts';
    const mk = (kind, label, hint) => {
      const b = document.createElement('button');
      b.className = 'btn sbtn';
      b.textContent = label;
      if (hint) b.title = hint;
      b.addEventListener('click', async () => {
        b.disabled = true;
        const rr = await api2.rpc('set_trust', { kind, cwd: targetProjectCwd() });
        if (!rr.success) { api2.toast(rr.error || '信任决策保存失败', true); b.disabled = false; return; }
        api2.toast('已保存：' + label, false);
        await refreshSettings(api2);
      });
      acts.appendChild(b);
    };
    if (!d.projectTrusted) {
      mk('trust', '信任', '保存信任决策（写入信任存储），本项目的设置/记忆/MCP 生效');
      mk('trust_parent', '信任父目录', '');
      mk('trust_session', '仅本会话信任', '不写存储，重开会话后重新询问');
      mk('distrust_session', '仅本会话不信任', '');
    } else {
      mk('distrust', '取消信任', '保存不信任决策');
    }
    row.appendChild(acts);
    el.appendChild(row);
  }
  if (!d.projectTrusted) {
    el.appendChild(elMsg('该项目未被信任，项目级设置不生效。选择上方决策后本页自动刷新（项目级 MCP 需新会话/新标签页加载）。'));
    return;
  }
  // Project-scoped overrides written to <cwd>/.ycode/settings.json (set_setting
  // scope=project). The loader understands object keys: memory:{useGlobal,
  // useProject} and mcp:{useGlobal}. We read the CURRENT (merged) values from
  // d.settings and write back the whole object, preserving the sibling field.
  const s = d.settings || {};
  toggle(el, '记忆用全局', s.memoryUseGlobal !== false, async (v) => {
    const r = await api2.rpc('set_setting', { key: 'memory', value: { useGlobal: v, useProject: s.memoryUseProject !== false }, scope: 'project', cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('已更新', false);
    await refreshSettings(api2);
  }, 'false = 只用项目 <项目>/.ycode/memory/');
  toggle(el, '记忆用项目', s.memoryUseProject !== false, async (v) => {
    const r = await api2.rpc('set_setting', { key: 'memory', value: { useGlobal: s.memoryUseGlobal !== false, useProject: v }, scope: 'project', cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('已更新', false);
    await refreshSettings(api2);
  }, 'false = 不读项目记忆');
  toggle(el, 'MCP 用全局服务器', s.mcpUseGlobal !== false, async (v) => {
    const r = await api2.rpc('set_setting', { key: 'mcp', value: { useGlobal: v }, scope: 'project', cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('已更新', false);
    await refreshSettings(api2);
  }, 'false = 只用项目 mcp.json');
  el.appendChild(elMsg('项目设置只影响当前项目（<项目>/.ycode/settings.json），不影响全局。其余覆盖项可直接编辑该文件。'));
}

// ---- 回收站 ------------------------------------------------------------------
// Deleted projects' session buckets live under <base_dir>/trash/<ms>--<enc>/.
// Two-level deletion: sidebar × moves here (recoverable); 彻底删除 here is
// permanent (purge_trash → deleteTree). The project's own files are never
// touched by either.
async function renderTrash(d, el, api2) {
  const r = await api2.rpc('list_trash');
  if (!r.success) {
    el.appendChild(elMsg('读取回收站失败：' + (r.error || '?')));
    return;
  }
  const items = (r.data && r.data.items) || [];
  if (!items.length) {
    el.appendChild(elMsg('回收站是空的。侧栏项目行的 × 会把项目的会话记录移到这里。'));
    return;
  }
  for (const it of items) {
    const card = document.createElement('div');
    card.className = 'prov-card';
    const nm = document.createElement('div');
    nm.className = 'prov-name';
    nm.textContent = it.cwd || it.name;
    card.appendChild(nm);
    const meta = document.createElement('div');
    meta.className = 'prov-meta';
    const when = it.deletedAt ? new Date(it.deletedAt).toLocaleString() : '';
    meta.textContent = `${it.sessions} 个会话` + (when ? ' · 删除于 ' + when : '') + (it.cwd ? ' · ' + it.cwd : '');
    card.appendChild(meta);
    const btns = document.createElement('div');
    btns.className = 'prov-actions';
    const rb = document.createElement('button');
    rb.className = 'btn ghost';
    rb.textContent = '还原';
    rb.addEventListener('click', async () => {
      const rr = await api2.rpc('restore_trash', { name: it.name });
      if (!rr.success) { api2.toast('还原失败：' + (rr.error || '?'), true); return; }
      api2.toast('已还原「' + (it.cwd || it.name) + '」');
      // The sidebar project list changed: refresh it + re-render this section.
      api2.state && api2.state.projects !== undefined && refreshProjectsAfterTrash(api2);
      render();
    });
    const pb = document.createElement('button');
    pb.className = 'btn danger';
    pb.textContent = '彻底删除';
    pb.addEventListener('click', async () => {
      if (!(await confirmDialog({ title: '彻底删除', message: '彻底删除「<b>' + escapeHtml(it.cwd || it.name) + '</b>」的 ' + it.sessions + ' 个会话记录？<br><span class="mut">此操作不可恢复。</span>', okText: '彻底删除', danger: true, icon: '×' }))) return;
      const rr = await api2.rpc('purge_trash', { name: it.name });
      if (!rr.success) { api2.toast('删除失败：' + (rr.error || '?'), true); return; }
      api2.toast('已彻底删除');
      render();
    });
    btns.appendChild(rb);
    btns.appendChild(pb);
    card.appendChild(btns);
    el.appendChild(card);
  }
}

// After a trash restore/delete, refresh the sidebar's project list so the
// restored project reappears (or stays gone) without a page reload.
function refreshProjectsAfterTrash(api2) {
  api2.rpc('list_projects').then((r) => {
    if (r.success && api2.state) {
      api2.state.projects = (r.data && r.data.projects) || [];
    }
  });
}

function renderAbout(d, el, api2) {
  const rows = [
    ['版本', d.version],
    ['Agent 目录', d.agentDir],
    ['当前项目', d.projectCwd],
    ['项目信任', d.projectTrusted ? '已信任' : '未信任'],
  ];
  for (const [k, v] of rows) {
    if (!v) continue;
    row(el, k, elText(v));
  }
  const links = document.createElement('div');
  links.className = 'about-links';
  for (const [label, href] of [['官网', 'https://ycode.yumakeji.cn'], ['GitHub', 'https://github.com/pengkebao/ycode'], ['Gitee', 'https://gitee.com/pkb/ycode']]) {
    const a = document.createElement('a');
    a.href = href;
    a.target = '_blank';
    a.rel = 'noopener';
    a.className = 'about-link';
    a.textContent = label + ' ↗';
    links.appendChild(a);
  }
  el.appendChild(links);
}

// ---- tiny helpers --------------------------------------------------------------
function elMsg(text) {
  const p = document.createElement('p');
  p.className = 'smsg';
  p.textContent = text;
  return p;
}
function elText(text) {
  const s = document.createElement('span');
  s.className = 'sval';
  s.textContent = text;
  return s;
}
