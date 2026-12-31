// ycode GUI entry — connection, commands, and the wiring between them.
//
// One EventSource carries everything: agent events and RPC responses.
// Commands go over POST /api/rpc and come back on that stream, matched
// by id. The reducer (state.js) is the only writer; Renderer (render.js)
// is the only DOM writer.

import { initialState, reduce, appendUser, appendSystem, appendError } from './state.js';
import { Renderer } from './render.js';
import { initSettings, settingsOpen, settingsOnSessionChanged } from './settings.js';
import { escapeHtml, confirmDialog, promptDialog } from './dialog.js';
import { humanSize } from './render.js';

const state = initialState();
const r = new Renderer(state, document);
window.__r = r; // debug channel (pin state, expanded set) — harmless in prod
let es = null;
let pending = new Map();   // id -> resolve
let rpcSeq = 0;
// Transcript window: how many history items the GUI renders at once.
// Streaming appends go BEYOND this freely (the window only caps the
// HISTORY load); "load older" fetches PAGE_SIZE more each time.
const PAGE_SIZE = 300;
let lastPrompt = null;
let booted = false;

// ---- RPC ----------------------------------------------------------------

// Wait (bounded) until the SSE stream is up. The RPC response comes back ON
// that stream, so a POST issued before it exists broadcasts to zero
// subscribers and the awaiting promise never resolves — the settings-page
// deep-link hit exactly this (page opens at script load, boot() still
// awaiting /api/health, first get_settings lost forever).
function rpcGuard(id, timeoutMs) {
  return new Promise((resolve) => {
    if (state.connected) return resolve(true);
    const t0 = Date.now();
    const iv = setInterval(() => {
      if (state.connected) { clearInterval(iv); resolve(true); }
      else if (Date.now() - t0 > timeoutMs) { clearInterval(iv); resolve(false); }
    }, 50);
  });
}

function rpc(type, params = {}) {
  return new Promise(async (resolve) => {
    const id = `c${++rpcSeq}`;
    const body = { type, id, ...params };
    // Multi-session: RPCs address the ACTIVE tab (tag 0 = boot session).
    if (state.activeTag) body.tag = state.activeTag;
    const ok = await rpcGuard(id, 15000);
    if (!ok) {
      resolve({ type: 'response', id, command: type, success: false, error: 'not connected' });
      return;
    }
    pending.set(id, resolve);
    // Bounded: a response lost in a reconnect gap (POST went out, the SSE
    // stream dropped before the reply arrived) would otherwise hang the
    // caller forever. The timeout answers with an error; callers that can
    // afford it retry. Excluded: turn commands whose reply legitimately
    // arrives only when the turn ENDS (minutes later) — a 30s timeout would
    // report "发送失败" while the turn is still streaming fine.
    const longRunning = type === 'prompt' || type === 'steer' || type === 'follow_up' || type === 'bash';
    if (!longRunning) {
      setTimeout(() => {
        if (pending.delete(id)) {
          resolve({ type: 'response', id, command: type, success: false, error: 'timeout' });
        }
      }, 30000);
    }
    fetch('/api/rpc', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
    }).catch(() => {
      pending.delete(id);
      resolve({ type: 'response', id, command: type, success: false, error: 'network' });
    });
  });
}

// Open a background tab on another session (multi-task): the tab gets its
// own turn engine, so prompts there run while THIS session keeps streaming.
async function openTab(opts) {
  const r = await new Promise((resolve) => {
    const id = `c${++rpcSeq}`;
    pending.set(id, resolve);
    fetch('/api/rpc', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ type: 'open_tab', id, ...opts }),
    }).catch(() => {
      pending.delete(id);
      resolve({ type: 'response', id, command: 'open_tab', success: false, error: 'network' });
    });
  });
  if (!r.success) { appendSystem(state, `打开会话失败：${r.error || '?'}`); paint(); return; }
  // Tab name = the session's PROJECT name (from cwd's basename), falling
  // back to the file-derived name. The filename timestamp meant every tab
  // read as "2026-12-08T00-…".
  const cwd = r.data.cwd || opts.cwd || '';
  // Split on BOTH separators: a Windows cwd (C:\\u\\proj) under a plain
  // '/' split stayed one chunk — the tab showed the whole path as its name.
  const name = cwd ? cwd.split(/[\\/]/).filter(Boolean).pop() : (opts.path ? (opts.path.split(/[\\/]/).pop() || '').replace(/\.jsonl$/, '').slice(0, 20) : '新会话');
  reduce(state, { type: 'tab_opened', tag: r.data.tag, name, session: { id: r.data.sessionId, path: r.data.sessionFile || null, cwd } });
  // The view just moved to a NEW session: the review pane must not keep the
  // previous session's change set (same hazard as switchTab).
  state.changes = [];
  state.changesStale = false;
  state.files = [];
  state.filesPath = "";
  // Load the tab's transcript (tagged get_messages on the new tab).
  const r2 = await rpc('get_messages', { limit: PAGE_SIZE });
  if (r2.success) reduce(state, r2);
  const r3 = await rpc('get_state');
  if (r3.success) reduce(state, r3);
  settingsOnSessionChanged(); // settings page follows the new project
  // get_state reset state.streaming for the NEW tab; the previous view's
  // busy state lives on in tabBusy (its engine keeps running). Recompute
  // like switchTab does, so the composer never steers into an idle engine.
  // Per-tab truth → the view's streaming/compacting (a new tab starts idle,
  // but a tab opened onto a session whose engine is mid-turn is not).
  state.syncViewBusy();
  state.workStartedAt = state.streaming ? (state.tabStartedAt[state.activeTag] || Date.now()) : null;
  paint();
  refreshChanges();
  refreshFiles();
}

async function closeTab(tag) {
  const r = await rpc('close_tab', { tag });
  if (r.success) reduce(state, { type: 'tab_closed', tag });
  paint();
}

async function switchTab(tag) {
  if (tag === state.activeTag) return;
  saveComposerDraft();
  state.activeTag = tag;
  // Window state must match the empty transcript: a stale windowStart here
  // made the target tab's first paged load take the PREPEND path (older
  // page appended ONTO the previous tab's window → the newest page looked
  // like it vanished).
  state.windowStart = 0;
  state.totalCount = null;
  state.prependedCount = 0;
  state.loadingOlder = false;
  state.messages = [];
  // The review pane is per-session: the new view's change set differs
  // (stale data here would let 撤销 hit files in the WRONG session's
  // project). Clear optimistically, re-fetch when the pane is open.
  state.changes = [];
  state.changesStale = false;
  state.files = [];
  state.filesPath = "";
  const r2 = await rpc('get_messages', { limit: PAGE_SIZE });
  if (r2.success) reduce(state, r2);
  const r3 = await rpc('get_state');
  if (r3.success) reduce(state, r3);
  settingsOnSessionChanged(); // settings page follows the new project
  // The composer status tag shows the ACTIVE tab's state, derived from the
  // per-tab maps: session A working while session B compacts must show
  // 工作中 when the user switches back to A (one global `compacting` flag
  // used to leak B's compaction into A's view).
  state.syncViewBusy();
  state.workStartedAt = state.streaming ? (state.tabStartedAt[tag] || Date.now()) : null;
  restoreComposerDraft();
  paint();
  refreshChanges();
  refreshFiles();
}

function resolvePending(ev) {
  const fn = pending.get(ev.id);
  if (fn) {
    pending.delete(ev.id);
    fn(ev);
  }
}

// ---- SSE ----------------------------------------------------------------

function connect() {
  es = new EventSource('/api/events');
  es.onopen = () => {
    const was = state.connected;
    state.connected = true;
    paint();
    // First connect: now that this stream is subscribed, the RPC responses
    // to boot() are guaranteed to arrive on it. A reconnect after a drop
    // re-syncs instead (events may have been missed).
    if (!was) {
      if (booted) resync(); else { booted = true; refreshAll(); }
    }
  };
  es.onerror = () => { state.connected = false; paint(); };
  es.onmessage = (e) => {
    let ev;
    try { ev = JSON.parse(e.data); } catch { return; }
    // Tagged envelope (multi-session): responses for OTHER tabs still need
    // their pending promise resolved (open_tab / get_messages issued from a
    // now-inactive tab), so resolve BEFORE the active-tag filter in reduce.
    const inner = ev.event || ev;
    // Responses for OTHER tabs still need their pending promise resolved
    // (open_tab / get_messages issued from a now-inactive tab). Carry the
    // tag through so the resolve-side reduce maps the response onto the
    // REQUESTING tab — stripping it made a tagged get_state from tab N fall
    // back to tab 0 and cross-wire the boot engine's session mapping.
    if (inner.type === 'response') resolvePending(ev.tag != null ? { ...inner, tag: ev.tag } : inner);
    reduce(state, ev);
    syncWorkTimer();
    onEvent(ev.event || inner); // US-005: notifications on turn-end / approval
    if (state.needsResync) { state.needsResync = false; resync(); }
    if (inner.type === 'agent_start' || inner.type === 'agent_settled' || inner.type === 'turn_start' || inner.type === 'turn_end') syncRunning();
    // A brand-new session's file exists from its first prompt (store.create);
    // refresh the lists at turn START too so the running row (with its
    // spinner) is actually IN the sidebar — waiting for agent_settled left
    // a fresh running session invisible for the whole first turn.
    if (inner.type === 'agent_start') refreshLists();
    paint();
    // The first prompt of a fresh session is when its file is created (empty
    // sessions never touch the disk), so this is the moment the sidebar can
    // show it. Without the refresh a new chat stayed invisible until a
    // manual reload / session switch.
    if (inner.type === 'agent_settled') refreshLists();
  };
}

