// ycode GUI render — block-granular DOM updates over `state`.
//
// Each transcript item owns one element (keyed by item.id). Streaming
// only touches the last element's text; everything else is appended or
// patched in place, so a 1000-message transcript never relayouts as a
// whole. Items are rendered as plain text while streaming and markdown
// once final.

import { renderMarkdown } from './markdown.js';

export class Renderer {
  constructor(state, doc) {
    this.state = state;
    this.doc = doc;
    this.nodes = new Map();      // item.id -> element
    this.renderedText = new Map(); // item.id -> last text rendered
    this.expanded = new Set();   // tool callIds the user opened (stable across reloads)
    this.thinkUser = new Map();  // thinking item.id -> user-toggled open state (wins over model-driven close)
    // Per-item child-element references, captured ONCE at build() time.
    // patch() used to querySelector 2-5 of these per item per paint — with a
    // 24k-message transcript that was ~100k selector scans per frame and
    // made typing visibly lag while streaming. Rebuilt when the node is.
    this.parts = new Map();      // item.id -> {body|imgs|flag|lbl|t|box|peek|head|thead|nm|pv|mark|st|dur|tbody|...}
    // Stream-follow state: true while the user is effectively at the bottom.
    // Decided BEFORE content mutates each paint (the old <160px check ran
    // AFTER insertion, so one tall block — a code fence, a table — pushed
    // the viewport off the bottom and the follow silently stopped).
    this.pinned = true;
    this.el = {
      transcript: doc.getElementById('transcript'),
      welcome: doc.getElementById('welcome'),
      sessions: doc.getElementById('sessions'),
      sessionsEmpty: doc.getElementById('sessions-empty'),
      sessionTitle: doc.getElementById('session-title'),
      cwd: doc.getElementById('cwd'),
      conn: doc.getElementById('conn'),
      model: doc.getElementById('model'),
      thinking: doc.getElementById('thinking'),
      approval: doc.getElementById('approval'),
      queuedBanner: doc.getElementById('queued-banner'),
      input: doc.getElementById('input'),
      send: doc.getElementById('send'),
      composer: doc.getElementById('composer'),
      compact: doc.getElementById('compact'),
      banner: doc.getElementById('banner'),
      lockBanner: doc.getElementById('lock-banner'),
      lockText: doc.getElementById('lock-text'),
      lockTakeover: doc.getElementById('lock-takeover'),
      usageBar: doc.getElementById('usage-bar'),
      sideLeft: doc.getElementById('side-left'),
      sideRight: doc.getElementById('side-right'),
      changes: doc.getElementById('changes'),
      files: doc.getElementById('files'),
      attachments: doc.getElementById('attachments'),
    };
    this.onRemoveAttachment = null; // (index) => void
    this.onApprove = null;       // (callId, allow) => void
    this.onRetry = null;         // (text) => void
    this.onTakeover = null;      // () => void — session-lock takeover
    this.onLoadOlder = null;     // () => void — scrolled near the top: fetch an older history page
    this.onRevert = null;        // (path) => void — review-pane revert
    this.onRevertAll = null;     // () => void — review-pane revert-all (confirm)
    this.onOpenDir = null;       // (path) => void — file panel: enter a directory
    this.onDownload = null;      // (path) => void — file panel: download a file
    this.onRename = null;        // (path) => void — file panel: rename a file
    this.onUpload = null;        // (FileList) => void — file panel: upload
    this.onToggleRight = null;   // () => void — open/close the review pane
    this.onDeleteSession = null; // (session) => void — sidebar "删除"
    // User upward-scroll intent unpins the stream follow IMMEDIATELY (the
    // wheel/touch handler sets pinned=false itself) — trackPin()'s
    // distance<160 re-pin must never override an in-progress gesture, or
    // the follow fights the user for the scrollbar during long tool runs
    // ("write 在写的时候往上滚，一直在和我抢"). Return-to-bottom is the
    // ONLY way back: scroll events within 40px of the bottom clear the
    // flag. Our OWN scrollTop writes also fire scroll events — ignored via
    // that same near-bottom branch (scroll() only writes when pinned).
    this._userScrolling = false;
    const t0 = doc.getElementById('transcript');
    if (t0) {
      // Any gesture start on the transcript means the user wants it.
      // touchstart fires for a downward flick too, but that only re-pins
      // via the scroll handler's near-bottom branch — harmless.
      const markUser = () => { this._userScrolling = true; this.pinned = false; };
      const decay = () => { this._userScrolling = false; };
      t0.addEventListener('wheel', (e) => { if (e.deltaY < 0) markUser(); else decay(); }, { passive: true });
      t0.addEventListener('touchstart', markUser, { passive: true });
      let prevTop = t0.scrollTop;
      t0.addEventListener('scroll', () => {
        const up = t0.scrollTop < prevTop - 2;
        prevTop = t0.scrollTop;
        if (up) markUser();
        else if (t0.scrollHeight - t0.scrollTop - t0.clientHeight < 40) decay();
        // Near the TOP of the window: fetch the next older page (once —
        // onLoadOlder guards re-entry while its RPC is in flight).
        if (t0.scrollTop < 120) this.onLoadOlder && this.onLoadOlder();
      }, { passive: true });
      // Tool-result thumbnails (collapsed previews are innerHTML): open the
      // lightbox on click, and never let it bubble to the tool header.
      t0.addEventListener('click', (ev) => {
        const btn = ev.target.closest && ev.target.closest('.tool-img');
        if (!btn) return;
        ev.stopPropagation();
        const img = btn.querySelector('img');
        if (img) openLightbox(this.doc, img.src);
      });
    }
  }

  // US-003: apply the pi theme from get_state.theme. The backend serializes
  // the active theme's 10 tokens to CSS #hex (omitting any it couldn't map,
  // so we only set what's present and clear the rest to fall back to the
  // built-in CSS defaults in app.css). `null`/missing theme → clear all.
  applyTheme(theme) {
    const root = this.doc.documentElement;
    const tokens = (theme && theme.tokens) || {};
    // Always reset to defaults first so a theme that drops a token we set
    // earlier reverts cleanly (e.g. dark→light, or a sparse custom theme).
    for (const k of ['accent','text','userMessageBg','border','success','error','warning','muted','dim','bg']) {
      root.style.removeProperty('--' + k);
    }
    for (const [k, v] of Object.entries(tokens)) {
      if (typeof v === 'string' && v) root.style.setProperty('--' + k, v);
    }
    // data-theme drives anything that needs a coarse dark/light switch.
    if (theme && theme.appearance) root.setAttribute('data-theme', theme.appearance);
    else root.removeAttribute('data-theme');
  }

  // ---- full pass (cheap: diff by id) ----------------------------------

