// Settings page (zcode-style): full-screen takeover over the workspace.
// Left: grouped menu + search filter. Right: the active section, rendered
// from ONE get_settings round-trip (cached while the page is open). Every
// control saves IMMEDIATELY (set_setting / set_theme RPC) — no Save button,
// no dirty state; a failed save paints a red toast and the control reverts.
//
// The workspace (state.js / render.js) is untouched underneath: opening the
// page just hides #settings-page, so an in-flight turn keeps streaming and
// re-paints on the way back.

const SECTIONS = [
  // [group, id, title, keywords, render(data, el, api)]
  { group: '基础设置', id: 'general', title: '常规', kw: '默认 模型 思考 压缩 记忆 审批 搜索 工具 消息', render: renderGeneral },
  { group: '基础设置', id: 'appearance', title: '外观', kw: '主题 颜色 深色 浅色 dark light theme', render: renderAppearance },
  { group: 'Agent 能力', id: 'models', title: '模型设置', kw: '供应商 provider apikey 模型 自定义 baseurl', render: renderModels },
  { group: 'Agent 能力', id: 'memory', title: '记忆', kw: 'memory 记忆 全局 项目 长记忆', render: renderMemory },
  { group: 'Agent 能力', id: 'tools', title: '工具', kw: 'tools 工具 defaulttools 权限 permission 命令', render: renderTools },
  { group: 'Agent 能力', id: 'mcp', title: 'MCP 服务器', kw: 'mcp server 服务器 工具', render: renderMcp },
  { group: 'Agent 能力', id: 'skills', title: '技能', kw: 'skills 技能 插件', render: renderSkills },
  { group: '项目', id: 'project', title: '项目设置', kw: 'project 项目 当前 覆盖', render: renderProject },
  { group: '其他', id: 'about', title: '关于', kw: 'about 版本 version 信息', render: renderAbout },
];