// After a gap (or a reconnect with a lost Last-Event-ID) rebuild the
// transcript from the server's own history.
async function resync() {
  // An "load older" prepend is in flight: its response carries a window_start
  // older than the live window and must PREPEND, not REPLACE. A resync firing
  // mid-flight issues a newest-page get_messages (no before_count) whose
  // REPLACE response would wipe the just-prepended history. Defer the resync
  // until the prepend settles (loadingOlder clears ~500ms after the anchor
  // paint) — the transcript the resync reloads then already includes the
  // older page.
  if (state.loadingOlder) { state.needsResync = true; return; }
  const r1 = await rpc('get_state');
  if (r1.success) reduce(state, r1);
  const r2 = await rpc('get_messages', { limit: PAGE_SIZE });
  if (r2.success) reduce(state, r2);
  // A notice queued alongside the resync (compaction outcome) survives the
  // transcript replacement: append it to the freshly loaded history.
  if (state.pendingNotice) {
    appendSystem(state, state.pendingNotice);
    state.pendingNotice = null;
  }
  syncRunning();
  paint();
}

// ---- US-005: turn / approval notifications ------------------------------
//
// A system notification fires when the agent finishes a turn (agent_end) or
// when a tool is waiting for approval, but only when the user is not looking
// at the page: hidden (other tab / phone locked / window minimized) OR the
// window simply lost focus (the ycode window is behind the terminal the user
// is working in — document.hidden is FALSE there, and the old hidden-only
// check meant those completions were never announced; "每次对话都问权限，完成
// 时却什么都没有"). While the page is visible AND focused, the user sees
// the stream live, so nothing fires.
//
// Dedup: agent_start resets the "notified this turn" flag; agent_end fires at
// most once per turn. Approvals fire per pending tool (keyed by callId) and
// are cleared once that tool is approved/rejected (its callId leaves
// state.pendingApprovals).
//
// Graceful degradation: no Notification API or permission != granted → the
// approval wait falls back to an in-page yellow banner (reusing the lock
// banner slot). Environments without the API never throw.

let turnNotified = false;          // one completion notification per turn
let approvalNotified = new Set();  // callIds already notified (avoid repeats)
let approvalBannerShown = false;   // in-page fallback banner state

function notifAvailable() {
  return typeof Notification !== 'undefined' && Notification.permission === 'granted';
}

// Is the user actually LOOKING at the page right now? Hidden covers other
// tabs / minimized / locked phone; hasFocus covers a visible window sitting
// BEHIND the active app (the terminal the user is working in) — a common ycode
// layout where the turn runs unattended even though document.hidden is false.
function userWatching() {
  return !document.hidden && document.hasFocus();
}

// Request permission once, the first time the user sends a message (the
// browser only allows a permission prompt from a user gesture).
let permRequested = false;
export function requestNotifPermission() {
  if (permRequested) return;
  permRequested = true;
  if (typeof Notification !== 'undefined' && Notification.permission === 'default') {
    Notification.requestPermission().catch(() => {}); // silent
  }
}

// The last assistant text (for the "回合完成" body), truncated to 80 chars.
function lastAssistantText() {
  for (let i = state.messages.length - 1; i >= 0; i--) {
    const m = state.messages[i];
    if (m.kind === 'assistant' && m.text) return m.text.slice(0, 80);
  }
  return '';
}

function focusAndScroll() {
  if (document.hidden) window.focus();
  const t = document.getElementById('transcript');
  if (t) t.scrollTop = t.scrollHeight;
}

function fireNotification(title, body) {
  if (!notifAvailable()) return false;
  try {
    const n = new Notification(title, { body: body || undefined, icon: '/icons/192.png', tag: 'ycode-' + title });
    n.onclick = () => { focusAndScroll(); n.close(); };
    return true;
  } catch {
    return false;
  }
}

// In-page fallback for approval waits when system notifications are off.
function showApprovalFallbackBanner(toolName) {
  if (approvalBannerShown) return;
  approvalBannerShown = true;
  const el = document.getElementById('approval-banner');
  if (!el) return;
  el.textContent = 'YCODE 等待审批：' + toolName;
  el.hidden = false;
}
function hideApprovalFallbackBanner() {
  if (!approvalBannerShown) return;
  approvalBannerShown = false;
  const el = document.getElementById('approval-banner');
  if (el) el.hidden = true;
}

function onEvent(ev) {
  switch (ev.type) {
    case 'agent_start':
      turnNotified = false; // a new turn may notify once on completion
      return;
    case 'file_uploaded': {
      // Server-side upload finished (driven from the files panel): refresh
      // the panel if this tab's files view is showing, and drop a note in
      // the transcript so the AGENT sees the file too (next turn's context).
      if ((ev.tag || 0) === (state.activeTag || 0)) {
        appendSystem(state, `已上传：${ev.path}${ev.size != null ? ` (${humanSize(ev.size)})` : ''}`);
        refreshFiles();
        paint();
      }
      return;
    }
    case 'files_changed': {
      // rename_file / future file ops broadcast this: keep the panel fresh.
      refreshFiles();
      return;
    }
    case 'agent_end': {
      if (turnNotified) return;
      if (userWatching()) return; // visible + focused → user sees it live
      turnNotified = true;
      fireNotification('YCODE 回合完成', lastAssistantText());
      return;
    }
    case 'approval_required': {
      const callId = ev.callId;
      if (approvalNotified.has(callId)) return;
      if (userWatching()) return; // visible + focused → the inline prompt shows
      approvalNotified.add(callId);
      const fired = fireNotification('YCODE 等待审批：' + (ev.name || '工具'), '');
      if (!fired) showApprovalFallbackBanner(ev.name || '工具');
      return;
    }
    // A tool was approved/rejected: it leaves state.pendingApprovals. Clear
    // the dedup set and the fallback banner when no approval is pending.
    case 'message_end': {
      if (ev.message?.role === 'toolResult') {
        const cid = ev.message.toolCallId;
        if (cid && !state.pendingApprovals[cid]) approvalNotified.delete(cid);
      }
      if (Object.keys(state.pendingApprovals).length === 0) hideApprovalFallbackBanner();
      return;
    }
    default:
      return;
  }
}

// ---- boot ---------------------------------------------------------------

async function boot() {
  paint();
  try {
    const h = await (await fetch('/api/health')).json();
    state.health = h;
    if (h.remote && !h.tls) state.banner = '未加密连接 — 仅在可信网络中使用';
    state.zeroModel = false; // until get_state says otherwise
  } catch { /* offline */ }
  paint();
  connect();
  registerSW();
}

// PWA (issue #21): register the offline-shell service worker. Only in a
// secure context (https or localhost) — a plain-HTTP remote host can't run a
// SW, so we skip silently there. (The e2e specs disable SW via addInitScript
// so a stale cache never shadows a freshly-built binary.)
function registerSW() {
  if (!('serviceWorker' in navigator)) return;
  if (!window.isSecureContext) return; // plain HTTP remote → no SW
  navigator.serviceWorker.register('/sw.js').catch(() => {}); // silent
}

// Sidebar data only (sessions + projects). Server-side these scan every
// session file under the project AND across all projects (mtime-cached now,
// but the first call after a cold start still costs seconds on big
// histories), and they used to fire on EVERY agent_start/agent_settled —
// on a 24k-message session the burst of turns' worth of full rescans was
// a big part of the "typ lag while working" report. Debounced: leading
// edge paints immediately, trailing edge coalesces bursts (start+settle
// within the window = ONE refresh); a spinner-only diff doesn't need the
// lists at all — those come from get_running/tabBusy, not list_sessions.
let listRefreshTimer = null;
let listRefreshLast = 0;
const LIST_REFRESH_MIN_MS = 2000;
function refreshLists() {
  const now = Date.now();
  if (now - listRefreshLast >= LIST_REFRESH_MIN_MS) {
    listRefreshLast = now;
    doRefreshLists();
  }
  if (listRefreshTimer) clearTimeout(listRefreshTimer);
  listRefreshTimer = setTimeout(() => {
    listRefreshTimer = null;
    listRefreshLast = Date.now();
    doRefreshLists();
  }, LIST_REFRESH_MIN_MS);
}
async function doRefreshLists() {
  const [r2, r3] = await Promise.all([rpc('list_sessions'), rpc('list_projects')]);
  if (r2.success) reduce(state, r2);
  if (r3.success) reduce(state, r3);
  paint();
}

async function refreshAll() {
  const [s, sess, projects, models, levels, cmds] = await Promise.all([
    rpc('get_state'),
    rpc('list_sessions'),
    rpc('list_projects'),
    rpc('get_available_models'),
    rpc('get_available_thinking_levels'),
    rpc('get_commands'),
  ]);
  if (s.success) reduce(state, s);
  if (sess.success) reduce(state, sess);
  if (projects.success) reduce(state, projects);
  if (models.success) reduce(state, models);
  if (levels.success) reduce(state, levels);
  // Slash commands incl. the discovered `/skill:<name>` entries (the "/"
  // palette). Failure is harmless: the palette just stays empty.
  if (cmds.success) reduce(state, cmds);
  // Which engines are mid-turn RIGHT NOW (page reload loses the SSE
  // agent_start bookkeeping): restore the sidebar spinners from the
  // server's live table.
  syncRunning();
  // All sessions across projects (for restore/lookup); the sidebar itself
  // renders the project tree from state.projects.
  const allSessions = state.projects.length
    ? state.projects.flatMap((p) => p.sessions)
    : state.sessions;
  // Restore the last session. The server remembers which session it was
  // on (get_state.sessionId), but its history is not in the stream — fetch
  // it. If the server has none yet, switch to the last-used one.
  const last = localStorage.getItem('ycode.session');
  if (!state.session?.id && allSessions.length) {
    const pick = allSessions.find((x) => x.id === last) || allSessions[0];
    if (pick) await selectSession(pick, true);
  } else if (state.session?.id) {
    const cur = allSessions.find((x) => x.id === state.session.id);
    if (cur && cur.messageCount > 0) {
      const r2 = await rpc('get_messages', { limit: PAGE_SIZE });
      if (r2.success) reduce(state, r2);
    }
    // Keep the sidebar's active state in sync with the server's session.
    if (cur) localStorage.setItem('ycode.session', cur.id);
  }
  paint();
}