  transcript() {
    const { transcript, welcome } = this.el;
    const items = this.state.messages;
    welcome.hidden = items.length > 0 && !this.state.zeroModel;
    // Capture the viewport state from BEFORE this paint so a history
    // prepend can restore it even when the scroll anchor misses: an image
    // that loads late, a lazy-loaded block, or a mid-gesture scroll can all
    // make the recorded anchor height a lie (the user's report: after
    // loading older pages the newest message slid out of view below).
    const prevScrollTop = transcript.scrollTop;
    const prevScrollHeight = transcript.scrollHeight;
    const prevClientHeight = transcript.clientHeight;
    // (History pagination has NO visible indicator by design: the
    // scroll-near-top gesture loads the older page silently. The old
    // #load-older element/button/spinner is gone — it stuck on screen
    // whenever the loading flag leaked (REPLACE-path responses never
    // cleared it), and the user asked for it to be removed.)

    // Remove nodes for items that vanished (new session / switch).
    const live = new Set(items.map((i) => i.id));
    for (const [id, node] of this.nodes) {
      if (!live.has(id)) {
        node.remove();
        this.nodes.delete(id);
        this.renderedText.delete(id);
        this.thinkUser.delete(id);
        this.parts.delete(id);
      }
    }

    this.trackPin();
    // "Load older" viewport anchor: BEFORE appending/prepending nodes,
    // record what the viewport was looking at; after the paint, scroll so
    // the same item sits at the same viewport offset. (The alternative —
    // scrollHeight delta — breaks when images/fonts finish loading late.)
    const prepended = this.state.prependedCount || 0;
    let anchorNode = null;
    let anchorTop = 0;
    if (prepended > 0) {
      const t = transcript;
      // First visible node at the OLD top of the window.
      anchorNode = t.querySelector(':scope > .msg, :scope > .tool, :scope > .thinking, :scope > details');
      if (anchorNode) anchorTop = anchorNode.getBoundingClientRect().top;
    }
    this.state.prependedCount = 0;
    // Append / patch in order.
    let prev = null;
    let appended = false;
    for (const item of items) {
      let node = this.nodes.get(item.id);
      if (!node) {
        node = this.build(item);
        this.nodes.set(item.id, node);
        this.parts.set(item.id, this.captureParts(item, node));
        appended = true;
      }
      // Keep DOM order in sync (history load may insert before existing).
      const expected = prev ? prev.nextSibling : transcript.firstElementChild === welcome ? welcome.nextSibling : transcript.firstElementChild;
      if (node !== expected) transcript.insertBefore(node, expected);
      this.patch(item, node);
      prev = node;
    }
    if (prepended > 0) {
      // Keep the anchor at the same viewport position: new content grows
      // ABOVE it, so scroll down by the growth. Instant (no smooth) — the
      // user is mid-gesture on the scrollbar.
      if (anchorNode && anchorNode.isConnected) {
        const delta = anchorNode.getBoundingClientRect().top - anchorTop;
        if (delta !== 0) {
          const prevB = transcript.style.scrollBehavior;
          transcript.style.scrollBehavior = 'auto';
          transcript.scrollTop += delta;
          transcript.style.scrollBehavior = prevB;
        }
      }
      // Bottom-of-window guard: the user scrolled UP to read history, so
      // they were NEVER pinned to the bottom. After the prepend the newest
      // message is still the last node; if the anchor correction left the
      // viewport showing LESS bottom margin than before (content slid out),
      // restore the absolute bottom-relative position so the newest message
      // stays exactly as visible as it was. Only fires when the anchor
      // math fell short — a correct anchor already passes this check.
      const prevBottomGap = prevScrollHeight - prevScrollTop - prevClientHeight;
      const nowBottomGap = transcript.scrollHeight - transcript.scrollTop - transcript.clientHeight;
      if (prevBottomGap < nowBottomGap) {
        const prevB = transcript.style.scrollBehavior;
        transcript.style.scrollBehavior = 'auto';
        transcript.scrollTop = transcript.scrollHeight - prevClientHeight - prevBottomGap;
        transcript.style.scrollBehavior = prevB;
      }
      this.state.loadingOlder = false;
      // The prepend owns the scroll position for this paint: a stream
      // chunk arriving in the same frame must not pull the viewport to the
      // bottom (that's exactly the "newest page gone after loading older"
      // report).
      this._skipNextScroll = true;
    }
    if (this.state.jumpToLatest) {
      // History load (switch/resync): land on the newest message. Setting
      // scrollTop right away is not enough — markdown, code blocks and
      // images finish laying out a few frames later and the scrollHeight
      // grows after we scrolled (observed: 28px short). Re-pin for a short
      // window: the next frames plus a ResizeObserver on the content.
      this.state.jumpToLatest = false;
      this.pinToBottom(600);
    } else if (appended || this.state.streaming) {
      this.scroll();
    }
  }

  build(item) {
    const d = this.doc;
    switch (item.kind) {
      case 'user': {
        const el = d.createElement('div');
        el.className = 'msg user';
        el.innerHTML = '<div class="imgs"></div><div class="body"></div>';
        return el;
      }
      case 'assistant': {
        const el = d.createElement('div');
        el.className = 'msg assistant';
        el.innerHTML = '<div class="body"></div><span class="flag-aborted" hidden>已中断</span>';
        return el;
      }
      case 'system': {
        const el = d.createElement('div');
        el.className = 'msg system';
        return el;
      }
      case 'error': {
        const el = d.createElement('div');
        el.className = 'msg error';
        el.innerHTML = '<div class="box"><span class="lbl">错误</span><span class="t"></span></div>';
        return el;
      }
      case 'thinking': {
        const el = d.createElement('details');
        el.className = 'thinking';
        el.innerHTML = '<summary><span class="t-label">思考</span><span class="t-peek"></span></summary><div class="body"></div>';
        // User toggles WIN over model-driven open/close: remember the manual
        // state per block so paint() never slams the <details> shut right
        // after the user opened it. A PROGRAMMATIC node.open assignment also
        // fires `toggle` (queued) — our own writes already updated
        // dataset.open, so only a MISMATCH is a real user toggle.
        el.addEventListener('toggle', () => {
          if (el.dataset.open === String(el.open)) return; // our own write
          this.thinkUser.set(item.id, el.open);
          el.dataset.open = String(el.open);
        });
        return el;
      }
      case 'tool': {
        const el = d.createElement('div');
        el.className = 'tool running';
        el.innerHTML =
          '<button class="tool-head" aria-expanded="false">' +
          '<span class="mark">▸</span><span class="thead"></span></button>' +
          '<div class="tprev"></div>' +
          '<div class="tool-body" hidden></div>' +
          '<div class="tfoot"><span class="st"></span><span class="dur"></span></div>';
        // Programmatic identity (e2e selectors, styling hooks); visually the
        // TUI-style thead carries the whole line.
        const nm = d.createElement('span');
        nm.className = 'name';
        nm.hidden = true;
        el.appendChild(nm);
        const head = el.querySelector('.tool-head');
        head.addEventListener('click', () => {
          const open = !this.expanded.has(item.callId);
          if (open) this.expanded.add(item.callId); else this.expanded.delete(item.callId);
          // The caret lives in the key-guarded header patch; a plain
          // patchToolBody call left ▸ while the block was expanded.
          this.patchTool(item, el);
        });
        return el;
      }
      default: {
        const el = d.createElement('div');
        el.className = 'msg system';
        return el;
      }
    }
  }

  // Capture the stable child-element references a patch() needs, once per
  // built node. Tool heads/carets/status live inside innerHTML built in
  // build(), so capture them here right after the markup is in place.
  captureParts(item, el) {
    switch (item.kind) {
      case 'user':
        return { imgs: el.querySelector('.imgs'), body: el.querySelector('.body') };
      case 'assistant':
        return { body: el.querySelector('.body'), flag: el.querySelector('.flag-aborted') };
      case 'error':
        return { t: el.querySelector('.t'), box: el.querySelector('.box') };
      case 'thinking':
        return { body: el.querySelector('.body'), peek: el.querySelector('.t-peek') };
      case 'tool':
        return {
          head: el.querySelector('.tool-head'),
          thead: el.querySelector('.thead'),
          nm: el.querySelector('.name'),
          pv: el.querySelector('.tprev'),
          mark: el.querySelector('.mark'),
          st: el.querySelector('.st'),
          dur: el.querySelector('.dur'),
          tbody: el.querySelector('.tool-body'),
        };
      default:
        return {};
    }
  }

