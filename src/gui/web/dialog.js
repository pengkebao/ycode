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
// promptDialog(opts) resolves the entered string, or null when cancelled.
// Same styled modal as confirmDialog, with an <input> between message and
// actions (Enter confirms, Esc cancels — native <dialog> handles both).
//   { title, message, value (initial), placeholder, okText, icon,
//     select (select the initial value: rename wants the stem edited whole) }
export function promptDialog(opts) {
  const dlg = document.getElementById('confirm-dialog');
  const icon = document.getElementById('confirm-icon');
  const title = document.getElementById('confirm-title');
  const body = document.getElementById('confirm-body');
  const meta = document.getElementById('confirm-meta');
  const ok = document.getElementById('confirm-ok');
  const cancel = document.getElementById('confirm-cancel');
  const actions = ok.parentElement;
  dlg.classList.remove('danger');
  icon.textContent = opts.icon || '✎';
  title.textContent = opts.title || '输入';
  body.innerHTML = opts.message || '';
  ok.textContent = opts.okText || '确定';
  ok.classList.remove('solid');
  meta.hidden = true;
  // The input: created per call, removed on close (the dialog element is
  // shared with confirmDialog, which must not see it).
  const input = document.createElement('input');
  input.className = 'modal-input';
  input.value = opts.value || '';
  if (opts.placeholder) input.placeholder = opts.placeholder;
  body.after(input);
  return new Promise((resolve) => {
    let done = false;
    const finish = (val) => {
      if (done) return;
      done = true;
      input.remove();
      dlg.close();
      // iOS Safari quirk: after showModal()+close(), touch scrolling on the
      // page can stay dead until something re-anchors the interaction.
      // Blurring the (now-detached) input and returning focus to <body>
      // re-arms the touch router — the file list scrolled fine again.
      if (document.activeElement && document.activeElement !== document.body) {
        document.activeElement.blur();
      }
      document.body.focus();
      resolve(val);
    };
    ok.onclick = () => finish(input.value.trim() || null);
    cancel.onclick = () => finish(null);
    dlg.oncancel = (e) => { e.preventDefault(); finish(null); };   // Esc
    dlg.onclick = (e) => { if (e.target === dlg) finish(null); };  // backdrop
    input.onkeydown = (e) => {
      if (e.key === 'Enter') { e.preventDefault(); finish(input.value.trim() || null); }
    };
    dlg.showModal();
    input.focus();
    if (opts.select !== false && opts.value) {
      // Rename UX: select the stem (before the last dot) so typing replaces
      // the name but the extension stays — the common edit.
      const v = opts.value;
      const dot = v.lastIndexOf('.');
      input.setSelectionRange(0, dot > 0 ? dot : v.length);
    }
  });
}
