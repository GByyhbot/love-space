// Sandboxed HPP 1.0 single-file plugin runner using only Node.js built-ins.
// Communicates with Python host (app/hpp_host.py) via newline-delimited JSON-RPC.
import vm from 'node:vm';
import crypto from 'node:crypto';
import fs from 'node:fs';
import readline from 'node:readline';

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
const pendingRpc = new Map();
let rpcSeq = 0;
let initResolve = null;

function sendLine(obj) {
  process.stdout.write(JSON.stringify(obj) + '\n');
}

rl.on('line', (line) => {
  if (!line) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  if (msg && msg.rpc_res !== undefined) {
    const entry = pendingRpc.get(msg.rpc_res);
    if (entry) {
      pendingRpc.delete(msg.rpc_res);
      if (msg.ok) entry.resolve(msg.result);
      else entry.reject(msg.error || { code: 'HOST_ERROR', message: 'RPC failed' });
    }
    return;
  }
  if (initResolve) {
    const fn = initResolve;
    initResolve = null;
    fn(msg);
  }
});

function callRpc(method, payload) {
  const id = ++rpcSeq;
  return new Promise((resolve, reject) => {
    pendingRpc.set(id, { resolve, reject });
    sendLine({ rpc: method, id, ...payload });
  });
}

// ── ESM export transform (no external bundler, handles strings/comments/regex safely) ──
function transformPluginModule(source) {
  let code = String(source || '');
  if (code.charCodeAt(0) === 0xfeff) code = code.slice(1);
  const out = [];
  let i = 0;
  const n = code.length;
  let braceDepth = 0;
  let parenDepth = 0;
  let bracketDepth = 0;
  let canRegex = true;

  const isIdentStart = (c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c === '_' || c === '$';
  const isIdentPart = (c) => isIdentStart(c) || (c >= '0' && c <= '9');

  function readString(quote, start) {
    let j = start + 1;
    while (j < n) {
      const ch = code[j];
      if (ch === '\\') { j += 2; continue; }
      if (ch === quote) { j++; break; }
      j++;
    }
    return j;
  }

  function readRegex(start) {
    let j = start + 1;
    let inClass = false;
    while (j < n) {
      const ch = code[j];
      if (ch === '\\') { j += 2; continue; }
      if (ch === '[') inClass = true;
      else if (ch === ']' && inClass) inClass = false;
      else if (ch === '/' && !inClass) {
        j++;
        while (j < n && /[a-z]/i.test(code[j])) j++;
        break;
      } else if (ch === '\n' || ch === '\r') {
        break;
      }
      j++;
    }
    return j;
  }

  function readTemplate(start) {
    let j = start + 1;
    while (j < n) {
      const ch = code[j];
      if (ch === '\\') { j += 2; continue; }
      if (ch === '`') { j++; break; }
      if (ch === '$' && code[j + 1] === '{') {
        j += 2;
        let d = 1;
        let subCanRegex = true;
        while (j < n && d > 0) {
          const c2 = code[j];
          if (c2 === '\\') { j += 2; continue; }
          if (c2 === '/' && code[j + 1] === '/') {
            const end = code.indexOf('\n', j);
            j = end < 0 ? n : end + 1;
            continue;
          }
          if (c2 === '/' && code[j + 1] === '*') {
            const end = code.indexOf('*/', j + 2);
            j = end < 0 ? n : end + 2;
            continue;
          }
          if (c2 === '/' && subCanRegex) {
            j = readRegex(j);
            subCanRegex = false;
            continue;
          }
          if (c2 === "'" || c2 === '"') {
            j = readString(c2, j);
            subCanRegex = false;
            continue;
          }
          if (c2 === '`') {
            j = readTemplate(j);
            subCanRegex = false;
            continue;
          }
          if (c2 === '{') { d++; subCanRegex = true; }
          else if (c2 === '}') { d--; subCanRegex = false; }
          else if (!/\s/.test(c2)) {
            subCanRegex = '([,;:=!&|?~+-*%^<>'.includes(c2);
          }
          j++;
        }
        continue;
      }
      j++;
    }
    return j;
  }

  const REGEX_PRE_WORDS = new Set([
    'return', 'typeof', 'void', 'delete', 'throw', 'case',
    'in', 'of', 'instanceof', 'await', 'yield', 'new', 'else',
  ]);

  outer: while (i < n) {
    const ch = code[i];
    if (ch === '/' && code[i + 1] === '/') {
      const end = code.indexOf('\n', i);
      const next = end < 0 ? n : end + 1;
      out.push(code.slice(i, next));
      i = next;
      continue;
    }
    if (ch === '/' && code[i + 1] === '*') {
      const end = code.indexOf('*/', i + 2);
      const next = end < 0 ? n : end + 2;
      out.push(code.slice(i, next));
      i = next;
      continue;
    }
    if (ch === '/' && canRegex) {
      const next = readRegex(i);
      out.push(code.slice(i, next));
      i = next;
      canRegex = false;
      continue;
    }
    if (ch === "'" || ch === '"') {
      const next = readString(ch, i);
      out.push(code.slice(i, next));
      i = next;
      canRegex = false;
      continue;
    }
    if (ch === '`') {
      const next = readTemplate(i);
      out.push(code.slice(i, next));
      i = next;
      canRegex = false;
      continue;
    }
    if (ch === '{') { braceDepth++; out.push(ch); i++; canRegex = true; continue; }
    if (ch === '}') { if (braceDepth > 0) braceDepth--; out.push(ch); i++; canRegex = true; continue; }
    if (ch === '(') { parenDepth++; out.push(ch); i++; canRegex = true; continue; }
    if (ch === ')') { if (parenDepth > 0) parenDepth--; out.push(ch); i++; canRegex = false; continue; }
    if (ch === '[') { bracketDepth++; out.push(ch); i++; canRegex = true; continue; }
    if (ch === ']') { if (bracketDepth > 0) bracketDepth--; out.push(ch); i++; canRegex = false; continue; }

    if (braceDepth === 0 && parenDepth === 0 && bracketDepth === 0 &&
        code.startsWith('export', i) &&
        (i === 0 || !isIdentPart(code[i - 1])) &&
        !isIdentPart(code[i + 6] || '')) {
      let j = i + 6;
      while (j < n && /\s/.test(code[j])) j++;
      if (code.startsWith('default', j) && !isIdentPart(code[j + 7] || '')) {
        out.push('__exports.default = ');
        i = j + 7;
        while (i < n && /[ \t]/.test(code[i])) i++;
        canRegex = true;
        continue outer;
      }
      for (const kw of ['const', 'let', 'var']) {
        if (code.startsWith(kw, j) && !isIdentPart(code[j + kw.length] || '')) {
          let k = j + kw.length;
          while (k < n && /\s/.test(code[k])) k++;
          let nameEnd = k;
          while (nameEnd < n && isIdentPart(code[nameEnd])) nameEnd++;
          const varName = code.slice(k, nameEnd);
          let eq = nameEnd;
          while (eq < n && /\s/.test(code[eq])) eq++;
          if (varName && code[eq] === '=') {
            out.push(`${kw} ${varName} = __exports.${varName} =`);
            i = eq + 1;
            canRegex = true;
            continue outer;
          }
        }
      }
      if (code.startsWith('async', j) && !isIdentPart(code[j + 5] || '')) {
        let k = j + 5;
        while (k < n && /\s/.test(code[k])) k++;
        if (code.startsWith('function', k) && !isIdentPart(code[k + 8] || '')) {
          let m = k + 8;
          while (m < n && /\s/.test(code[m])) m++;
          let nameEnd = m;
          while (nameEnd < n && isIdentPart(code[nameEnd])) nameEnd++;
          const fnName = code.slice(m, nameEnd);
          if (fnName) {
            out.push(`__exports.${fnName} = async function ${fnName}`);
            i = nameEnd;
            canRegex = false;
            continue outer;
          }
        }
      }
      if (code.startsWith('function', j) && !isIdentPart(code[j + 8] || '')) {
        let m = j + 8;
        while (m < n && /\s/.test(code[m])) m++;
        let nameEnd = m;
        while (nameEnd < n && isIdentPart(code[nameEnd])) nameEnd++;
        const fnName = code.slice(m, nameEnd);
        if (fnName) {
          out.push(`__exports.${fnName} = function ${fnName}`);
          i = nameEnd;
          canRegex = false;
          continue outer;
        }
      }
    }

    if (isIdentStart(ch)) {
      let end = i + 1;
      while (end < n && isIdentPart(code[end])) end++;
      const word = code.slice(i, end);
      out.push(word);
      i = end;
      canRegex = REGEX_PRE_WORDS.has(word);
      continue;
    }
    if (!/\s/.test(ch)) {
      if (ch === '=' && code[i + 1] === '>') {
        out.push('=>');
        i += 2;
        canRegex = true;
        continue;
      }
      canRegex = ',;:=!&|?~+-*%^<>'.includes(ch);
    }
    out.push(ch);
    i++;
  }
  return `"use strict";\nconst __exports = {};\n${out.join('')}\nreturn __exports;`;
}

// ── Minimal resilient HTML5 parser + CSS3/:has/:not selector engine ──
const VOID_TAGS = new Set([
  'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
  'link', 'meta', 'param', 'source', 'track', 'wbr',
]);
const RAW_TEXT_TAGS = new Set(['script', 'style', 'textarea', 'title']);
const AUTO_CLOSE_MAP = {
  li: new Set(['li']),
  dt: new Set(['dt', 'dd']),
  dd: new Set(['dt', 'dd']),
  p: new Set(['p', 'div', 'section', 'article', 'aside', 'header', 'footer', 'nav', 'ul', 'ol', 'dl', 'table', 'blockquote', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6']),
  tr: new Set(['tr']),
  td: new Set(['td', 'th', 'tr']),
  th: new Set(['td', 'th', 'tr']),
  option: new Set(['option', 'optgroup']),
};

const NAMED_ENTITIES = {
  amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: '\u00a0',
  hellip: '…', mdash: '—', ndash: '–', lsquo: '‘', rsquo: '’',
  ldquo: '“', rdquo: '”', copy: '©', reg: '®', trade: '™', middot: '·',
};

function decodeEntities(str) {
  if (!str || str.indexOf('&') < 0) return str || '';
  return str.replace(/&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]+);/g, (full, ent) => {
    if (ent[0] === '#') {
      const cp = ent[1] === 'x' || ent[1] === 'X'
        ? parseInt(ent.slice(2), 16)
        : parseInt(ent.slice(1), 10);
      if (Number.isFinite(cp) && cp > 0 && cp <= 0x10ffff) {
        try { return String.fromCodePoint(cp); } catch { return full; }
      }
      return full;
    }
    return Object.prototype.hasOwnProperty.call(NAMED_ENTITIES, ent) ? NAMED_ENTITIES[ent] : full;
  });
}

function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function parseAttributes(attrStr) {
  const attrs = {};
  const re = /([^\s=/>"']+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let m;
  while ((m = re.exec(attrStr)) !== null) {
    const key = m[1].toLowerCase();
    const rawVal = m[2] !== undefined ? m[2] : (m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : ''));
    if (!Object.prototype.hasOwnProperty.call(attrs, key)) {
      attrs[key] = decodeEntities(rawVal);
    }
  }
  return attrs;
}

function parseHtmlTree(html) {
  const src = String(html || '');
  const root = { type: 'element', tag: '#document', attrs: {}, children: [], parent: null };
  const stack = [root];
  let pos = 0;
  const len = src.length;

  const current = () => stack[stack.length - 1];

  while (pos < len) {
    const lt = src.indexOf('<', pos);
    if (lt < 0) {
      const txt = src.slice(pos);
      if (txt) current().children.push({ type: 'text', data: decodeEntities(txt), raw: txt, parent: current() });
      break;
    }
    if (lt > pos) {
      const txt = src.slice(pos, lt);
      current().children.push({ type: 'text', data: decodeEntities(txt), raw: txt, parent: current() });
    }
    if (src.startsWith('<!--', lt)) {
      const end = src.indexOf('-->', lt + 4);
      pos = end < 0 ? len : end + 3;
      continue;
    }
    if (src.startsWith('<!', lt) || src.startsWith('<?', lt)) {
      const end = src.indexOf('>', lt + 2);
      pos = end < 0 ? len : end + 1;
      continue;
    }
    if (src[lt + 1] === '/') {
      const gt = src.indexOf('>', lt + 2);
      if (gt < 0) { pos = len; break; }
      const tag = src.slice(lt + 2, gt).trim().toLowerCase().split(/\s/)[0];
      for (let k = stack.length - 1; k > 0; k--) {
        if (stack[k].tag === tag) {
          stack.length = k;
          break;
        }
      }
      pos = gt + 1;
      continue;
    }
    const nameMatch = src.slice(lt + 1).match(/^([a-zA-Z][a-zA-Z0-9:-]*)/);
    if (!nameMatch) {
      current().children.push({ type: 'text', data: '<', raw: '<', parent: current() });
      pos = lt + 1;
      continue;
    }
    const tag = nameMatch[1].toLowerCase();
    let j = lt + 1 + nameMatch[1].length;
    let quote = null;
    while (j < len) {
      const c = src[j];
      if (quote) {
        if (c === quote) quote = null;
      } else {
        if (c === '"' || c === "'") quote = c;
        else if (c === '>') break;
      }
      j++;
    }
    if (j >= len) { pos = len; break; }
    let attrChunk = src.slice(lt + 1 + nameMatch[1].length, j);
    const selfClosing = /\/\s*$/.test(attrChunk);
    if (selfClosing) attrChunk = attrChunk.replace(/\/\s*$/, '');
    const attrs = parseAttributes(attrChunk);
    pos = j + 1;

    const autoClose = AUTO_CLOSE_MAP[tag];
    if (autoClose && stack.length > 1 && autoClose.has(current().tag)) {
      stack.pop();
    }
    const node = { type: 'element', tag, attrs, children: [], parent: current() };
    current().children.push(node);

    if (RAW_TEXT_TAGS.has(tag) && !selfClosing) {
      const closeRe = new RegExp(`</${tag}\\s*>`, 'i');
      const rest = src.slice(pos);
      const m = closeRe.exec(rest);
      const rawEnd = m ? pos + m.index : len;
      const inner = src.slice(pos, rawEnd);
      if (inner) node.children.push({ type: 'text', data: tag === 'title' ? decodeEntities(inner) : inner, raw: inner, parent: node });
      pos = m ? pos + m.index + m[0].length : len;
    } else if (!VOID_TAGS.has(tag) && !selfClosing) {
      stack.push(node);
    }
  }
  return root;
}

// ── CSS Selector Parser & Matcher ──
function splitTopLevel(str, sep) {
  const parts = [];
  let start = 0, p = 0, b = 0, q = null;
  for (let i = 0; i < str.length; i++) {
    const c = str[i];
    if (q) { if (c === '\\') i++; else if (c === q) q = null; continue; }
    if (c === '"' || c === "'") { q = c; continue; }
    if (c === '(') p++;
    else if (c === ')' && p > 0) p--;
    else if (c === '[') b++;
    else if (c === ']' && b > 0) b--;
    else if (p === 0 && b === 0 && c === sep) {
      parts.push(str.slice(start, i));
      start = i + 1;
    }
  }
  parts.push(str.slice(start));
  return parts;
}

function parseSimpleSelector(raw) {
  let i = 0;
  const n = raw.length;
  const simple = { tag: null, id: null, classes: [], attrs: [], pseudos: [] };
  if (i < n && raw[i] === '*') { simple.tag = '*'; i++; }
  else if (i < n && /[a-zA-Z_-]/.test(raw[i])) {
    let j = i;
    while (j < n && /[a-zA-Z0-9_-]/.test(raw[j])) j++;
    simple.tag = raw.slice(i, j).toLowerCase();
    i = j;
  }
  while (i < n) {
    const ch = raw[i];
    if (ch === '#') {
      let j = i + 1;
      while (j < n && /[a-zA-Z0-9_-]/.test(raw[j])) j++;
      simple.id = raw.slice(i + 1, j);
      i = j;
    } else if (ch === '.') {
      let j = i + 1;
      while (j < n && /[a-zA-Z0-9_-]/.test(raw[j])) j++;
      simple.classes.push(raw.slice(i + 1, j));
      i = j;
    } else if (ch === '[') {
      let j = i + 1, q = null;
      while (j < n) {
        if (q) { if (raw[j] === '\\') j++; else if (raw[j] === q) q = null; }
        else if (raw[j] === '"' || raw[j] === "'") q = raw[j];
        else if (raw[j] === ']') break;
        j++;
      }
      const inside = raw.slice(i + 1, j).trim();
      const am = inside.match(/^([a-zA-Z0-9_:-]+)(?:\s*(=|\^=|\$=|\*=|~=|\|=)\s*(?:"([^"]*)"|'([^']*)'|([^\s\]]+))(?:\s+([iI]))?)?$/);
      if (am) {
        simple.attrs.push({
          name: am[1].toLowerCase(),
          op: am[2] || null,
          val: am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : (am[5] !== undefined ? am[5] : '')),
          ci: !!am[6],
        });
      }
      i = j + 1;
    } else if (ch === ':') {
      let j = i + 1;
      if (raw[j] === ':') j++;
      let nameEnd = j;
      while (nameEnd < n && /[a-zA-Z0-9_-]/.test(raw[nameEnd])) nameEnd++;
      const pname = raw.slice(j, nameEnd).toLowerCase();
      let parg = null;
      i = nameEnd;
      if (raw[i] === '(') {
        let k = i + 1, d = 1, q = null;
        while (k < n && d > 0) {
          if (q) { if (raw[k] === '\\') k++; else if (raw[k] === q) q = null; }
          else if (raw[k] === '"' || raw[k] === "'") q = raw[k];
          else if (raw[k] === '(') d++;
          else if (raw[k] === ')') d--;
          k++;
        }
        parg = raw.slice(i + 1, k - 1).trim();
        i = k;
      }
      simple.pseudos.push({ name: pname, arg: parg });
    } else {
      throw new Error('Invalid selector token near: ' + raw.slice(i));
    }
  }
  return simple;
}

function parseComplexSelector(raw) {
  const s = raw.trim();
  if (!s) throw new Error('Empty selector');
  const tokens = [];
  let i = 0, n = s.length;
  while (i < n) {
    while (i < n && /\s/.test(s[i])) i++;
    if (i >= n) break;
    if (s[i] === '>' || s[i] === '+' || s[i] === '~') {
      tokens.push({ comb: s[i] });
      i++;
      continue;
    }
    let start = i, p = 0, b = 0, q = null;
    while (i < n) {
      const c = s[i];
      if (q) { if (c === '\\') i++; else if (c === q) q = null; }
      else if (c === '"' || c === "'") q = c;
      else if (c === '(') p++;
      else if (c === ')' && p > 0) p--;
      else if (c === '[') b++;
      else if (c === ']' && b > 0) b--;
      else if (p === 0 && b === 0 && (/\s/.test(c) || c === '>' || c === '+' || c === '~')) break;
      i++;
    }
    const compound = parseSimpleSelector(s.slice(start, i));
    if (tokens.length > 0 && !tokens[tokens.length - 1].comb) {
      tokens.push({ comb: ' ' });
    }
    tokens.push({ compound });
  }
  return tokens;
}

function parseSelectorList(selector) {
  return splitTopLevel(String(selector || ''), ',').map(parseComplexSelector);
}

function matchNth(expr, idx1Based) {
  const s = expr.replace(/\s+/g, '').toLowerCase();
  if (s === 'odd') return idx1Based % 2 === 1;
  if (s === 'even') return idx1Based % 2 === 0;
  if (/^[+-]?\d+$/.test(s)) return idx1Based === Number(s);
  const m = s.match(/^([+-]?\d*)?n([+-]\d+)?$/);
  if (!m) return false;
  const a = m[1] === '' || m[1] === '+' ? 1 : (m[1] === '-' ? -1 : Number(m[1]));
  const b = m[2] ? Number(m[2]) : 0;
  if (a === 0) return idx1Based === b;
  const diff = idx1Based - b;
  return diff % a === 0 && diff / a >= 0;
}

function elemSiblings(node) {
  if (!node.parent) return [];
  return node.parent.children.filter((c) => c.type === 'element');
}

function matchesSimple(node, simple) {
  if (!node || node.type !== 'element' || node.tag === '#document') return false;
  if (simple.tag && simple.tag !== '*' && node.tag !== simple.tag) return false;
  if (simple.id && node.attrs.id !== simple.id) return false;
  if (simple.classes.length) {
    const cls = (node.attrs.class || '').trim().split(/\s+/).filter(Boolean);
    for (const c of simple.classes) {
      if (!cls.includes(c)) return false;
    }
  }
  for (const a of simple.attrs) {
    if (!Object.prototype.hasOwnProperty.call(node.attrs, a.name)) return false;
    if (a.op) {
      const actual = a.ci ? node.attrs[a.name].toLowerCase() : node.attrs[a.name];
      const expected = a.ci ? a.val.toLowerCase() : a.val;
      if (a.op === '=' && actual !== expected) return false;
      if (a.op === '^=' && (!expected || !actual.startsWith(expected))) return false;
      if (a.op === '$=' && (!expected || !actual.endsWith(expected))) return false;
      if (a.op === '*=' && (!expected || !actual.includes(expected))) return false;
      if (a.op === '~=' && (!expected || !actual.split(/\s+/).includes(expected))) return false;
      if (a.op === '|=' && actual !== expected && !actual.startsWith(expected + '-')) return false;
    }
  }
  for (const p of simple.pseudos) {
    if (p.name === 'first-child') {
      const sibs = elemSiblings(node);
      if (sibs[0] !== node) return false;
    } else if (p.name === 'last-child') {
      const sibs = elemSiblings(node);
      if (sibs[sibs.length - 1] !== node) return false;
    } else if (p.name === 'only-child') {
      const sibs = elemSiblings(node);
      if (sibs.length !== 1 || sibs[0] !== node) return false;
    } else if (p.name === 'nth-child') {
      const sibs = elemSiblings(node);
      if (!matchNth(p.arg || '', sibs.indexOf(node) + 1)) return false;
    } else if (p.name === 'first-of-type') {
      const sibs = elemSiblings(node).filter((s) => s.tag === node.tag);
      if (sibs[0] !== node) return false;
    } else if (p.name === 'last-of-type') {
      const sibs = elemSiblings(node).filter((s) => s.tag === node.tag);
      if (sibs[sibs.length - 1] !== node) return false;
    } else if (p.name === 'empty') {
      if (node.children.some((c) => c.type === 'element' || (c.type === 'text' && c.data.length > 0))) return false;
    } else if (p.name === 'not') {
      const list = parseSelectorList(p.arg || '');
      if (list.some((seq) => matchesComplex(node, seq))) return false;
    } else if (p.name === 'has') {
      const sub = (p.arg || '').trim();
      const direct = sub.startsWith('>');
      const list = parseSelectorList(direct ? sub.slice(1).trim() : sub);
      const pool = direct ? node.children.filter((c) => c.type === 'element') : collectDescendants(node);
      if (!pool.some((d) => list.some((seq) => matchesComplex(d, seq, direct ? node : null)))) return false;
    }
  }
  return true;
}

function matchesComplex(node, tokens, scopeRoot = null) {
  let idx = tokens.length - 1;
  if (idx < 0) return false;
  if (!matchesSimple(node, tokens[idx].compound)) return false;
  let cur = node;
  idx--;
  while (idx >= 0) {
    const comb = tokens[idx].comb;
    const prevComp = tokens[idx - 1].compound;
    idx -= 2;
    if (comb === '>') {
      cur = cur.parent;
      if (!cur || (scopeRoot && cur === scopeRoot && idx >= 0) || !matchesSimple(cur, prevComp)) return false;
    } else if (comb === ' ') {
      let anc = cur.parent;
      let hit = null;
      while (anc && anc !== scopeRoot) {
        if (matchesSimple(anc, prevComp)) { hit = anc; break; }
        anc = anc.parent;
      }
      if (!hit) return false;
      cur = hit;
    } else if (comb === '+') {
      const sibs = elemSiblings(cur);
      const pos = sibs.indexOf(cur);
      if (pos <= 0 || !matchesSimple(sibs[pos - 1], prevComp)) return false;
      cur = sibs[pos - 1];
    } else if (comb === '~') {
      const sibs = elemSiblings(cur);
      const pos = sibs.indexOf(cur);
      let hit = null;
      for (let k = pos - 1; k >= 0; k--) {
        if (matchesSimple(sibs[k], prevComp)) { hit = sibs[k]; break; }
      }
      if (!hit) return false;
      cur = hit;
    }
  }
  return true;
}

function collectDescendants(root, out = []) {
  for (const ch of root.children) {
    if (ch.type === 'element') {
      out.push(ch);
      collectDescendants(ch, out);
    }
  }
  return out;
}

function nodeText(node) {
  if (node.type === 'text') return node.data;
  let s = '';
  for (const ch of node.children) s += nodeText(ch);
  return s;
}

function innerHtml(node) {
  let out = '';
  for (const ch of node.children) {
    if (ch.type === 'text') {
      out += RAW_TEXT_TAGS.has(node.tag) ? (ch.raw ?? ch.data) : escapeHtml(ch.data);
    } else if (ch.type === 'element') {
      out += outerHtml(ch);
    }
  }
  return out;
}

function outerHtml(node) {
  if (node.tag === '#document') return innerHtml(node);
  const attrParts = Object.entries(node.attrs).map(([k, v]) =>
    v === '' ? ` ${k}` : ` ${k}="${escapeHtml(v)}"`
  );
  if (VOID_TAGS.has(node.tag)) return `<${node.tag}${attrParts.join('')}>`;
  return `<${node.tag}${attrParts.join('')}>${innerHtml(node)}</${node.tag}>`;
}

function wrapHtmlNode(node, activeFlag) {
  if (!node) return null;
  const ensureActive = () => {
    if (!activeFlag.alive) throw new Error('HTML node handle expired after plugin call finished');
  };
  return {
    get tag() { ensureActive(); return node.tag; },
    select(selector) {
      ensureActive();
      const list = parseSelectorList(selector);
      const out = [];
      const seen = new Set();
      for (const d of collectDescendants(node)) {
        if (!seen.has(d) && list.some((seq) => matchesComplex(d, seq))) {
          seen.add(d);
          out.push(wrapHtmlNode(d, activeFlag));
        }
      }
      return out;
    },
    first(selector) {
      ensureActive();
      const list = parseSelectorList(selector);
      for (const d of collectDescendants(node)) {
        if (list.some((seq) => matchesComplex(d, seq))) {
          return wrapHtmlNode(d, activeFlag);
        }
      }
      return null;
    },
    text() {
      ensureActive();
      return nodeText(node).replace(/\s+/g, ' ').trim();
    },
    ownText() {
      ensureActive();
      return node.children
        .filter((c) => c.type === 'text')
        .map((c) => c.data)
        .join('')
        .replace(/\s+/g, ' ')
        .trim();
    },
    attr(name) {
      ensureActive();
      const k = String(name || '').toLowerCase();
      return Object.prototype.hasOwnProperty.call(node.attrs, k) ? node.attrs[k] : null;
    },
    attrs() {
      ensureActive();
      return { ...node.attrs };
    },
    html() {
      ensureActive();
      return innerHtml(node);
    },
    outerHtml() {
      ensureActive();
      return outerHtml(node);
    },
    parent() {
      ensureActive();
      return node.parent && node.parent.tag !== '#document'
        ? wrapHtmlNode(node.parent, activeFlag)
        : null;
    },
    children() {
      ensureActive();
      return node.children
        .filter((c) => c.type === 'element')
        .map((c) => wrapHtmlNode(c, activeFlag));
    },
  };
}

// ── Host hg.* API Builder ──
function createHg(meta, userSettings, endpointObj, allowRpc, activeHtmlFlag) {
  class PluginError extends Error {
    constructor(code, message, options = {}) {
      super(message || code);
      this.name = 'PluginError';
      this.code = String(code || 'UPSTREAM_ERROR');
      this.retryable = Boolean(options.retryable);
      this.retryAfterSec = options.retryAfterSec ?? null;
      this.details = options.details ?? null;
      if (options.cause !== undefined) this.cause = options.cause;
    }
  }

  const mergedSettings = {};
  if (Array.isArray(meta?.settings)) {
    for (const s of meta.settings) {
      if (s && s.key !== undefined && s.default !== undefined) mergedSettings[s.key] = s.default;
    }
  } else if (meta?.settings && typeof meta.settings === 'object') {
    for (const [k, s] of Object.entries(meta.settings)) {
      if (s && typeof s === 'object' && s.default !== undefined) mergedSettings[k] = s.default;
    }
  }
  Object.assign(mergedSettings, userSettings || {});

  const toBuf = (val) => {
    if (typeof val === 'string') return Buffer.from(val, 'utf8');
    if (val instanceof Uint8Array || ArrayBuffer.isView(val)) {
      return Buffer.from(val.buffer, val.byteOffset, val.byteLength);
    }
    if (val && typeof val === 'object' && typeof val.byteLength === 'number') {
      return Buffer.from(new Uint8Array(val));
    }
    throw new PluginError('INVALID_ARGUMENT', 'Expected string or Uint8Array');
  };

  const toUint8 = (buf) => new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);

  const logSend = (level, args) => {
    const text = args.map((a) => {
      if (a instanceof Uint8Array || ArrayBuffer.isView(a)) return `<Uint8Array(${a.byteLength})>`;
      if (typeof a === 'object' && a !== null) {
        try { return JSON.stringify(a); } catch { return String(a); }
      }
      return String(a);
    }).join(' ');
    if (allowRpc) sendLine({ rpc: 'log', level, message: text.slice(0, 1000) });
  };

  const curEp = endpointObj || (Array.isArray(meta?.endpoints) && meta.endpoints[0]) || null;

  return {
    PluginError,
    env: { platform: 'linux', protocol: 1, appVersion: '1.0.0', features: [] },
    endpoint: {
      current: curEp,
      url(path) {
        const p = String(path || '');
        if (curEp && typeof curEp.url === 'string' && curEp.url) {
          try { return new URL(p, curEp.url).toString(); } catch { return p; }
        }
        return p;
      },
    },
    settings: {
      get(k) { return mergedSettings[k]; },
      getAll() { return { ...mergedSettings }; },
    },
    log: {
      debug: (...a) => logSend('debug', a),
      info: (...a) => logSend('info', a),
      warn: (...a) => logSend('warn', a),
      error: (...a) => logSend('error', a),
    },
    codec: {
      utf8Encode: (s) => toUint8(Buffer.from(String(s ?? ''), 'utf8')),
      utf8Decode: (b) => toBuf(b).toString('utf8'),
      base64Encode: (b) => toBuf(b).toString('base64'),
      base64Decode: (s) => toUint8(Buffer.from(String(s ?? ''), 'base64')),
    },
    crypto: {
      digest(algo, data) {
        const name = String(algo || '').toLowerCase();
        if (!['md5', 'sha1', 'sha256', 'sha384', 'sha512'].includes(name)) {
          throw new PluginError('INVALID_ARGUMENT', `Unsupported digest: ${algo}`);
        }
        return toUint8(crypto.createHash(name).update(toBuf(data)).digest());
      },
      aesEncrypt(opts, data) {
        const mode = String(opts?.mode || 'cbc').toLowerCase();
        const key = toBuf(opts?.key);
        const iv = opts?.iv ? toBuf(opts.iv) : null;
        const padding = String(opts?.padding || 'pkcs7').toLowerCase();
        const bits = key.length * 8;
        if (![128, 192, 256].includes(bits)) throw new PluginError('INVALID_ARGUMENT', 'Invalid AES key length');
        const alg = `aes-${bits}-${mode}`;
        const cipher = crypto.createCipheriv(alg, key, mode === 'ecb' ? null : iv);
        cipher.setAutoPadding(padding === 'pkcs7');
        return toUint8(Buffer.concat([cipher.update(toBuf(data)), cipher.final()]));
      },
      aesDecrypt(opts, data) {
        const mode = String(opts?.mode || 'cbc').toLowerCase();
        const key = toBuf(opts?.key);
        const iv = opts?.iv ? toBuf(opts.iv) : null;
        const padding = String(opts?.padding || 'pkcs7').toLowerCase();
        const bits = key.length * 8;
        if (![128, 192, 256].includes(bits)) throw new PluginError('INVALID_ARGUMENT', 'Invalid AES key length');
        const alg = `aes-${bits}-${mode}`;
        const decipher = crypto.createDecipheriv(alg, key, mode === 'ecb' ? null : iv);
        decipher.setAutoPadding(padding === 'pkcs7');
        return toUint8(Buffer.concat([decipher.update(toBuf(data)), decipher.final()]));
      },
    },
    html: {
      parse(html) {
        const str = String(html || '');
        if (str.length > 8 * 1024 * 1024) {
          throw new PluginError('INVALID_ARGUMENT', 'HTML exceeds 8 MiB limit');
        }
        return wrapHtmlNode(parseHtmlTree(str), activeHtmlFlag);
      },
    },
    http: {
      async fetch(req) {
        if (!allowRpc) throw new PluginError('UNSUPPORTED', 'hg.http unavailable during plugin initialization');
        if (req?.signal?.aborted) throw new PluginError('CANCELLED', 'Request aborted');
        const cleanReq = {
          url: String(req?.url || ''),
          method: req?.method ? String(req.method).toUpperCase() : 'GET',
          headers: req?.headers || {},
          query: req?.query || undefined,
          responseType: req?.responseType || 'text',
          charset: req?.charset || undefined,
          timeoutMs: req?.timeoutMs,
          redirect: req?.redirect || 'follow',
          maxBytes: req?.maxBytes,
          cache: req?.cache,
          retry: req?.retry ?? 0,
          credentials: req?.credentials || 'include',
        };
        if (req?.body !== undefined) {
          if (req.body instanceof Uint8Array || ArrayBuffer.isView(req.body)) {
            cleanReq.body_b64 = Buffer.from(req.body.buffer, req.body.byteOffset, req.body.byteLength).toString('base64');
          } else {
            cleanReq.body = req.body;
          }
        }
        try {
          const res = await callRpc('http.fetch', { req: cleanReq });
          if (req?.signal?.aborted) throw new PluginError('CANCELLED', 'Request aborted');
          if (res && res.data_b64 !== undefined) {
            res.data = toUint8(Buffer.from(res.data_b64, 'base64'));
            delete res.data_b64;
          }
          return res;
        } catch (err) {
          if (err instanceof PluginError) throw err;
          throw new PluginError(err?.code || 'NETWORK', err?.message || String(err), {
            retryable: Boolean(err?.retryable),
            retryAfterSec: err?.retryAfterSec,
          });
        }
      },
    },
    storage: {
      async get(key) {
        if (!allowRpc) throw new PluginError('UNSUPPORTED', 'hg.storage unavailable during init');
        return callRpc('storage.get', { key: String(key) });
      },
      async set(key, value, opts) {
        if (!allowRpc) throw new PluginError('UNSUPPORTED', 'hg.storage unavailable during init');
        return callRpc('storage.set', { key: String(key), value, ttlSec: opts?.ttlSec ?? null });
      },
      async delete(key) {
        if (!allowRpc) throw new PluginError('UNSUPPORTED', 'hg.storage unavailable during init');
        return callRpc('storage.delete', { key: String(key) });
      },
    },
  };
}

function compilePlugin(source) {
  const wrapped = transformPluginModule(source);
  const sandbox = {
    URL, URLSearchParams, TextEncoder, TextDecoder,
    Uint8Array, Int8Array, Uint16Array, Int16Array, Uint32Array, Int32Array,
    Float32Array, Float64Array, ArrayBuffer, DataView,
    Map, Set, WeakMap, WeakSet, Promise, JSON, Math, Date, RegExp,
    Error, TypeError, RangeError, SyntaxError, Symbol,
    Object, Array, String, Number, Boolean, BigInt,
    parseInt, parseFloat, isNaN, isFinite,
    encodeURIComponent, decodeURIComponent, encodeURI, decodeURI,
    atob, btoa, setTimeout, clearTimeout,
    AbortController, AbortSignal, structuredClone,
    console: { log() {}, info() {}, warn() {}, error() {}, debug() {} },
  };
  const ctx = vm.createContext(sandbox);
  const fn = vm.runInContext(`(function(){\n${wrapped}\n})`, ctx);
  const exp = fn();
  if (!exp || !exp.meta || typeof exp.default !== 'function') {
    throw new Error('Invalid HPP 1.0 plugin: missing meta or default factory');
  }
  return exp;
}

function discoverCaps(instance) {
  const caps = [];
  if (instance?.home && typeof instance.home.getSections === 'function') caps.push('home');
  if (instance?.catalog && typeof instance.catalog.getCategories === 'function') caps.push('categories');
  if (instance?.catalog && typeof instance.catalog.getFilters === 'function') caps.push('filters');
  if (instance?.catalog && typeof instance.catalog.list === 'function') caps.push('catalog');
  if (instance?.search && typeof instance.search.search === 'function') caps.push('search');
  if (instance?.media && typeof instance.media.getDetail === 'function') caps.push('detail');
  if (instance?.media && typeof instance.media.resolvePlayback === 'function') caps.push('playback');
  if (instance?.media && typeof instance.media.matchUrl === 'function') caps.push('matchUrl');
  return caps;
}

async function main() {
  const msg = await new Promise((resolve) => { initResolve = resolve; });
  const source = msg.codePath ? fs.readFileSync(msg.codePath, 'utf8') : String(msg.code || '');
  const exp = compilePlugin(source);
  const meta = exp.meta;
  const activeHtmlFlag = { alive: true };

  if (msg.cmd === 'meta') {
    const hg = createHg(meta, msg.settings, msg.endpoint, false, activeHtmlFlag);
    const instance = exp.default(hg);
    const caps = discoverCaps(instance);
    activeHtmlFlag.alive = false;
    sendLine({
      done: true,
      ok: true,
      result: {
        meta: JSON.parse(JSON.stringify(meta)),
        caps,
      },
    });
    process.exit(0);
  }

  if (msg.cmd === 'call') {
    const hg = createHg(meta, msg.settings, msg.endpoint, true, activeHtmlFlag);
    const instance = exp.default(hg);
    const [ns, fnName] = String(msg.method || '').split('.');
    const target = instance?.[ns]?.[fnName];
    if (typeof target !== 'function') {
      sendLine({ done: true, ok: false, error: { code: 'UNSUPPORTED', message: `Method ${msg.method} not implemented` } });
      process.exit(0);
    }
    const ac = new AbortController();
    const ctxObj = { signal: ac.signal, deadline: Date.now() + (msg.timeoutMs || 25000) };
    const result = await target(msg.params || {}, ctxObj);
    activeHtmlFlag.alive = false;
    sendLine({ done: true, ok: true, result: result ?? null });
    process.exit(0);
  }

  sendLine({ done: true, ok: false, error: { code: 'INVALID_ARGUMENT', message: `Unknown cmd: ${msg.cmd}` } });
  process.exit(0);
}

main().catch((err) => {
  sendLine({
    done: true,
    ok: false,
    error: {
      code: err?.code || 'UPSTREAM_ERROR',
      message: err?.message || String(err),
      retryable: Boolean(err?.retryable),
      retryAfterSec: err?.retryAfterSec ?? null,
    },
  });
  process.exit(0);
});