  patch(item, node) {
    const last = this.renderedText.get(item.id);
    const p = this.parts.get(item.id) || {};
    switch (item.kind) {
      case 'user': {
        // Image thumbnails (data URLs) — render once, text below.
        const imgs = p.imgs;
        const sig = (item.images || []).map((i) => i.dataUrl.length).join(',');
        if (imgs.dataset.sig !== sig) {
          imgs.dataset.sig = sig;
          imgs.textContent = '';
          for (const im of item.images || []) {
            const img = this.doc.createElement('img');
            img.src = im.dataUrl;
            img.alt = im.mime || 'image';
            imgs.appendChild(img);
          }
          imgs.hidden = !(item.images || []).length;
        }
        if (last !== item.text) {
          p.body.textContent = item.text;
          this.renderedText.set(item.id, item.text);
        }
        return;
      }
      case 'system':
        if (last !== item.text) {
          node.textContent = item.text;
          this.renderedText.set(item.id, item.text);
        }
        return;
      case 'assistant': {
        node.hidden = item.quiet && !item.text;
        const body = p.body;
        if (item.open) {
          // streaming: live markdown. renderMarkdown is a pure text→HTML
          // pass over the CURRENT text; unclosed fences render as code to
          // the end (safe), tables/list/headings form as soon as their
          // lines arrive — the text stops appearing as raw ** ``` # soup.
          // Reparse happens at most once per animation frame (paint is
          // already rAF-coalesced) and only when the text actually changed
          // (renderedText guard); the finished branch below does the same
          // pass once more with no visual difference, so no "jump" at turn
          // end. A trailing zero-width space keeps the cursor visible.
          const t = item.text + '\u200b';
          if (last !== t) {
            body.innerHTML = renderMarkdown(item.text);
            // streaming cursor: appended INTO the last block element so it
            // rides the current line. Never inside a table (would corrupt
            // the DOM shape) — fall back to appending after the wrapper.
            let cur = body.querySelector('.cursor');
            if (!cur) { cur = this.doc.createElement('span'); cur.className = 'cursor'; }
            const lastEl = body.lastElementChild;
            const host = lastEl && !lastEl.closest('table') && !lastEl.classList.contains('tbl-wrap') ? lastEl : body;
            host.appendChild(cur);
            this.renderedText.set(item.id, t);
          }
        } else if (last !== item.text) {
          body.innerHTML = renderMarkdown(item.text);
          this.renderedText.set(item.id, item.text);
        }
        p.flag.hidden = !item.aborted;
        return;
      }
      case 'error': {
        const t = item.text;
        if (last !== t) {
          p.t.textContent = t;
          if (item.retryOf && !p.box.querySelector('button')) {
            const b = this.doc.createElement('button');
            b.className = 'btn';
            b.textContent = '重试';
            b.addEventListener('click', () => this.onRetry && this.onRetry(item.retryOf));
            p.box.appendChild(b);
          }
          this.renderedText.set(item.id, t);
        }
        return;
      }
      case 'thinking': {
        const body = p.body;
        if (last !== item.text) {
          body.textContent = item.text;
          // First non-empty line as the collapsed peek, so several collapsed
          // thinking blocks are distinguishable at a glance.
          if (p.peek) p.peek.textContent = (item.text || '').split('\n').find((l) => l.trim()) || '';
          this.renderedText.set(item.id, item.text);
        }
        // STREAMING thinking must grow the transcript, not an inner 320px
        // scroller: a capped inner box (a) stopped the page from following —
        // new lines appeared inside its own viewport while the screen "停在
        // 那里" — and (b) swallowed every wheel-up (content grows faster than
        // the user can exhaust the inner scroll), so the page could not be
        // scrolled at all. The .streaming class lifts the cap; finished
        // blocks keep it.
        node.classList.toggle('streaming', !!item.open);
        // Sync the open state when it CHANGES, but a USER toggle wins:
        // endThinking flips item.open without a text change (a text-guarded
        // update would leave it open forever), and without the override map
        // every paint re-closed the details the user just opened.
        const override = this.thinkUser.get(item.id);
        const want = override !== undefined ? override : (item.open && item.text.length < 4000);
        if (node.dataset.open !== String(want)) {
          node.open = want;
          node.dataset.open = String(want);
        }
        return;
      }
      case 'tool':
        this.patchTool(item, node);
        return;
      default:
        return;
    }
  }

  patchTool(item, node, p) {
    p = p || this.parts.get(item.id) || {};
    // Output preview changes as the result lands; the full key covers it.
    // The trailing timer bucket makes RUNNING tools repaint once a second
    // (Date.now()/1000 floor) so the live Elapsed label ticks — other
    // statuses share a constant bucket (no extra repaints).
    const tbucket = item.status === 'running' ? Math.floor(Date.now() / 1000) : 0;
    const key = `${item.status}|${item.dur}|${item.args}|${item.name}|${(item.output || '').length}|${this.expanded.has(item.callId)}|${tbucket}`;
    if (this.renderedText.get(item.id) !== key) {
      node.className = `tool ${item.status}`;
      p.thead.innerHTML = toolHeadHtml(item);
      if (p.nm) p.nm.textContent = item.name;
      // Collapsed inline preview (TUI parity): bash tail, edit diff, write
      // content, list tails — visible WITHOUT expanding.
      const pv = p.pv;
      pv.innerHTML = this.expanded.has(item.callId) ? '' : (toolPreviewHtml(item) || '');
      pv.hidden = !pv.innerHTML;
      // Caret follows the fold state: down = expanded, right = collapsed
      // (same convention as the code-fold and thinking blocks).
      p.mark.textContent = this.expanded.has(item.callId) ? '▾' : '▸';
      const st = p.st;
      st.textContent =
        item.status === 'running' ? '⟳' :
        item.status === 'pending' ? '等待审批' :
        item.status === 'failed' ? '✗ 失败' : '✓';
      st.classList.toggle('spin', item.status === 'running');
      // pi/TUI tool_block wording: live `Elapsed X.Xs` while running (from
      // the tool's start timestamp, ticking once a second via tbucket);
      // final `Took X.Xs` once the duration is known. Same formatDuration
      // rules as tool_block.zig: <60s → X.Xs, <1h → Xm Ys, else Xh Ym Ys.
      if (item.status === 'running' && item.startedAt) {
        p.dur.textContent = `Elapsed ${formatDuration(Date.now() - item.startedAt)}`;
      } else {
        p.dur.textContent = item.dur != null ? `Took ${formatDuration(item.dur)}` : '';
      }
      this.renderedText.set(item.id, key);
    }
    // Always sync the fold: the collapse path used to skip this (the key
    // guard had already refreshed the header, so the caret flipped back to ▸
    // while the body stayed open — "展开后收不起来").
    this.patchToolBody(item, node, p);
  }

  patchToolBody(item, node, p) {
    p = p || this.parts.get(item.id) || {};
    const body = p.tbody;
    const head = p.head;
    const open = this.expanded.has(item.callId);
    head.setAttribute('aria-expanded', String(open));
    body.hidden = !open;
    if (!open) return;
    // Rebuild only when the CONTENT changed: a paint that only moved the
    // caret (or a timer tick) must not wipe the body, or the user's scroll
    // position inside it resets on every frame.
    const bodyKey = `${item.status}|${item.args}|${item.output || ''}`;
    if (body.dataset.key === bodyKey) return;
    body.dataset.key = bodyKey;
    const d = this.doc;
    body.textContent = '';
    if (item.images && item.images.length) {
      const wrap = d.createElement('div');
      wrap.className = 'tool-imgs';
      for (const im of item.images) {
        const btn = d.createElement('button');
        btn.type = 'button';
        btn.className = 'tool-img';
        const img = d.createElement('img');
        img.src = `data:${im.mime};base64,${im.data}`;
        img.alt = im.mime;
        img.loading = 'lazy';
        btn.title = '点击放大';
        btn.appendChild(img);
        btn.addEventListener('click', (ev) => { ev.stopPropagation(); openLightbox(this.doc, img.src); });
        wrap.appendChild(btn);
      }
      body.appendChild(wrap);
    }
    const pre = (label, text) => {
      const k = d.createElement('div'); k.className = 'k'; k.textContent = label;
      const p = d.createElement('pre'); p.textContent = text;
      body.appendChild(k); body.appendChild(p);
    };
    pre('参数', prettyArgs(item.args));
    if (item.output) pre('输出', item.output);
    if (item.status === 'pending') {
      const row = d.createElement('div'); row.className = 'tool-approve';
      const ok = d.createElement('button'); ok.className = 'btn primary'; ok.textContent = '允许';
      const no = d.createElement('button'); no.className = 'btn danger'; no.textContent = '拒绝';
      ok.addEventListener('click', () => this.onApprove && this.onApprove(item.callId, true));
      no.addEventListener('click', () => this.onApprove && this.onApprove(item.callId, false));
      row.appendChild(ok); row.appendChild(no);
      body.appendChild(row);
    }
  }

  // pi updatePendingMessagesDisplay: dim "Steering: / Follow-up:" rows
  // above the composer. Each row's ✕ restores THAT message into the
  // composer for editing (pi alt+up restored everything at once — with the
  // rows per-line, per-row removal is what the click means; the whole-queue
  // unqueue RPC stays for compat).
  queued(onUnqueue) {
    const el = this.el.queuedBanner;
    if (!el) return;
    const q = this.state.queued || [];
    if (!q.length) { el.hidden = true; el.textContent = ''; return; }
    el.hidden = false;
    el.textContent = '';
    q.forEach((item, i) => {
      const row = this.doc.createElement('div');
      row.className = 'queued-row';
      const tag = this.doc.createElement('span');
      tag.className = 'q-tag ' + (item.mode === 'follow_up' ? 'q-fu' : 'q-st');
      tag.textContent = item.mode === 'follow_up' ? 'follow-up' : 'steering';
      const txt = this.doc.createElement('span');
      txt.className = 'q-text';
      txt.textContent = item.text;
      const x = this.doc.createElement('button');
      x.className = 'q-x';
      x.title = '退回输入框继续编辑';
      x.textContent = '✕';
      x.addEventListener('click', () => onUnqueue && onUnqueue(i));
      row.append(tag, txt, x);
      el.appendChild(row);
    });
  }