// ---- module state -----------------------------------------------------------
let open = false;
let data = null;        // last get_settings payload (cached while open)
let activeId = 'general';
let api = null;         // { rpc, state, applyTheme, toast }
let themes = null;      // list_themes payload (appearance only)
// Project switcher: null = follow the active session's project (the default);
// a fixed cwd = the user pinned another project from the dropdown.
let targetCwd = null;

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
export function openSettings(section) {
  if (api) {
    api.el.hidden = false; // re-show the page (el is the settings container)
    open = true;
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
  document.getElementById('settings-back').addEventListener('click', () => closeSettings());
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
    b.addEventListener('click', () => { activeId = s.id; render(); });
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
  follow.textContent = '跟随当前会话' + (sess ? '（' + sess.split('/').filter(Boolean).pop() + '）' : '');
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
  const wrap = document.createElement('label');
  wrap.className = 'switch';
  wrap.appendChild(i);
  wrap.appendChild(track);
  const t = document.createElement('span');
  t.className = 'switch-label';
  t.textContent = label;
  wrap.appendChild(t);
  row(parent, '', wrap, hint);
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
    const ok = await api2.saveSetting('memory', { enabled: v, useGlobal: s.memoryUseGlobal !== false, useProject: !!s.memoryUseProject }, 'global');
    if (ok) data.settings.memoryEnabled = v;
  });
  toggle(el, '项目记忆', !!s.memoryUseProject, async (v) => {
    const ok = await api2.saveSetting('memory', { enabled: s.memoryEnabled !== false, useGlobal: s.memoryUseGlobal !== false, useProject: v }, 'global');
    if (ok) data.settings.memoryUseProject = v;
  }, '读写 <项目>/.ycode/memory/');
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
  // Web search.
  toggle(el, 'Web 搜索工具', s.webSearchEnabled !== false, async (v) => {
    const ok = await api2.saveSetting('webSearch', { enabled: v, provider: s.webSearchProvider || 'auto' }, 'global');
    if (ok) data.settings.webSearchEnabled = v;
  });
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
    empty.textContent = '还没有自定义供应商。点上方「＋ 添加供应商」创建，或在 ~/.ycode/models.json 里手写。';
    list.appendChild(empty);
  }
  for (const p of providers) {
    const b = document.createElement('button');
    b.className = 'models-row' + (modelsSel === p.id ? ' active' : '');
    const nm = document.createElement('span');
    nm.className = 'prov-name';
    nm.textContent = p.name || p.id;
    const dot = document.createElement('span');
    dot.className = 'prov-dot' + (p.hasApiKey ? ' on' : '');
    dot.title = p.hasApiKey ? '已配置 API Key' : '未配置 API Key';
    b.append(nm, dot);
    b.addEventListener('click', () => { modelsSel = p.id; paintModels(d, wrap, api2); });
    list.appendChild(b);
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
  const isNew = modelsSel === '__new__';
  const p = isNew ? null : providers.find((x) => x.id === modelsSel);
  if (!p && !isNew) return;

  const form = document.createElement('div');
  form.className = 'prov-form';
  detail.appendChild(form);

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

  const nameInp = field('名称', 'name', '显示名（如 My Provider）', p ? p.name : '');
  const idInp = field('ID', 'id', 'provider id（如 my-provider）', p ? p.id : '');
  idInp.disabled = !isNew; // id is the map key; immutable after add
  const baseInp = field('Base URL', 'baseUrl', 'https://api.example.com/v1', p ? p.baseUrl : '');
  const apiInp = field('API 协议', 'api', 'openai-completions / anthropic / …', p ? p.api : '');

  // API key: masked. value shows ••••tail when present; typing replaces it.
  const keyRow = row(form, 'API Key', null);
  const keyWrap = document.createElement('span');
  keyWrap.className = 'key-wrap';
  const keyInp = document.createElement('input');
  keyInp.className = 'sfield text';
  keyInp.type = 'password';
  keyInp.placeholder = p && p.hasApiKey ? '（已配置，留空保留）' : 'sk-…';
  keyInp.value = '';
  const eye = document.createElement('button');
  eye.className = 'btn ghost icon key-eye';
  eye.textContent = '👁';
  eye.title = '显示/隐藏';
  keyWrap.append(keyInp, eye);
  keyRow.querySelector('.srow-control').appendChild(keyWrap);

  // Models editor
  const mh = document.createElement('h3');
  mh.className = 'sub-h';
  mh.textContent = '模型';
  form.appendChild(mh);
  const modelsBox = document.createElement('div');
  modelsBox.className = 'models-edit';
  form.appendChild(modelsBox);

  const modelRows = (p && p.models) ? p.models.slice() : [];
  const addModelBtn = document.createElement('button');
  addModelBtn.className = 'btn ghost models-add';
  addModelBtn.textContent = '＋ 添加模型';
  addModelBtn.addEventListener('click', () => { modelRows.push({ id: '', name: '', contextWindow: 128000, maxTokens: 16384, reasoning: false, input: ['text'] }); paintModelRows(); });

  function paintModelRows() {
    modelsBox.textContent = '';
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
      const mz = document.createElement('input'); mz.type = 'checkbox'; mz.className = 'm-reason'; mz.checked = !!m.reasoning; mz.title = '推理';
      mz.addEventListener('change', () => { m.reasoning = mz.checked; });
      const rmv = document.createElement('button'); rmv.className = 'btn ghost icon'; rmv.textContent = '✕'; rmv.title = '删除模型';
      rmv.addEventListener('click', () => { modelRows.splice(i, 1); paintModelRows(); });
      mr.append(mk, mn, mc, mt, mz, rmv);
      modelsBox.appendChild(mr);
    }
  }
  paintModelRows();
  form.appendChild(addModelBtn);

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
      name: nameInp.value.trim(),
      baseUrl: baseInp.value.trim(),
      api: apiInp.value.trim(),
      models: modelRows.filter((m) => m.id.trim()),
    };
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
    // The backend hot-reloaded cfg.models; re-fetch so the chat model dropdown
    // picks up the new list (app.js reduce consumes get_available_models).
    api2.rpc('get_available_models');
    await refreshSettings(api2);
    render();
  });

  delBtn.addEventListener('click', async () => {
    if (!p) return;
    if (!confirm('删除供应商 ' + (p.name || p.id) + '？')) return;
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
      el.appendChild(elMsg('该项目未信任，项目记忆不可用（在 TUI 里 /trust 后刷新）。'));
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
        if (!confirm('删除这条记忆？\n' + e.text)) return;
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
  // permissionMode
  const pm = document.createElement('select');
  pm.className = 'select sfield';
  pm.innerHTML = '<option value="off">关闭（off）</option><option value="strict">严格（strict）</option><option value="custom">自定义（custom）</option>';
  pm.value = s.permissionMode || 'off';
  pm.addEventListener('change', () => api2.saveSetting('permissionMode', pm.value, 'global'));
  row(el, '权限模式', pm, 'custom = 按 permission 规则；strict = ask 降级为 deny');
  // defaultTools (null/empty = all). Editable comma-separated list; empty = all.
  const dt = s.defaultTools;
  const dtRow = row(el, '默认工具', null, '留空 = 全部工具；逗号分隔以限制可用工具');
  const dtInp = document.createElement('input');
  dtInp.className = 'sfield text';
  dtInp.placeholder = '留空 = 全部工具';
  dtInp.value = Array.isArray(dt) ? dt.join(', ') : '';
  dtRow.querySelector('.srow-control').appendChild(dtInp);
  const dtSave = document.createElement('button');
  dtSave.className = 'btn ghost';
  dtSave.textContent = '应用';
  dtSave.addEventListener('click', async () => {
    const raw = dtInp.value.trim();
    const val = raw ? raw.split(',').map((x) => x.trim()).filter(Boolean) : null;
    const r = await api2.rpc('set_setting', { key: 'defaultTools', value: val, scope: 'global' });
    if (!r.success) { api2.toast(r.error || '保存失败', true); return; }
    api2.toast('默认工具已更新', false);
    await refreshSettings(api2);
  });
  dtRow.querySelector('.srow-control').appendChild(dtSave);
  // commandTools
  const ct = (d.settings && d.settings.commandTools) || [];
  if (ct.length) {
    const h = document.createElement('h3');
    h.className = 'sub-h';
    h.textContent = '命令工具（commandTools）';
    el.appendChild(h);
    for (const t of ct) {
      const line = document.createElement('div');
      line.className = 'prov-model';
      line.textContent = t.name || t.command;
      el.appendChild(line);
    }
  }
}

function renderMcp(d, el, api2) {
  const servers = d.mcp || [];
  if (!servers.length) {
    el.appendChild(elMsg('还没有 MCP 服务器。在下方添加，或直接编辑 ~/.ycode/mcp.json 的 mcpServers。'));
  }
  for (const s of servers) {
    const card = document.createElement('div');
    card.className = 'prov-card';
    const head = document.createElement('div');
    head.className = 'prov-head';
    const nm = document.createElement('span');
    nm.className = 'prov-name';
    nm.textContent = s.name;
    const st = document.createElement('span');
    st.className = 'prov-dot' + (s.enabled ? ' on' : '');
    st.title = s.enabled ? '已启用' : '已禁用';
    const src = document.createElement('span');
    src.className = 'prov-src';
    src.textContent = s.source === 'project' ? '项目' : '全局';
    const del = document.createElement('button');
    del.className = 'btn ghost icon mcp-del';
    del.textContent = '✕';
    del.title = '删除';
    del.addEventListener('click', async () => {
      if (!confirm('删除 MCP 服务器 ' + s.name + '？')) return;
      const r = await api2.rpc('set_mcp', { action: 'remove', name: s.name, scope: s.source === 'project' ? 'project' : 'global', cwd: targetProjectCwd() });
      if (!r.success) { api2.toast(r.error || '删除失败', true); return; }
      api2.toast('已删除', false);
      await refreshSettings(api2);
    });
    head.append(nm, st, src, del);
    card.appendChild(head);
    const cmd = document.createElement('div');
    cmd.className = 'prov-meta';
    cmd.textContent = s.command ? [s.command, ...(s.args || [])].join(' ') : (s.url || s.kind);
    card.appendChild(cmd);
    el.appendChild(card);
  }
  // Add form (stdio server: name + command + args).
  const h = document.createElement('h3');
  h.className = 'sub-h';
  h.textContent = '添加 MCP 服务器（stdio）';
  el.appendChild(h);
  const form = document.createElement('div');
  form.className = 'mcp-add';
  const f = (label, ph) => {
    const inp = document.createElement('input');
    inp.className = 'sfield text';
    inp.placeholder = ph;
    const r = row(form, label, null);
    r.querySelector('.srow-control').appendChild(inp);
    return inp;
  };
  const nInp = f('名称', 'server name');
  const cInp = f('命令', 'command，如 npx');
  const aInp = f('参数', 'args，空格分隔，如 -y @modelcontextprotocol/server-filesystem /path');
  const addBtn = document.createElement('button');
  addBtn.className = 'btn primary';
  addBtn.textContent = '添加';
  addBtn.addEventListener('click', async () => {
    const name = nInp.value.trim();
    const cmd = cInp.value.trim();
    if (!name || !cmd) { api2.toast('名称和命令必填', true); return; }
    const args = aInp.value.trim() ? aInp.value.trim().split(/\s+/) : [];
    const r = await api2.rpc('set_mcp', { action: 'add', name, scope: 'global', server: { command: cmd, args, enabled: true }, cwd: targetProjectCwd() });
    if (!r.success) { api2.toast(r.error || '添加失败', true); return; }
    api2.toast('已添加', false);
    await refreshSettings(api2);
  });
  form.appendChild(addBtn);
  el.appendChild(form);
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
  if (!d.projectTrusted) {
    el.appendChild(elMsg('该项目未被信任，项目级设置不生效。在 TUI 里 /trust 信任后刷新本页。'));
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