// ---- actions ------------------------------------------------------------

async function send(text, queueMode) {
  // Note: NOT guarded by state.streaming — a prompt that fails after its
  // agent_start already ran must still surface its error.
  if ((!text.trim() && !state.attachments.length) || state.lock || state.zeroModel) return;
  // /plan (TUI parity): answered by the backend without a model round-trip
  // (cmdPrompt intercepts it). Must bypass the streaming→steer branch below,
  // otherwise typing /plan mid-turn would queue the literal text into the
  // model's next request instead of toggling the mode.
  // /plan, /goal, /compact: answered by the backend without a model
  // round-trip (cmdPrompt intercepts them). Must bypass the
  // streaming→steer branch below, otherwise typing them mid-turn would
  // queue the literal text into the model's next request instead of
  // running the command. /compact runs the SAME compaction as the old
  // toolbar button — the palette is its only entry point now.
  {
    const t = text.trim();
    if (t === '/plan' || t === '/goal' || t.startsWith('/goal ') || t === '/rewind' || t.startsWith('/rewind ') || t === '/compact' || t.startsWith('/compact ')) {
      appendUser(state, text, []);
      paint();
      const r = await rpc('prompt', { message: t });
      if (!r.success) {
        // /compact failures answer as command 'compact' (shared compactImpl):
        // the reducer's compact-failure path already paints them (the
        // compaction_error event carries the concrete HTTP error). The other
        // commands answer as 'prompt' and need the error here.
        if (!t.startsWith('/compact')) { appendError(state, r.error || '切换失败', text); paint(); }
      }
      return;
    }
  }
  requestNotifPermission(); // US-005: first send is a user gesture → ask once
  // pi TUI: enter while streaming queues a STEER (injected before the next
  // LLM request of the running turn); alt+enter queues a FOLLOW-UP (a new
  // turn after this one ends). Both show as dim pending rows until the
  // backend reports them as real messages (steering_injected / new turn).
  if (state.streaming && (queueMode || true)) {
    const mode = queueMode === 'follow_up' ? 'follow_up' : 'steer';
    const r = await rpc(mode, { message: text });
    if (r.success) {
      // Two outcomes: (a) a turn IS running — the message joined the queue,
      // show a dim pending row; (b) the server had NO live turn (our
      // streaming flag was stale) — it started a fresh turn with the
      // message and the steering_injected / follow_up_started event already
      // painted the user block. The response carries the turn's terminal
      // state in that case: reconcile busy from it and do NOT push a
      // pending row (it would linger, the row's text already "went out").
      if (r.data && typeof r.data.isStreaming === 'boolean') {
        if (!r.data.isStreaming) { state.tabBusy[state.activeTag] = false; state.tabStartedAt[state.activeTag] = 0; }
        state.syncViewBusy();
        if (!state.streaming) state.workStartedAt = null;
        if (Array.isArray(r.data.queued)) state.queued = r.data.queued;
      } else {
        state.queued.push({ mode, text });
      }
      paint();
    } else {
      // A failed steer/follow_up also carries the turn state: reconcile
      // busy from it before showing the error (same as the prompt path).
      if (r.data && typeof r.data.isStreaming === 'boolean') {
        if (!r.data.isStreaming) { state.tabBusy[state.activeTag] = false; state.tabStartedAt[state.activeTag] = 0; }
        state.syncViewBusy();
        if (!state.streaming) state.workStartedAt = null;
      }
      appendError(state, r.error || '排队失败', text);
      paint();
    }
    return;
  }
  lastPrompt = text;
  appendUser(state, text, state.attachments.map((a) => ({ mime: a.mime, dataUrl: a.dataUrl })));
  // Attach pending images (issue #16): [{data: base64, mime}].
  const images = state.attachments.map((a) => {
    const m = a.dataUrl.match(/^data:(image\/\w+);base64,(.*)$/);
    return { data: m ? m[2] : '', mime: m ? m[1] : 'image/png' };
  }).filter((a) => a.data);
  state.attachments = [];
  composerDrafts.delete(composerKey()); // sent: the draft is consumed
  paint();
  const r = await rpc('prompt', { message: text, images });
  // The agent's own errors surface here as an RPC failure (pi emits no
  // `turn_error` event; agent_settled still closes the turn).
  if (!r.success) {
    appendError(state, r.error || '发送失败', text);
    paint();
  }
}

async function stop() {
  await rpc('abort');
}

// Switching to another session while a turn is streaming would interleave
// the OLD session's events into the NEW transcript (and the backend used to
// refuse the switch outright because every RPC queued behind the running
// prompt). Orchestrate it: request abort, wait for the turn to settle, then
// switch. A hard cap keeps a wedged turn from hanging the UI forever.
async function settleIfStreaming() {
  if (!state.streaming) return;
  await rpc('abort');
  for (let i = 0; i < 100; i++) {
    await new Promise((r) => setTimeout(r, 100));
    const st = await rpc('get_state');
    if (st.success && st.data && st.data.isStreaming === false) return;
    if (!state.streaming) return;   // settled marker already seen on SSE
  }
}

// Sidebar-first UX (tab pills are gone): every session is just a click.
//  - Session already has an engine (a tab): switch the VIEW to it. If its
//    turn is live, the transcript streams live and Enter steers — exactly
//    like the TUI switching into a running session.
//  - Otherwise: while THIS session is streaming/compacting, keep its engine
//    alive and open the target in a fresh hidden tab; while idle, switch the
//    boot engine (tag 0) to it. Either way the user lands IN the session —
//    no preview, no confirm dialogs.
function findTabBySession(id) {
  return (state.tabs || []).find((t) => t.sessionId === id) || null;
}

async function selectSession(x, quiet) {
  if (state.session && x.id === state.session.id && state.activeTag === 0) { paint(); return; }
  saveComposerDraft();
  // 1) The session already has an engine → just view it.
  const tab = findTabBySession(x.id);
  if (tab) {
    if (tab.tag === state.activeTag) { paint(); return; }
    await switchTab(tab.tag);
    if (!quiet) appendSystem(state, `已切换到会话 ${x.name || x.id.slice(0, 8)}${state.streaming ? '（运行中）' : ''}`);
    paint();
    return;
  }
  // 2) No engine yet. While the current view runs, its engine must keep
  //    running: open the target in a new (hidden) tab. The SSE tag routing
  //    keeps feeding the old tab's busy spinner while we watch the new one.
  if (state.streaming || state.compacting) {
    await openTab({ path: x.path });
    if (!quiet) appendSystem(state, `已进入会话 ${x.name || x.id.slice(0, 8)}${state.streaming ? '（运行中）' : ''}`);
    restoreComposerDraft();
    paint();
    return;
  }
  // 3) Idle current view: switch the BOOT engine (tag 0) to the target —
  //    but ONLY if the boot engine itself is idle. Switching a RUNNING
  //    engine mid-turn corrupts it (the turn keeps writing into the NEW
  //    session's store) and its busy flag then lands on the freshly
  //    clicked row — the "spinner jumps to the session I just clicked"
  //    bug. A busy boot engine routes through openTab like any other.
  const bootBusy = !!state.tabBusy[0];
  if (bootBusy) {
    await openTab({ path: x.path });
    if (!quiet) appendSystem(state, `已进入会话 ${x.name || x.id.slice(0, 8)}${state.streaming ? '（运行中）' : ''}`);
    restoreComposerDraft();
    paint();
    return;
  }
  if (state.activeTag !== 0) {
    const oldTag = state.activeTag;
    state.activeTag = 0;
    // Same window-state sync as switchTab: an empty transcript with a stale
    // windowStart mis-routes the boot tab's first paged load.
    state.windowStart = 0;
    state.totalCount = null;
    state.prependedCount = 0;
    state.loadingOlder = false;
    state.messages = [];
    await rpc('close_tab', { tag: oldTag });
    reduce(state, { type: 'tab_closed', tag: oldTag });
  }
  const r1 = await rpc('switch_session', { name: x.path }); // pi rpc: `name` carries the path
  if (!r1.success) { restoreComposerDraft(); paint(); return; }
  localStorage.setItem('ycode.session', x.id);
  // Review pane is per-session (same hazard as switchTab).
  state.changes = [];
  state.changesStale = false;
  state.files = [];
  state.filesPath = "";
  const r2 = await rpc('get_messages', { limit: PAGE_SIZE });
  if (r2.success) reduce(state, r2);
  const r3 = await rpc('get_state');
  if (r3.success) reduce(state, r3);
  settingsOnSessionChanged(); // settings page follows the new project
  // tab 0's engine now carries this session — keep the mapping fresh even
  // when the backend session event raced ahead of these RPCs.
  if (state.tabs[0]) state.tabs[0].sessionId = x.id;
  if (!quiet) appendSystem(state, `已切换到会话 ${x.name || x.id.slice(0, 8)}`);
  restoreComposerDraft();
  paint();
  refreshChanges();
  refreshFiles();
}