  // Keep the transcript pinned to the bottom while late layout settles
  // (history load). Stops after `ms` or as soon as the user scrolls up.
  pinToBottom(ms) {
    const t = this.el.transcript;
    // `.transcript { scroll-behavior: smooth }` turns every assignment into an
    // animation; a history load must LAND at the bottom at once (and repeated
    // pins during the animation cancelled each other mid-way — 125px short).
    const prevBehavior = t.style.scrollBehavior;
    t.style.scrollBehavior = 'auto';
    const pin = () => { t.scrollTop = t.scrollHeight; };
    pin();
    const t0 = Date.now();
    let lastH = t.scrollHeight;
    let quietSince = Date.now();
    const stop = () => { ro.disconnect(); t.removeEventListener('wheel', onUser); t.removeEventListener('touchstart', onUser); t.removeEventListener('keydown', onUser); t.style.scrollBehavior = prevBehavior; };
    // Only genuine user input ends the pin — NOT the scroll events our own
    // pin() fires (listening to `scroll` made it cancel itself).
    const onUser = () => stop();
    // Any late layout (markdown, code blocks, images, web fonts) grows the
    // content: re-pin. Keep going until the height has been stable for a
    // while, with a hard cap.
    const ro = new ResizeObserver(() => {
      if (Date.now() - t0 > 4000) return stop();
      pin();
    });
    ro.observe(t.firstElementChild || t);
    const tick = () => {
      if (Date.now() - t0 > 4000) return stop();
      if (t.scrollHeight !== lastH) { lastH = t.scrollHeight; quietSince = Date.now(); pin(); }
      else if (Date.now() - quietSince >= Math.max(ms, 400)) return stop();
      requestAnimationFrame(tick);
    };
    t.addEventListener('wheel', onUser, { passive: true });
    t.addEventListener('touchstart', onUser, { passive: true });
    t.addEventListener('keydown', onUser);
    requestAnimationFrame(tick);
  }

  scroll() {
    const t = this.el.transcript;
    // A history prepend just grew content ABOVE the viewport; scroll()
    // would jump to the newest message and erase it from view. Skip while
    // the prepend anchor correction owns the scroll position (one paint).
    if (this._skipNextScroll) { this._skipNextScroll = false; return; }
    if (this.pinned) {
      // Jump instantly: `.transcript { scroll-behavior: smooth }` turns the
      // assignment into a ~300ms animation, and a new stream chunk mid-glide
      // re-targets it — the viewport visibly lags and rubber-bands during
      // heavy streaming. The user's OWN wheel/scrollbar keeps its smooth
      // feel (that path doesn't go through here).
      const prev = t.style.scrollBehavior;
      t.style.scrollBehavior = 'auto';
      t.scrollTop = t.scrollHeight;
      t.style.scrollBehavior = prev;
    }
  }

  // Track whether the user wants to follow the stream. Called at the START
  // of paint (before nodes mutate). Content growth during one paint can be
  // hundreds of px; a post-insertion "am I near the bottom" check saw the
  // NEW height, decided the user had scrolled up, and stopped following —
  // the report: "输入一块内容，屏不会自动往下滚".
  //
  // An explicit user gesture (wheel-up / touch / scrollbar-drag up) WINS
  // over the distance heuristic: while _userScrolling is set, never re-pin,
  // even if the viewport happens to sit within 160px of the bottom (a
  // mid-gesture snapshot). The flag clears only by scrolling back to the
  // bottom (scroll handler, <40px) — see the constructor comment.
  trackPin() {
    const t = this.el.transcript;
    if (this._userScrolling) { this.pinned = false; return; }
    const distance = t.scrollHeight - t.scrollTop - t.clientHeight;
    if (distance < 160) this.pinned = true;
  }

  // ---- chrome --------------------------------------------------------

  usage() {
    const s = this.state;
    const bar = this.el.usageBar;
    if (!bar) return;
    const u = s.usage;
    if (!u || (!u.input && !u.output && !u.cost)) { bar.hidden = true; return; }
    bar.hidden = false;
    const fmtT = (n) => n < 1000 ? String(n) : n < 10000 ? (n / 1000).toFixed(1) + 'k' : n < 1e6 ? Math.round(n / 1000) + 'k' : n < 1e7 ? (n / 1e6).toFixed(1) + 'M' : Math.round(n / 1e6) + 'M';
    const parts = [];
    if (u.input) parts.push('\u2191' + fmtT(u.input));
    if (u.output) parts.push('\u2193' + fmtT(u.output));
    if (u.cached) parts.push('R' + fmtT(u.cached));
    if (u.cost) parts.push('$' + Number(u.cost).toFixed(3));
    let pct = null;
    let ctx = '';
    if (u.contextTokens == null) {
      // Post-compaction: the next context size is unknown until the next
      // assistant round (pi ?/window).
      if (u.contextWindow) ctx = '?/' + fmtT(u.contextWindow) + (u.autoCompaction ? ' (auto)' : '');
    } else if (u.contextWindow) {
      pct = u.contextTokens * 100 / u.contextWindow;
      // Narrow screens: drop the decimal (8.1% → 9%) — the toolbar row 2
      // carries the usage bar beside the approval switch, and a long
      // "18.1%/202k (auto)" clips on phones (user report).
      const pct_s = (typeof window !== 'undefined' && window.innerWidth <= 900)
        ? String(Math.round(pct))
        : pct.toFixed(1);
      ctx = pct_s + '%/' + fmtT(u.contextWindow) + (u.autoCompaction ? ' (auto)' : '');
    } else if (u.contextTokens) {
      ctx = fmtT(u.contextTokens);
    }
    if (ctx) parts.push(ctx);
    bar.textContent = parts.join('  ');
    bar.classList.toggle('warn', pct != null && pct > 70);
    bar.classList.toggle('danger', pct != null && pct > 90);
  }

