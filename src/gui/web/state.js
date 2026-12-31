// ycode GUI state — one reducer over the SSE event stream.
//
// The server sends the K1 event stream (agent_start / message_* / text /
// tool_execution_* / turn_end / agent_settled) interleaved with RPC
// responses. Everything the UI shows is derived from `state`; render.js
// applies the diff. Streaming text is appended token by token to the
// last assistant turn; markdown is rendered once when the message ends.

export const initialState = () => ({
  connected: false,
  health: null,            // {version, commit, remote, tls}
  model: '',
  thinking: 'off',
  approvalEnabled: false,
  streaming: false,
  pendingAssistant: null,  // slot opened by message_start, consumed at message_end
  flushedTextIds: new Set(), // assistant slots whose text was flushed before a tool call (message_end replays must not duplicate them)
  tabs: [{ tag: 0, name: '本页', sessionId: null }], // multi-session tabs; tag 0 = boot session
  activeTag: 0,            // which tab the composer/transcript shows
  tabBusy: {},             // tag -> bool (that tab's turn is running)
  // Per-tab busy state is the truth; `streaming` / `compacting` are the ACTIVE
  // tab's view of it. One global flag leaked session B's compaction into
  // session A's view (switching back to a WORKING session showed 压缩中).
  syncViewBusy() {
    const t = this.activeTag;
    this.streaming = !!this.tabBusy[t];
    this.compacting = !!this.tabCompacting[t];
  },
  tabStartedAt: {},        // tag -> server wall-clock ms the tab's turn began (0 = idle); keeps the 工作中 timer across switches/reloads
  usage: null,             // {input,output,cached,cost,contextTokens,contextWindow,autoCompaction}
  session: null,           // {id, path, name}
  sessions: [],            // [{id, path, timestamp, messageCount, name?, firstMessage?}]
  messages: [],            // rendered transcript: {kind:'user'|'assistant'|'tool'|'system'|'error'|'thinking', ...}
  queued: [],              // pending steering/follow-up rows [{mode,text}] (pi pendingMessage display)
  models: [],              // [{provider, id}]
  thinkingLevels: [],
  commands: [],            // [{name, desc}]
  planMode: false,         // native plan mode (get_state.planMode / prompt /plan)
  lock: null,              // {holder:{frontend,pid}} when read-only
  zeroModel: false,
  banner: null,            // cleartext / remote notice text
  pendingApprovals: {},    // callId -> {name, argsJson}
  changes: [],             // review pane: [{path,status,diff}] from get_changes
  changesGit: false,       // session cwd is a git working tree
  changesStale: false,     // a tool may have touched a file → re-fetch
  files: [],               // file panel: [{path,dir,size,mtime}] from list_files
  filesPath: "",           // the directory currently listed ("" = root)
  rightTab: "files",       // which right-pane tab is visible: files | changes
  attachments: [],         // pending image attachments: [{name, mime, dataUrl}]
  projects: [],            // [{cwd, name, sessions:[...]}] from list_projects
  openProjects: {},        // cwd -> true when expanded (sidebar tree)
  theme: null,             // {name, appearance, tokens:{...}} from get_state
  compacting: false,       // DERIVED: is the ACTIVE tab's session compacting (see syncViewBusy)
  tabCompacting: {},       // tag -> bool: that tab's session is compacting (server truth per engine)
  workStartedAt: null,     // Date.now() when the current agent turn began (for the "工作中 x s" indicator)
  pendingNotice: null,     // system line to append after the next resync
  jumpToLatest: false,     // one-shot: scroll to the bottom on the next paint
  // Transcript windowing (huge histories): state.messages holds ONLY the
  // rendered window. windowStart = index (in the full leaf transcript) of
  // messages[0]; totalCount = full length (null = unpaged/unknown);
  // prependedCount = one-shot: how many items an "older page" response
  // PREPENDED, so the renderer can anchor the viewport after the paint.
  windowStart: 0,
  totalCount: null,
  prependedCount: 0,
  loadingOlder: false,     // an "load older" RPC is in flight (guard re-entry)
  // _olderReq = snapshot of the window at the moment an "load older" request
  // was issued: {windowStart, totalCount}. The response's isOlderPage check
  // uses THIS snapshot, not the live state.windowStart — a resync() (or any
  // other REPLACE-path response) landing mid-flight rewrote windowStart,
  // and the prepend response then compared against the rewritten value and
  // took the REPLACE branch, wiping the first page. Snapshot pins the
  // comparison to the window the request was actually asked about.
  _olderReq: null,
});


// Transcript window reset (new/switch/tab change): the window state must
// match the empty messages array or "load older" guards mis-fire.
function resetTranscriptWindow(state) {
  state.messages = [];
  state.windowStart = 0;
  state.totalCount = null;
  state.prependedCount = 0;
  state.loadingOlder = false;
  state._olderReq = null;
}

// ---- transcript item constructors --------------------------------------

let seq = 0;
export const nid = () => `n${++seq}`;

export function appendUser(state, text, images = []) {
  // images: [{mime, dataUrl}] snapshots for the bubble's thumbnail strip
  // (the wire format keeps {mime, data}; the UI only needs the dataUrl).
  state.messages.push({ id: nid(), kind: 'user', text, images });
}
export function appendSystem(state, text) {
  state.messages.push({ id: nid(), kind: 'system', text });
}
export function appendError(state, text, retryOf) {
  state.messages.push({ id: nid(), kind: 'error', text, retryOf });
}