async function newSession(cwd) {
  // cwd (a project path) starts the new session in THAT project; omitted it
  // starts in the process cwd (the default top-bar button).
  // Mid-turn: DON'T abort the running task — open the fresh session in a
  // hidden tab (its own engine) and switch there. The old turn keeps
  // running, its sidebar spinner stays live (user request: a new chat must
  // never kill a running task). This also covers "current view idle but
  // the boot engine busy" (a hidden tab is running): new_session goes to
  // the boot engine and would corrupt that turn the same way.
  if (state.streaming || state.compacting || state.tabBusy[0]) {
    await openTab({ ...(cwd ? { cwd } : {}), new_session: true });
    restoreComposerDraft();
    return;
  }
  const r1 = await rpc('new_session', cwd ? { cwd } : {});
  if (r1.success) localStorage.removeItem('ycode.session');
  restoreComposerDraft(); // view now belongs to the fresh (empty-draft) session
  // A fresh session has no changes; drop the previous session's pane data.
  state.changes = [];
  state.changesStale = false;
  state.files = [];
  state.filesPath = "";
  // get_state refreshes state.session (id/path) so the header cwd + sidebar
  // highlight reflect the freshly-created session; list_projects shows it.
  const [r0, r2, r3] = await Promise.all([rpc('get_state'), rpc('list_sessions'), rpc('list_projects')]);
  if (r0.success) reduce(state, r0);
  if (r2.success) reduce(state, r2);
  if (r3.success) reduce(state, r3);
  // Make the freshly-created project visible in the sidebar tree.
  if (cwd) state.openProjects[cwd] = true;
  // Tell the user WHICH directory the new session actually lives in — the
  // backend resolves relative / ~-prefixed / mixed-separator paths, so the
  // typed value and the real cwd can differ; show the resolved one.
  if (cwd && r0.success && r0.data && r0.data.cwd) {
    appendSystem(state, `新会话 · 工作目录 ${r0.data.cwd}`);
  } else if (!r1.success) {
    appendSystem(state, `新建会话失败：${r1.error || '?'}`);
  }
  paint();
}

async function setModel(ref) {
  const r1 = await rpc('set_model', { modelId: ref });
  if (!r1.success) {
    // The <select> already shows the new value; put it back so the UI never
    // claims a model the backend did not switch to.
    appendSystem(state, `切换模型失败：${r1.error || ref}`);
    const r0 = await rpc('get_state');
    if (r0.success) reduce(state, r0);
    paint();
    return;
  }
  // The set_model response carries no modelId, so state.model would keep
  // the OLD value while the <select> (moved by the user) shows the new one.
  // Re-read get_state: the backend is authoritative, and it reports the
  // bare id the same way a session switch does.
  const [r0, r2] = await Promise.all([rpc('get_state'), rpc('get_available_thinking_levels')]);
  if (r0.success) reduce(state, r0);
  if (r2.success) reduce(state, r2);
  paint();
}

// ---- paint ---------------------------------------------------------------

let scheduled = false;
let appliedThemeName = undefined; // last theme actually applied to the DOM
// While a turn runs, repaint once a second so the "工作中 x s" timer
// advances (paint() is otherwise event-driven; SSE can be quiet during a
// long tool call). Stops itself when streaming ends.
let workTimer = null;
// Server-side truth about which engines are mid-turn (get_running): rebuilds
// the sidebar spinners after a page reload — the SSE agent_start events that
// normally feed tabBusy are gone by the time the fresh page connects — and
// after every turn starts/ends so hidden tabs stay accurate.
async function syncRunning() {
  const r = await rpc('get_running');
  if (r.success && r.data) reduce(state, { type: 'running_tabs', tabs: r.data.tabs });
  paint();
}

// Working spinner: a CSS dot ring (see .ycode-spin in app.css) advanced by
// swapping a frame class every 120ms — the same 10-step cadence as pi's
// braille spinner, but drawn with real circles so every frame is visibly
// different in every browser/font (font braille rendered as 1px specks, or
// with a stroke as one solid block that never changed).
const SPIN_FRAMES = 10;
let spinIdx = 0;
setInterval(() => {
  if (document.hidden) return; // background tab: skip the DOM churn
  spinIdx = (spinIdx + 1) % SPIN_FRAMES;
  const cls = 'f' + (spinIdx + 1);
  for (const el of document.querySelectorAll('.sess-run:not(.compacting), #composer-status:not([hidden]) .spin')) {
    el.className = el.className.replace(/\s*\bf(?:10|[1-9])\b/g, '') + ' ' + cls;
  }
}, 120);

function syncWorkTimer() {
  if (state.streaming && workTimer === null) {
    workTimer = setInterval(() => { if (!state.streaming) { clearInterval(workTimer); workTimer = null; return; } paint(); }, 1000);
  } else if (!state.streaming && workTimer !== null) {
    clearInterval(workTimer);
    workTimer = null;
  }
}

// pi alt+up: restore every queued steering/follow-up message into the
// composer (backend 'unqueue' returns and clears the queue).
async function unqueueAll() {
  const r = await rpc('unqueue');
  if (r.success && r.data && r.data.text) {
    input.value = input.value ? input.value + '\n\n' + r.data.text : r.data.text;
    autosize();
    input.focus();
  }
  state.queued = [];
  paint();
}

// One pending row's ✕: take THAT message back into the composer (it is
// queued server-side, so removal must go through the backend) and leave the
// rest of the queue untouched. The response carries the removed text plus
// the remaining queue, so the rows re-render without a get_state round-trip.
async function unqueueOne(i) {
  const r = await rpc('unqueue_one', { index: i });
  if (!r.success) return;
  if (r.data && r.data.text) {
    input.value = input.value ? input.value + '\n\n' + r.data.text : r.data.text;
    autosize();
    input.focus();
  }
  state.queued = (r.data && r.data.queued) || [];
  paint();
}

function paint() {
  if (scheduled) return;
  scheduled = true;
  requestAnimationFrame(() => {
    scheduled = false;
    // US-003: re-apply the pi theme only when the backend reports a new one
    // (get_state arrives on boot / reconnect / transition). applyTheme is
    // idempotent but resets 10 custom properties, so we skip it per-frame.
    const tname = state.theme ? state.theme.name : null;
    if (tname !== appliedThemeName) {
      appliedThemeName = tname;
      r.applyTheme(state.theme);
    }
    r.transcript();
    r.usage();
    r.chrome();
    r.models(state.models, state.model);
    r.thinkingLevels(state.thinkingLevels, state.thinking);
    r.sessions();
    r.queued(unqueueOne);
    r.files();
    r.changes();
    r.attachments();
    // A tool may have touched a file: if the review pane is open, re-fetch.
    if (state.changesStale) refreshChanges();
  });
}
r.onRemoveAttachment = (i) => {
  state.attachments.splice(i, 1);
  paint();
};

// Re-fetch the change set from the backend. Only worth it while the review
// pane is actually open (git calls per tool otherwise). The response is
// applied by the SSE reducer (state.js) under the isView gate there, so a
// reply always describes the CURRENTLY active session as of its own reply
// time; the last reply wins.
function refreshChanges() {
  if (!state.session) return;
  if (!rightPaneOpen()) return;
  rpc('get_changes');
}

// ---- file panel (right tab 1) --------------------------------------------

// Re-fetch the current directory of the ACTIVE session's project. Only while
// the right pane is open AND the files tab is showing (list is cheap, but
// why spend it).
function refreshFiles() {
  if (!state.session) return;
  if (!rightPaneOpen()) return;
  if (state.rightTab !== 'files') return;
  rpc('list_files', { query: state.filesPath });
}

// ---- input ---------------------------------------------------------------

// Per-session composer drafts: what is typed/pasted while viewing session X
// stays with session X. switchTab/selectSession swap the composer content
// (text + image attachments) out and the target session's draft in — the
// global input/state.attachments used to leak a session A draft into session
// B. send()/newChatHere() drop the current session's draft. Keyed by session
// id; the boot view before any session is known uses the tag key "tag:N"
// (a new session created later gets its own id key).
const composerDrafts = new Map(); // id -> { text, attachments }
function composerKey() {
  return state.session?.id || (state.activeTag != null ? 'tag:' + state.activeTag : 'tag:0');
}
function saveComposerDraft() {
  composerDrafts.set(composerKey(), { text: input.value, attachments: state.attachments });
}
function restoreComposerDraft() {
  const d = composerDrafts.get(composerKey()) || { text: '', attachments: [] };
  input.value = d.text;
  state.attachments = d.attachments;
  autosize();
}
function dropComposerDraft() {
  composerDrafts.delete(composerKey());
  input.value = '';
  state.attachments = [];
  autosize();
}

const input = document.getElementById('input');
const sendBtn = document.getElementById('send');
let composing = false;
let paletteIdx = 0;

input.addEventListener('compositionstart', () => { composing = true; });
input.addEventListener('compositionend', () => {
  composing = false;
  // Mid-IME autosize skipped the height update (composing guard) — now
  // that the text is committed, size the box for it.
  autosize();
});

