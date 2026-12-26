// ycode site — terminal demo playback + copy buttons + version badge.
// No dependencies. The demo re-enacts a real session (frames captured from
// the TUI with a pty) so the hero shows the product, not an illustration.

(function () {
  'use strict';

  // ---- copy buttons -------------------------------------------------------
  document.querySelectorAll('[data-copy]').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var text = btn.getAttribute('data-copy');
      var done = function () {
        var old = btn.textContent;
        btn.textContent = '已复制';
        btn.classList.add('copied');
        setTimeout(function () { btn.textContent = old; btn.classList.remove('copied'); }, 1400);
      };
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(done, function () { fallback(text, done); });
      } else {
        fallback(text, done);
      }
    });
  });
  function fallback(text, done) {
    var ta = document.createElement('textarea');
    ta.value = text; ta.setAttribute('readonly', '');
    ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    try { document.execCommand('copy'); done(); } catch (e) { /* ignore */ }
    document.body.removeChild(ta);
  }

  // ---- version badge ------------------------------------------------------
  var ver = document.getElementById('ver');
  if (ver) {
    fetch('dl/latest/version.txt', { cache: 'no-store' })
      .then(function (r) { return r.ok ? r.text() : ''; })
      .then(function (t) {
        var v = t.trim().split(/\s+/);
        if (!v[0]) return;
        ver.textContent = 'v' + v[0] + (v[1] ? ' (' + v[1] + ')' : '');
        // Rewrite dl/latest/ links to the pinned version so a visitor who
        // clicks minutes after a release still gets the version they read.
        var pin = v[0];
        document.querySelectorAll('#dl-table a[href^="dl/latest/"]').forEach(function (a) {
          a.href = a.href.replace('dl/latest/', 'dl/' + pin + '/');
        });
        // Keep the demo's banner on the released version (the static script
        // seed lags behind releases; noscript keeps the real one).
        window.__ycodeDemoVersion = pin;
        var first = document.querySelector('#demo-body .g');
        if (first && /^YCODE\s+v/.test(first.textContent)) {
          var updated = 'YCODE  v' + pin + '\n';
          first.textContent = updated;
          first.dataset.full = updated;
        }
      })
      .catch(function () { /* offline / file:// — leave "—" */ });
  }

  // ---- terminal demo ------------------------------------------------------
  var body = document.getElementById('demo-body');
  if (!body) return;
  var reduce = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  // Script: sequence of {t: ms delay from previous, s: text, c: class,
  // type: chars-per-tick for typed segments}. Faithful to the TUI:
  //   · user message — pi userMessageBg #213b49, every row full-width bg
  //   · tool block  — pi toolSuccessBg #254131, padded header/output rows
  //   · Took line   — muted, outside the block
  // The bottom (Working border / input box / cwd / status line) is the
  // persistent .term-foot in index.html, not part of the playback.
  var script = [
    { t: 0,    s: 'YCODE  v0.5.14\n', c: 'g' },
    { t: 0,    s: 'esc interrupt · ctrl+c/ctrl+d clear/exit · / commands · ! bash · ctrl+o more\n\n', c: 'k' },

    // pi user block: blank row, text rows, blank row — all on userMessageBg.
    { t: 600,  s: '\n', c: 'u' },
    { t: 0,    s: ' 看看这个项目有几个 .zig 文件，一句话总结', c: 'u', type: 22 },
    { t: 0,    s: '\n\n', c: 'u' },

    // Tool 1 — green block (header + output rows), Took outside.
    { t: 900,  s: ' ', c: 'tb' },
    { t: 0,    s: ' $ find . -name \'*.zig\' -not -path \'./.zig-cache/*\' | wc -l', c: 'tb', cls: 'tt' },
    { t: 300,  s: ' 90', c: 'tb', cls: 'to' },
    { t: 0,    s: ' ', c: 'tb' },
    { t: 100,  s: ' Took 0.0s\n\n', c: 'tg' },

    // Tool 2.
    { t: 700,  s: ' ', c: 'tb' },
    { t: 0,    s: ' $ ls src', c: 'tb', cls: 'tt' },
    { t: 400,  s: ' ai  core  platform.zig  tools  ui', c: 'tb', cls: 'to' },
    { t: 0,    s: ' ', c: 'tb' },
    { t: 100,  s: ' Took 0.0s\n\n', c: 'tg' },

    // Assistant reply (typed), then a blinking cursor where the model is
    // still writing — the Working spinner in the foot keeps turning.
    { t: 800,  s: '这个仓库有 ', c: 'a', type: 14 },
    { t: 0,    s: '90 个 .zig 文件', c: 'g', type: 14 },
    { t: 0,    s: '，是一个纯 Zig 从零实现的终端编码智能体。特点是零第三方依赖、单二进制、跨平台，内置跨会话记忆、子代理、目标循环与检查点回滚。', c: 'a', type: 10 },

    { t: 1400, s: '▊', c: 'c', cursor: true }
  ];

  // Render: build the final DOM once as spans, then reveal characters.
  var spans = [];
  script.forEach(function (ev) {
    var sp = document.createElement('span');
    sp.className = ev.c + (ev.cls ? ' ' + ev.cls : '');
    if (ev.cursor) { sp.className = 'c'; sp.textContent = ' '; spans.push(sp); return; }
    sp.textContent = ev.s;
    sp.dataset.full = ev.s;
    sp.textContent = ev.type ? '' : ev.s;   // typed segments start empty
    body.appendChild(sp);
    spans.push(sp);
  });

  if (reduce) {
    // Static: show the finished frame, no cursor blink (CSS handles that too).
    spans.forEach(function (sp) { if (sp.dataset.full !== undefined) sp.textContent = sp.dataset.full; });
    return;
  }

  // Playback clock: each event has a delay from the previous one; typed
  // segments then reveal at ~type chars per 100ms. Content scrolls with
  // the newest line (fixed-height body + persistent footer).
  var i = 0, timer = null;
  function scrollToEnd() { body.scrollTop = body.scrollHeight; }
  function schedule() {
    if (i >= script.length) {
      // Hold the final frame for a while, then restart.
      timer = setTimeout(function () {
        spans.forEach(function (sp) { if (sp.dataset.full !== undefined) sp.textContent = ''; if (sp.classList.contains('c')) sp.style.display = 'none'; });
        i = 0;
        spans.forEach(function (sp) { if (sp.dataset.full === undefined && !sp.classList.contains('c')) sp.style.display = ''; });
        schedule();
      }, 6000);
      return;
    }
    var ev = script[i], sp = spans[i];
    i++;
    timer = setTimeout(function () {
      if (ev.type) {
        var full = ev.s, n = 0;
        (function tick() {
          n = Math.min(full.length, n + Math.max(1, Math.round(ev.type / 6)));
          sp.textContent = full.slice(0, n);
          scrollToEnd();
          if (n < full.length) { timer = setTimeout(tick, 40); } else { sp.dataset.full = full; schedule(); }
        })();
      } else {
        sp.textContent = ev.s;
        if (ev.cursor) sp.style.display = '';
        scrollToEnd();
        schedule();
      }
    }, ev.t);
  }

  // Working spinner: the TUI advances a frame every 80ms (spinnerLoop) —
  // same cadence here so the border feels identical.
  var SPIN = ['\u280b', '\u2819', '\u2839', '\u2838', '\u283c', '\u2834', '\u2826', '\u2827', '\u2807', '\u280f'];
  var spinEl = document.getElementById('demo-spin');
  var spinTimer = null;
  function spinStart() {
    if (!spinEl || spinTimer) return;
    var f = 0;
    spinTimer = setInterval(function () {
      f = (f + 1) % SPIN.length;
      spinEl.textContent = SPIN[f];
    }, 80);
  }
  function spinStop() { clearInterval(spinTimer); spinTimer = null; if (spinEl) spinEl.textContent = SPIN[0]; }

  // Start when the terminal scrolls into view (or immediately if visible).
  var started = false;
  function start() { if (started) return; started = true; spinStart(); schedule(); }
  if ('IntersectionObserver' in window) {
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { if (e.isIntersecting) { start(); io.disconnect(); } });
    }, { threshold: 0.3 });
    io.observe(body);
  } else {
    start();
  }
  // Pause while the tab is hidden so the loop never races.
  document.addEventListener('visibilitychange', function () {
    if (document.hidden) { clearTimeout(timer); spinStop(); }
    else if (started) { spinStart(); schedule(); }
  });
})();