  chrome() {
    const s = this.state;
    this.el.conn.textContent = s.connected ? '已连接' : '连接中…';
    this.el.conn.dataset.state = s.connected ? 'ok' : 'connecting';
    this.el.sessionTitle.textContent = s.session?.name || (s.messages.find((m) => m.kind === 'user')?.text || '').slice(0, 30) || '新会话';
    // TUI footer "· planning" parity: a small badge next to the title while
    // native plan mode is on (get_state.planMode; toggled by sending /plan).
    const planBadge = this.doc.getElementById('plan-badge');
    if (planBadge) planBadge.hidden = !s.planMode;
    // Show the real project path (not the encoded --dir-- name).
    // Session path looks like "--Users-pengkebao-Projects-rpi-zig--/2026-....jsonl".
    // Match the encoded dir against state.projects to find the real cwd.
    let cwdText = location.hostname;
    if (s.session?.path) {
      const enc = s.session.path.replace(/^.*sessions\//, '').split('/')[0]; // "--xxx--"
      // Replicate Store.encodeCwd (lossless percent-encoding): strip
      // leading / and \, then % → %25, / → %2F, \ → %5C, : → %3A.
      const encCwd = (cwd) =>
        cwd.replace(/^[\/\\]+/, '').replace(/%/g, '%25').replace(/\//g, '%2F').replace(/\\/g, '%5C').replace(/:/g, '%3A');
      const found = (s.projects || []).find((p) => '--' + encCwd(p.cwd) + '--' === enc);
      if (found) cwdText = found.cwd;
      else {
        // Project not in the list yet (fresh session, no file on disk):
        // the encoding is lossless, so decoding it gives the exact cwd.
        const inner = enc.replace(/^-+/, '').replace(/-+$/, '');
        cwdText = '/' + decodeURIComponent(inner);
      }
    }
    this.el.cwd.textContent = cwdText;
    this.el.cwd.title = cwdText;
    const ver = this.doc.getElementById('ver');
    if (ver) ver.textContent = s.health ? `v${s.health.version}` : '';
    this.el.approval.checked = s.approvalEnabled;
    this.el.send.textContent = s.streaming ? '■' : '➤';
    // TUI-parity status tag ON the composer's top border: `── ⠹ 工作中 12s ──`
    // while a turn runs, `── ⠹ 压缩上下文中… ──` while a compaction summarizes
    // (compaction wins: it can run while the turn engine is busy).
    const cs = this.doc.getElementById('composer-status');
    if (cs) {
      const on = !!s.compacting || !!s.streaming;
      cs.hidden = !on;
      this.el.composer.classList.toggle('working', on);
      if (on) {
        const compacting = !!s.compacting;
        const tEl = cs.querySelector('.t');
        if (compacting) {
          cs.querySelector('.txt').textContent = '压缩上下文中…';
          if (tEl) tEl.hidden = true;
          cs.title = '正在压缩上下文…';
        } else {
          cs.querySelector('.txt').textContent = '工作中';
          if (tEl) {
            tEl.hidden = false;
            const secs = s.workStartedAt ? Math.floor((Date.now() - s.workStartedAt) / 1000) : 0;
            tEl.textContent = secs < 60 ? `${secs}s` : `${Math.floor(secs / 60)}m${secs % 60}s`;
          }
          cs.title = 'agent 正在处理';
        }
      }
    }
    this.el.send.className = s.streaming ? 'send stop' : 'send';
    this.el.send.title = s.streaming ? '停止' : '发送';
    // Compaction runs an LLM summary round-trip: reflect it on the button
    // (and block a second click) so the toolbar is never a dead control.
    if (this.el.compact) {
      const busy = !!s.compacting;
      this.el.compact.disabled = busy;
      this.el.compact.classList.toggle('busy', busy);
      this.el.compact.title = busy ? '正在压缩上下文…' : '压缩上下文';
      this.el.compact.setAttribute('aria-busy', busy ? 'true' : 'false');
    }
    // Preview mode: viewing another session while the live one keeps
    // running. Read-only composer + a banner with a close button.
    const locked = !!s.lock;
    this.el.composer.classList.toggle('disabled', locked || s.zeroModel);
    this.el.input.disabled = locked || s.zeroModel;
    // Short hint in the box (phones clip the long wrapped hint — user
    // report); the @/slash/shift+enter hints live in the static title
    // tooltip (index.html) instead. Streaming keeps its operational hint
    // (it tells the user how to queue mid-turn) but stays one line.
    // Narrow screens: the streaming hint clips on phones — keep only the
    // primary action (Enter 插队); the queue button (⏭ 排队) covers Alt+Enter.
    const narrow = typeof window !== 'undefined' && window.innerWidth <= 900;
    this.el.input.placeholder = locked ? '此会话正在其它窗口中使用' : (s.zeroModel ? '还没有配置模型' : (s.streaming ? (narrow ? '回车插队' : '流式中：Enter 插队 · Alt+Enter 排队') : '输入消息…'));
    // The follow-up queue button only makes sense while a turn is running.
    const qfu = this.doc.getElementById('queue-fu');
    if (qfu) qfu.hidden = !s.streaming || locked;
    // Session lock banner (spec §5.3): read-only + a takeover button.
    if (locked) {
      const h = s.lock.holder;
      const where = h?.frontend === 'tui' ? '终端' : (h?.frontend ? h.frontend : '其它窗口');
      const pid = h?.pid ? `（pid ${h.pid}）` : '';
      const lost = s.lock.state === 'lost';
      this.el.lockText.textContent = lost
        ? `此会话已被其它窗口接管${pid}，当前为只读`
        : `此会话正在${where}中使用${pid}，当前为只读`;
      // Takeover is only meaningful while the other holder is still there
      // (locked). After a "lost", the previous owner is gone — re-acquiring
      // would race; the user should switch sessions instead.
      this.el.lockTakeover.hidden = lost;
      this.el.lockBanner.hidden = false;
    } else {
      this.el.lockBanner.hidden = true;
    }

    // The dismiss (✕) sets localStorage 'ycode.bannerDismissed' = the
    // banner text: the SAME notice never comes back for the rest of the
    // browser session (a NEW notice text — different host, actually-TLS —
    // still shows). Text lives in #banner-text; #banner also holds the ✕.
    const dismissKey = 'ycode.bannerDismissed';
    const dismissed = localStorage.getItem(dismissKey);
    if (s.banner && s.banner !== dismissed) {
      const textEl = this.doc.getElementById('banner-text');
      if (textEl) textEl.textContent = s.banner;
      this.el.banner.hidden = false;
    } else if (!s.banner || s.banner === dismissed) {
      this.el.banner.hidden = true;
    }
  }

  models(list, current) {
    const sel = this.el.model;
    // The option LIST is rebuilt only when the models change. The selected
    // option is synced on every call: the user can move the <select> by hand
    // (a failed set_model rolls it back, a session switch changes the
    // backend's model to one we already had before) and `current` alone does
    // not tell us whether the DOM still agrees with state.model.
    const listKey = list.map((m) => `${m.provider}/${m.id}`).join('|');
    if (sel.dataset.key !== listKey) {
      sel.dataset.key = listKey;
      sel.textContent = '';
    const byProv = new Map();
    for (const m of list) {
      const p = m.provider || 'model';
      if (!byProv.has(p)) byProv.set(p, []);
      byProv.get(p).push(m);
    }
    for (const [p, ms] of byProv) {
      const g = this.doc.createElement('optgroup');
      g.label = p;
      for (const m of ms) {
        const o = this.doc.createElement('option');
        const ref = `${m.provider}/${m.id}`;
        o.value = ref;
        // Tag the vision capability (get_available_models supportsImages) so a
        // text-only model is recognisable at a glance — e.g. before pasting
        // an image into it. Native <select> options can't style a badge, so
        // the marker is plain text.
        o.textContent = m.supportsImages ? m.id : `${m.id} · 无识图`;
        o.title = m.supportsImages
          ? `${m.id} — 支持识图`
          : `${m.id} — 仅文本（粘贴图片会报错/被忽略）`;
        g.appendChild(o);
      }
      sel.appendChild(g);
    }
    if (!list.length) {
      const o = this.doc.createElement('option');
      o.textContent = current || '(无模型)';
      sel.appendChild(o);
    }
    }
    // `current` is normally the full "provider/id" ref (get_state.modelRef
    // / set_model data). Exact match first. The bare-id fallback (older
    // servers) only applies when it is UNAMBIGUOUS: several providers can
    // expose the same id, and picking the first suffix match highlighted
    // the wrong optgroup.
    if (current) {
      const opts = [...sel.options];
      const hit = opts.find((o) => o.value === current);
      if (hit) {
        if (sel.value !== hit.value) sel.value = hit.value;
      } else if (!current.includes('/')) {
        const suff = opts.filter((o) => o.value.endsWith('/' + current));
        if (suff.length === 1 && sel.value !== suff[0].value) sel.value = suff[0].value;
      }
    }
  }

  thinkingLevels(levels, current) {
    const sel = this.el.thinking;
    const list = levels.length ? levels : ['off', 'minimal', 'low', 'medium', 'high', 'xhigh'];
    const key = list.join('|') + '|' + current;
    if (sel.dataset.key === key) return;
    sel.dataset.key = key;
    sel.textContent = '';
    for (const l of list) {
      const o = this.doc.createElement('option');
      o.value = l; o.textContent = `thinking: ${l}`;
      if (l === current) o.selected = true;
      sel.appendChild(o);
    }
    // A single level (non-reasoning model) is not a choice: disable it.
    sel.disabled = list.length <= 1;
    sel.title = list.length <= 1 ? '当前模型不支持思考' : '';
  }

  // Sidebar: two-level project → session tree (pi/Codex-style grouping).
  // Falls back to the flat session list when the backend has no projects
  // (list_projects unsupported) — the data shape is identical per session.
  sessions() {
    const nav = this.el.sessions;
    const s = this.state;
    const d = this.doc;
    const projects = s.projects && s.projects.length ? s.projects : null;
    // Which sessions are RUNNING (their tab's turn is live): the sidebar
    // row shows the working spinner instead of the delete ×.
    // A session is busy while its turn runs OR while it compacts (a manual
    // /compact is an LLM round-trip of its own — the row used to go idle for
    // the whole summary, "压缩中左侧没有显示工作中状态").
    const busyIds = new Set();
    const compactIds = new Set();
    for (const t of s.tabs) {
      if (!t.sessionId) continue;
      if (s.tabCompacting[t.tag]) compactIds.add(t.sessionId);
      if (s.tabBusy[t.tag] || s.tabCompacting[t.tag]) busyIds.add(t.sessionId);
    }
    const busyKey = [...busyIds].join(',') + '|' + [...compactIds].join(',');
    const key = (projects
      ? projects.map((p) => p.cwd + ':' + p.sessions.map((x) => x.id).join(',')).join(';')
      : s.sessions.map((x) => x.id).join('|'))
      + '|' + (s.session?.id || '')
      + '|' + Object.keys(s.openProjects || {}).join(',')
      + '|' + busyKey;
    if (nav.dataset.key === key) return;
    nav.dataset.key = key;
    nav.textContent = '';

    // One sidebar row. A <div> wrapper: the row body (select) and the
    // hover-revealed "删除" are two separate buttons (a <button> cannot nest
    // another <button>).
    const sessionBtn = (x) => {
      const d = this.doc;
      const row = d.createElement('div');
      row.className = 'sess' + (x.id === s.session?.id ? ' active' : '');
      row.dataset.id = x.id; // stable hook for tests / automation
      const title = x.name || x.firstMessage || x.id.slice(0, 8);
      const b = d.createElement('button');
      b.type = 'button';
      b.className = 'sess-main';
      b.title = title;
      b.innerHTML = `<span class="t"></span><span class="m"></span>`;
      b.querySelector('.t').textContent = title;
      b.querySelector('.m').textContent = `${x.messageCount} 条 · ${x.timestamp?.slice(5, 16).replace('T', ' ')}`;
      b.addEventListener('click', () => this.onSelectSession && this.onSelectSession(x));
      row.appendChild(b);
      // A click anywhere else on the row (padding, a programmatic row.click())
      // selects too — the row used to BE the button, keep that contract.
      if (busyIds.has(x.id)) {
        // Running: the × becomes the working spinner (CSS dot ring). No delete
        // while a turn is live; clicking does nothing (the row switches to
        // the live view like any other session).
        const run = d.createElement('span');
        const compacting = compactIds.has(x.id) && !s.tabBusy[s.tabs.find((t) => t.sessionId === x.id)?.tag];
        run.className = compacting ? 'sess-run compacting' : 'sess-run';
        run.title = compacting ? '正在压缩上下文' : '正在运行';
        run.setAttribute('aria-label', '会话 ' + title + (compacting ? ' 正在压缩上下文' : ' 正在运行'));
        if (compacting) {
          run.textContent = '✂';
        } else {
          run.classList.add('ycode-spin', 'f1');
          run.textContent = '';
          for (let k = 0; k < 6; k++) run.appendChild(d.createElement('i'));
        }
        row.appendChild(run);
      } else {
        const del = d.createElement('button');
        del.type = 'button';
        del.className = 'sess-del';
        del.title = '删除此会话';
        del.setAttribute('aria-label', '删除会话 ' + title);
        del.textContent = '×';
        del.addEventListener('click', (e) => {
          e.stopPropagation();
          this.onDeleteSession && this.onDeleteSession(x);
        });
        row.appendChild(del);
      }
      row.addEventListener('click', (e) => {
        if (e.target.closest('button')) return; // main / delete handle themselves
        this.onSelectSession && this.onSelectSession(x);
      });
      return row;
    };

    if (!projects) {
      const empty = this.doc.createElement('div');
      empty.className = 'empty'; empty.textContent = '还没有会话';
      if (!s.sessions.length) { nav.appendChild(empty); return; }
      for (const x of s.sessions) nav.appendChild(sessionBtn(x));
      return;
    }

    for (const p of projects) {
      const open = !!(s.openProjects && s.openProjects[p.cwd]);
      const head = this.doc.createElement('div');
      head.className = 'proj' + (open ? ' open' : '');
      head.title = p.cwd;
      const pname = p.name || p.cwd;
      // Project row: toggle + delete. The ＋ is gone (the top 新对话 button
      // already covers "new chat in this project" — pick the project, then
      // hit it). While ANY session of this project is mid-turn, the × becomes
      // the working spinner and the project cannot be deleted (the server
      // refuses the active session anyway; this just shows it).
      const projBusy = p.sessions.some((x) => busyIds.has(x.id));
      head.innerHTML = `<button class="toggle" type="button"><span class="caret">▸</span><span class="t"></span><span class="n"></span></button>`;
      head.querySelector('.t').textContent = pname;
      head.querySelector('.n').textContent = p.sessions.length;
      head.querySelector('.toggle').addEventListener('click', () => this.onToggleProject && this.onToggleProject(p.cwd));
      if (projBusy) {
        const run = d.createElement('span');
        run.className = 'sess-run ycode-spin f1';
        run.title = '此项目有会话正在运行';
        run.setAttribute('aria-label', '项目 ' + pname + ' 有会话正在运行');
        for (let k = 0; k < 6; k++) run.appendChild(d.createElement('i'));
        head.appendChild(run);
      } else {
        const del = d.createElement('button');
        del.type = 'button';
        del.className = 'proj-del';
        del.title = '删除此项目（仅会话记录）';
        del.setAttribute('aria-label', '删除项目 ' + pname);
        del.textContent = '×';
        del.addEventListener('click', (e) => {
          e.stopPropagation();
          this.onDeleteProject && this.onDeleteProject(p);
        });
        head.appendChild(del);
      }
      nav.appendChild(head);
      if (open) {
        for (const x of p.sessions) nav.appendChild(sessionBtn(x));
      }
    }
  }

  // ---- file panel (right tab 1): the session's project files ----------
  //
  // One directory level at a time (backend list_files is non-recursive);
  // breadcrumb to go back up, click a directory to descend. Per file:
  // download (a href to /api/file) + rename. Size in human units.
  files() {
    const s = this.state;
    const host = this.el.files;
    if (!host) return;
    const list = s.files || [];
    const sig = list.map((f) => f.path + (f.dir ? 'd' : (f.size || 0))).join('|') + '|' + s.filesPath;
    if (host.dataset.sig === sig && host.dataset.built === '1') return;
    host.dataset.sig = sig;
    host.dataset.built = '1';
    host.textContent = '';

    // Breadcrumb: 项目根 / sub / deeper.
    const crumb = this.doc.createElement('div');
    crumb.className = 'file-crumb';
    const rootB = this.doc.createElement('button');
    rootB.textContent = '项目根';
    rootB.addEventListener('click', () => this.onOpenDir && this.onOpenDir(''));
    crumb.appendChild(rootB);
    if (s.filesPath) {
      const parts = s.filesPath.split('/').filter(Boolean);
      let acc = '';
      for (const p of parts) {
        acc = acc ? acc + '/' + p : p;
        const sep = this.doc.createElement('span');
        sep.textContent = ' / ';
        crumb.appendChild(sep);
        const b = this.doc.createElement('button');
        b.textContent = p;
        const target = acc;
        b.addEventListener('click', () => this.onOpenDir && this.onOpenDir(target));
        crumb.appendChild(b);
      }
    }
    host.appendChild(crumb);

    if (!list.length) {
      const empty = this.doc.createElement('div');
      empty.className = 'empty';
      empty.textContent = '目录为空';
      host.appendChild(empty);
      return;
    }
    // Dirs first, then files, both alphabetical.
    const sorted = [...list].sort((a, b) => (b.dir - a.dir) || a.path.localeCompare(b.path));
    for (const f of sorted) {
      const name = f.path.split('/').pop();
      const row = this.doc.createElement('div');
      row.className = 'file-row';
      // Size span: declared OUTSIDE the dir/file branches — the re-append
      // below references it unconditionally, and a const declared inside the
      // file branch is a ReferenceError for dir rows (TDZ), which aborted
      // the whole render loop: files vanished, only folders stayed.
      const sizeEl = this.doc.createElement('span');
      sizeEl.className = 'size';
      if (!f.dir) sizeEl.textContent = f.size != null ? humanSize(f.size) : '';
      // Interaction model (desktop vs touch), per user feedback:
      // - Desktop: icons (⬇ download / ✎ rename) CENTERED in the row, dim
      //   until hover; size pinned to the right edge (margin-left auto).
      // - Touch (hover:none): NO icons — CSS hides them; size hidden too.
      //   Tapping the row downloads (files) / enters (dirs), long-pressing
      //   opens rename (pointer timers wired below).
      const isTouchRow = window.matchMedia && window.matchMedia('(hover: none)').matches;
      if (f.dir) {
        const btn = this.doc.createElement('button');
        btn.className = 'file-tree-btn';
        btn.innerHTML = '<span class="icon">📁</span><span class="name"></span>';
        btn.querySelector('.name').textContent = name;
        btn.addEventListener('click', () => this.onOpenDir && this.onOpenDir(f.path));
        row.appendChild(btn);
      } else {
        const icon = this.doc.createElement('span');
        icon.className = 'icon';
        icon.textContent = '📄';
        const nm = this.doc.createElement('span');
        nm.className = 'name';
        nm.textContent = name;
        nm.title = f.path;
        // Touch: the ROW is the download (icons are hidden there).
        nm.addEventListener('click', () => { if (isTouchRow) this.onDownload && this.onDownload(f.path); });
        row.appendChild(icon);
        row.appendChild(nm);
        if (!isTouchRow) row.appendChild(sizeEl);
      }
      // Icon actions (desktop only — CSS hides .ficon on touch). Inserted
      // BEFORE the size span so the DOM order is: name … icons … size,
      // with size pinned right (margin-left auto on it is moot — name's
      // flex:1 absorbs the slack; the order alone puts size last).
      const dl = this.doc.createElement('button');
      const rn = this.doc.createElement('button');
      rn.className = 'ficon';
      rn.title = '改名';
      rn.setAttribute('aria-label', '改名 ' + name);
      rn.textContent = '✎';
      rn.addEventListener('click', (e) => { e.stopPropagation(); this.onRename && this.onRename(f.path, f.dir); });
      if (!f.dir) {
        dl.className = 'ficon';
        dl.title = '下载';
        dl.setAttribute('aria-label', '下载 ' + name);
        dl.textContent = '⬇';
        dl.addEventListener('click', (e) => { e.stopPropagation(); this.onDownload && this.onDownload(f.path); });
        row.appendChild(dl);
      }
      row.appendChild(rn);
      if (!f.dir && !isTouchRow) {
        // Re-append size AFTER the icons: it must be the LAST child so it
        // hugs the row's right edge.
        row.appendChild(sizeEl);
      }
      // Touch gestures on the WHOLE row: tap = download (files) / enter
      // (dirs happens via the tree button), long-press = rename. 550ms
      // hold, cancelled by movement/scroll/second finger.
      if (isTouchRow) {
        let pressTimer = null;
        let startX = 0, startY = 0;
        let longPressFired = false;
        const cancel = () => { if (pressTimer) { clearTimeout(pressTimer); pressTimer = null; } };
        row.addEventListener('pointerdown', (e) => {
          if (e.pointerType === 'mouse') return;
          startX = e.clientX; startY = e.clientY;
          longPressFired = false;
          pressTimer = setTimeout(() => {
            pressTimer = null;
            longPressFired = true;
            // Suppress the long-press aftermath: the system context menu and
            // the text-selection sweep both fire around now, and either can
            // leave the row in a state where touch scrolling stays broken
            // after the dialog closes.
            e.preventDefault && e.preventDefault();
            this.onRename && this.onRename(f.path, f.dir);
          }, 550);
        });
        // The system long-press menu must never appear (it fights the dialog).
        row.addEventListener('contextmenu', (e) => { e.preventDefault(); });
        row.addEventListener('pointermove', (e) => {
          if (pressTimer && (Math.abs(e.clientX - startX) > 10 || Math.abs(e.clientY - startY) > 10)) cancel();
        });
        row.addEventListener('pointerup', cancel);
        row.addEventListener('pointercancel', cancel);
        // Tap-to-download for FILES (dirs keep their tree button click);
        // a long-press that just opened the dialog must NOT also download.
        if (!f.dir) {
          row.addEventListener('click', () => {
            if (longPressFired) { longPressFired = false; return; }
            this.onDownload && this.onDownload(f.path);
          });
        }
      }
      host.appendChild(row);
    }
  }

  // ---- review pane (right) --------------------------------------------
  //
  // Lists the files this session touched (write/edit), with a unified diff
  // (git vs HEAD) and a per-file 撤销 (revert). Rebuilt when the change-set
  // signature changes; the diff body is the only heavy part.

  changes() {
    const s = this.state;
    const host = this.el.changes;
    if (!host) return;
    const list = s.changes || [];
    const sig = list.map((c) => c.path + c.status + (c.diff || '').length).join('|') + '|' + (s.changesGit ? 1 : 0);
    if (host.dataset.sig === sig && host.dataset.built === '1') return;
    host.dataset.sig = sig;
    host.dataset.built = '1';
    host.textContent = '';

    const head = this.doc.createElement('div');
    head.className = 'changes-head';
    head.innerHTML = '<span class="t">变更</span><span class="n"></span>';
    const n = head.querySelector('.n');
    n.textContent = list.length ? `${list.length} 个文件` : '';
    if (list.length && s.changesGit && this.onRevertAll) {
      const ra = this.doc.createElement('button');
      ra.className = 'revert-all';
      ra.textContent = '全部撤销';
      ra.addEventListener('click', () => this.onRevertAll());
      head.appendChild(ra);
    }
    host.appendChild(head);

    if (!list.length) {
      const empty = this.doc.createElement('div');
      empty.className = 'empty';
      empty.textContent = s.changesGit ? '本会话还没有改动文件' : '非 git 目录，无法对比差异';
      host.appendChild(empty);
      return;
    }

    for (const c of list) {
      const item = this.doc.createElement('div');
      item.className = 'change';
      const status = c.status || '';
      const badge = status === 'A' ? '新增' : status === 'D' ? '删除' : status === 'M' ? '修改' : '';
      const revertable = s.changesGit && !!this.onRevert;
      item.innerHTML =
        `<div class="change-head">
           <span class="badge ${status}">${badge}</span>
           <span class="path"></span>
           <button class="revert"${revertable ? '' : ' disabled'}>撤销</button>
         </div>
         <pre class="diff"></pre>`;
      item.querySelector('.path').textContent = c.path;
      if (revertable) {
        item.querySelector('.revert').addEventListener('click', () => this.onRevert(c.path));
      }
      const diff = item.querySelector('.diff');
      if (c.diff) {
        // Render the unified diff line-by-line with +/-/context coloring.
        for (const line of c.diff.split('\n')) {
          const span = this.doc.createElement('span');
          let cls = '';
          if (line.startsWith('+') && !line.startsWith('+++')) cls = 'add';
          else if (line.startsWith('-') && !line.startsWith('---')) cls = 'del';
          else if (line.startsWith('@@')) cls = 'hunk';
          else if (line.startsWith('diff ') || line.startsWith('index ') || line.startsWith('---') || line.startsWith('+++')) cls = 'meta';
          span.className = cls;
          span.textContent = line;
          span.appendChild(this.doc.createTextNode('\n'));
          diff.appendChild(span);
        }
      } else {
        diff.textContent = '(无差异)';
      }
      host.appendChild(item);
    }
  }

  // ---- image attachments strip (issue #16) ----------------------------
  attachments() {
    const host = this.el.attachments;
    if (!host) return;
    const list = this.state.attachments || [];
    host.hidden = list.length === 0;
    // Rebuild only when the count changes (a removal is a count change too).
    if (host.dataset.n !== String(list.length)) {
      host.dataset.n = String(list.length);
      host.textContent = '';
      list.forEach((a, i) => {
        const chip = this.doc.createElement('div');
        chip.className = 'att';
        const img = this.doc.createElement('img');
        img.src = a.dataUrl;
        img.alt = a.name;
        const name = this.doc.createElement('span');
        name.className = 'att-name';
        name.textContent = a.name;
        const x = this.doc.createElement('button');
        x.className = 'att-x';
        x.textContent = '✕';
        x.addEventListener('click', () => this.onRemoveAttachment && this.onRemoveAttachment(i));
        chip.appendChild(img);
        chip.appendChild(name);
        chip.appendChild(x);
        host.appendChild(chip);
      });
    }
  }
}

// ---- helpers -------------------------------------------------------------

export function humanSize(n) {
  if (n == null) return '';
  if (n < 1024) return n + ' B';
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
  if (n < 1024 * 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
  return (n / 1024 / 1024 / 1024).toFixed(1) + ' GB';
}

function prettyArgs(argsJson) {
  try { return JSON.stringify(JSON.parse(argsJson || '{}'), null, 2); } catch { return argsJson || ''; }
}

// ---- TUI-style per-tool blocks (tool_block.zig parity) ----
// ==== TUI-style tool block rendering (web) ====
// Escaped text node helper
function tesc(s) { const d = document.createElement('div'); d.textContent = s == null ? '' : String(s); return d.innerHTML; }

function argsOf(a) { try { return JSON.parse(a || '{}'); } catch { return {}; } }
function trunc(s, n) { s = String(s == null ? '' : s); return s.length > n ? s.slice(0, n - 1) + '…' : s; }

// Duration formatting, same rules as tool_block.zig formatDuration (TUI
// parity): <60s → `X.Xs` (tenths, rounded half-up), <1h → `Xm Ys`, else
// `Xh Ym Ys`. Drives the live `Elapsed` label on running tool rows.
function formatDuration(ms) {
  if (ms == null || ms < 0) return '?';
  const seconds = Math.floor(ms / 1000);
  if (seconds < 60) {
    const tenths = Math.floor((ms + 50) / 100);
    return `${Math.floor(tenths / 10)}.${tenths % 10}s`;
  }
  const minutes = Math.floor(seconds / 60);
  const rest = seconds % 60;
  if (minutes < 60) return `${minutes}m ${rest}s`;
  return `${Math.floor(minutes / 60)}h ${minutes % 60}m ${rest}s`;
}
function linesOf(s) { return String(s == null ? '' : s).replace(/\s+$/, '').split('\n'); }

// TUI header per tool (tool_block.zig renderers)
function toolHeadHtml(item) {
  const a = argsOf(item.args);
  const name = item.name || '';
  const path = a.path || a.file_path || '';
  if (name === 'bash') {
    const cmd = String(a.command || '...');
    const ls = cmd.split('\n');
    let h = '';
    for (let i = 0; i < ls.length; i++) h += tesc(i === 0 ? '$ ' + ls[i] : ls[i]) + '\n';
    const to = a.timeout ? `<span class="mut"> (timeout ${tesc(a.timeout)}s)</span>` : '';
    return h + to;
  }
  if (name === 'read') {
    let range = '';
    if (a.offset != null || a.limit != null) {
      const off = a.offset != null ? Number(a.offset) + 1 : 1;
      const lim = a.limit != null ? Number(a.limit) : '';
      range = `:${off}${lim !== '' ? '-' + (Number(a.offset) + Number(a.limit)) : ''}`;
    }
    return `read <b>${tesc(path)}</b><span class="rng">${tesc(range)}</span>`;
  }
  if (name === 'edit') return `edit <b>${tesc(path)}</b>`;
  if (name === 'write') return `write <b>${tesc(path)}</b>`;
  if (name === 'grep') {
    const g = a.glob ? ` (${tesc(a.glob)})` : '';
    const lim = a.limit != null ? ` limit ${tesc(a.limit)}` : '';
    return `grep <span class="pat">/${tesc(a.pattern || '')}/</span> in ${tesc(a.path || '.')}<span class="mut">${g}${lim}</span>`;
  }
  if (name === 'find') return `find <span class="pat">${tesc(a.pattern || '')}</span> in ${tesc(a.path || '')}${a.limit != null ? `<span class="mut"> (limit ${tesc(a.limit)})</span>` : ''}`;
  if (name === 'ls') return `ls <b>${tesc(a.path || '.')}</b>${a.limit != null ? `<span class="mut"> (limit ${tesc(a.limit)})</span>` : ''}`;
  // generic: name + collapsed args pairs
  const pairs = Object.entries(a).map(([k, v]) => `${k}=${trunc(JSON.stringify(v), 40)}`).join(', ');
  return `${tesc(name)} <span class="mut">${tesc(trunc(pairs, 100))}</span>`;
}

// diff line class (tool_block diffKind)
function diffClass(l) {
  const m = /^[+-]\d+ /.exec(l);
  if (m) return l[0] === '+' ? 'd-add' : 'd-del';
  if (/^\d+ /.test(l)) return 'd-ctx';
  return 'd-other';
}

// Collapsed preview (pi per-tool rules). Returns '' when nothing to show.
// Lightbox for tool-result images: one overlay element per document,
// opened by any .tool-img click (event delegation on the transcript covers
// the innerHTML-built collapsed previews; the expanded body's buttons call
// openLightbox directly). Clicking the picture toggles fit-to-screen ↔
// natural pixels (a zoomed picture scrolls inside the overlay); clicking
// the backdrop or pressing Esc closes.
let lightboxEl = null;
function openLightbox(doc, src) {
  if (!lightboxEl) {
    lightboxEl = doc.createElement('div');
    lightboxEl.className = 'lightbox';
    lightboxEl.hidden = true;
    lightboxEl.innerHTML = '<img alt="">';
    lightboxEl.addEventListener('click', (ev) => {
      if (ev.target === lightboxEl) { closeLightbox(); return; }
      lightboxEl.classList.toggle('full');
    });
    doc.body.appendChild(lightboxEl);
    doc.addEventListener('keydown', (ev) => { if (ev.key === 'Escape' && !lightboxEl.hidden) closeLightbox(); });
  }
  lightboxEl.querySelector('img').src = src;
  lightboxEl.classList.remove('full');
  lightboxEl.hidden = false;
}
function closeLightbox() { if (lightboxEl) lightboxEl.hidden = true; }

// Inline images of a tool result (read of an image file). Thumbnails are
// capped; clicking opens the lightbox (see attachImageZoom). dataUrl is
// built from the base64 the backend sends.
function toolImagesHtml(item) {
  const imgs = item.images || [];
  if (!imgs.length) return '';
  return imgs.map((im) => {
    const src = `data:${im.mime};base64,${im.data}`;
    return `<button type="button" class="tool-img" data-full="${src}" title="点击放大"><img src="${src}" alt="${tesc(im.mime)}" loading="lazy"></button>`;
  }).join('');
}

function toolPreviewHtml(item) {
  const a = argsOf(item.args);
  const out = String(item.output || '');
  const name = item.name || '';
  if (item.status === 'pending') return '';
  if (item.status === 'failed') {
    const ls = linesOf(out).slice(0, 8);
    return ls.length ? `<pre class="tp err">${tesc(ls.join('\n'))}</pre>` : '';
  }
  if (name === 'bash') {
    if (!out.trim()) return '';
    let ls = linesOf(out);
    const skip = ls.length - 5;
    let head = skip > 0 ? `<div class="tp-hint">…前面 ${skip} 行</div>` : '';
    if (skip > 0) ls = ls.slice(-5);
    return head + `<pre class="tp">${tesc(ls.join('\n'))}</pre>`;
  }

  if (name === 'edit') {
    let d = out;
    const m = /^Successfully applied[^\n]*\n\n/.exec(d);
    if (m) d = d.slice(m[0].length);
    const ls = linesOf(d).filter(x => x.trim() !== '');
    if (!ls.length) return '';
    // Collapsed preview: cap the diff, keep the FIRST lines (the change
    // usually starts at the top of the hunk) and hint at the rest.
    const cap = 12;
    const shown = ls.slice(0, cap);
    const hint = ls.length > cap ? `<div class="tp-hint">…其余 ${ls.length - cap} 行（点开查看全部）</div>` : '';
    return `<pre class="tp diff">${shown.map(l => `<span class="${diffClass(l)}">${tesc(l)}</span>`).join('\n')}</pre>` + hint;
  }
  if (name === 'write') {
    const c = String(a.content || '');
    if (!c) return '';
    const ls = linesOf(c);
    const total = ls.length > 10 ? `<span class="mut">, ${ls.length} total</span>` : '';
    return `<pre class="tp">${tesc(ls.slice(0, 10).join('\n'))}</pre>${total}`;
  }
  if (name === 'read') {
    // A read of an image shows the picture itself — TUI parity (the tool
    // block renders it inline, no need to expand). The text note alone
    // ("Read image file [image/png]") told the user nothing.
    return toolImagesHtml(item);
  }
  if (name === 'grep' || name === 'find' || name === 'ls') {
    if (!out.trim()) return '';
    const max = 8;
    let ls = linesOf(out);
    const skip = ls.length - max;
    let head = skip > 0 ? `<div class="tp-hint">…前面 ${skip} 行</div>` : '';
    if (skip > 0) ls = ls.slice(-max);
    return head + `<pre class="tp">${tesc(ls.join('\n'))}</pre>`;
  }
  // generic fallback: first 10 lines of output
  if (!out.trim()) return '';
  const ls = linesOf(out);
  return `<pre class="tp">${tesc(ls.slice(0, 10).join('\n'))}</pre>${ls.length > 10 ? '<div class="tp-hint">…</div>' : ''}`;
}