// Placeholder + title are set statically in index.html (network-only
// document — always the running binary's version, unlike app.js which a
// stale service-worker cache can serve): short hint in the box, the
// @/slash/shift+enter hints in the hover tooltip.
input.addEventListener('input', () => {
  autosize();
  // `@` at the start of the line → file-mention palette (issue #16).
  // (The `/` command palette was removed — model/thinking/approval live in
  // the toolbar, and compact/clear have their own toolbar buttons.)
  const v = input.value;
  if (v.startsWith('@')) showMention(v.slice(1));
  else if (v.startsWith('/')) showSlash(v.slice(1));
  else hidePalette();
});
input.addEventListener('keydown', (e) => {
  if (composing || e.isComposing) return; // IME: Enter confirms the candidate
  if (paletteOpen()) {
    if (e.key === 'ArrowDown') { e.preventDefault(); movePalette(1); return; }
    if (e.key === 'ArrowUp') { e.preventDefault(); movePalette(-1); return; }
    if (e.key === 'Escape') {
      e.preventDefault();
      // Mention palette: keep the "@…" text so the user can keep typing
      // (just close the list).
      hidePalette();
      autosize();
      return;
    }
    if (e.key === 'Enter') { e.preventDefault(); pickPalette(); return; }
  }
  if (e.key === 'Enter' && !e.shiftKey) {
    e.preventDefault();
    const v = input.value;
    input.value = '';
    autosize();
    hidePalette();
    // pi TUI: alt+enter (web: alt or ctrl+enter) queues a FOLLOW-UP —
    // a new turn after the current one. Plain enter queues a steer when
    // streaming, or starts a turn when idle.
    const queueMode = (e.altKey || e.ctrlKey) && state.streaming ? 'follow_up' : undefined;
    send(v, queueMode);
  }
});
sendBtn.addEventListener('click', () => {
  const v = input.value;
  if (state.streaming) { stop(); return; }  // ■ = abort (unchanged)
  input.value = ''; autosize();
  send(v);
});
// 附件按钮（📎）：手机端没有粘贴/拖拽，用系统文件选择器补上图片附件入口。
// 与 queue-fu 同模式：JS 动态创建插在 send 之前，复用 addImageFiles。
const attachBtn = document.createElement('button');
attachBtn.id = 'attach';
attachBtn.className = 'send attach';
attachBtn.title = '添加图片附件';
attachBtn.setAttribute('aria-label', '添加图片附件');
attachBtn.textContent = '📎';
const attachInput = document.createElement('input');
attachInput.type = 'file';
attachInput.accept = 'image/*';
attachInput.multiple = true;
attachInput.hidden = true;
attachInput.addEventListener('change', () => {
  addImageFiles([...attachInput.files]);
  attachInput.value = ''; // 同一张图可重复选
});
attachBtn.addEventListener('click', () => attachInput.click());
sendBtn.before(attachBtn);
sendBtn.before(attachInput);
// 排队按钮（streaming 时出现）：把输入框内容作为 follow-up 排队（= alt+enter）
const queueFuBtn = document.createElement('button');
queueFuBtn.id = 'queue-fu';
queueFuBtn.className = 'btn ghost';
queueFuBtn.hidden = true;
queueFuBtn.title = '排队为 follow-up（本轮结束后自动开始新轮，相当于 Alt+Enter）';
queueFuBtn.textContent = '⏭ 排队';
sendBtn.after(queueFuBtn);
queueFuBtn.addEventListener('click', () => {
  const v = input.value;
  if (!v.trim()) return;
  input.value = ''; autosize();
  send(v, 'follow_up');
});

// Text-measurement canvas (autosize's line-count fallback). Created lazily,
// kept module-level so per-keystroke autosize doesn't re-allocate.
let _measureCanvas = null;
function autosize() {
  // IME composing: the browser does NOT count the in-flight (uncommitted)
  // line in scrollHeight, so a mid-IME autosize SHRINKS the box and the
  // next keystroke's committed text lands in a too-short textarea — the
  // classic mobile "只露出一行 + 内部滚动条" (user report: text wrapped
  // but only one line visible, scroll up to see the second). Don't touch
  // the height while composing; the compositionend handler re-runs autosize.
  if (composing) return;
  input.style.height = 'auto';
  let h = input.scrollHeight;
  // scrollHeight alone under-measures on mobile (webfont fallback line box,
  // IME uncommitted text, browser-specific scrollHeight rounding): the box
  // ends up 1-2 lines short and the content scrolls INSIDE it instead of
  // growing the box. Ground truth = wrap the text ourselves: measure every
  // character's real width and count rendered lines, then take the LARGER
  // of the two measurements.
  const cs = getComputedStyle(input);
  const lineH = parseFloat(cs.lineHeight) || 20.25;
  const padY = parseFloat(cs.paddingTop) + parseFloat(cs.paddingBottom);
  const w = input.clientWidth;
  if (w > 0 && input.value) {
    if (!_measureCanvas) _measureCanvas = document.createElement('canvas');
    const ctx = _measureCanvas.getContext('2d');
    ctx.font = `${cs.fontSize} ${cs.fontFamily}`;
    let lines = 0;
    for (const l of input.value.split('\n')) {
      if (!l) { lines++; continue; }
      let cur = 0,
        count = 1;
      for (const ch of l) {
        const cw = ctx.measureText(ch).width;
        if (cur + cw > w && cur > 0) {
          count++;
          cur = cw;
        } else cur += cw;
      }
      lines += count;
    }
    h = Math.max(h, lines * lineH + padY);
  }
  input.style.height = Math.min(h, window.innerHeight * 0.45) + 'px';
}

// ---- @file mention palette (issue #16) ------------------------------------

const palette = document.getElementById('cmd-palette');
let paletteMode = 'mention'; // 'mention' (@file) | 'slash' (/skill:name)
let mentionFiles = [];       // current @file candidates
function paletteOpen() { return !palette.hidden; }

// `/skill:<name>` palette: lists the skills the backend discovered
// (get_commands → state.commands). Picking one fills `/skill:<name> ` so the
// user can append args; the server expands it on send (Rpc cmdPrompt).
function showSlash(q) {
  const ql = q.toLowerCase();
  // All backend commands (get_commands), not just skills: /plan is
  // intercepted by the server (cmdPrompt) and needs the palette too.
  // Toolbar-covered commands (model/thinking/settings/…) are still listed
  // but sending one would reach the model as plain text — same limitation
  // as before; /plan is the one that must work end to end.
  const items = state.commands
    .map((c) => ({ name: c.name, desc: c.desc || '' }))
    .filter((c) => (!ql || c.name.slice(1).toLowerCase().startsWith(ql) || c.name.toLowerCase().includes(ql)));
  // /plan first (the only locally-executed one), then skills by name.
  items.sort((a, b) => {
    const pa = a.name === '/plan' ? 0 : a.name.startsWith('/skill:') ? 2 : 1;
    const pb = b.name === '/plan' ? 0 : b.name.startsWith('/skill:') ? 2 : 1;
    return pa !== pb ? pa - pb : a.name.localeCompare(b.name);
  });
  if (!items.length) { hidePalette(); return; }
  paletteMode = 'slash';
  paletteIdx = 0;
  palette.textContent = '';
  items.forEach((c, i) => {
    const d = document.createElement('div');
    d.className = 'cmd' + (i === 0 ? ' sel' : '');
    const n = document.createElement('span');
    n.className = 'n';
    n.textContent = c.name;
    d.appendChild(n);
    if (c.desc) {
      const ds = document.createElement('span');
      ds.className = 'd';
      ds.textContent = c.desc;
      d.appendChild(ds);
    }
    d.addEventListener('mousedown', (e) => { e.preventDefault(); paletteIdx = i; pickPalette(); });
    palette.appendChild(d);
  });
  palette.hidden = false;
}
let _mentionSeq = 0;
function showMention(q) {
  paletteMode = 'mention';
  const seq = ++_mentionSeq;
  rpc('search_files', { query: q }).then((r) => {
    if (seq !== _mentionSeq) return; // superseded by a newer keystroke
    mentionFiles = (r && r.success) ? (r.data?.files || []) : [];
    if (!mentionFiles.length) { hidePalette(); return; }
    paletteIdx = 0;
    palette.textContent = '';
    mentionFiles.forEach((f, i) => {
      const d = document.createElement('div');
      d.className = 'cmd' + (i === 0 ? ' sel' : '');
      d.innerHTML = `<span class="n"></span>`;
      d.querySelector('.n').textContent = '@' + f;
      d.addEventListener('mousedown', (e) => { e.preventDefault(); paletteIdx = i; pickPalette(); });
      palette.appendChild(d);
    });
    palette.hidden = false;
  });
}
function hidePalette() { palette.hidden = true; palette.textContent = ''; }
function movePalette(d) {
  const items = [...palette.children];
  if (!items.length) return;
  paletteIdx = (paletteIdx + d + items.length) % items.length;
  items.forEach((el, i) => el.classList.toggle('sel', i === paletteIdx));
  // The palette is a scrollable window (max-height 280px); without this the
  // selection walks out of view and only the mouse wheel could follow it.
  // 'nearest' scrolls the minimum distance — no jump when visible.
  items[paletteIdx]?.scrollIntoView({ block: 'nearest' });
}
function pickPalette() {
  const el = palette.children[paletteIdx];
  if (!el) return;
  const n = el.querySelector('.n').textContent;
  // Replace the typed "@query" / "/query" with the picked item + a space.
  input.value = n + ' ';
  hidePalette();
  autosize();
  input.focus();
}

// ---- toolbar action buttons (replaces the old `/` command palette) --------
// (The old ≡ compact button is gone: /compact in the input is its entry
// point now — cmdPrompt intercepts it and runs the same compaction.)
// "＋ 对话": start a fresh session in the CURRENT session's project (not the
// process cwd — after a cross-project switch the new chat must land in the
// project the user is looking at). Replaces the old "清空显示" button, which
// only blanked the right pane while the model still held the whole history
// and the session stayed in the sidebar — everyone read ✕ as "delete/clear
// this session" and clicked on confused.
function newChatHere() {
  // Prefer the project entry the sidebar already has for this session: its
  // cwd is the exact string list_projects reported, so the new session lands
  // in the SAME project bucket (a header cwd that merely points at the same
  // directory via another spelling — a symlink, a trailing slash — would
  // show up as a duplicate project).
  const proj = (state.projects || []).find((p) => p.sessions?.some((x) => x.id === state.session?.id));
  const cwd = proj?.cwd || state.session?.cwd;
  // A draft typed for the old conversation must not survive into the new one.
  composerDrafts.delete(composerKey());
  input.value = '';
  state.attachments = [];
  autosize();
  hidePalette();
  newSession(cwd || undefined);
}
// The "＋ 对话" toolbar button is gone (the sidebar's 新会话 menu covers it
// — it lists projects AND lets you type a new path); the ⌘⇧O shortcut and
// the palette entries below still use newChatHere.
window.addEventListener('keydown', (e) => {
  if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.key.toLowerCase() === 'o') { e.preventDefault(); newChatHere(); }
});