// The assistant turn being streamed. Created on message_start, text is
// appended on `text` events, finalized on message_end.
export function beginAssistant(state, quiet = false) {
  const m = { id: nid(), kind: 'assistant', text: '', open: true, aborted: false, quiet };
  state.messages.push(m);
  return m;
}
export function currentAssistant(state) {
  for (let i = state.messages.length - 1; i >= 0; i--) {
    const m = state.messages[i];
    if (m.kind === 'assistant' && m.open) return m;
  }
  return null;
}
export function appendText(state, delta) {
  const m = currentAssistant(state) || beginAssistant(state);
  m.quiet = false;
  m.text += delta;
  return m;
}
export function endAssistant(state) {
  const m = currentAssistant(state);
  if (m) {
    m.open = false;
    // An assistant slot that never received text (the model went straight
    // to a tool call) stays hidden.
    if (!m.text) m.quiet = true;
  }
  return m;
}

// Tool calls: one row per callId.
export function beginTool(state, id, name, argsJson) {
  let t = state.messages.find((x) => x.kind === 'tool' && x.callId === id);
  if (!t) {
    t = { id: nid(), kind: 'tool', callId: id, name, args: argsJson || '', output: '', status: 'running', dur: null, startedAt: Date.now() };
    state.messages.push(t);
  } else {
    t.status = 'running';
    if (!t.startedAt) t.startedAt = Date.now();
  }
  return t;
}
export function appendToolArgs(state, id, delta) {
  const t = state.messages.find((x) => x.kind === 'tool' && x.callId === id);
  if (t) t.args = (t.args || '') + delta;
  return t;
}
export function updateTool(state, id, partial) {
  const t = state.messages.find((x) => x.kind === 'tool' && x.callId === id);
  if (t) t.output = partial;
  return t;
}

export function endTool(state, id, result, isError, durMs, images) {
  const t = state.messages.find((x) => x.kind === 'tool' && x.callId === id);
  if (!t) return null;
  t.output = result || t.output;
  t.status = isError ? 'failed' : 'done';
  t.dur = durMs;
  // Images the read tool returned (TUI parity: rendered inline in the block).
  if (images && images.length) t.images = images;
  return t;
}
export function setToolPending(state, callId, name, argsJson) {
  state.pendingApprovals[callId] = { name, argsJson };
  const t = state.messages.find((x) => x.kind === 'tool' && x.callId === callId);
  if (t) t.status = 'pending';
}

// Thinking block: one collapsible per turn. A NEW thinking block is inserted
// BEFORE the current assistant slot when that slot has no text yet (the
// normal case: the model thinks, then answers — thinking must render above
// the reply). Interleaved thinking (text already streamed) appends after.
export function appendThinking(state, delta) {
  // Reuse the LAST thinking block while it is open. It may sit BEFORE the
  // current assistant slot (inserted above it), so scan the whole array —
  // breaking at the assistant slot would miss it and drop every delta after
  // the first.
  let found = null;
  for (let i = state.messages.length - 1; i >= 0; i--) {
    if (state.messages[i].kind === 'thinking') { found = state.messages[i]; break; }
  }
  if (found && found.open) {
    found.text += delta;
    return;
  }
  const block = { id: nid(), kind: 'thinking', text: '', open: true };
  const asst = currentAssistant(state);
  if (asst && !asst.text) {
    const i = state.messages.indexOf(asst);
    state.messages.splice(i, 0, block);
  } else {
    state.messages.push(block);
  }
  block.text += delta;
}
export function endThinking(state) {
  // The thinking block may sit BEFORE the assistant slot, so scan the whole
  // array for the most recent thinking item (a break at the assistant slot
  // would leave it open forever).
  for (let i = state.messages.length - 1; i >= 0; i--) {
    if (state.messages[i].kind === 'thinking') { state.messages[i].open = false; return; }
  }
}

// ---- the reducer --------------------------------------------------------

