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

  // Script: sequence of {t: cumulative ms, s: text, c: class}. Reproduces
  // the actual TUI: user bubble, tool block with elapsed timer, assistant
  // reply, status line, footer. Classes match style.css (.u .a .t .o .g .k).
  var COLS = 86;
  var script = [
    { t: 0,    s: 'YCODE  v0.5.11\n', c: 'g' },
    { t: 0,    s: 'esc interrupt · ctrl+c/ctrl+d clear/exit · / commands · ! bash · ctrl+o more\n\n', c: 'k' },

    // pi's user block: no border — a blank row, the text rows, a blank
    // row, every row on the user background, full width.
    { t: 600,  s: '\n', c: 'u' },
    { t: 0,    s: ' 看看这个项目有几个 .zig 文件，一句话总结', c: 'u', type: 22 },
    { t: 0,    s: '\n\n', c: 'u' },

    { t: 900,  s: ' $ find . -name \'*.zig\' -not -path \'./.zig-cache/*\' | wc -l\n', c: 't' },
    { t: 1200, s: ' 90\n', c: 'o' },
    { t: 0,    s: ' Took 0.0s\n\n', c: 'g' },

    { t: 700,  s: ' $ ls src\n', c: 't' },
    { t: 1000, s: ' ai  core  platform.zig  tools  ui\n', c: 'o' },
    { t: 0,    s: ' Took 0.0s\n\n', c: 'g' },

    { t: 800,  s: '这个仓库有 ', c: 'a', type: 14 },
    { t: 0,    s: '90 个 .zig 文件', c: 'g', type: 14 },
    { t: 0,    s: '，是一个纯 Zig 从零实现的终端编码智能体。特点是零第三方依赖、单二进制、跨平台，内置跨会话记忆、子代理、目标循环与检查点回滚。', c: 'a', type: 10 },

    { t: 1400, s: '\n\n── ⠋ Working ──────────────────────────────────────────────\n', c: 'k' },
    { t: 1200, s: '\n~/Projects/rpi-zig (main)\n', c: 'k' },
    { t: 0,    s: '↑5.5k ↓162 R8.7k CH90.8% 0.5%/1.0M (auto)        (GLM) glm-5.3-flash • thinking off\n', c: 'k' },
    { t: 1800, s: '▊', c: 'c', cursor: true }
  ];

  // Render: build the final DOM once as spans, then reveal characters.
  var spans = [];
  script.forEach(function (ev) {
    var sp = document.createElement('span');
    if (ev.c) sp.className = ev.c;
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
  // segments then reveal at ~type chars per 100ms.
  var i = 0, timer = null;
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
          if (n < full.length) { timer = setTimeout(tick, 40); } else { sp.dataset.full = full; schedule(); }
        })();
      } else {
        sp.textContent = ev.s;
        if (ev.cursor) sp.style.display = '';
        schedule();
      }
    }, ev.t);
  }

  // Start when the terminal scrolls into view (or immediately if visible).
  var started = false;
  function start() { if (started) return; started = true; schedule(); }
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
    if (document.hidden) { clearTimeout(timer); } else if (started) { schedule(); }
  });
})();