// ---- theme picker -------------------------------------------------------
// ◐ in the chat header opens a dropdown of every pi theme (dark / light /
// `~/.ycode/themes/*.json`); picking one calls set_theme, which persists
// to settings.json (the TUI reads the same key) and answers with the resolved
// colour JSON, applied live by the reducer. list_themes is fetched on OPEN,
// so a theme dropped into the themes dir shows up without a reload.
const themeBtn = document.getElementById('theme-btn');
const themeDrop = document.getElementById('theme-drop');
let themeOpen = false;

function renderThemeMenu(themes) {
  themeDrop.textContent = '';
  for (const t of themes || []) {
    const b = document.createElement('button');
    b.className = 'theme-item' + (t.active ? ' active' : '');
    const sw = document.createElement('span'); sw.className = 'sw';
    // Swatch previews the theme: accent on top, page background below.
    // (list_themes flattens the pair to the top level for the picker.)
    const acc = t.accent || t.tokens?.accent;
    const bgc = t.bg || t.tokens?.bg;
    if (acc) sw.style.background = `linear-gradient(135deg, ${acc} 50%, ${bgc || '#0f1113'} 50%)`; else sw.style.background = bgc || 'transparent';
    const nm = document.createElement('span'); nm.className = 'tname'; nm.textContent = t.name;
    const ck = document.createElement('span'); ck.className = 'ck'; ck.textContent = '✓';
    b.append(sw, nm, ck);
    b.addEventListener('click', async () => {
      closeThemeMenu();
      if (t.active) return;
      const r = await rpc('set_theme', { theme: t.name });
      if (!r.success) { appendSystem(state, `主题切换失败：${r.error || '?'}`); paint(); }
    });
    themeDrop.appendChild(b);
  }
}

function closeThemeMenu() {
  themeOpen = false;
  themeDrop.hidden = true;
}

async function openThemeMenu() {
  themeOpen = true;
  themeDrop.hidden = false;
  themeDrop.textContent = '';
  const loading = document.createElement('div');
  loading.className = 'theme-item'; loading.style.color = 'var(--dim)';
  loading.textContent = '加载中…';
  themeDrop.appendChild(loading);
  const r = await rpc('list_themes');
  if (!themeOpen) return; // closed while fetching
  if (r.success && r.data?.themes) renderThemeMenu(r.data.themes);
  else { loading.textContent = '读取主题失败'; closeThemeMenu(); }
}

themeBtn.addEventListener('click', (e) => {
  e.stopPropagation();
  if (themeOpen) closeThemeMenu(); else openThemeMenu();
});
document.addEventListener('click', (e) => {
  if (themeOpen && !document.getElementById('theme-menu').contains(e.target)) closeThemeMenu();
});
window.addEventListener('keydown', (e) => { if (e.key === 'Escape' && themeOpen) closeThemeMenu(); });

// ---- resizable sidebars -----------------------------------------------------
// The grid reads --side-w / --right-w on :root. Drag the edge handle to
// change them; persist so the layout sticks across reloads. Clamp so the
// chat column can't be squeezed to nothing (the ≤900px bug we had once).
(function setupResize() {
  const root = document.documentElement;
  const MIN = 160, MAX = () => Math.max(MIN, Math.floor(window.innerWidth * 0.5));
  const clamp = (v) => Math.min(Math.max(v, MIN), MAX());
  const apply = (key, cssVar, v) => { root.style.setProperty(cssVar, v + 'px'); localStorage.setItem(key, String(v)); };
  const saved = localStorage.getItem('ycode.sideW'); if (saved) root.style.setProperty('--side-w', clamp(+saved) + 'px');
  const savedR = localStorage.getItem('ycode.rightW'); if (savedR) root.style.setProperty('--right-w', clamp(+savedR) + 'px');
  let resize_paint_t = 0;
  window.addEventListener('resize', () => { // the window may have shrunk
    const a = root.style.getPropertyValue('--side-w'); if (a) root.style.setProperty('--side-w', clamp(parseInt(a, 10) || MIN) + 'px');
    const b = root.style.getPropertyValue('--right-w'); if (b) root.style.setProperty('--right-w', clamp(parseInt(b, 10) || MIN) + 'px');
    // Repaint the chrome (usage bar / input placeholder read window.innerWidth
    // to pick the narrow-screen short forms) — debounced so a drag does not
    // repaint every frame.
    clearTimeout(resize_paint_t);
    resize_paint_t = setTimeout(() => paint(), 150);
  });
  const bind = (id, cssVar, key, fromRight) => {
    const h = document.getElementById(id);
    if (!h) return;
    h.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      h.setPointerCapture(e.pointerId);
      h.classList.add('dragging');
      document.body.classList.add('resizing');
      const move = (ev) => {
        const v = fromRight ? window.innerWidth - ev.clientX : ev.clientX;
        apply(key, cssVar, clamp(v));
      };
      const up = () => {
        h.classList.remove('dragging');
        document.body.classList.remove('resizing');
        h.removeEventListener('pointermove', move);
        h.removeEventListener('pointerup', up);
        h.removeEventListener('pointercancel', up);
      };
      h.addEventListener('pointermove', move);
      h.addEventListener('pointerup', up);
      h.addEventListener('pointercancel', up);
    });
  };
  bind('resize-left', '--side-w', 'ycode.sideW', false);
  bind('resize-right', '--right-w', 'ycode.rightW', true);
})();

// ---- chrome wiring ---------------------------------------------------------

r.onSelectSession = (x) => selectSession(x);
r.onSwitchTab = (tag) => switchTab(tag);
r.onCloseTab = (tag) => closeTab(tag);
// Sidebar "×": delete a session. The server refuses the ACTIVE session and
// one another live process holds; both come back as errors. Deleting the
// session that is open would leave the page on a dead store, so we start a
// fresh chat in the same project first and delete afterwards.
r.onDeleteSession = async (x) => {
  const title = (x.name || x.firstMessage || x.firstMessage || x.id.slice(0, 8)).slice(0, 60);
  const when = x.timestamp ? x.timestamp.slice(0, 16).replace('T', ' ') : '';
  const okGo = await confirmDialog({
    title: '删除这个会话？',
    message: `会话 <b>${escapeHtml(title)}</b> 将被永久删除，对话记录无法恢复。`,
    okText: '删除',
    danger: true,
    icon: '×',
    meta: [
      { k: '消息', v: `${x.messageCount ?? 0} 条` },
      ...(when ? [{ k: '时间', v: when }] : []),
      ...(x.path ? [{ k: '文件', v: x.path.split(/[\\/]/).pop() }] : []),
    ],
  });
  if (!okGo) return;
  const isActive = state.session?.id === x.id;
  if (isActive) await newChatHere();
  const r1 = await rpc('delete_session', { name: x.path });
  if (!r1.success) {
    appendSystem(state, r1.error === 'locked' ? '无法删除：此会话正在其它窗口中使用' : `删除失败：${r1.error || ''}`);
    paint();
    return;
  }
  // Drop it from the local view immediately (list_* refresh follows).
  for (const p of state.projects || []) p.sessions = p.sessions.filter((y) => y.id !== x.id);
  state.sessions = (state.sessions || []).filter((y) => y.id !== x.id);
  const [r2, r3] = await Promise.all([rpc('list_sessions'), rpc('list_projects')]);
  if (r2.success) reduce(state, r2);
  if (r3.success) reduce(state, r3);
  appendSystem(state, `已删除会话「${title}」`);
  paint();
};
r.onToggleProject = (cwd) => {
  if (state.openProjects[cwd]) delete state.openProjects[cwd];
  else state.openProjects[cwd] = true;
  paint();
};
// Sidebar project ×: move the project's SESSION records to the TRASH — the
// project directory on disk is never touched. Recover from 设置 → 回收站,
// or permanently delete there. If the project holds the open session, start
// a fresh chat first (the server refuses the active session).
r.onDeleteProject = async (p) => {
  const name = p.name || p.cwd;
  const n = (p.sessions || []).length;
  const okGo = await confirmDialog({
    title: '删除这个项目？',
    message: `项目 <b>${escapeHtml(name)}</b> 的 ${n} 个会话记录将移入回收站，<b>项目文件不受影响</b>。` +
      `<br><span class="mut">可在 设置 → 回收站 中还原或彻底删除。</span>`,
    okText: '移入回收站',
    danger: true,
    icon: '×',
    meta: [
      { k: '项目', v: name },
      { k: '会话', v: `${n} 个` },
      { k: '路径', v: p.cwd },
    ],
  });
  if (!okGo) return;
  // The active session may live in this project: move to a fresh chat in the
  // same project first, so the server's "session is active" guard never trips.
  const activeIn = (p.sessions || []).some((x) => x.id === state.session?.id);
  if (activeIn) await newChatHere();
  const r1 = await rpc('delete_project', { name: p.cwd });
  if (!r1.success) {
    appendSystem(state, r1.error === 'locked' ? '无法删除：有会话正在其它窗口中使用' : `删除项目失败：${r1.error || ''}`);
    paint();
    return;
  }
  // Drop it from the local view immediately; list_projects is authoritative.
  state.projects = (state.projects || []).filter((x) => x.cwd !== p.cwd);
  delete state.openProjects[p.cwd];
  const [r2, r3] = await Promise.all([rpc('list_sessions'), rpc('list_projects')]);
  if (r2.success) reduce(state, r2);
  if (r3.success) reduce(state, r3);
  appendSystem(state, `已将项目「${name}」的会话记录移入回收站（项目文件保留）`);
  paint();
};
r.onApprove = async (callId, allow) => {
  await fetch('/api/approve', {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ callId, allow }),
  });
};
r.onRetry = (text) => send(text);
// Session-lock takeover (spec §5.3): rewrite the lock with generation+1.
async function takeover() {
  await rpc('takeover_session');
  paint();
}
r.onTakeover = takeover;
  // Scroll near the top of the transcript: fetch the next OLDER page of
  // history into the window (server-side pagination via get_messages
  // limit/before_count). Guards: nothing to load, already fetching.
  // Streaming is ALLOWED: the scroll-follow machinery is gesture-aware
  // (an upward wheel sets pinned=false, stream chunks stop pulling the
  // viewport to the bottom), the prepend's anchor correction owns the
  // scroll for its paint (_skipNextScroll), and reduce() de-dups the
  // double response delivery — the old streaming ban predates all three
  // and blocked reading history while a turn was running.