export function reduce(state, ev) {
  // Response dedup: every RPC response reaches the view TWICE — once via the
  // SSE stream (es.onmessage → reduce) and once via the rpc() Promise chain
  // (`rpc(...).then(r => reduce(state, r))`). Idempotent reducers hid this
  // for most commands, but get_messages is NOT idempotent: an "load older"
  // response PREPENDS on the first pass and — arriving again with the
  // snapshot already cleared and windowStart already advanced — took the
  // REPLACE branch, wiping both pages down to the single older page (the
  // user's report: the newest message vanished and the scrollbar sat at the
  // bottom after one "load older" click). RPC ids are globally unique
  // (c<seq>), so the first pass claims the id and the duplicate is dropped.
  // Synthetic failures (not connected / timeout / network) never carry a
  // server id overlap and still reduce normally.
  if (ev && ev.type === 'response' && ev.id) {
    if (!state._seenResp) state._seenResp = new Set();
    if (state._seenResp.has(ev.id)) return;
    state._seenResp.add(ev.id);
    // Bounded: ids grow with the session's lifetime; keep the tail only.
    if (state._seenResp.size > 2000) {
      let i = 0;
      for (const id of state._seenResp) {
        state._seenResp.delete(id);
        if (++i >= 1000) break;
      }
    }
  }
  // Tagged envelope (multi-session): {"tag":N,"event":{...}}. Events for
  // OTHER tabs only update that tab's busy dot; events for the ACTIVE tag
  // (or untagged legacy/server-level) flow through normally.
  // The boot engine's events are untagged — they belong to tag 0. Track its
  // busy flag the same way so the sidebar's running spinner covers it.
  const evTag = ev.tag != null ? ev.tag : (ev.event ? 0 : null);
  if (evTag != null && ev.event) {
    const inner = ev.event;
    if (inner.type === 'agent_settled') { state.tabBusy[evTag] = false; state.tabStartedAt[evTag] = 0; }
    if (inner.type === 'agent_start') { state.tabBusy[evTag] = true; state.tabStartedAt[evTag] = inner.startedAt || 0; }
    if (inner.type === 'compaction_start') state.tabCompacting[evTag] = true;
    if (inner.type === 'compaction_end') state.tabCompacting[evTag] = false;
    // A busy flag is only useful if the tab knows WHICH session is busy: the
    // sidebar keys its spinner by sessionId. switch_session returns (and the
    // view records state.session) before the first prompt's agent_start, so
    // when a turn starts on the ACTIVE tab make sure the tab's sessionId is
    // the session the user is looking at — otherwise the spinner landed on
    // the tab's previous session (or nowhere).
    if ((inner.type === 'agent_start' || inner.type === 'compaction_start') && evTag === state.activeTag && state.session?.id) {
      const tab = state.tabs.find((t) => t.tag === evTag);
      if (tab && tab.sessionId !== state.session.id) tab.sessionId = state.session.id;
    }
    // A session switch INSIDE a tab updates THAT tab's session id — the
    // event carries the source tag, and mapping it onto tab 0 unconditionally
    // cross-wired the spinner: clicking session B while A ran retargeted
    // tab 0's (A's, busy) sessionId to B, so B's idle row spun and A's
    // running row went dark.
    if (inner.type === 'session' && inner.id) {
      const tab = state.tabs.find((t) => t.tag === evTag);
      if (tab) tab.sessionId = inner.id;
      // Handle it here and STOP: recursing with the tag stripped would hit
      // case 'session' again, whose untagged path writes tab 0 — every
      // tagged session event double-processed and re-cross-wired the map.
      if (evTag === state.activeTag) state.session = { id: inner.id, path: null, name: null };
      return;
    }
    if (evTag !== state.activeTag) {
      // Other tab's events: only busy-dot bookkeeping (and nothing else —
      // its transcript state lives backend-side until the tab is shown).
      return;
    }
    // Recurse with the tag PRESERVED: handlers that map events onto a tab
    // (get_state writes the requesting tab's sessionId) used to see tag
    // undefined and fall back to tab 0 — a tagged get_state from tab N
    // cross-wired the boot engine's mapping (spinner jumped onto the
    // session just opened in tab N, the real running session went dark).
    return reduce(state, { ...inner, tag: evTag });
  }
  switch (ev.type) {

    case 'running_tabs': {
      // Server-side truth (get_running): every engine's {tag,sessionId,
      // streaming}. Called after boot/resync and on turn start/end so the
      // sidebar spinners survive a page reload (SSE agent_start events are
      // gone by then) and stay accurate across hidden tabs.
      const list = ev.tabs || [];
      for (const r of list) {
        let tab = state.tabs.find((t) => t.tag === r.tag);
        if (!tab) {
          if (!r.sessionId) continue; // idle anonymous engine: skip
          tab = { tag: r.tag, name: (r.sessionId || '').slice(0, 8), sessionId: r.sessionId };
          state.tabs.push(tab);
        }
        if (tab.sessionId !== r.sessionId) 
        tab.sessionId = r.sessionId || tab.sessionId;
        state.tabBusy[r.tag] = !!r.streaming;
        state.tabStartedAt[r.tag] = r.streaming ? (r.startedAt || 0) : 0;
        state.tabCompacting[r.tag] = !!r.compacting;
      }
      // Drop busy flags for tags the server no longer knows (closed tabs).
      for (const k of Object.keys(state.tabBusy)) {
        if (!list.some((r) => String(r.tag) === String(k))) { delete state.tabBusy[k]; delete state.tabStartedAt[k]; delete state.tabCompacting[k]; }
      }
      state.syncViewBusy();
      return;
    }

    case 'tab_opened': {
      // Server-confirmed new tab: {tag, name, session?}
      state.tabs.push({ tag: ev.tag, name: ev.name || ('会话 ' + ev.tag), sessionId: ev.session?.id || null });
      state.activeTag = ev.tag;
      resetTranscriptWindow(state);
      state.session = ev.session || null;
      return;
    }

    case 'tab_closed': {
      // Remove the tab; if it was active, fall back to the LAST remaining
      // tab (tag 0 usually) and force a transcript reload.
      state.tabs = state.tabs.filter((t) => t.tag !== ev.tag);
      delete state.tabBusy[ev.tag];
      delete state.tabStartedAt[ev.tag];
      delete state.tabCompacting[ev.tag];
      if (state.activeTag === ev.tag) {
        const last = state.tabs[state.tabs.length - 1];
        state.activeTag = last ? last.tag : 0;
        resetTranscriptWindow(state);
        state.syncViewBusy();
        state.needsResync = true; // reload the now-active tab's transcript
      }
      return;
    }

    case 'session':
      state.session = { id: ev.id, path: null, name: null };
      // Untagged = the boot engine (tag 0): it follows the switched session.
      // Tagged session events are mapped to their own tab above.
      if (state.tabs[0]) state.tabs[0].sessionId = ev.id;
      return;

    case 'system_note':
      // Backend status notes outside a turn (goal loop outcomes). Shown as
      // a system row; kind is future-tagging only.
      appendSystem(state, ev.text || '');
      return;

    case 'agent_start':
      // This case only runs for the ACTIVE tab's engine (wrapped events for
      // other tabs are routed at the top of reduce, and the tagged branch
      // there has already set tabBusy/tabStartedAt for it).
      // Derive from the per-tab truth (compaction may overlap a turn).
      state.syncViewBusy();
      // Server wall-clock of the turn start (turn_started_ms): the timer
      // survives a tab switch + come-back, instead of restarting at zero.
      {
        const t0 = Number.isFinite(ev.startedAt) && ev.startedAt > 0 ? ev.startedAt : Date.now();
        if (evTag != null) state.tabStartedAt[evTag] = t0;
        state.workStartedAt = state.tabStartedAt[state.activeTag] || t0;
      }
      state.pendingAssistant = null;
      state.flushedTextIds.clear();
      return;

    case 'turn_start':
      return;

    case 'message_start':
      if (ev.message?.role === 'assistant') {
        // A second message_start while a slot is still open means the previous
        // round died mid-stream and the agent is RETRYING it (a transport
        // retry re-emits message_start with no toolResult in between). The
        // retried round restreams EVERYTHING (thinking + text), so the stale
        // partial must go — keeping it showed the same sentence twice: the
        // fragment above 思考 and the full text below it.
        for (let i = state.messages.length - 1; i >= 0; i--) {
          const m = state.messages[i];
          if (m.kind === 'thinking' && m.open) state.messages.splice(i, 1);
          else if (m.kind === 'assistant' && m.open) {
            if (m.text) state.messages.splice(i, 1);
            else { m.open = false; m.quiet = true; }
          }
        }
        // A fresh open slot; any text it carries will arrive via deltas.
        // Reused at message_end: text emitted BEFORE a tool call was already
        // flushed by toolcall_start (endAssistant) — see flushedTextIds.
        state.pendingAssistant = beginAssistant(state);
      }
      return;

    // Provider-layer transport retry: the failed attempt's partial output
    // was discarded backend-side (resetStream) and the retry restreams the
    // whole round. Drop our stale partials, or the retry's deltas land in
    // the old slot: the same sentence showed twice (fragment above 思考,
    // full text below it).
    case 'stream_reset': {
      // Remove the failed attempt's partials (open thinking block, open
      // assistant slot) — the retry restreams everything from zero. The
      // transcript reducer drops nodes whose ids vanish, so plain removal
      // is enough.
      for (let i = state.messages.length - 1; i >= 0; i--) {
        const m = state.messages[i];
        if (m.kind === 'thinking' && m.open) state.messages.splice(i, 1);
        else if (m.kind === 'assistant' && m.open) state.messages.splice(i, 1);
        else break; // stop at the first finished item (older turns stay)
      }
      state.pendingAssistant = null;
      return;
    }

    case 'message_update': {
      const a = ev.assistantMessageEvent;
      if (!a) return;
      switch (a.type) {
        case 'text_delta':
          appendText(state, a.delta || '');
          return;
        case 'thinking_start':
          appendThinking(state, '');
          return;
        case 'thinking_delta':
          appendThinking(state, a.delta || '');
          return;
        case 'thinking_end':
          endThinking(state);
          return;
        case 'toolcall_start':
          endThinking(state);
          // Flush any text before the tool so the block order is text → tool.
          // Remember the closed slot: message_end replays the FULL content of
          // this assistant message (text included), and without this record
          // that replay built a second, identical text bubble (text was
          // duplicated on screen while tool rows — keyed by callId — were not).
          {
            const flushed = endAssistant(state);
            if (flushed && flushed.text) state.flushedTextIds.add(flushed.id);
          }
          beginTool(state, a.id, a.toolName || a.name || '', '');
          // beginTool stamps t.startedAt = Date.now() — the live Elapsed
          // timer in render.js computes from it (TUI parity: tool_block's
          // now_ms - started_ms).
          return;
        case 'toolcall_delta':
          appendToolArgs(state, a.id, a.delta || '');
          return;
        case 'toolcall_end':
          // Arguments complete; the tool is about to run. Keep it "running".
          return;
        default:
          return;
      }
    }

    case 'message_end': {
      const m = ev.message || {};
      // Final usage from the assistant message: live-update the footer
      // without waiting for the next get_state.
      if (m.role === 'assistant' && m.usage) {
        // A brand-new session has state.usage === null (boot get_state ran
        // before any turn): seed it here so the usage bar appears after the
        // first turn instead of staying hidden until a manual get_state.
        if (!state.usage) {
          state.usage = { input: 0, output: 0, cached: 0, cost: 0, contextTokens: null, contextWindow: null, autoCompaction: false };
        }
        const u = m.usage;
        const u0 = state.usage;
        u0.output = u.output ?? u0.output;
        u0.input = u.input ?? u0.input;
        u0.cached = u.cacheRead ?? u0.cached;
        if (u.cost?.total != null) u0.cost = u.cost.total;
        // Context size = THIS request's real token count, in the provider's
        // own accounting (the wire `context` field): OpenAI prompt_tokens
        // ALREADY include cached tokens, Anthropic input_tokens exclude
        // them. The old input+cacheRead+output sum double-counted the
        // cached prefix on OpenAI-compatible APIs (90% shown for a 46%-
        // full context; a refresh "fixed" it because get_state uses the
        // char-based estimate). Fall back to total/input for old servers.
        if (u.context != null) {
          u0.contextTokens = u.context;
        } else if (u.total != null) {
          u0.contextTokens = u.total;
        } else if (u.input != null) {
          u0.contextTokens = u.input;
        }
      }
      if (m.role === 'toolResult') {
        endTool(state, m.toolCallId, m.content || '', !!m.isError, m.durationMs ?? null, m.images || null);
        // A tool (write/edit) may have touched a file → the review pane is
        // stale; app.js re-fetches get_changes if the pane is open.
        state.changesStale = true;
        // Reopen an assistant slot: the model continues after the result.
        beginAssistant(state, true);
        return;
      }
      if (m.role === 'assistant') {
        endThinking(state);
        // The final message is authoritative: text (if any) and the complete
        // tool-call arguments (the model may not stream toolcall_delta at all).
        for (const c of m.content || []) {
          if (c.type === 'text' && c.text) {
            const cur = currentAssistant(state);
            if (!cur) {
              // No open slot: either the stream ended without deltas, or this
              // text was already flushed before a tool call. Only rebuild the
              // bubble in the first case — replaying flushed text would show
              // it twice.
              const pid = state.pendingAssistant?.id;
              if (pid && state.flushedTextIds.has(pid)) {
                state.flushedTextIds.delete(pid);
                continue;
              }
              beginAssistant(state);
            }
            const m2 = currentAssistant(state) || beginAssistant(state);
            m2.quiet = false;
            m2.text = c.text;
          } else if (c.type === 'toolCall') {
            const t = state.messages.find((x) => x.kind === 'tool' && x.callId === c.id);
            if (t) t.args = typeof c.arguments === 'string' ? c.arguments : JSON.stringify(c.arguments || {});
          }
        }
        endAssistant(state);
        return;
      }
      return;
    }

    case 'tool_execution_update':
      updateTool(state, ev.toolCallId, ev.partialResult || '');
      return;

    case 'turn_end':
      endAssistant(state);
      return;

    case 'agent_end':
      state.syncViewBusy();
      endAssistant(state);
      return;

    case 'agent_settled': {
      state.syncViewBusy();
      // The turn's wall-clock start is now garbage: a NEXT agent_start must
      // not inherit it (the 工作中 timer would show "since the previous
      // turn" ≈ 0s, and a settled-but-stale tabStartedAt is what made the
      // timer read 0s on a freshly started follow-up turn).
      if (evTag != null) state.tabStartedAt[evTag] = 0;
      if (!state.streaming) state.workStartedAt = null;
      // Mark the CURRENT assistant slot as aborted before endAssistant
      // finalizes (and the trailing-empty drop below may remove it).
      if (ev.aborted) {
        const cur = currentAssistant(state);
        if (cur && cur.text) cur.aborted = true;
      }
      endAssistant(state);
      // Drop a trailing empty assistant slot (toolResult reopens one).
      const last = state.messages[state.messages.length - 1];
      if (last && last.kind === 'assistant' && !last.text && !last.aborted) state.messages.pop();
      if (ev.aborted && !state.messages.some((x) => x.kind === 'assistant' && x.aborted)) {
        appendSystem(state, '已中断');
      }
      return;
    }

    case 'turn_error':
    case 'changes_reverted':
      // A file was reverted; the pane re-fetches (app.js watches changesStale).
      state.changesStale = true;
      return;

    case 'error':
      state.syncViewBusy();
      if (!state.streaming) state.workStartedAt = null;
      appendError(state, ev.error?.message || ev.message || JSON.stringify(ev), null);
      return;

    case 'steering_injected': {
      // The injected message just became a real user block in the live
      // context. Append it now (resync would also find it, but this paints
      // instantly) and drop our local pending row.
      const txt = ev.text || '';
      state.queued = state.queued.filter((q) => q.text !== txt);
      appendUser(state, txt, []);
      return;
    }

    case 'follow_up_started': {
      // A queued follow-up just started as a NEW turn. The pending rows
      // for follow-ups are consumed by the backend (all mode joins them
      // into one prompt), so drop every follow-up row whose text is part of
      // the started prompt, then show the user block. Without this the row
      // vanished (get_state.queued emptied) but the transcript never showed
      // the message.
      const txt = ev.text || '';
      state.queued = state.queued.filter((q) => q.mode !== 'follow_up' || !txt.includes(q.text));
      appendUser(state, txt, []);
      return;
    }

    case 'compaction_start':
      // Manual or automatic compaction is summarizing (an LLM round-trip,
      // seconds to tens of seconds). Recorded per tab (the tagged branch
      // above already did it for wrapped events; this covers the untagged
      // boot-engine form).
      state.tabCompacting[state.activeTag] = true;
      state.syncViewBusy();
      return;

    case 'compaction_error':
      // The summarization round failed (HTTP 429 quota, transport, ...).
      // The backend emits this BEFORE compaction_end and carries the
      // provider's concrete error (pi formatProviderError shape, e.g.
      // "429: {\"error\":{...限额将在…重置…}}") — shown as a red error block
      // like a failed turn, not a quiet system line.
      appendError(state, ev.message || '压缩失败', null);
      return;

    case 'compaction_end':
      // Also the failure path: the backend always emits compaction_end
      // (defer), so the spinner stops whether the summary succeeded or
      // failed. Guarded write: a 429 could arrive before any compaction_start
      // was observed (SSE drop), and assigning false unconditionally is
      // harmless — the flag is only read via syncViewBusy.
      state.tabCompacting[state.activeTag] = false;
      state.syncViewBusy();
      return;

    case 'approval_required':
      setToolPending(state, ev.callId, ev.name, ev.argsJson);
      return;

    case 'lock_state':
      // acquired clears the banner; locked/lost go read-only (spec §5.3).
      state.lock = ev.state === 'acquired' ? null : { holder: ev.holder || null, state: ev.state };
      return;

    case 'response':
      return applyResponse(state, ev);

    case 'gap':
      state.needsResync = true;
      return;

    default:
      return;
  }
}

