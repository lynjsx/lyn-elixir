// The Elixir & Lyn functions browser code can call, with Elixir/Lyn parity:
// String.*, Enum.*, List.*, Map.*, Integer.*, Float.*, Kernel helpers,
// number_format, sprintf, json_encode, json_decode, z_index*, is_allowed, and helpers.
// Each function is minified independently into dist/elixir.json so pages ship only the functions they call.
(({ php, global, entriesOf, fromEntries, isArrayLike, isNumericString, isPlainObject, keysOf, raw, setKey, toNumber, typeName, utf8Length, valuesOf }) => {
  function exRound(value, precision) {
    const p = precision || 0;
    const m = Math.pow(10, p);
    const x = Math.abs(value) * m;
    const pre = Number(x.toPrecision(15));
    const r = Math.floor(pre + 0.5) / m;
    return value < 0 ? -r : r;
  }

  function zState() {
    if (!global.__lynZ) {
      global.__lynZ = {
        layers: { base: 0, sticky: 100, dropdown: 200, overlay: 300, drawer: 400, modal: 500, popover: 600, toast: 700, tooltip: 800 },
        stacks: {},
      };
    }
    return global.__lynZ;
  }

  function lynPermissions() {
    if (Array.isArray(global.__lyn_permissions)) return global.__lyn_permissions;
    if (global.document && typeof global.document.querySelector === 'function') {
      const meta = global.document.querySelector('meta[name="lyn-permissions"]');
      if (meta) {
        try {
          const parsed = JSON.parse(meta.getAttribute('content') || '[]');
          if (Array.isArray(parsed)) return parsed;
        } catch {}
      }
    }
    return [];
  }

  function permMatches(grants, needed) {
    const n = String(needed || '').trim().toLowerCase();
    if (!n) return false;
    for (const rawGrant of grants) {
      const g = String(rawGrant || '').trim().toLowerCase();
      if (!g) continue;
      if (g === '*' || g === n) return true;
      if (g.endsWith('.*') && n.startsWith(g.slice(0, -1))) return true;
      if (g.endsWith(':*') && n.startsWith(g.slice(0, -1))) return true;
    }
    return false;
  }

  function safeKey(k) {
    const s = String(k);
    return s === '__proto__' || s === 'constructor' || s === 'prototype';
  }

  function kindOf(v) {
    if (v === null || v === undefined) return 'nil';
    if (Array.isArray(v)) return 'a list';
    if (typeof v === 'string') return 'a text';
    if (typeof v === 'number') return 'a number';
    if (typeof v === 'boolean') return String(v);
    return isPlainObject(v) ? 'a map' : 'a ' + typeof v;
  }

  // Elixir raises BadMapError or FunctionClauseError here: the browser must not go on with an empty map or list instead
  function needMap(m, name) {
    if (m !== null && typeof m === 'object' && !Array.isArray(m)) return m;
    throw new TypeError(name + ' needs a map, but got ' + kindOf(m)
      + (Array.isArray(m) ? '. To add to a list write list ++ [value]; to change one of its values use List.replace_at(list, index, value).' : '.'));
  }

  function needList(list, name) {
    if (Array.isArray(list)) return list;
    throw new TypeError(name + ' needs a list, but got ' + kindOf(list)
      + (isPlainObject(list) ? '. To add a key to a map use Map.put(map, key, value).' : typeof list === 'string' && name[0] === '+' ? '. To join texts write a <> b.' : '.'));
  }

  function copyMap(...maps) {
    const out = {};
    for (const m of maps) for (const [k, v] of entriesOf(m)) if (!safeKey(k)) setKey(out, k, v);
    return out;
  }

  function toList(enumVal) {
    if (enumVal === null || enumVal === undefined) return [];
    if (Array.isArray(enumVal)) return enumVal;
    if (typeof enumVal === 'object') return entriesOf(enumVal);
    return [];
  }

  return {
    // --- Elixir Core & Operators
    ex_truthy(v) {
      return v !== false && v !== null && v !== undefined;
    },
    ex_concat(a, b) {
      const sa = (a === null || a === undefined) ? '' : String(a);
      const sb = (b === null || b === undefined) ? '' : String(b);
      return sa + sb;
    },
    ex_list_concat(a, b) {
      const left = needList(a, '++ (on its left)');
      return left.length ? left.concat(needList(b, '++ (on its right)')) : b; // ([] ++ x is x, whatever x is)
    },
    ex_list_sub(a, b) {
      const la = needList(a, '-- (on its left)').slice();
      for (const item of needList(b, '-- (on its right)')) {
        const idx = la.indexOf(item);
        if (idx !== -1) la.splice(idx, 1);
      }
      return la;
    },
    ex_in(elem, container) {
      if (container === null || container === undefined) return false;
      if (Array.isArray(container)) return container.includes(elem);
      if (typeof container === 'string') return container.includes(String(elem));
      if (typeof container === 'object') return Object.prototype.hasOwnProperty.call(container, String(elem));
      return false;
    },
    ex_get(obj, key, defVal) {
      if (obj === null || obj === undefined) return defVal === undefined ? null : defVal;
      if (Array.isArray(obj) && typeof key === 'number' && Number.isInteger(key)) {
        const idx = key < 0 ? obj.length + key : key;
        return idx >= 0 && idx < obj.length ? obj[idx] : (defVal === undefined ? null : defVal);
      }
      if (safeKey(key)) return defVal === undefined ? null : defVal;
      const v = php.at(obj, key);
      return v === undefined ? (defVal === undefined ? null : defVal) : v;
    },
    ex_map_update(obj, patch) {
      return copyMap(needMap(obj, '%{map | key: value}'), patch);
    },
    to_string(v) {
      if (v === null || v === undefined) return '';
      if (typeof v === 'boolean') return v ? 'true' : 'false';
      return String(v);
    },
    length(v) {
      if (v === null || v === undefined) return 0;
      if (Array.isArray(v) || typeof v === 'string') return v.length;
      if (typeof v === 'object') return keysOf(v).length;
      return 0;
    },
    map_size(v) {
      if (!v || typeof v !== 'object' || Array.isArray(v)) return 0;
      return keysOf(v).length;
    },
    elem(tuple, idx) {
      if (!Array.isArray(tuple)) return null;
      return idx >= 0 && idx < tuple.length ? tuple[idx] : null;
    },
    abs(v) { return Math.abs(Number(v) || 0); },
    round(v, p) { return exRound(Number(v) || 0, p || 0); },
    trunc(v) { return Math.trunc(Number(v) || 0); },
    floor(v) { return Math.floor(Number(v) || 0); },
    ceil(v) { return Math.ceil(Number(v) || 0); },
    min(a, b) { return a <= b ? a : b; },
    max(a, b) { return a >= b ? a : b; },
    rem(a, b) { return Math.trunc(Number(a) || 0) % Math.trunc(Number(b) || 1); },
    div(a, b) { return Math.trunc((Number(a) || 0) / (Number(b) || 1)); },
    is_nil(v) { return v === null || v === undefined; },
    is_binary(v) { return typeof v === 'string'; },
    is_integer(v) { return typeof v === 'number' && Number.isInteger(v); },
    is_float(v) { return typeof v === 'number' && !Number.isInteger(v); },
    is_number(v) { return typeof v === 'number' && !Number.isNaN(v); },
    is_boolean(v) { return typeof v === 'boolean'; },
    is_list(v) { return Array.isArray(v); },
    is_map(v) { return isPlainObject(v); },
    is_atom(v) { return typeof v === 'string' || typeof v === 'boolean' || v === null; },

    // --- String.*
    string_trim(s) { return php.strval(s).trim(); },
    string_trim_leading(s) { return php.strval(s).replace(/^\s+/, ''); },
    string_trim_trailing(s) { return php.strval(s).replace(/\s+$/, ''); },
    string_upcase(s) { return php.strval(s).toUpperCase(); },
    string_downcase(s) { return php.strval(s).toLowerCase(); },
    string_capitalize(s) {
      const str = php.strval(s);
      return str.length ? str[0].toUpperCase() + str.slice(1).toLowerCase() : '';
    },
    string_length(s) { return Array.from(php.strval(s)).length; },
    string_contains(h, n) { return php.strval(h).includes(php.strval(n)); },
    string_starts_with(h, n) {
      const str = php.strval(h);
      if (Array.isArray(n)) return n.some((p) => str.startsWith(php.strval(p)));
      return str.startsWith(php.strval(n));
    },
    string_ends_with(h, n) {
      const str = php.strval(h);
      if (Array.isArray(n)) return n.some((p) => str.endsWith(php.strval(p)));
      return str.endsWith(php.strval(n));
    },
    string_split(s, sep, opts) {
      const str = php.strval(s);
      if (sep === undefined || sep === null) return str.trim() === '' ? [] : str.trim().split(/\s+/);
      const { trim, parts } = opts || {};
      const keep = (x) => !trim || x !== '';
      const seps = (Array.isArray(sep) ? sep : [sep]).map((x) => php.strval(x));
      if (seps.includes('')) return ['', ...Array.from(str), ''].filter(keep);
      const out = [];
      let rest = str;
      for (;;) {
        let at = -1;
        let len = 0;
        for (const d of seps) {
          const i = rest.indexOf(d);
          if (i >= 0 && (at < 0 || i < at || (i === at && d.length > len))) { at = i; len = d.length; }
        }
        if (at < 0 || (parts && out.length >= parts - 1)) break;
        if (keep(rest.slice(0, at))) out.push(rest.slice(0, at));
        rest = rest.slice(at + len);
      }
      if (keep(rest)) out.push(rest);
      return out;
    },
    uri_encode_www_form(s) {
      const hex = (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase();
      return encodeURIComponent(php.to_string(s)).replace(/[!'()*]/g, hex).replace(/%20/g, '+');
    },
    string_slice_range(s, from, to) { return php.enum_slice_range(Array.from(php.strval(s)), from, to).join(''); },
    enum_slice_range(col, from, to) {
      const list = toList(col);
      const first = from < 0 ? list.length + from : from;
      return first < 0 ? [] : list.slice(first, (to < 0 ? list.length + to : to) + 1);
    },
    string_replace(s, pat, repl) {
      const str = php.strval(s);
      const p = php.strval(pat);
      if (p === '') return str;
      return str.split(p).join(php.strval(repl));
    },
    string_slice(s, start, len) {
      const chars = Array.from(php.strval(s));
      let st = Math.trunc(Number(start) || 0);
      if (st < 0) st = Math.max(0, chars.length + st);
      if (len === undefined || len === null) return chars.slice(st).join('');
      const count = Math.max(0, Math.trunc(Number(len) || 0));
      return chars.slice(st, st + count).join('');
    },
    string_pad_leading(s, count, pad) {
      return php.strval(s).padStart(Math.max(0, Math.trunc(Number(count) || 0)), pad === undefined ? ' ' : php.strval(pad));
    },
    string_pad_trailing(s, count, pad) {
      return php.strval(s).padEnd(Math.max(0, Math.trunc(Number(count) || 0)), pad === undefined ? ' ' : php.strval(pad));
    },
    string_reverse(s) { return Array.from(php.strval(s)).reverse().join(''); },
    string_duplicate(s, n) { return php.strval(s).repeat(Math.max(0, Math.trunc(Number(n) || 0))); },
    string_to_integer(s, base) { return parseInt(php.strval(s).trim(), base || 10); },
    string_to_float(s) { return parseFloat(php.strval(s).trim()); },
    string_first(s) { const c = Array.from(php.strval(s)); return c.length ? c[0] : null; },
    string_last(s) { const c = Array.from(php.strval(s)); return c.length ? c[c.length - 1] : null; },
    string_at(s, idx) {
      const c = Array.from(php.strval(s));
      let i = Math.trunc(Number(idx) || 0);
      if (i < 0) i = c.length + i;
      return i >= 0 && i < c.length ? c[i] : null;
    },

    // --- Enum.*
    enum_map(col, fn) { return toList(col).map((v) => fn(v)); },
    enum_filter(col, fn) { return toList(col).filter((v) => php.ex_truthy(fn(v))); },
    enum_reject(col, fn) { return toList(col).filter((v) => !php.ex_truthy(fn(v))); },
    enum_reduce(col, acc, fn) {
      let cur = acc;
      for (const v of toList(col)) cur = fn(v, cur);
      return cur;
    },
    enum_count(col, fn) {
      const list = toList(col);
      if (typeof fn !== 'function') return list.length;
      let n = 0;
      for (const v of list) if (php.ex_truthy(fn(v))) n++;
      return n;
    },
    enum_any(col, fn) {
      const list = toList(col);
      if (typeof fn !== 'function') return list.some((v) => php.ex_truthy(v));
      return list.some((v) => php.ex_truthy(fn(v)));
    },
    enum_all(col, fn) {
      const list = toList(col);
      if (typeof fn !== 'function') return list.every((v) => php.ex_truthy(v));
      return list.every((v) => php.ex_truthy(fn(v)));
    },
    enum_empty(col) { return toList(col).length === 0; },
    enum_find(col, defOrFn, maybeFn) {
      const hasDef = typeof maybeFn === 'function';
      const defVal = hasDef ? defOrFn : null;
      const fn = hasDef ? maybeFn : defOrFn;
      for (const v of toList(col)) if (php.ex_truthy(fn(v))) return v;
      return defVal;
    },
    enum_find_index(col, fn) {
      const list = toList(col);
      for (let i = 0; i < list.length; i++) if (php.ex_truthy(fn(list[i]))) return i;
      return null;
    },
    enum_member(col, item) { return toList(col).includes(item); },
    enum_at(col, idx, defVal) {
      const list = toList(col);
      let i = Math.trunc(Number(idx) || 0);
      if (i < 0) i = list.length + i;
      return i >= 0 && i < list.length ? list[i] : (defVal === undefined ? null : defVal);
    },
    enum_take(col, count) {
      const list = toList(col);
      const n = Math.trunc(Number(count) || 0);
      if (n === 0) return [];
      return n > 0 ? list.slice(0, n) : list.slice(n);
    },
    enum_drop(col, count) {
      const list = toList(col);
      const n = Math.trunc(Number(count) || 0);
      if (n === 0) return list.slice();
      return n > 0 ? list.slice(n) : list.slice(0, Math.max(0, list.length + n));
    },
    enum_slice(col, start, amount) {
      const list = toList(col);
      let st = Math.trunc(Number(start) || 0);
      if (st < 0) st = Math.max(0, list.length + st);
      if (amount === undefined || amount === null) return list.slice(st);
      return list.slice(st, st + Math.max(0, Math.trunc(Number(amount) || 0)));
    },
    enum_reverse(col) { return toList(col).slice().reverse(); },
    enum_sort(col, cmp) {
      const list = toList(col).slice();
      if (typeof cmp === 'function') {
        return list.sort((a, b) => (php.ex_truthy(cmp(a, b)) ? -1 : 1));
      }
      const desc = cmp === 'desc';
      return list.sort((a, b) => {
        if (a === b) return 0;
        const r = a < b ? -1 : 1;
        return desc ? -r : r;
      });
    },
    enum_sort_by(col, mapper, dir) {
      const list = toList(col).slice();
      const desc = dir === 'desc';
      return list.sort((a, b) => {
        const ka = mapper(a);
        const kb = mapper(b);
        if (ka === kb) return 0;
        if (typeof dir === 'function') return php.ex_truthy(dir(ka, kb)) ? -1 : 1;
        const r = ka < kb ? -1 : 1;
        return desc ? -r : r;
      });
    },
    enum_uniq(col) {
      const seen = new Set();
      const out = [];
      for (const v of toList(col)) {
        const key = typeof v === 'object' && v !== null ? JSON.stringify(v) : v;
        if (!seen.has(key)) { seen.add(key); out.push(v); }
      }
      return out;
    },
    enum_uniq_by(col, fn) {
      const seen = new Set();
      const out = [];
      for (const v of toList(col)) {
        const k = fn(v);
        const key = typeof k === 'object' && k !== null ? JSON.stringify(k) : k;
        if (!seen.has(key)) { seen.add(key); out.push(v); }
      }
      return out;
    },
    enum_join(col, joiner) {
      return toList(col).map((v) => (v === null || v === undefined ? '' : String(v))).join(joiner === undefined ? '' : php.strval(joiner));
    },
    enum_sum(col) {
      let total = 0;
      for (const v of toList(col)) total += Number(v) || 0;
      return total;
    },
    enum_min(col, defFn) {
      const list = toList(col);
      if (!list.length) return typeof defFn === 'function' ? defFn() : null;
      let m = list[0];
      for (let i = 1; i < list.length; i++) if (list[i] < m) m = list[i];
      return m;
    },
    enum_max(col, defFn) {
      const list = toList(col);
      if (!list.length) return typeof defFn === 'function' ? defFn() : null;
      let m = list[0];
      for (let i = 1; i < list.length; i++) if (list[i] > m) m = list[i];
      return m;
    },
    enum_concat(a, b) {
      if (b !== undefined) return toList(a).concat(toList(b));
      const out = [];
      for (const sub of toList(a)) for (const v of toList(sub)) out.push(v);
      return out;
    },
    enum_flat_map(col, fn) {
      const out = [];
      for (const v of toList(col)) for (const item of toList(fn(v))) out.push(item);
      return out;
    },
    enum_with_index(col, offset) {
      const start = Math.trunc(Number(offset) || 0);
      return toList(col).map((v, i) => [v, start + i]);
    },
    enum_each(col, fn) {
      for (const v of toList(col)) fn(v);
      return 'ok';
    },
    enum_group_by(col, keyFn, valFn) {
      const out = {};
      for (const v of toList(col)) {
        const k = String(keyFn(v));
        if (safeKey(k)) continue;
        if (!Object.prototype.hasOwnProperty.call(out, k)) setKey(out, k, []);
        out[k].push(typeof valFn === 'function' ? valFn(v) : v);
      }
      return out;
    },
    enum_chunk_every(col, count) {
      const n = Math.max(1, Math.trunc(Number(count) || 1));
      const list = toList(col);
      const out = [];
      for (let i = 0; i < list.length; i += n) out.push(list.slice(i, i + n));
      return out;
    },
    enum_frequencies(col) {
      const out = {};
      for (const v of toList(col)) {
        const k = String(v);
        if (safeKey(k)) continue;
        setKey(out, k, (Object.prototype.hasOwnProperty.call(out, k) ? out[k] : 0) + 1);
      }
      return out;
    },

    // --- List.*
    list_first(list, defVal) {
      const a = needList(list, 'List.first');
      return a.length ? a[0] : (defVal === undefined ? null : defVal);
    },
    list_last(list, defVal) {
      const a = needList(list, 'List.last');
      return a.length ? a[a.length - 1] : (defVal === undefined ? null : defVal);
    },
    list_flatten(list) {
      return needList(list, 'List.flatten').flat(Infinity);
    },
    list_insert_at(list, idx, val) {
      const a = needList(list, 'List.insert_at').slice();
      let i = Math.trunc(Number(idx) || 0);
      if (i < 0) i = Math.max(0, a.length + i + 1);
      a.splice(i, 0, val);
      return a;
    },
    list_delete_at(list, idx) {
      const a = needList(list, 'List.delete_at').slice();
      let i = Math.trunc(Number(idx) || 0);
      if (i < 0) i = a.length + i;
      if (i >= 0 && i < a.length) a.splice(i, 1);
      return a;
    },
    list_replace_at(list, idx, val) {
      const a = needList(list, 'List.replace_at').slice();
      let i = Math.trunc(Number(idx) || 0);
      if (i < 0) i = a.length + i;
      if (i >= 0 && i < a.length) a[i] = val;
      return a;
    },
    list_wrap(v) {
      if (v === null || v === undefined) return [];
      return Array.isArray(v) ? v : [v];
    },

    // --- Map.* (H-26 prototype-pollution safe)
    map_get(m, k, defVal) { return php.ex_get(needMap(m, 'Map.get'), k, defVal); },
    map_put(m, k, v) {
      const out = copyMap(needMap(m, 'Map.put'));
      if (!safeKey(k)) setKey(out, String(k), v);
      return out;
    },
    map_delete(m, k) {
      const out = copyMap(needMap(m, 'Map.delete'));
      if (!safeKey(k)) delete out[String(k)];
      return out;
    },
    map_merge(a, b) { return copyMap(needMap(a, 'Map.merge'), needMap(b, 'Map.merge')); },
    map_keys(m) { return keysOf(needMap(m, 'Map.keys')); },
    map_values(m) { return valuesOf(needMap(m, 'Map.values')); },
    map_has_key(m, k) {
      return Object.prototype.hasOwnProperty.call(needMap(m, 'Map.has_key?'), String(k)) && !safeKey(k);
    },
    map_take(m, ks) {
      const out = {};
      needMap(m, 'Map.take');
      for (const k of needList(ks, 'Map.take (for the keys)')) {
        const s = String(k);
        if (!safeKey(s) && Object.prototype.hasOwnProperty.call(m, s)) setKey(out, s, m[s]);
      }
      return out;
    },
    map_drop(m, ks) {
      const out = copyMap(needMap(m, 'Map.drop'));
      for (const k of needList(ks, 'Map.drop (for the keys)')) delete out[String(k)];
      return out;
    },
    map_update(m, k, defVal, fn) {
      const out = copyMap(needMap(m, 'Map.update'));
      const s = String(k);
      if (safeKey(s)) return out;
      setKey(out, s, Object.prototype.hasOwnProperty.call(out, s) ? fn(out[s]) : defVal);
      return out;
    },

    // --- Integer / Float / Formatting / JSON / Lyn helpers
    integer_to_string(v, base) { return Math.trunc(Number(v) || 0).toString(base || 10).toUpperCase(); },
    float_round(v, p) { return exRound(Number(v) || 0, p || 0); },
    float_to_string(v) { return String(Number(v) || 0); },
    trim(s) { return php.strval(s).trim(); },
    strtolower(s) { return php.strval(s).toLowerCase(); },
    strtoupper(s) { return php.strval(s).toUpperCase(); },
    strlen(s) { return utf8Length(php.strval(s)); },
    str_contains(h, n) { return php.strval(h).includes(php.strval(n)); },
    str_starts_with(h, n) { return php.strval(h).startsWith(php.strval(n)); },
    str_ends_with(h, n) { return php.strval(h).endsWith(php.strval(n)); },
    str_replace(search, replace, subject) {
      const needle = php.strval(search);
      if (needle === '') return php.strval(subject);
      return php.strval(subject).split(needle).join(php.strval(replace));
    },
    sprintf(format, ...args) {
      let i = 0;
      return php.strval(format).replace(/%([+-0 #]*)(\d+)?(?:\.(\d+))?([dfsxXoq%])/g, (_, flags, width, prec, conv) => {
        if (conv === '%') return '%';
        const v = args[i++];
        let out;
        if (conv === 'd') out = String(Math.trunc(Number(v) || 0));
        else if (conv === 'f') out = (Number(v) || 0).toFixed(prec !== undefined ? Number(prec) : 6);
        else if (conv === 'x') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16);
        else if (conv === 'X') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16).toUpperCase();
        else if (conv === 'o') out = (Math.trunc(Number(v) || 0) >>> 0).toString(8);
        else if (conv === 'q') out = JSON.stringify(php.strval(v));
        else {
          out = php.strval(v);
          if (prec !== undefined) out = out.slice(0, Number(prec));
        }
        if (width) {
          const w = Number(width);
          const padChar = flags.includes('0') && !flags.includes('-') ? '0' : ' ';
          if (out.length < w) {
            const pad = padChar.repeat(w - out.length);
            out = flags.includes('-') ? out + pad : pad + out;
          }
        }
        return out;
      });
    },
    number_format(num, decimals, decPoint, thousandsSep) {
      const d = Math.max(0, php.intval(decimals === undefined ? 0 : decimals));
      const dp = decPoint === undefined ? '.' : php.strval(decPoint);
      const ts = thousandsSep === undefined ? ',' : php.strval(thousandsSep);
      const rounded = exRound(Number(num) || 0, d);
      const neg = rounded < 0 ? '-' : '';
      const fixed = Math.abs(rounded).toFixed(d);
      const [intPart, fracPart] = fixed.split('.');
      const grouped = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, ts);
      return neg + grouped + (fracPart !== undefined ? dp + fracPart : '');
    },
    json_encode(v) { return JSON.stringify(raw(v)); },
    json_decode(s) {
      try { return JSON.parse(php.strval(s)); } catch { return null; }
    },
    rawurlencode(s) {
      return encodeURIComponent(php.strval(s)).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
    },
    escape_html(s) {
      return php.strval(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' }[c]));
    },
    slugify(s) { return php.strval(s).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'general'; },
    humanize(s) {
      return php.strval(s).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_.-]+/g, ' ').trim()
        .replace(/\b\w/g, (c) => c.toUpperCase());
    },

    // --- Z-Index layer manager (SSR + Browser parity)
    z_index(layer, offset) {
      const st = zState();
      const key = String(layer || 'base');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      return base + Math.trunc(Number(offset) || 0);
    },
    z_index_next(layer) {
      const st = zState();
      const key = String(layer || 'modal');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      const stack = st.stacks[key] || (st.stacks[key] = []);
      const top = stack.length ? Math.max(...stack) : base;
      const val = top + 1;
      stack.push(val);
      return val;
    },
    z_index_current(layer) {
      const st = zState();
      const key = String(layer || 'modal');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      const stack = st.stacks[key] || [];
      return stack.length ? Math.max(...stack) : base;
    },
    z_index_release(layer, value) {
      const st = zState();
      const key = String(layer || 'modal');
      const stack = st.stacks[key];
      if (!Array.isArray(stack)) return false;
      const idx = stack.lastIndexOf(Math.trunc(Number(value)));
      if (idx === -1) return false;
      stack.splice(idx, 1);
      return true;
    },

    // --- Granular RBAC Permission Objects (SSR + Browser parity)
    is_allowed(permission) {
      const grants = lynPermissions();
      if (!grants.length) return false;
      const parts = String(permission || '').split(/[|,]+/).map((p) => p.trim()).filter(Boolean);
      return parts.some((p) => permMatches(grants, p));
    },
    isAllowed(permission) {
      return php.is_allowed(permission);
    },
  };
});
