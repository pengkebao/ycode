// Shared confirm dialog + HTML escape. Extracted from app.js so the settings
// page (a separate ES module that cannot import app.js — app.js imports
// settings.js, the reverse would be a cycle) can use the SAME styled dialog
// instead of window.confirm().
//
// confirmDialog(opts) resolves true when the user confirmed. `opts`:
//   { title, message (may contain <b>…</b>), okText, danger, icon (a glyph
//     for the chip), meta ([{k,v}] rows shown under the message, e.g. the
//     file path being removed) }

export function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

export function confirmDialog(opts) {
  const dlg = document.getElementById('confirm-dialog');
  const icon = document.getElementById('confirm-icon');
  const title = document.getElementById('confirm-title');
  const body = document.getElementById('confirm-body');
  const meta = document.getElementById('confirm-meta');
  const ok = document.getElementById('confirm-ok');
  const cancel = document.getElementById('confirm-cancel');
  dlg.classList.toggle('danger', !!opts.danger);
  icon.textContent = opts.icon || (opts.danger ? '!' : '?');
  title.textContent = opts.title || '确认';
  body.innerHTML = opts.message || '';
  ok.textContent = opts.okText || '确定';
  ok.classList.toggle('solid', !!opts.danger);
  if (opts.meta?.length) {
    meta.hidden = false;
    meta.textContent = '';
    for (const row of opts.meta) {
      const d = document.createElement('div');
      const k = document.createElement('span'); k.className = 'k'; k.textContent = row.k + '  ';
      const v = document.createElement('span'); v.className = 'v'; v.textContent = row.v;
      d.appendChild(k); d.appendChild(v); meta.appendChild(d);
    }
  } else meta.hidden = true;
  return new Promise((resolve) => {
    let done = false;
    const finish = (val) => { if (done) return; done = true; dlg.close(); resolve(val); };
    ok.onclick = () => finish(true);
    cancel.onclick = () => finish(false);
    dlg.oncancel = (e) => { e.preventDefault(); finish(false); };   // Esc
    dlg.onclick = (e) => { if (e.target === dlg) finish(false); };  // backdrop
    dlg.showModal();
    ok.focus();
  });
}