function applyResponse(state, ev) {
  const { command, success, data } = ev;
  // Tagged responses: the tag is the tab that ISSUED the request (rpc()
  // stamps activeTag; the SSE wrapper carries it through). Untagged = the
  // boot engine (tag 0). Only the ACTIVE tab's responses may rewrite the
  // view-wide fields (model/theme/usage/session/streaming): a late
  // response from a hidden tab used to clobber the current view.
  const rtag = ev.tag != null ? ev.tag : 0;
  const isView = rtag === state.activeTag;
  if (!success) {
    if (ev.error === 'locked' || /locked/.test(ev.error || '')) {
      // The holder JSON is `data` itself ({frontend,pid}); accept a nested
      // {holder} too for forward compatibility.
      state.lock = { holder: ev.data?.holder || (ev.data && ev.data.pid != null ? ev.data : null), state: 'locked' };
      return;
    }
    // A failed prompt STILL carries the turn's terminal state (the server
    // attaches it to the failure too): reconcile busy from it. This is the
    // exact case the view stuck on — the turn died with a provider error
    // and agent_settled was lost, leaving 工作中 forever and every later
    // send re-routed to steer.
    if (command === 'prompt' && isView && data && typeof data.isStreaming === 'boolean') {
      if (!data.isStreaming) {
        state.tabBusy[rtag] = false;
        state.tabStartedAt[rtag] = 0;
      }
      state.syncViewBusy();
      if (!state.streaming) state.workStartedAt = null;
      if (Array.isArray(data.queued)) state.queued = data.queued;
    }
    // prompt failures are handled by send() (red error block + 重试);
    // other failures become a quiet system line. A failed compact is NOT
    // quiet: the compaction_error event already painted the concrete
    // failure (HTTP status + server body) as a red block; only failures
    // WITHOUT that event (OOM inside the compaction bookkeeping, ...) fall
    // through here — the backend prefixes provider failures with
    // "压缩失败：", so show the bare-fallback ones.
    if (command !== 'prompt') {
      if (command === 'compact') {
        if (!/压缩失败：/.test(ev.error || '')) appendError(state, ev.error || '压缩失败', null);
      } else {
        appendSystem(state, `${command}: ${ev.error || 'failed'}`);
      }
    }
    return;
  }
function applyCompactData(state, rtag, isView, data) {
      // data = {tokensBefore, input, output, cached, cost, contextTokens,
      // contextWindow, autoCompaction} when something was compacted (the
      // same usage block get_state carries). Apply it NOW: the context just
      // shrank and the footer would otherwise show the pre-compaction
      // estimate until the next turn.
      if (data && data.tokensBefore != null) {
        // contextTokens is ABSENT right after compaction (unknown until the
        // next round): null it explicitly so the footer shows ?/window —
        // keeping the stale pre-compaction number showed a wrong percentage
        // until the next get_state replaced the whole usage object.
        if (state.usage) {
          state.usage.input = data.input ?? state.usage.input;
          state.usage.output = data.output ?? state.usage.output;
          state.usage.cached = data.cached ?? state.usage.cached;
          if (data.cost != null) state.usage.cost = data.cost;
          state.usage.contextTokens = data.contextTokens != null ? data.contextTokens : null;
          if (data.contextWindow != null) state.usage.contextWindow = data.contextWindow;
          if (data.autoCompaction != null) state.usage.autoCompaction = !!data.autoCompaction;
        } else {
          state.usage = { input: data.input || 0, output: data.output || 0, cached: data.cached || 0, cost: data.cost || 0, contextTokens: data.contextTokens ?? null, contextWindow: data.contextWindow || 0, autoCompaction: !!data.autoCompaction };
        }
        // The active branch now starts with the summary: reload the transcript
        // so the view matches what the model will see, THEN show the outcome
        // (a resync replaces state.messages, so the line is deferred — see
        // app.js resync()).
        state.pendingNotice = `已压缩上下文（压缩前约 ${data.tokensBefore} tokens）`;
        state.needsResync = true;
      } else {
        appendSystem(state, '上下文较少，无需压缩');
      }
}

  switch (command) {
    case 'get_state':
      if (isView) {
        // Prefer the full "provider/id" ref (modelRef): several providers
        // may expose the same id, and a bare id matched the FIRST option
        // with that suffix — the <select> then highlighted the wrong
        // optgroup (zai-coding-cn/glm-5.4 selected, GLM/glm-5.4 shown).
        state.model = data.modelRef || data.model || '';
        state.thinking = data.thinkingLevel || 'off';
        state.approvalEnabled = !!data.approvalEnabled;
        state.planMode = !!data.planMode;
        state.zeroModel = !data.model;
        state.theme = data.theme || null; // null → keep built-in CSS defaults
        // get_state describes the tab that ISSUED it (rtag). Record THAT
        // tab's busy state, then refresh the ACTIVE view's derived flags —
        // a response for a hidden tab must not touch what the user sees.
        // Page (re)loaded mid-turn, or the tab was switched away and back:
        // take the SERVER's turn-start wall clock so the 工作中 timer
        // continues from the real start instead of restarting at zero.
        // tabBusy is only ever SET here (cleared by agent_settled and by the
        // authoritative get_running table): a get_state that was answered
        // just before an agent_start must not wipe the fresh busy flag.
        if (data.isStreaming) {
          state.tabBusy[rtag] = true;
          if (data.turnStartedAt > 0) state.tabStartedAt[rtag] = data.turnStartedAt;
          else if (!state.tabStartedAt[rtag]) state.tabStartedAt[rtag] = Date.now();
        }
        if (data.isCompacting !== undefined) state.tabCompacting[rtag] = !!data.isCompacting;
        state.syncViewBusy();
        state.workStartedAt = state.streaming ? (state.tabStartedAt[state.activeTag] || Date.now()) : null;
        // Usage stats for the footer (pi footer statsLine).
        if (data.usage) state.usage = data.usage;
      }
      if (isView) {
        if (data.queued) state.queued = data.queued;
        else if (data.pendingMessageCount === 0) state.queued = [];
      }
      if (data.sessionId) {
        if (isView) state.session = { id: data.sessionId, path: data.sessionFile || null, name: data.sessionName || null, cwd: data.cwd || null };
        // The tab that asked keeps ITS sessionId — never tab 0's: a
        // get_state from tab N used to cross-wire the boot engine's mapping
        // (spinner jumped onto the session just opened in tab N, the real
        // running session went dark, and clicking back opened a FRESH idle
        // engine instead of switching to the live one).
        const t = state.tabs.find((x) => x.tag === rtag);
        if (t) { if (t.sessionId !== data.sessionId) t.sessionId = data.sessionId; }
        else if (rtag === 0 && state.tabs[0]) state.tabs[0].sessionId = data.sessionId;
      }
      // Lock state (spec §5.3): the server is authoritative on who writes.
      if (data.lock === 'locked') state.lock = { holder: data.lockHolder || null, state: 'locked' };
      else if (data.lock === 'acquired') state.lock = null;
      return;
    case 'set_approval':
      state.approvalEnabled = !!data?.approvalEnabled;
      return;
    case 'prompt':
      // /plan toggle answered inline by the backend (never reaches the
      // model): apply the returned state immediately and echo a system row.
      if (data && typeof data.planMode === 'boolean') {
        state.planMode = data.planMode;
        if (data.note) appendSystem(state, data.note);
        state.syncViewBusy();
      }
      // /rewind answered inline (cmdPrompt intercept): {note} only — list
      // or restore result. No other field, so it must not fall into the
      // empty-object /compact no-op branch below; echo the note as a system
      // row (the TUI does the same via self.note).
      if (data && typeof data.note === 'string' && data.planMode == null && data.tokensBefore == null) {
        appendSystem(state, data.note);
      }
      // /compact answered inline too (cmdPrompt intercept, same impl and
      // response shape as the `compact` RPC): apply the post-compaction
      // usage block exactly like case 'compact' below.
      if (data && data.tokensBefore != null) applyCompactData(state, rtag, isView, data);
      else if (data && Object.keys(data).length === 0 && !('isStreaming' in data)) {
        // /compact on a tiny context: compactImpl answers `{}` (nothing to
        // summarize) — same "no-op" notice as the compact RPC path. A real
        // prompt answer always carries isStreaming, so this can't misfire.
        appendSystem(state, '上下文较少，无需压缩');
      }
      // The prompt RPC response is the GUARANTEED completion signal (it
      // resolves on the same connection that posted it); agent_settled is
      // a fire-and-forget SSE event that a dropped/reconnecting EventSource
      // can lose. If it was lost, tabBusy stayed true forever: the view
      // showed 工作中 with a frozen timer, and every later send took the
      // streaming→steer branch ("steering that never goes out"). Reconcile
      // with the server's own turn state on every prompt answer.
      if (isView && data && typeof data.isStreaming === 'boolean') {
        if (!data.isStreaming) {
          state.tabBusy[rtag] = false;
          state.tabStartedAt[rtag] = 0;
        }
        state.syncViewBusy();
        if (!state.streaming) state.workStartedAt = null;
        if (Array.isArray(data.queued)) state.queued = data.queued;
      }
      return;
    case 'compact':
      state.tabCompacting[rtag] = false;
      if (isView) state.syncViewBusy();
      applyCompactData(state, rtag, isView, data);
      return;

      return;
    case 'set_model':
    case 'set_theme':
      // The backend already persisted the choice; the response carries the
      // resolved colour JSON — apply it immediately (no get_state round-trip).
      // state.theme is set too so the paint()-level applyTheme (keyed by
      // theme.name) does not revert us on the next get_state.
      if (data?.theme) {
        state.theme = data.theme;
        if (typeof window !== 'undefined' && window.__r) window.__r.applyTheme(data.theme);
      }
      return;
    case 'cycle_model':
      // The response carries the FULL ref now (provider + modelId).
      state.model = data?.provider ? `${data.provider}/${data.modelId}` : (ev.modelId || state.model);
      return;
    case 'get_changes':
      // Per-view data: a background tab's response must not rewrite the
      // ACTIVE view's pane (cross-session clobber — switching tabs never
      // re-fetches the hidden tab's change set).
      if (isView) {
        state.changes = data?.changes || [];
        state.changesGit = !!data?.git;
        state.changesStale = false;
      }
      return;
    case 'list_files':
      if (isView) state.files = data?.entries || [];
      return;
    case 'file_uploaded':
      // SSE event (not a response): the server announces a finished upload.
      // The panel refresh + transcript note live in app.js (needs DOM + rpc).
    case 'set_thinking_level':
      state.thinking = data?.level || ev.level || state.thinking;
      return;
    case 'list_sessions':
      state.sessions = data?.sessions || [];
      return;
    case 'list_projects':
      state.projects = data?.projects || [];
      // Auto-expand the project that owns the current session so the active
      // session is visible without an extra click.
      if (state.session?.id) {
        for (const p of state.projects) {
          if (p.sessions.some((s) => s.id === state.session.id)) {
            state.openProjects[p.cwd] = true;
          }
        }
      }
      return;
    case 'get_available_models':
      state.models = data?.models || data?.parsed || [];
      return;
    case 'get_available_thinking_levels':
      state.thinkingLevels = data?.levels || [];
      return;
    case 'get_commands':
      state.commands = data?.commands || [];
      return;
    case 'new_session':
      resetTranscriptWindow(state);
      state.session = { id: data?.sessionId, path: data?.sessionFile || null, name: null };
      return;
    case 'switch_session':
      resetTranscriptWindow(state);
      state.session = { id: data?.sessionId, path: data?.sessionFile || null, name: data?.sessionName || null };
      return;
    case 'get_messages': {
      // Pagination: a paged response REPLACES the transcript window (boot
      // history = latest page; an "load older" response = PREPEND into the
      // existing window, signaled by window_start < state.windowStart).
      // `total_count` drives the end-of-history check (no more pages).
      const total = data?.total_count ?? null;
      const winStart = data?.window_start ?? 0;
      const msgs = fromHistory(data?.messages || []);
      // PREPEND only when the response is STRICTLY older than the window the
      // request was asked about. For an "load older" response that window is
      // the SNAPSHOT taken at request time (_olderReq), NOT the live
      // state.windowStart: a resync() landing mid-flight rewrote windowStart
      // (and messages), and comparing the prepend response against the
      // rewritten value made winStart >= windowStart → REPLACE → the first
      // page vanished. A newest-page response (no _olderReq, or winStart >=
      // the snapshot) always REPLACES.
      const reqWin = state._olderReq ? state._olderReq.windowStart : state.windowStart;
      const isOlderPage = state.messages.length > 0 && winStart < reqWin;
      state.totalCount = total;
      if (isOlderPage) {
        // Prepend: ids must not collide with anything already in view.
        state.messages = msgs.concat(state.messages);
        state.windowStart = winStart;
        // The request is satisfied; drop the snapshot so a later newest-page
        // response (resync, switch) compares against the live window again.
        state._olderReq = null;
        // After the prepend paints, keep the viewport anchored on the SAME
        // content the user was looking at (render.js handles the math via
        // prependedCount).
        state.prependedCount = msgs.length;
        state.jumpToLatest = false;
      } else {
        state.messages = msgs;
        state.windowStart = winStart;
        state.prependedCount = 0;
        // TUI parity: dim "Session compacted N times" note at the top.
        if (data?.compactions > 0) {
          state.messages.unshift({ id: nid(), kind: 'system', text: `会话已压缩 ${data.compactions} 次` });
        }
        // A history load replaces the transcript: the view must land on the
        // NEWEST message, not the top (the stream-follow rule only applies
        // when already near the bottom, which a fresh scrollTop=0 is not).
        state.jumpToLatest = true;
      }
      return;
    }

    default:
      return;
  }
}