let loadingOlder = false;
r.onLoadOlder = () => {
  if (loadingOlder) return;
  if (state.windowStart <= 0) return; // already at the very top of history
  if (state.totalCount != null && state.windowStart >= state.totalCount) return;
  loadingOlder = true;
  state.loadingOlder = true;
  // Snapshot the window the request is asked about. The reduce's isOlderPage
  // check compares the response's window_start against THIS snapshot, not
  // the live state.windowStart — a resync() landing mid-flight would
  // otherwise rewrite windowStart and make the prepend response take the
  // REPLACE branch, wiping the first page.
  state._olderReq = { windowStart: state.windowStart, totalCount: state.totalCount };
  // before_count is measured FROM THE LEAF (server semantics): the older
  // page's END sits `before_count` messages before the newest message, i.e.
  // at absolute index `windowStart`. Passing windowStart itself made the
  // server compute end = total - windowStart — the FIRST page came back as
  // the OLDEST messages [0..300), the newest page slid out of view, and the
  // next request found windowStart=0 → "load older" stopped after one page.
  rpc('get_messages', { limit: PAGE_SIZE, before_count: state.totalCount - state.windowStart })
    .then((r2) => {
      if (r2.success) {
        reduce(state, r2);
        paint(); // reduce set prependedCount; this paint anchors the viewport
      } else {
        state._olderReq = null; // failed request: drop the snapshot
      }
      // Release the guard after the anchor paint settles; a small delay
      // keeps one long upward glide from stacking several fetches.
      // NOTE: state.loadingOlder is cleared HERE (and in the catch) — the
      // old render.js prepend block also cleared it, but that block only
      // runs for PREPEND responses; a REPLACE response (or a dropped
      // response) left the flag stuck true forever, pinning the loading
      // indicator on screen.
      state.loadingOlder = false;
      loadingOlder = false;
    })
    .catch(() => { state._olderReq = null; state.loadingOlder = false; loadingOlder = false; });
};
document.getElementById('lock-takeover').addEventListener('click', takeover);
// Review-pane revert (issue #15): restore the file from git (or delete a
// new one). The backend re-broadcasts changes_reverted; the pane re-fetches.
r.onRevert = (path) => { rpc('revert_file', { name: path }); };
// Revert all: confirm, then revert each listed file (the backend re-broadcasts
// changes_reverted per file; the pane re-fetches after each).
r.onRevertAll = () => {
  const n = state.changes.length;
  if (!n) return;
  if (!confirm(`撤销本会话的全部 ${n} 个文件改动？`)) return;
  appendSystem(state, `已撤销 ${n} 个文件`);
  for (const c of state.changes) rpc('revert_file', { name: c.path });
  paint();
};

// ---- new-session menu (pick an existing project or create a new one) ----

const nsm = document.getElementById('new-session-menu');
const nsmList = document.getElementById('nsm-list');
const nsmPath = document.getElementById('nsm-path');

document.getElementById('new-session').addEventListener('click', (e) => {
  e.stopPropagation();
  if (!nsm.hidden) { closeNsm(); return; }
  // Build the list of existing projects from state.projects.
  nsmList.textContent = '';
  const items = (state.projects || []).map((p) => ({ name: p.name || p.cwd, cwd: p.cwd, n: p.sessions.length }));
  if (!items.length) {
    const d = document.createElement('div');
    d.className = 'nsm-empty';
    d.textContent = '还没有项目';
    nsmList.appendChild(d);
  }
  items.forEach((p) => {
    const d = document.createElement('div');
    d.className = 'nsm-item';
    d.innerHTML = `<span class="n"></span><span class="c"></span>`;
    d.querySelector('.n').textContent = p.name;
    d.querySelector('.c').textContent = String(p.n);
    d.title = p.cwd;
    d.addEventListener('click', () => { closeNsm(); newSession(p.cwd); });
    nsmList.appendChild(d);
  });
  nsmPath.value = '';
  nsm.hidden = false;
});

document.getElementById('nsm-create').addEventListener('click', () => {
  const p = nsmPath.value.trim();
  if (!p) return;
  closeNsm();
  newSession(p);
});
nsmPath.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') { e.preventDefault(); document.getElementById('nsm-create').click(); }
  if (e.key === 'Escape') closeNsm();
});
// Click anywhere else closes the menu.
document.addEventListener('click', (e) => { if (!nsm.hidden && !nsm.contains(e.target)) closeNsm(); });
function closeNsm() { nsm.hidden = true; nsmList.textContent = ''; }
document.getElementById('model').addEventListener('change', (e) => setModel(e.target.value));
document.getElementById('thinking').addEventListener('change', (e) => rpc('set_thinking_level', { level: e.target.value }));
document.getElementById('approval').addEventListener('change', (e) => rpc('set_approval', { enabled: e.target.checked }));
// Right pane open/close. Desktop: grid column toggle (hidden + no-right).
// Mobile (<=900px): fixed drawer — hidden stays false once opened, the
// `open` class slides it in/out (see .side.right in the @media block);
// closing on mobile only removes the class so the drawer animates out.
function setRightPane(show) {
  const right = document.getElementById('side-right');
  const mobile = window.innerWidth <= 900;
  if (mobile) {
    right.hidden = false; // the drawer always exists; transform hides it
    right.classList.toggle('open', show);
    // Page load adds .no-right to the shell (desktop default); its
    // `.shell.no-right .side.right { display:none }` would keep the
    // drawer invisible even when open — drop it on narrow screens.
    document.querySelector('.shell').classList.remove('no-right');
    if (show && (state.rightTab === 'files')) refreshFiles();
  } else {
    right.hidden = !show;
    right.classList.remove('open');
    document.querySelector('.shell').classList.toggle('no-right', !show);
    if (show) {
      if (state.rightTab === 'files') refreshFiles(); else refreshChanges();
    }
  }
}
function rightPaneOpen() {
  const right = document.getElementById('side-right');
  return window.innerWidth <= 900 ? right.classList.contains('open') : !right.hidden;
}
document.getElementById('toggle-right').addEventListener('click', () => setRightPane(!rightPaneOpen()));
document.getElementById('side-close').addEventListener('click', () => setRightPane(false));

// ---- right-pane tabs (files / changes) ------------------------------------

function showRightTab(tab) {
  state.rightTab = tab;
  document.getElementById('rtab-files').classList.toggle('active', tab === 'files');
  document.getElementById('rtab-changes').classList.toggle('active', tab === 'changes');
  document.getElementById('files').hidden = tab !== 'files';
  document.getElementById('changes').hidden = tab !== 'changes';
  document.getElementById('upload-btn').hidden = tab !== 'files';
  if (tab === 'files') refreshFiles(); else refreshChanges();
  paint();
}

document.getElementById('rtab-files').addEventListener('click', () => showRightTab('files'));
document.getElementById('rtab-changes').addEventListener('click', () => showRightTab('changes'));

// File panel callbacks. Download = direct navigation (the browser streams
// it; inline types preview, the rest download via Content-Disposition).
r.onOpenDir = (path) => { state.filesPath = path; refreshFiles(); paint(); };
r.onDownload = (path) => {
  const tag = state.activeTag || 0;
  // dl=1 forces Content-Disposition: attachment on the server. Without it
  // text/pdf responses are marked inline: mobile browsers RENDER them in a
  // tab, and the save-as fallback names the file after the URL ("file.txt")
  // — the a[download] attribute alone does not win against inline on all
  // mobile browsers. Same-origin + attachment + RFC 5987 filename* does.
  const url = `/api/file?tag=${tag}&p=${encodeURIComponent(path)}&dl=1`;
  const a = document.createElement('a');
  a.href = url;
  a.download = path.split('/').pop();
  a.rel = 'noopener';
  document.body.appendChild(a);
  a.click();
  a.remove();
};
r.onRename = async (path, isDir) => {
  const oldName = path.split('/').pop();
  const newName = await promptDialog({
    title: isDir ? '重命名目录' : '重命名文件',
    message: `将 <b>${escapeHtml(oldName)}</b> 改名为：`,
    value: oldName,
    placeholder: isDir ? '新的目录名' : '新的文件名',
    okText: '改名',
  });
  if (!newName || newName === oldName) return;
  const dir = path.includes('/') ? path.slice(0, path.lastIndexOf('/') + 1) : '';
  const target = dir + newName;
  const r2 = await rpc('rename_file', { name: path, mode: target });
  if (r2.success) {
    appendSystem(state, `已重命名：${path} → ${target}`);
  } else if (/target exists/.test(r2.error || '')) {
    // Collision: retry with auto-numbered name (report.pdf → report(1).pdf).
    const dot = newName.lastIndexOf('.');
    const stem = dot > 0 ? newName.slice(0, dot) : newName;
    const ext = dot > 0 ? newName.slice(dot) : '';
    let n = 1;
    let candidate = '';
    // Try up to 50 numbered names; each attempt asks the server.
    for (; n <= 50; n++) {
      candidate = `${dir}${stem}(${n})${ext}`;
      const r3 = await rpc('rename_file', { name: path, mode: candidate });
      if (r3.success) {
        appendSystem(state, `已重命名：${path} → ${candidate}`);
        break;
      }
      if (!/target exists/.test(r3.error || '')) {
        appendError(state, `重命名失败：${r3.error || '?'}`, null);
        break;
      }
    }
    if (n > 50) appendError(state, '重命名失败：目标名都被占用', null);
  } else {
    appendError(state, `重命名失败：${r2.error || '?'}`, null);
  }
  paint();
  refreshFiles();
};

