// Minimal markdown → safe HTML. Escapes everything first, then applies a
// small set of block and inline rules. No raw HTML ever passes through.
//
// Supported block syntax: fenced code (``` with language tag), headings,
// unordered/ordered lists (NESTED, by indent), task lists (- [ ]/- [x]),
// blockquotes (> , with lazy continuation), thematic breaks (--- *** ___),
// GFM tables. Inline: `code`, **bold**, *italic*, ~~strike~~, links, and
// bare-www autolinks. Everything is escaped before rules apply, so raw
// HTML/JS in the source can never reach the DOM.

export function renderMarkdown(src) {
  const lines = src.replace(/\r\n?/g, '\n').split('\n');
  const out = [];
  let i = 0;
  let para = [];

  const flushPara = () => {
    if (!para.length) return;
    out.push(`<p>${inline(para.join(' '))}</p>`);
    para = [];
  };

  // List parser: runs on a SLICE of lines starting at the first list item,
  // collects nested items by indent into a tree, returns [html, nextIndex].
  // A list ends at a blank line followed by a non-indented, non-list line,
  // or at any non-indented non-list line directly.
  const parseList = (start, baseIndent) => {
    const ordered = /^\s*\d+\./.test(lines[start]);
    // items[i] = {task, html, children}; children are sub-items whose
    // marker indent is deeper than their parent's.
    const parseItems = (from, minIndent) => {
      const items = [];
      let j = from;
      while (j < lines.length) {
        const raw = lines[j];
        if (raw.trim() === '') {
          // Blank inside a list: an indented/list line after it continues
          // (loose list); anything else closes this level.
          const nxt = lines[j + 1];
          if (nxt !== undefined && (nxt.trim() === '' || indentOf(nxt) > minIndent || /^\s*(?:[-*+]|\d+\.)\s/.test(nxt))) { j++; continue; }
          break;
        }
        const m = raw.match(/^(\s*)([-*+]|\d+\.)\s+(.*)$/);
        const ind = indentOf(raw);
        if (!m || ind < minIndent) break; // dedented non-list line ends the level
        if (ind > minIndent) {
          // Deeper marker: hand the rest to a recursive level that hangs off
          // the PREVIOUS item's children.
          if (items.length) {
            const [kids, next] = parseItems(j, ind);
            items[items.length - 1].children.push(...kids);
            j = next;
            continue;
          }
          break; // deeper marker with no parent item — malformed, stop
        }
        // Same-level item.
        const task = m[3].match(/^\[([ xX])\]\s+(.*)$/);
        items.push({
          task: task ? (task[1].toLowerCase() === 'x' ? 'x' : ' ') : null,
          html: inline(task ? task[2] : m[3]),
          children: [],
        });
        j++;
      }
      return [items, j];
    };
    const [items, next] = parseItems(start, baseIndent);
    const render = (its, top) => {
      const anyTask = its.some((it) => it.task != null);
      const lis = its.map((it) => {
        const head = it.task != null
          ? `<input type="checkbox" disabled${it.task === 'x' ? ' checked' : ''}> `
          : '';
        const kids = it.children.length ? render(it.children, false) : '';
        return `<li>${head}${it.html}${kids}</li>`;
      });
      const tag = top && ordered ? 'ol' : 'ul';
      return `<${tag}${anyTask ? ' class="tasklist"' : ''}>${lis.join('')}</${tag}>`;
    };
    return [render(items, true), next];
  };

  const indentOf = (s) => {
    const m = s.match(/^[ \t]*/);
    let n = 0;
    for (const ch of m[0]) n += ch === '\t' ? 4 : 1;
    return n;
  };

  while (i < lines.length) {
    const line = lines[i];

    // fenced code
    const fence = line.match(/^```(\w*)\s*$/);
    if (fence) {
      flushPara();
      const lang = fence[1];
      const code = [];
      i++;
      while (i < lines.length && !/^```\s*$/.test(lines[i])) code.push(lines[i++]);
      i++; // closing fence (may be missing while streaming — safe: code runs to end)
      const escaped = esc(code.join('\n'));
      const copy = `<button class="copy-code" type="button" aria-label="复制代码">复制</button>`;
      // Long code blocks fold by default (pi TUI keeps scrollback compact);
      // short ones render open. The caret on the fold button points down
      // while OPEN and right while COLLAPSED so the state is unambiguous.
      const n = code.length;
      const folded = n > 25;
      out.push(`<pre data-lang="${esc(lang)}" data-folded="${folded ? '1' : '0'}"><code>${escaped}</code>${copy}${folded ? `<button class="code-fold" type="button" aria-expanded="false">展开（${n} 行）</button>` : ''}</pre>`);
      continue;
    }

    // heading
    const h = line.match(/^(#{1,6})\s+(.*)$/);
    if (h) {
      flushPara();
      out.push(`<h${h[1].length}>${inline(h[2])}</h${h[1].length}>`);
      i++;
      continue;
    }

    // thematic break: --- *** ___ (3+, spaces allowed) — BEFORE list parsing
    // so "---" doesn't need a space-after-marker disambiguation.
    if (/^\s*(?:-{3,}|\*{3,}|_{3,})\s*$/.test(line)) {
      flushPara();
      out.push('<hr>');
      i++;
      continue;
    }

    // blockquote: consecutive ">" lines (lazy continuation joins them), one
    // level deep — nested "> >" renders as nested quotes via recursion.
    if (/^\s*>/.test(line)) {
      flushPara();
      const quote = [];
      while (i < lines.length && /^\s*>/.test(lines[i])) {
        quote.push(lines[i].replace(/^\s*>\s?/, ''));
        i++;
      }
      // Recurse for nesting: a quote body that itself starts with ">" becomes
      // a nested blockquote through renderMarkdown's own block loop.
      out.push(`<blockquote>${renderMarkdown(quote.join('\n'))}</blockquote>`);
      continue;
    }

    // list (unordered / ordered, NESTED, with GFM task items)
    const li0 = line.match(/^(\s*)([-*+]|\d+\.)\s+(.*)$/);
    if (li0) {
      flushPara();
      const baseIndent = indentOf(line);
      const [html, next] = parseList(i, baseIndent);
      out.push(html);
      i = next;
      continue;
    }

    // table (GFM): a header row, a |---|---| separator, then body rows.
    if (/^\s*\|.*\|\s*$/.test(line) && i + 1 < lines.length && /^\s*\|[\s:|-]+\|?\s*$/.test(lines[i + 1])) {
      flushPara();
      const cells = (row) => row.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => c.trim());
      const header = cells(line);
      i += 2; // header + separator
      const body = [];
      while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) body.push(cells(lines[i++]));
      const th = header.map((c) => `<th>${inline(c)}</th>`).join('');
      const trs = body.map((r) => `<tr>${r.map((c) => `<td>${inline(c)}</td>`).join('')}</tr>`).join('');
      // Column count mismatch (ragged rows): pad/truncate is unnecessary —
      // browsers render short rows fine and extra cells overflow visibly.
      out.push(`<div class="tbl-wrap"><table><thead><tr>${th}</tr></thead><tbody>${trs}</tbody></table></div>`);
      continue;
    }

    // blank
    if (line.trim() === '') {
      flushPara();
      i++;
      continue;
    }

    para.push(line.trim());
    i++;
  }
  flushPara();
  return out.join('');
}

function inline(s) {
  // code spans first so their content is not further formatted
  const parts = [];
  let rest = s;
  while (true) {
    const m = rest.match(/`([^`]+)`/);
    if (!m) break;
    parts.push(fmt(rest.slice(0, m.index)));
    parts.push(`<code>${esc(m[1])}</code>`);
    rest = rest.slice(m.index + m[0].length);
  }
  parts.push(fmt(rest));
  return parts.join('');
}

function fmt(s) {
  // Bold first; then italic only where the asterisks are not part of a
  // bold pair (the lookbehind/ahead keep `**x**` from becoming `<em>*x</em>`).
  return esc(s)
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|[^*\w])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![*\w])/g, '$1<em>$2</em>')
    .replace(/~~([^~\n]+)~~/g, '<del>$1</del>')
    .replace(/\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>')
    // bare www./https URLs → links (no scheme-required form second, so
    // markdown links above are already consumed and never double-matched)
    .replace(/(^|[\s(])((?:https?:\/\/|www\.)[^\s<>()]+[^\s<>().,;:!?'"）】》])/g,
      (m0, pre, url) => `${pre}<a href="${url.startsWith('www.') ? 'https://' + url : url}" target="_blank" rel="noopener">${url}</a>`);
}

function esc(s) {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}