// History (from get_messages) → transcript items.
function fromHistory(messages) {
  const out = [];
  for (const m of messages) {
    if (m.role === 'user') {
      const text = (m.blocks || []).filter((b) => b.type === 'text').map((b) => b.text).join('\n');
      const images = (m.blocks || []).filter((b) => b.type === 'image')
        .map((b) => ({ mime: b.mime || 'image/png', dataUrl: `data:${b.mime || 'image/png'};base64,${b.data || ''}` }))
        .filter((b) => b.dataUrl.length > 30); // skip mime-only placeholders
      out.push({ id: nid(), kind: 'user', text, images });
    } else if (m.role === 'assistant') {
      const thinking = (m.blocks || []).find((b) => b.type === 'thinking');
      // get_messages serializes the thinking block as {type,text}; the live
      // stream path uses {thinking}. Accept both — one of them was always
      // empty, so historical thinking blocks opened to nothing.
      if (thinking) out.push({ id: nid(), kind: 'thinking', text: thinking.text || thinking.thinking || '', open: false });
      const text = (m.blocks || []).filter((b) => b.type === 'text').map((b) => b.text).join('\n');
      if (text) out.push({ id: nid(), kind: 'assistant', text, open: false });
      for (const b of m.blocks || []) {
        if (b.type === 'toolCall') {
          const args = typeof b.arguments === 'string' ? b.arguments : JSON.stringify(b.arguments || {});
          out.push({ id: nid(), kind: 'tool', callId: b.id, name: b.name, args, output: '', status: 'running', dur: null });
        }
      }
    } else if (m.role === 'tool' || m.role === 'toolResult') {
      // History shape: {role:"tool", blocks:[{type:"toolResult", toolCallId, content, isError},
      //                                    {type:"image", mime, data}]} — an image read by the
      // read tool is a SIBLING block of the toolResult (pi message shape).
      const imgs = (m.blocks || []).filter((b) => b.type === 'image' && b.data)
        .map((b) => ({ mime: b.mime || 'image/png', data: b.data }));
      for (const b of m.blocks || []) {
        if (b.type !== 'toolResult') continue;
        const t = [...out].reverse().find((x) => x.kind === 'tool' && x.callId === b.toolCallId);
        if (t) {
          t.output = b.content || '';
          t.status = b.isError ? 'failed' : 'done';
          if (b.durationMs != null) t.dur = b.durationMs;
          if (imgs.length) t.images = imgs;
        }
      }
    }
  }
  return out;
}