// Upload: files land in the project ROOT of the ACTIVE tab's session.
// POST /api/upload with X-Tag + X-File-Path (basename only); the server
// auto-renames on collision and publishes file_uploaded on the SSE stream.
const uploadInput = document.getElementById('upload-input');
document.getElementById('upload-btn').addEventListener('click', () => uploadInput.click());
uploadInput.addEventListener('change', () => {
  uploadFiles(uploadInput.files);
  uploadInput.value = ''; // allow re-picking the same file
});
function uploadFiles(fileList) {
  const tag = state.activeTag || 0;
  for (const f of fileList) {
    fetch('/api/upload', {
      method: 'POST',
      headers: { 'x-tag': String(tag), 'x-file-path': encodeURIComponent(f.name) },
      body: f,
    }).then((res) => res.json()).then((j) => {
      // Success note + panel refresh ride the file_uploaded SSE event
      // (onEvent); only failures surface here.
      if (!j.ok) {
        appendError(state, `上传失败：${j.error || f.name}`, null);
        paint();
      }
    }).catch(() => {
      appendError(state, `上传失败（网络）：${f.name}`, null);
      paint();
    });
  }
}

// ---- image attachments (issue #16) --------------------------------------
// Drag-and-drop / paste onto the composer → thumbnail + filename strip; sent
// with the next prompt via the `images` field. Capped at 4 images.
const MAX_IMAGES = 4;
function addImageFiles(files) {
  for (const f of files) {
    if (!f || !/^image\//.test(f.type)) continue;
    if (state.attachments.length >= MAX_IMAGES) {
      appendSystem(state, `最多附带 ${MAX_IMAGES} 张图片`);
      paint();
      break;
    }
    const reader = new FileReader();
    reader.onload = () => {
      state.attachments.push({ name: f.name || 'image', mime: f.type, dataUrl: reader.result });
      paint();
    };
    reader.readAsDataURL(f);
  }
}
const composerEl = document.getElementById('composer');
composerEl.addEventListener('dragover', (e) => { e.preventDefault(); composerEl.classList.add('drag'); });
composerEl.addEventListener('dragleave', () => composerEl.classList.remove('drag'));
composerEl.addEventListener('drop', (e) => {
  e.preventDefault();
  composerEl.classList.remove('drag');
  addImageFiles([...(e.dataTransfer?.files || [])]);
});
input.addEventListener('paste', (e) => {
  const files = [...(e.clipboardData?.files || [])].filter((f) => /^image\//.test(f.type));
  if (files.length) { e.preventDefault(); addImageFiles(files); }
});

document.querySelector('.shell').classList.add('no-right');
document.getElementById('side-right').hidden = true;
// Narrow screens: the sidebar is a drawer; the ☰ affordance toggles it.
document.querySelector('.chat-head').addEventListener('click', (e) => {
  if (e.target.closest('button')) return;
  const left = document.getElementById('side-left');
  if (window.innerWidth <= 900) left.classList.toggle('open');
});
document.getElementById('transcript').addEventListener('click', () => {
  document.getElementById('side-left').classList.remove('open');
});

// copy buttons on code blocks (delegated: blocks are re-rendered)
// navigator.clipboard exists ONLY in secure contexts (HTTPS / localhost).
// Over LAN HTTP (phone / another machine) it is undefined — the old
// `?.writeText()` silently did nothing while the button still flashed
// 「已复制」. Fallback: a temporary textarea + document.execCommand('copy'),
// which works on plain HTTP. If BOTH paths fail, the button says so.
async function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    try { await navigator.clipboard.writeText(text); return true; } catch {}
  }
  try {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0';
    document.body.appendChild(ta);
    ta.focus(); ta.select();
    const ok = document.execCommand('copy');
    ta.remove();
    return ok;
  } catch { return false; }
}
document.getElementById('transcript').addEventListener('click', async (e) => {
  const b = e.target.closest('.copy-code');
  if (!b) return;
  const code = b.parentElement.querySelector('code')?.textContent || '';
  const ok = await copyText(code);
  b.textContent = ok ? '已复制' : '复制失败';
  setTimeout(() => { b.textContent = '复制'; }, 1200);
});

// long code blocks fold by default; the button toggles. The caret points
// DOWN while expanded and RIGHT while collapsed — unambiguous at a glance.
document.getElementById('transcript').addEventListener('click', (e) => {
  const btn = e.target.closest('.code-fold');
  if (!btn) return;
  const pre = btn.closest('pre');
  const open = pre.dataset.folded === '1';
  pre.dataset.folded = open ? '0' : '1';
  btn.setAttribute('aria-expanded', String(open));
  const n = (pre.querySelector('code')?.textContent || '').split('\n').length;
  btn.textContent = open ? `收起（${n} 行）` : `展开（${n} 行）`;
});

// ---- zero-model onboarding ---------------------------------------------------

const origTranscript = r.transcript.bind(r);
r.transcript = function () {
  origTranscript();
  const w = this.el.welcome;
  if (state.zeroModel) {
    w.hidden = false;
    w.innerHTML = `
      <div class="onboarding">
        <h1>还没有配置模型</h1>
        <p>在终端里运行 <code>ycode</code> 然后 <code>/login &lt;provider&gt;</code>，或在
        <code>~/.ycode/models.json</code> 里添加一个供应商。</p>
        <p>配置好后刷新这个页面。文档：<a href="https://ycode.yumakeji.cn/wiki/config.html" target="_blank" rel="noopener">YCODE Wiki · 配置详解</a></p>
      </div>`;
    w.classList.add('onboard');
  } else if (w.classList.contains('onboard')) {
    w.classList.remove('onboard');
    w.innerHTML = `<div class="welcome-logo" aria-hidden="true"><img src="data:image/svg+xml,%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 512 512%22%3E%3Crect width=%22512%22 height=%22512%22 rx=%22112%22 fill=%22%230b2a5b%22/%3E%3Cg transform=%22translate(58.0,60.2) scale(1.0939)%22%3E%3Cg transform=%22translate(0.000000,358.000000) scale(0.100000,-0.100000)%22 fill=%22%23fff%22 stroke=%22none%22%3E%3Cpath d=%22M1612 3548 c-8 -8 -12 -67 -12 -200 l0 -188 63 0 c134 0 380 -52 522 -109 441 -179 788 -547 929 -986 41 -126 43 -136 55 -205 27 -164 31 -223 31 -429 l0 -221 200 0 200 0 0 261 c0 276 -9 371 -52 559 -33 145 -118 368 -180 473 -15 26 -28 50 -28 53 0 15 -142 217 -206 293 -132 159 -316 317 -494 427 -74 45 -272 144 -289 144 -6 0 -19 4 -29 9 -37 19 -91 39 -137 51 -16 5 -55 15 -85 23 -30 8 -86 20 -125 27 -38 7 -92 16 -118 21 -71 13 -231 11 -245 -3z M1192 2832 c-14 -14 -22 -39 -27 -79 -38 -344 -242 -627 -558 -772 -77 -36 -105 -45 -219 -70 -26 -6 -109 -11 -185 -11 -109 0 -143 -3 -161 -16 -22 -15 -22 -15 -22 -345 l0 -329 200 0 200 0 0 145 0 144 37 10 c21 6 46 11 55 11 9 0 27 4 40 9 13 5 57 19 98 32 247 77 514 274 672 495 58 81 145 246 169 319 24 73 33 76 149 51 291 -62 526 -238 663 -497 80 -151 98 -234 106 -494 l6 -220 200 0 200 0 3 165 c8 416 -99 732 -343 1011 -171 197 -453 367 -690 418 -27 6 -72 15 -100 21 -27 6 -144 14 -261 17 -204 6 -212 5 -232 -15z M20 788 c0 -101 4 -188 8 -194 21 -32 53 -34 519 -34 345 0 477 -4 503 -13 89 -31 167 -104 206 -194 21 -47 24 -69 24 -174 0 -96 4 -127 17 -150 l17 -29 189 0 190 0 -6 183 c-7 206 -16 252 -77 373 -77 152 -181 257 -334 334 -151 76 -170 78 -758 79 l-498 1 0 -182z M2417 964 c-4 -4 -7 -223 -7 -486 l0 -478 205 0 205 0 -2 482 -3 483 -196 3 c-107 1 -198 -1 -202 -4z M3200 485 l0 -485 183 0 c165 0 186 2 200 18 15 17 17 65 17 485 l0 467 -200 0 -200 0 0 -485z%22/%3E%3C/g%3E%3C/g%3E%3C/svg%3E" width="64" height="64" alt="" style="display:block;border-radius:14px"></div><h1>YCODE</h1><p>御码自研 · 纯 Zig 终端编码智能体。在下面输入，<kbd>@</kbd> 引用文件。</p>`;
  }
};

// Dismissible cleartext/remote banner: remembers the DISMISSED TEXT, so a
// different warning (bound host changed, actually went TLS) still shows.
document.getElementById('banner-close').addEventListener('click', () => {
  const el = document.getElementById('banner');
  const text = document.getElementById('banner-text')?.textContent || '';
  if (text) localStorage.setItem('ycode.bannerDismissed', text);
  el.hidden = true;
});

boot();

// Settings page (zcode-style): full-screen takeover. initSettings only wires
// the ⚙ button + hash deep-link + Esc; it fetches get_settings lazily on open.
initSettings({
  rpc,
  state,
  applyTheme: (t) => r.applyTheme(t),
});
// While the settings page is covering the workspace, a streamed get_state
// still re-paints underneath (harmless) and the settings page stays on top.
// No special-casing needed: the settings page is a sibling overlay.
