/*
 * Pager for MDict entries, running inside the offscreen WebView (or any
 * Chromium for tests). The page size is the viewport size; pages are CSS
 * columns of exactly one viewport, laid out side by side for horizontal text
 * and stacked top to bottom for vertical-rl text.
 *
 * The host talks to it through window.MDict.<op>(opId). Arguments are read
 * with KOBridge.arg(opId) (a JSON string) and results are returned with
 * KOBridge.done(opId, json). Coordinates exchanged with the host are device
 * pixels relative to the page.
 *
 * Two pagination modes:
 *  - columns: CSS multi-column layout, one column per page. Lines never
 *    straddle pages and images avoid breaks.
 *  - slices: the entry is laid out as one long strip and shown a page at a
 *    time, with page breaks moved back to line boundaries and the part of
 *    the next line below the break clipped. It is the fallback for layouts
 *    multi-column fragmentation cannot split (monolithic boxes taller than a
 *    page), chosen automatically when columns would lose text.
 */
(function () {
  "use strict";

  var state = {
    vertical: false,
    page: 0,
    pages: 1,
    W: 0,
    H: 0,
    dpr: 1,
    mode: "columns",
    search: null,
    slices: null, // slices mode: page start offsets along the reading axis, plus the extent
    loadedScripts: {},
    scripts: false, // a script of an entry ran in this document (its listeners stay)
    overlays: [], // viewers scripts opened over the entry (see markOverlays)
    rectScale: 1, // see scaled()
    pictured: -1, // the page whose pictures were waited for since the entry was laid out
  };

  // CSS pixels left and right of a page of horizontal text (scaled with the entry), where what
  // an entry hangs outside its lines stays in view: LDELC sets its sense numbers 0.2rem to the left.
  var GUTTER = 4;

  function el(id) { return document.getElementById(id); }
  function arg(opId) { return JSON.parse(KOBridge.arg(opId) || "{}"); }
  function done(opId, result) { KOBridge.done(opId, JSON.stringify(result === undefined ? null : result)); }
  function fail(opId, e) {
    KOBridge.done(opId, JSON.stringify({ error: String(e && e.stack || e) }));
  }

  function frame() {
    return new Promise(function (resolve) { requestAnimationFrame(function () { resolve(); }); });
  }
  function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }
  function withTimeout(promise, ms) {
    return Promise.race([promise, sleep(ms)]);
  }

  // CSS round() came with Chromium 125. Before it a declaration that uses it is dropped, and a
  // registered custom property that holds one takes its initial value: a dictionary that sets
  // line-height: var(--line) with --line: round(nearest, 1.5em, 1px), registered with 0px, had
  // every line of an entry drawn over the one before in WebView 109. Such a WebView gets the
  // stylesheets that use it (marked data-mdict-round by Document.build) and the entry's own
  // styles rewritten, with each value unrounded: round(<strategy>?, A, <step>?) becomes calc(A),
  // at most half a step off.
  var HAS_ROUND = !!(window.CSS && CSS.supports && CSS.supports("width", "round(nearest, 1px, 1px)"));
  var ROUND_STRATEGIES = { nearest: 1, up: 1, down: 1, "to-zero": 1 };

  function unround(css) {
    var re = /(^|[^\w-])round\(/gi, out = "", from = 0, m;
    while ((m = re.exec(css))) {
      var at = m.index + m[1].length, open = at + 5;
      var depth = 0, args = [], start = open + 1, end = -1, quote = null;
      for (var i = open; i < css.length; i++) {
        var c = css[i];
        if (quote) {
          if (c === "\\") i++;
          else if (c === quote) quote = null;
        } else if (c === '"' || c === "'") {
          quote = c;
        } else if (c === "(") {
          depth++;
        } else if (c === ")") {
          if (--depth === 0) { end = i; break; }
        } else if (c === "," && depth === 1) {
          args.push(css.slice(start, i));
          start = i + 1;
        }
      }
      if (end < 0) break; // not closed: the rest stays as it is
      args.push(css.slice(start, end));
      var value = args.length > 1 && ROUND_STRATEGIES[args[0].trim().toLowerCase()] ? args[1] : args[0];
      out += css.slice(from, at) + "calc(" + unround(value) + ")";
      from = re.lastIndex = end + 1;
    }
    return out + css.slice(from);
  }

  // A stylesheet's references made absolute: its text moves from its own URL into the page.
  function absoluteRefs(css, base) {
    function abs(ref) {
      if (!ref || /^([a-z][\w+.-]*:|#|\/\/)/i.test(ref)) return ref;
      try { return new URL(ref, base).href; } catch (e) { return ref; }
    }
    css = css.replace(/url\(\s*(['"]?)([^'")]*)\1\s*\)/gi, function (all, q, ref) {
      return "url(" + q + abs(ref.trim()) + q + ")";
    });
    return css.replace(/@import\s+(['"])([^'"]*)\1/gi, function (all, q, ref) { return "@import " + q + abs(ref) + q; });
  }

  // Selectors for WebViews before Chromium 88, which have no :is(), :where() or :not() with a
  // list or more than one simple selector, and drop every rule whose selector list holds one (or
  // :has(), from Chromium 105): such selectors are written out as the ones they stand for, and
  // those that still cannot be read are left out of their lists. As Selectors.flatten in
  // mdict/selectors.lua, which explains it and rewrites saved copies of stylesheets: keep the two
  // alike.
  var HAS_SELECTORS = (function () {
    try { document.querySelector(":is(a):where(b):not(c, d)"); return true; } catch (e) { return false; }
  })();
  var SELECTORS_MAX = 256;
  var SPACE = " \t\n\f\r";

  function isIdent(c) { return c !== undefined && (/[A-Za-z0-9_-]/.test(c) || c.charCodeAt(0) >= 128); }
  function asciiLower(s) { return s.replace(/[A-Z]+/g, function (m) { return m.toLowerCase(); }); }
  function trimSpace(s) { return s.replace(/^[ \t\n\r\f\v]+|[ \t\n\r\f\v]+$/g, ""); }

  // Index of the quote that closes the string starting at i, or -1.
  function stringEnd(s, i) {
    var q = s[i];
    for (var j = i + 1; j < s.length;) {
      if (s[j] === "\\") j += 2;
      else if (s[j] === q) return j;
      else j++;
    }
    return -1;
  }

  // Index of the bracket that closes the one at i ("(" or "["), or -1.
  function closing(s, i) {
    var depth = 0;
    for (var j = i; j < s.length; j++) {
      var c = s[j];
      if (c === "\\") {
        j++;
      } else if (c === '"' || c === "'") {
        j = stringEnd(s, j);
        if (j < 0) return -1;
      } else if (c === "(" || c === "[") {
        depth++;
      } else if (c === ")" || c === "]") {
        if (--depth === 0) return j;
      }
    }
    return -1;
  }

  function splitList(s) {
    var out = [], start = 0, n = s.length;
    for (var j = 0; j < n; j++) {
      var c = s[j];
      if (c === "\\") j++;
      else if (c === '"' || c === "'") { j = stringEnd(s, j); if (j < 0) j = n - 1; }
      else if (c === "(" || c === "[") { j = closing(s, j); if (j < 0) j = n - 1; }
      else if (c === ",") { out.push(trimSpace(s.slice(start, j))); start = j + 1; }
    }
    out.push(trimSpace(s.slice(start)));
    return out;
  }

  function parseComplex(s) {
    var nodes = [], start = 0, j = 0, n = s.length;
    function push(k) {
      var raw = s.slice(start, j);
      if (raw === "") return false;
      nodes.push({ raw: raw, k: k });
      return true;
    }
    while (j < n) {
      var c = s[j], e;
      if (c === "\\") {
        j += 2;
      } else if (c === '"' || c === "'") {
        e = stringEnd(s, j);
        j = (e < 0 ? n - 1 : e) + 1;
      } else if (c === "(" || c === "[") {
        e = closing(s, j);
        if (e < 0) return null;
        j = e + 1;
      } else if (SPACE.indexOf(c) >= 0 || c === ">" || c === "+" || c === "~") {
        var stop = j, k = " ";
        for (; j < n; j++) {
          var d = s[j];
          if (d === ">" || d === "+" || d === "~") {
            if (k !== " ") return null;
            k = d;
          } else if (SPACE.indexOf(d) < 0) {
            break;
          }
        }
        if (j >= n) {
          if (k !== " ") return null;
          j = stop;
          break; // trailing space
        }
        var keep = j;
        j = stop;
        if (!push(k)) return null;
        j = start = keep;
      } else {
        j++;
      }
    }
    if (!push(null)) return null;
    return nodes;
  }

  function parseCompound(s) {
    var subs = [], j = 0, n = s.length, typ = null, k, e, stop;
    function ident(from) {
      var i = from;
      while (i < n) {
        if (s[i] === "\\") i += 2;
        else if (isIdent(s[i])) i++;
        else break;
      }
      return i;
    }
    var b = s[0];
    if (b === "*" || b === "|" || b === "\\" || isIdent(b) && !/[0-9]/.test(b)) {
      k = 0;
      while (k < n) {
        if (s[k] === "*" || s[k] === "|") k++;
        else if (s[k] === "\\" || isIdent(s[k])) k = ident(k);
        else break;
      }
      typ = s.slice(0, k);
      j = k;
    }
    while (j < n) {
      var c = s[j];
      if (c === "." || c === "#") {
        stop = ident(j + 1);
        if (stop === j + 1) return null;
      } else if (c === "[") {
        e = closing(s, j);
        if (e < 0) return null;
        stop = e + 1;
      } else if (c === ":") {
        k = j + 1;
        if (s[k] === ":") k++;
        stop = ident(k);
        if (stop === k) return null;
        if (s[stop] === "(") {
          e = closing(s, stop);
          if (e < 0) return null;
          stop = e + 1;
        }
      } else {
        return null;
      }
      subs.push(s.slice(j, stop));
      j = stop;
    }
    return { type: typ, subs: subs };
  }

  function renderCompound(c) { return (c.type || "") + c.subs.join("") || "*"; }

  function renderChain(chain) {
    var out = "";
    for (var i = 0; i < chain.length; i++) {
      out += renderCompound(chain[i].c);
      var k = chain[i].k;
      if (k && i < chain.length - 1) out += k === " " ? " " : " " + k + " ";
    }
    return out;
  }

  function copyCompound(c) { return { type: c.type, subs: c.subs.slice() }; }

  // One compound for an element that matches both, or null when no element can (two types).
  function mergeCompounds(a, b) {
    var ta = a.type, tb = b.type, typ = ta;
    if (ta && ta !== "*" && tb && tb !== "*") {
      if (asciiLower(ta) !== asciiLower(tb)) return null;
    } else if (!ta || ta === "*") {
      typ = tb || ta;
    }
    var c = copyCompound(a);
    c.type = typ;
    c.subs = c.subs.concat(b.subs);
    return c;
  }

  // Two chains of ancestors for one subject, joined: one before the other, or their last nodes
  // on one element.
  function ancestral(k) { return k === " " || k === ">"; }

  // Whether a node with combinator bk to the subject can come right before a node with
  // combinator ak to it, keeping bk (now to that node) and still standing as bk to the subject.
  function canPrecede(bk, ak) {
    if (bk === " ") return true;
    if (bk === "+") return false;
    return !ancestral(ak);
  }

  // The combinator to the subject of one element that two nodes stand for, or null.
  function bothCombinators(k1, k2) {
    if (ancestral(k1) !== ancestral(k2)) return null;
    if (ancestral(k1)) return k1 === ">" || k2 === ">" ? ">" : " ";
    return k1 === "+" || k2 === "+" ? "+" : "~";
  }

  // Two chains for the same subject, joined in each order they can take (see join in
  // mdict/selectors.lua).
  function joinChains(p, x) {
    if (!x.length) return [p.slice()];
    if (!p.length) return [x.slice()];
    var out = [], pl = p[p.length - 1], xl = x[x.length - 1];
    function add(chains, node) {
      for (var i = 0; i < chains.length && out.length <= SELECTORS_MAX; i++) {
        chains[i].push(node);
        out.push(chains[i]);
      }
    }
    if (canPrecede(xl.k, pl.k)) add(joinChains(p.slice(0, -1), x), pl);
    if (canPrecede(pl.k, xl.k)) add(joinChains(p, x.slice(0, -1)), xl);
    var k = bothCombinators(pl.k, xl.k), m = k && mergeCompounds(pl.c, xl.c);
    if (m) add(joinChains(p.slice(0, -1), x.slice(0, -1)), { c: m, k: k });
    return out;
  }

  function expandCompound(raw) {
    var parsed = parseCompound(raw);
    if (!parsed) return null;
    var alts = [{ chain: [], c: { type: parsed.type, subs: [] } }];
    for (var i = 0; i < parsed.subs.length; i++) {
      var sub = parsed.subs[i], m = /^:([A-Za-z0-9-]+)\(/.exec(sub), name = m && asciiLower(m[1]), next;
      if (name === "is" || name === "where" || name === "matches") {
        var args = [];
        splitList(sub.slice(name.length + 2, -1)).forEach(function (item) {
          // (forgiving: an argument that cannot be written out is left out)
          var ex = item !== "" && expandComplex(item);
          if (ex) args = args.concat(ex);
        });
        next = [];
        alts.forEach(function (alt) {
          args.forEach(function (e) {
            var merged = mergeCompounds(alt.c, e[e.length - 1].c);
            if (!merged) return;
            joinChains(alt.chain, e.slice(0, -1)).forEach(function (chain) {
              next.push({ chain: chain, c: copyCompound(merged) });
            });
          });
        });
        alts = next;
      } else if (name === "not") {
        // not (A or B) = not A and not B; not (a.b) = not a, or not b
        var items = splitList(sub.slice(5, -1));
        for (var t = 0; t < items.length; t++) {
          var ex = items[t] !== "" && expandComplex(items[t]);
          if (!ex) return null;
          for (var u = 0; u < ex.length; u++) {
            if (ex[u].length > 1) return null; // not with ancestors: no way to write it
            var c = ex[u][0].c, choices = [];
            if (c.type && c.type !== "*") choices.push(":not(" + c.type + ")");
            c.subs.forEach(function (s) { choices.push(":not(" + s + ")"); });
            next = [];
            alts.forEach(function (alt) {
              choices.forEach(function (ch) {
                var a = { chain: alt.chain, c: copyCompound(alt.c) };
                a.c.subs.push(ch);
                next.push(a);
              });
            });
            alts = next; // (none for :not(*): it matches nothing)
          }
        }
      } else {
        alts.forEach(function (alt) { alt.c.subs.push(sub); });
      }
      if (alts.length > SELECTORS_MAX) return null;
    }
    return alts;
  }

  function expandComplex(s) {
    var nodes = parseComplex(s);
    if (!nodes) return null;
    var alts = [[]];
    for (var i = 0; i < nodes.length; i++) {
      var ecs = expandCompound(nodes[i].raw), k = nodes[i].k, next = [];
      if (!ecs) return null;
      alts.forEach(function (alt) {
        ecs.forEach(function (e) {
          joinChains(alt, e.chain).forEach(function (chain) {
            chain.push({ c: e.c, k: k });
            next.push(chain);
          });
        });
      });
      if (next.length > SELECTORS_MAX) return null;
      alts = next;
    }
    return alts;
  }

  var NEW_SELECTORS = [":is(", ":where(", ":matches(", ":has("];

  function hasNewSelectors(s) {
    var low = asciiLower(s);
    for (var f = 0; f < NEW_SELECTORS.length; f++) if (low.indexOf(NEW_SELECTORS[f]) >= 0) return true;
    // :not() with more than one simple selector
    for (var from = 0;;) {
      var i = low.indexOf(":not(", from);
      if (i < 0) return false;
      var e = closing(s, i + 4);
      if (e < 0) return true;
      var items = splitList(s.slice(i + 5, e));
      if (items.length !== 1) return true;
      var c = parseCompound(items[0]);
      if (!c || c.subs.length + (c.type ? 1 : 0) !== 1) return true;
      from = e + 1;
    }
  }

  function flattenList(prelude) {
    if (!hasNewSelectors(prelude)) return null;
    var out = [], changed = false;
    splitList(prelude).forEach(function (item) {
      if (!hasNewSelectors(item)) { out.push(item); return; }
      changed = true;
      (expandComplex(item) || []).forEach(function (chain) {
        var s = renderChain(chain);
        if (!hasNewSelectors(s)) out.push(s);
      });
    });
    if (!changed || !out.length) return null; // (nothing left: the rule stays as it was)
    return out.join(", ");
  }

  var GROUP_RULES = { media: 1, supports: 1, document: 1, "-moz-document": 1, layer: 1, container: 1, scope: 1,
                      "starting-style": 1 };

  // Index of the "{" or ";" that ends the prelude starting at i, or of the "}" that ends the
  // block, or -1 at the end.
  function preludeEnd(css, i) {
    for (var n = css.length; i < n; i++) {
      var c = css[i], e;
      if (c === "/" && css[i + 1] === "*") {
        e = css.indexOf("*/", i + 2);
        if (e < 0) return -1;
        i = e + 1;
      } else if (c === "\\") {
        i++;
      } else if (c === '"' || c === "'") {
        e = stringEnd(css, i);
        i = e < 0 ? n - 1 : e;
      } else if (c === "(" || c === "[") {
        e = closing(css, i);
        i = e < 0 ? n - 1 : e;
      } else if (c === "{" || c === ";" || c === "}") {
        return i;
      }
    }
    return -1;
  }

  // Index of the "}" that closes the block opened at i.
  function blockEnd(css, i) {
    var depth = 0, n = css.length;
    for (; i < n; i++) {
      var c = css[i], e;
      if (c === "/" && css[i + 1] === "*") {
        e = css.indexOf("*/", i + 2);
        if (e < 0) return n - 1;
        i = e + 1;
      } else if (c === "\\") {
        i++;
      } else if (c === '"' || c === "'") {
        e = stringEnd(css, i);
        i = e < 0 ? n - 1 : e;
      } else if (c === "{") {
        depth++;
      } else if (c === "}") {
        if (--depth === 0) return i;
      }
    }
    return n - 1;
  }

  // Rewrites the rules from i to the "}" that closes their block; returns the index after it.
  function flattenRules(css, i, out) {
    var n = css.length;
    while (i < n) {
      var e = preludeEnd(css, i);
      if (e < 0) { out.push(css.slice(i)); return n; }
      var c = css[e];
      if (c === "}") { out.push(css.slice(i, e + 1)); return e + 1; }
      var prelude = css.slice(i, e), at = /^[ \t\n\r\f\v]*@([A-Za-z0-9-]+)/.exec(prelude), stop;
      if (c === ";") {
        out.push(css.slice(i, e + 1));
        i = e + 1;
      } else if (at && GROUP_RULES[asciiLower(at[1])]) {
        out.push(css.slice(i, e + 1));
        i = flattenRules(css, e + 1, out);
      } else if (at) {
        stop = blockEnd(css, e);
        out.push(css.slice(i, stop + 1));
        i = stop + 1;
      } else {
        stop = blockEnd(css, e);
        var lead = /^[ \t\n\r\f\v]*/.exec(prelude)[0], sel = prelude.slice(lead.length);
        var flat = /[:(]/.test(sel) ? flattenList(sel.replace(/\/\*[\s\S]*?\*\//g, "")) : null;
        out.push(flat ? lead + flat + " " : prelude);
        out.push(css.slice(e, stop + 1));
        i = stop + 1;
      }
    }
    return i;
  }

  function flattenSelectors(css) {
    var out = [];
    flattenRules(css, 0, out);
    return out.join("");
  }

  // CSS rewritten for what this WebView lacks.
  function rewriteCss(css, round, selectors) {
    if (round && !HAS_ROUND) css = unround(css);
    if (selectors && !HAS_SELECTORS) css = flattenSelectors(css);
    return css;
  }

  // Each marked stylesheet, rewritten, in place of its <link>, and the reader's override CSS
  // (once per document; started as the document loads). Resolves when they are all in.
  function rewriteSheet(link) {
    return fetch(link.href).then(function (r) { return r.ok ? r.text() : null; }).then(function (text) {
      if (text === null || !link.parentNode) return;
      var style = document.createElement("style");
      style.textContent = absoluteRefs(rewriteCss(text, link.hasAttribute("data-mdict-round"),
        link.hasAttribute("data-mdict-flat")), link.href);
      link.parentNode.replaceChild(style, link);
    }).catch(function () { /* the sheet stays as it was */ });
  }

  var unroundedSheets = null;
  function unroundSheets() {
    if (unroundedSheets) return unroundedSheets;
    var marks = [];
    if (!HAS_ROUND) marks.push("link[data-mdict-round]");
    if (!HAS_SELECTORS) marks.push("link[data-mdict-flat]");
    var links = marks.length ? Array.prototype.slice.call(document.querySelectorAll(marks.join(","))) : [];
    var own = el("mdict-user-css");
    if (own && !(HAS_ROUND && HAS_SELECTORS)) own.textContent = rewriteCss(own.textContent, true, true);
    unroundedSheets = Promise.all(links.map(rewriteSheet));
    return unroundedSheets;
  }

  // The entry's <style> elements and style attributes.
  function unroundStyles(root) {
    var styles = root.getElementsByTagName("style");
    for (var i = 0; i < styles.length; i++) {
      var css = styles[i].textContent;
      var round = !HAS_ROUND && /round\(/i.test(css), selectors = !HAS_SELECTORS && /:(is|where|matches|has|not)\(/i.test(css);
      if (round || selectors) styles[i].textContent = rewriteCss(css, round, selectors);
    }
    if (HAS_ROUND) return;
    var styled = root.querySelectorAll('[style*="round(" i]');
    for (var j = 0; j < styled.length; j++) styled[j].setAttribute("style", unround(styled[j].getAttribute("style")));
  }

  // The reader's font ("My font"). Its faces stand in for the families the dictionary's
  // stylesheets name (the @font-face rules of #mdict-user-font, see Document.userFontCss), which
  // misses text in generic families (serif, sans-serif, system-ui, ui-serif) and in families
  // only the entry's own styles name: such a family list gets "MDict User" put in front, so the
  // characters the reader's font is for take it and the others keep the dictionary's fonts.
  // ui-serif, ui-sans-serif, ui-monospace and ui-rounded (dictionaries made from macOS ones use
  // them) are unknown to Chromium, which draws their text in the default font, sans-serif on
  // Android: they get the generic family they stand for after them, with or without the
  // reader's font.
  var USER_FAMILY = "MDict User";
  var UI_GENERICS = { "ui-serif": "serif", "ui-sans-serif": "sans-serif", "ui-monospace": "monospace",
                      "ui-rounded": "sans-serif" };
  // pager stylesheets, which name no dictionary fonts
  var OWN_SHEETS = { "mdict-fonts": 1, "mdict-user-font": 1, "mdict-pager-css": 1 };
  var userFamilies; // lower-case names of the families with the reader's font; null: no reader's font
  var fontSheetsDone = typeof WeakSet === "function" ? new WeakSet() : null;

  function rulesOf(sheet) {
    try { return sheet.cssRules; } catch (e) { return null; } // another origin's sheet
  }

  // A family list split into its families, each as written (quoted or not).
  function familyItems(value) {
    var out = [], cur = "", quote = null;
    for (var i = 0; i < value.length; i++) {
      var c = value[i];
      if (quote) {
        if (c === "\\") { cur += c + (value[++i] || ""); continue; }
        if (c === quote) quote = null;
      } else if (c === '"' || c === "'") {
        quote = c;
      } else if (c === ",") {
        out.push(cur.trim());
        cur = "";
        continue;
      }
      cur += c;
    }
    out.push(cur.trim());
    return out;
  }

  function familyName(item) {
    var q = item.charAt(0);
    if ((q === '"' || q === "'") && item.length > 1 && item.charAt(item.length - 1) === q) {
      return item.slice(1, -1).replace(/\\(.)/g, "$1").toLowerCase();
    }
    return item.replace(/\s+/g, " ").toLowerCase();
  }

  function readUserFamilies() {
    if (userFamilies !== undefined) return userFamilies;
    userFamilies = null;
    var style = el("mdict-user-font");
    var rules = style && style.sheet && rulesOf(style.sheet);
    if (!rules) return null;
    userFamilies = {};
    for (var i = 0; i < rules.length; i++) {
      var f = rules[i].style && rules[i].style.getPropertyValue("font-family");
      if (f) userFamilies[familyName(f.trim())] = true;
    }
    return userFamilies;
  }

  // The family list a font-family value should have, or null to keep it.
  function fixedFamilies(value) {
    if (!value || /\b(var|env|attr)\(/i.test(value) || /^\s*(inherit|initial|unset|revert|revert-layer)\s*$/i.test(value)) {
      return null;
    }
    var items = familyItems(value), changed = false;
    if (!items[0]) return null;
    for (var i = 0; i < items.length; i++) {
      var generic = UI_GENERICS[items[i].toLowerCase()];
      if (generic && items.indexOf(generic) < 0) {
        items.splice(i + 1, 0, generic);
        changed = true;
      }
    }
    var user = readUserFamilies();
    var first = familyName(items[0]);
    if (user && first !== USER_FAMILY.toLowerCase() && !user[first]) {
      items.unshift('"' + USER_FAMILY + '"');
      changed = true;
    }
    return changed ? items.join(", ") : null;
  }

  function fixFontFamily(style) {
    var value = style.getPropertyValue("font-family");
    var fixed = value && fixedFamilies(value);
    if (fixed) style.setProperty("font-family", fixed, style.getPropertyPriority("font-family"));
  }

  function fixFontRules(rules, depth) {
    for (var i = 0; i < rules.length; i++) {
      var r = rules[i];
      if (r.type === 1) fixFontFamily(r.style); // a style rule (not @font-face or a keyframe)
      if (r.type === 3 && r.styleSheet && depth < 4) fixFontSheet(r.styleSheet, depth + 1); // @import
      if (r.type !== 7 && r.cssRules) fixFontRules(r.cssRules, depth); // @media, @supports, nesting
    }
  }

  function fixFontSheet(sheet, depth) {
    if (fontSheetsDone) {
      if (fontSheetsDone.has(sheet)) return;
      fontSheetsDone.add(sheet);
    }
    var rules = rulesOf(sheet);
    if (rules) fixFontRules(rules, depth);
  }

  // The stylesheets of the page and of the entry (each once), and the entry's style attributes
  // and <font face>.
  function fixFonts(root) {
    var sheets = document.styleSheets;
    for (var i = 0; i < sheets.length; i++) {
      var owner = sheets[i].ownerNode;
      if (!(owner && OWN_SHEETS[owner.id] === 1)) fixFontSheet(sheets[i], 0);
    }
    var styled = root.querySelectorAll("[style]");
    for (var j = 0; j < styled.length; j++) fixFontFamily(styled[j].style);
    var fonts = root.querySelectorAll("font[face]");
    for (var k = 0; k < fonts.length; k++) {
      var face = fonts[k].getAttribute("face");
      var fixed = !fonts[k].style.fontFamily && fixedFamilies(face);
      if (fixed) fonts[k].style.fontFamily = fixed;
    }
  }

  function measureViewport() {
    state.W = window.innerWidth;
    // a bridge can keep a strip below the pages for itself (KOBridge.reserve CSS pixels)
    state.H = window.innerHeight - ((window.KOBridge && KOBridge.reserve) | 0);
    state.dpr = window.devicePixelRatio || 1;
    var root = document.documentElement;
    root.style.setProperty("--mdict-page-w", state.W + "px");
    root.style.setProperty("--mdict-page-h", state.H + "px");
  }

  // Handlers an entry's scripts set for the page's DOMContentLoaded or load (Chambers 13th
  // shows its entries only once its DOMContentLoaded handler has run). Entries are swapped
  // into a page that loaded long before, so these events never come: the pager calls the
  // handlers itself once the entry's scripts have run, as a browser would for each page.
  // A handler an external script set is kept and called for each entry that has that script
  // (the script runs once per document); one an inline script set is called once.
  var READY_EVENTS = { DOMContentLoaded: true, load: true };
  var ready = { handlers: [], src: undefined }; // src: the script running (null: inline)
  function hookReady(target) {
    var add = target.addEventListener;
    target.addEventListener = function (type, fn) {
      if (ready.src !== undefined && READY_EVENTS[type] === true && fn) {
        ready.handlers.push({ type: type, fn: fn, target: this, src: ready.src });
        return;
      }
      return add.apply(this, arguments);
    };
  }
  hookReady(document);
  hookReady(window);

  // Runs fn as part of the script src (null: inline), catching the handlers it sets.
  function asScript(src, fn) {
    var onload = window.onload;
    ready.src = src;
    try { fn(); } finally {
      ready.src = undefined;
      if (window.onload !== onload && typeof window.onload === "function") {
        ready.handlers.push({ type: "load", fn: window.onload, target: window, src: src });
        window.onload = onload;
      }
    }
  }

  // Calls the ready handlers for an entry whose external scripts are srcs.
  function fireReady(srcs) {
    var all = ready.handlers.filter(function (h) { return h.src === null || srcs[h.src]; });
    var kept = ready.handlers.filter(function (h) { return h.src !== null; });
    ready.handlers = [];
    ["DOMContentLoaded", "load"].forEach(function (type) {
      // a handler may set more: they run once, in turn
      for (var i = 0; i < all.length; i++) {
        var h = all[i];
        if (h.type !== type) continue;
        try {
          asScript(null, function () {
            if (typeof h.fn === "function") h.fn.call(h.target, new Event(type));
            else if (h.fn && typeof h.fn.handleEvent === "function") h.fn.handleEvent(new Event(type));
          });
        } catch (e) { /* a broken handler must not stop the entry */ }
        if (ready.handlers.length) {
          all = all.concat(ready.handlers.map(function (n) { n.src = null; return n; }));
          ready.handlers = [];
        }
      }
    });
    ready.handlers = kept;
  }

  var monokakidoDirections = new WeakMap();

  function savedMonokakidoDirection(stem) {
    try { return localStorage.getItem("monokakido:settings:" + stem + ":direction"); }
    catch (e) { return null; }
  }

  function refreshMonokakidoSettings() {
    var books = window.monokakidoSettings;
    if (!(books instanceof Map)) return;
    // About can change the saved direction in a different WebView. The export
    // reads it when it creates the book controller and keeps it in that controller.
    books.forEach(function (book, stem) {
      if (monokakidoDirections.has(book) && monokakidoDirections.get(book) !== savedMonokakidoDirection(stem)) {
        books.delete(stem);
      }
    });
  }

  function monokakidoSettingsReady() {
    var books = window.monokakidoSettings;
    if (!(books instanceof Map)) return;
    var pending = [];
    books.forEach(function (book, stem) {
      if (!monokakidoDirections.has(book)) monokakidoDirections.set(book, savedMonokakidoDirection(stem));
      pending.push(book.ready);
    });
    // A replacement controller appends the same stylesheet as the previous one.
    var styles = new Set();
    document.head.querySelectorAll('link[href$="/monokakido-settings.css"]').forEach(function (sheet) {
      if (styles.has(sheet.href)) {
        sheet.remove();
        return;
      }
      styles.add(sheet.href);
      if (!sheet.sheet) pending.push(new Promise(function (resolve) {
        sheet.addEventListener("load", resolve, { once: true });
        sheet.addEventListener("error", resolve, { once: true });
      }));
    });
    // The reader settings use a two-second request for settings.ini.
    return withTimeout(Promise.all(pending), 2200);
  }

  // Re-creates scripts in entry order. Monokakido settings use the script's
  // previous sibling to find the article or About panel, on each lookup.
  function runScripts(container, opts) {
    var skip = Array.isArray(opts.skipScripts) ? opts.skipScripts : [];
    var scripts = Array.prototype.slice.call(container.querySelectorAll("script"));
    var chain = Promise.resolve();
    var srcs = {}, any = false, settings = false;
    scripts.forEach(function (old) {
      var src = old.getAttribute("src");
      var name = src && src.split(/[\\/]/).pop().split(/[?#]/)[0];
      var run = opts.runScripts && skip.indexOf(name) < 0;
      var inPlace = run && name === "monokakido-settings.js";
      if (!inPlace) old.remove();
      if (!run) return;
      if (src) {
        srcs[src] = any = true;
        if (inPlace) {
          settings = true;
        } else {
          if (state.loadedScripts[src]) return;
          state.loadedScripts[src] = true;
        }
        state.scripts = true;
        chain = chain.then(function () {
          return withTimeout(new Promise(function (resolve) {
            var s = document.createElement("script");
            if (inPlace) {
              if (!old.parentNode) return resolve();
              refreshMonokakidoSettings();
              for (var i = 0; i < old.attributes.length; i++) {
                var attr = old.attributes[i];
                s.setAttribute(attr.name, attr.value);
              }
            } else {
              s.src = src;
            }
            // it runs just before onload: its handlers are caught from now until then
            var onload = window.onload;
            ready.src = src;
            s.onload = s.onerror = function () {
              ready.src = undefined;
              if (window.onload !== onload && typeof window.onload === "function") {
                ready.handlers.push({ type: "load", fn: window.onload, target: window, src: src });
                window.onload = onload;
              }
              if (inPlace) s.remove();
              resolve();
            };
            if (inPlace) old.parentNode.replaceChild(s, old);
            else document.head.appendChild(s);
          }), 1500).then(function () { ready.src = undefined; });
        });
      } else {
        var code = old.textContent;
        state.scripts = any = true;
        chain = chain.then(function () {
          try {
            asScript(null, function () {
              var s = document.createElement("script");
              s.textContent = code;
              document.head.appendChild(s);
              document.head.removeChild(s);
            });
          } catch (e) { /* a broken inline script must not stop the entry */ }
        });
      }
    });
    return chain.then(function () {
      if (any) fireReady(srcs);
      if (settings) return monokakidoSettingsReady();
    });
  }

  function loaded(img) {
    if (img.complete) return null;
    return new Promise(function (r) {
      img.addEventListener("load", r, { once: true });
      img.addEventListener("error", r, { once: true });
    });
  }

  // An image whose width and height its own style sets (a list of thumbnails in boxes)
  // takes the same room loaded or not. Not a share of the height (in a box whose height is
  // not set, the picture's own), nor a size left to the picture, a keyword or a variable.
  var OPEN_SIZE = /auto|content|fill|stretch|intrinsic|inherit|initial|unset|revert|var\(/i;
  function sized(img) {
    var w = img.style.width, h = img.style.height;
    return !!(w && h) && !OPEN_SIZE.test(w) && !OPEN_SIZE.test(h) && h.indexOf("%") < 0;
  }

  // Images whose picture did not come. A picture of the dictionary that the WebView asks for
  // while KOReader is not waiting on it (newer WebViews fetch lazy pictures pages ahead once a
  // page is drawn) is not extracted in time: the WebView gets nothing after 4 s.
  var failed = typeof WeakSet === "function" ? new WeakSet() : null;
  var retried = failed && new WeakSet();
  if (failed) {
    document.addEventListener("error", function (e) {
      if (e.target && e.target.tagName === "IMG") failed.add(e.target);
    }, true);
  }

  // Asks once more for a picture that did not come (the page that shows it waits for it).
  function retry(img) {
    if (!failed || !failed.has(img) || retried.has(img) || !img.isConnected) return false;
    failed.delete(img);
    retried.add(img);
    if (img.getAttribute("srcset")) img.srcset = img.getAttribute("srcset");
    if (img.getAttribute("src")) img.src = img.getAttribute("src");
    return !img.complete;
  }

  // A lazily loaded image is fetched once the WebView finds it near the viewport: one pages
  // away, never while the layout waits for it (it was laid out without its picture, and the
  // pages moved when it came).
  function fetchNow(img) {
    if (img.loading === "lazy") img.loading = "eager";
  }

  // Waits for the images that can move the layout when they arrive: not those in a hidden
  // part of the entry or whose box is set (a page waits for those it shows: picturesShown).
  function waitForImages(container, ms) {
    var imgs = Array.prototype.slice.call(container.querySelectorAll("img")).filter(function (img) {
      return !img.complete && !sized(img) && img.getClientRects().length > 0;
    });
    if (!imgs.length) return Promise.resolve();
    imgs.forEach(fetchNow);
    return withTimeout(Promise.all(imgs.map(loaded)), ms);
  }

  // Whether a box (an empty one: where it sits) is in v, the part of the viewport the shown
  // page covers. A picture across a page break is on both pages.
  function onShownPage(r, v) {
    var x = r.right > r.left ? r.right > v.left : r.left >= v.left;
    var y = r.bottom > r.top ? r.bottom > v.top : r.top >= v.top;
    return x && y && r.left < v.right && r.top < v.bottom;
  }

  // Waits for the images on the shown page that have not arrived, so the capture has them.
  function picturesShown(ms) {
    var v = viewBox();
    var on = function (r) { return onShownPage(r, v); };
    var imgs = Array.prototype.filter.call(el("mdict-zoom").querySelectorAll("img"), function (img) {
      if (img.complete && !(failed && failed.has(img))) return false;
      if (!Array.prototype.some.call(rectsOf(img), on)) return false;
      return !img.complete || retry(img);
    });
    if (!imgs.length) return Promise.resolve();
    return withTimeout(Promise.all(imgs.map(loaded)), ms);
  }

  // Waits for the pictures of the page just shown (the host captures it next).
  function shownWithPictures(ms) {
    var n = state.page;
    return picturesShown(ms).then(function () { if (state.page === n) state.pictured = n; });
  }

  // Lets multi-column layout break the entry where a reader would expect.
  //  - Scroll containers are monolithic: an entry root with overflow:auto would be
  //    clipped to one page. Make them fragmentable while keeping clipping where the
  //    entry asked for it.
  //  - An inline element holding blocks (a span around a definition and its examples)
  //    is split around them, and the layout then only breaks before the whole run of
  //    blocks: an entry a little taller than the page moved all of it to the next
  //    page. Such an element is left out of the layout (display: contents), so its
  //    blocks break like any others and its text stays on the lines it was on; not
  //    links, and not elements that draw something of their own.
  //  - Space after the entry's last lines is dropped (see trailing).
  var CLIP = (window.CSS && CSS.supports && CSS.supports("overflow", "clip")) ? "clip" : "visible";
  var BLOCK_LEVEL = { block: 1, "flow-root": 1, "list-item": 1, table: 1, flex: 1, grid: 1 };
  var RUBY_PARTS = { RT: 1, RP: 1, RB: 1, RTC: 1 };
  var CONTENTS = "data-mdict-contents";
  function fragmentable(zoom) {
    var all = zoom.getElementsByTagName("*"), styles = new Map(), unwrap = new Set(), fixes = [];
    function style(e) {
      var cs = styles.get(e);
      if (!cs) styles.set(e, cs = getComputedStyle(e));
      return cs;
    }
    var fix = function (o) { return o === "auto" || o === "scroll" ? "visible" : o === "hidden" ? CLIP : o; };
    // reads every style first: a write in between would make each read lay out again
    for (var i = 0; i < all.length; i++) {
      var e = all[i], cs = style(e);
      // Chromium before 121 lays ruby text out as a block (ruby > rt { display: block }):
      // it is part of its ruby, which must stay whole.
      if (BLOCK_LEVEL[cs.display] && !RUBY_PARTS[e.tagName] && cs.float === "none" && cs.position !== "absolute"
          && cs.position !== "fixed") {
        for (var p = e.parentElement; p && p !== zoom && !unwrap.has(p); p = p.parentElement) {
          var ps = style(p);
          if (ps.display !== "inline" || !plainInline(p, ps, style(p.parentElement))) break;
          unwrap.add(p);
        }
      }
      var ox = cs.overflowX, oy = cs.overflowY;
      if (ox === "visible" && oy === "visible" || ox === "clip" && oy === "clip") continue;
      // overflow other than visible made it a block formatting context (contains floats)
      fixes.push([e, fix(ox), fix(oy), cs.display === "block"]);
    }
    var trim = trailing(zoom, style, unwrap), trimmed = zoom.querySelectorAll("[" + TRIM + "]");
    for (var q = 0; q < trimmed.length; q++) trimmed[q].removeAttribute(TRIM);
    for (var r = 0; r < trim.length; r++) trim[r][0].setAttribute(TRIM, trim[r][1]);
    unwrap.forEach(function (u) {
      u.setAttribute(CONTENTS, "");
      u.style.setProperty("display", "contents", "important");
    });
    for (var k = 0; k < fixes.length; k++) {
      var f = fixes[k];
      f[0].style.setProperty("overflow-x", f[1], "important");
      f[0].style.setProperty("overflow-y", f[2], "important");
      if (f[3]) f[0].style.setProperty("display", "flow-root", "important");
    }
  }

  // An inline element that is only a container for its text: nothing it draws or
  // sets for itself alone (as opposed to what its content inherits) is lost when it
  // is left out of the layout.
  function plainInline(e, cs, parent) {
    if (e.tagName === "A" || e.tagName === "RUBY" || ATOMIC[e.tagName]) return false;
    if (cs.position !== "static" || cs.verticalAlign !== "baseline" || cs.unicodeBidi !== "normal") return false;
    if (cs.writingMode !== parent.writingMode || cs.textCombineUpright && cs.textCombineUpright !== "none") return false;
    // (e-ink mode draws a light background as the white paper: inkBackgrounds)
    if (cs.textDecorationLine !== "none" || cs.backgroundImage !== "none"
        || !clear(cs.backgroundColor) && e.getAttribute(INK) !== "light") return false;
    if (cs.boxShadow !== "none" || cs.outlineStyle !== "none" || cs.opacity !== "1") return false;
    if (cs.transform !== "none" || cs.filter !== "none" || cs.clipPath !== "none") return false;
    if (cs.counterReset !== "none" || cs.counterIncrement !== "none") return false;
    var sides = ["Top", "Right", "Bottom", "Left"];
    for (var i = 0; i < 4; i++) {
      var s = sides[i];
      if (parseFloat(cs["border" + s + "Width"]) || parseFloat(cs["padding" + s]) || parseFloat(cs["margin" + s])) return false;
    }
    return true;
  }

  // (alpha 0; rgb(0, 0, 0) is black)
  function clear(color) { return color === "transparent" || /^rgba\([^)]*,\s*0\)$/.test(color); }

  // E-ink mode (pager.css) draws all text black, and the backgrounds marked here black
  // or white instead of tinted. A dark one turns black under white text: a reversed
  // label or a heading bar still stands out. Any other opaque one turns white, so it
  // still hides what it covered (a caption over its box's border); a see-through one
  // goes. Marked again at each layout, from the entry's own colours, which pager.css
  // leaves alone on elements without a mark.
  var INK = "data-mdict-ink";
  function rgbaOf(color) {
    var m = /^rgba?\(([^)]*)\)$/.exec(color);
    var v = m ? m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat) : [];
    return v.length >= 3 ? [v[0], v[1], v[2], v.length > 3 ? v[3] : 1] : null;
  }
  // relative luminance (0 black .. 1 white) of a colour drawn over white paper
  function luminance(c) {
    var lin = function (v) {
      v = (c[3] * v + (1 - c[3]) * 255) / 255;
      return v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
    };
    return 0.2126 * lin(c[0]) + 0.7152 * lin(c[1]) + 0.0722 * lin(c[2]);
  }
  function textLength(root) {
    var n = 0, walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    for (var t = walker.nextNode(); t; t = walker.nextNode()) {
      var p = t.parentNode.nodeName;
      if (p !== "STYLE" && p !== "SCRIPT" && p !== "TEMPLATE") n += t.data.length;
    }
    return n;
  }
  function inkBackgrounds(zoom) {
    var marked = zoom.querySelectorAll("[" + INK + "]");
    for (var i = 0; i < marked.length; i++) marked[i].removeAttribute(INK);
    if (!document.body.classList.contains("mdict-eink")) return;
    // reads every style first: a write in between would make each read compute styles again
    var all = zoom.getElementsByTagName("*"), marks = [], dark = [], text = -1;
    for (var j = 0; j < all.length; j++) {
      var e = all[j], bg = getComputedStyle(e).backgroundColor;
      if (clear(bg) || e.hasAttribute("data-mdict-overlay")) continue;
      var c = rgbaOf(bg), mark = "clear";
      if (c && !ATOMIC[e.tagName]) {
        if (luminance(c) < 0.4) {
          // a dark background behind most of the entry is the page's: white paper instead
          if (text < 0) text = textLength(zoom);
          mark = textLength(e) * 2 > text ? "light" : "dark";
        } else if (c[3] >= 1) {
          mark = "light";
        }
      }
      // (in document order: an element comes after those that hold it)
      var inDark = false;
      for (var d = 0; d < dark.length && !inDark; d++) inDark = dark[d].contains(e);
      if (mark === "dark") dark.push(e);
      // inside a black one, a white one sets its text black again
      else if (mark === "light" && inDark) mark = "paper";
      // white already: nothing to change (marking it would compute what it holds again)
      else if (mark === "light" && c[0] + c[1] + c[2] >= 765) continue;
      marks.push(e, mark);
    }
    for (var k = 0; k < marks.length; k += 2) marks[k].setAttribute(INK, marks[k + 1]);
  }

  // An entry can end with space below its last lines, such as the margin of a desktop
  // window. It only costs a page: when the last lines just fit, the layout moves them to
  // the next page so that the space after them fits too. Its last boxes lose their end
  // margin, and their end padding where nothing is drawn around it (pager.css).
  // Returns them as [element, "margin" or "all"], from styles read before any write.
  var TRIM = "data-mdict-trim";
  var FLOW = { block: 1, "flow-root": 1, "list-item": 1 };
  function trailing(zoom, style, unwrap) {
    var out = [], axis = state.vertical ? "vertical-rl" : "horizontal-tb";
    for (var node = zoom; node;) {
      var e = node.lastChild, cs = null;
      for (; e; e = e.previousSibling) {
        if (e.nodeType === 3 && e.data.trim()) return out;
        if (e.nodeType !== 1) continue;
        cs = style(e);
        if (cs.display !== "none" && cs.position !== "absolute" && cs.position !== "fixed") break;
      }
      if (!e) return out;
      // left out of the layout (see fragmentable): what it holds is its parent's
      if (cs.display === "contents" || unwrap.has(e)) { node = e; continue; }
      if (!FLOW[cs.display] || cs.float !== "none" || cs.writingMode !== axis) return out;
      var drawn = parseFloat(cs.getPropertyValue("border-block-end-width")) || !clear(cs.backgroundColor)
        || cs.backgroundImage !== "none" || cs.boxShadow !== "none" || cs.outlineStyle !== "none";
      out.push([e, drawn ? "margin" : "all"]);
      node = drawn ? null : e;
    }
    return out;
  }

  // Detects vertical writing from what the entry's own CSS computes for its
  // main content, before the pager's axis is chosen.
  function detectVertical(zoom) {
    // Text inside the outermost vertical boxes, against all text: a record
    // can hold several entries, each in its own vertical root.
    var verticalLen = 0;
    var queue = Array.prototype.slice.call(zoom.children);
    for (var depth = 0; depth < 5 && queue.length; depth++) {
      var next = [];
      for (var i = 0; i < queue.length; i++) {
        var node = queue[i];
        var wm = getComputedStyle(node).writingMode;
        if (wm && (wm.indexOf("vertical") === 0 || wm.indexOf("tb") === 0 || wm.indexOf("sideways") === 0)) {
          verticalLen += (node.textContent || "").length;
        } else {
          next = next.concat(Array.prototype.slice.call(node.children));
        }
      }
      queue = next;
    }
    var total = (zoom.textContent || "").length;
    return total > 0 && verticalLen >= total * 0.5;
  }

  function content() { return el("mdict-content"); }

  // Boxes of what the entry holds, in viewport pixels. Chromium before 128 gives them in the
  // pixels of the zoomed element that holds them (the viewport's divided by the text size):
  // taps then found their target pages too early, and links were missed.
  function scaled(r) {
    var s = state.rectScale;
    if (s === 1) return r;
    return { left: r.left * s, top: r.top * s, right: r.right * s, bottom: r.bottom * s,
             width: r.width * s, height: r.height * s };
  }
  function rectsOf(node) {
    var list = node.getClientRects();
    return state.rectScale === 1 ? list : Array.prototype.map.call(list, scaled);
  }
  function boxOf(node) { return scaled(node.getBoundingClientRect()); }

  // Whether this Chromium does that: a 10 px box in an element zoomed twice measures 10, not 20.
  var zoomedBoxes = null;
  function boxesZoomed() {
    if (zoomedBoxes === null) {
      var probe = document.createElement("mdict-probe");
      probe.style.cssText = "display: block !important; position: absolute !important;"
        + " visibility: hidden !important; zoom: 2 !important";
      probe.innerHTML = '<mdict-probe style="display: block !important; width: 10px !important;'
        + ' height: 10px !important; padding: 0 !important; border: 0 !important; zoom: 1 !important"></mdict-probe>';
      document.body.appendChild(probe);
      zoomedBoxes = probe.firstChild.getBoundingClientRect().width < 15;
      document.body.removeChild(probe);
    }
    return zoomedBoxes;
  }

  var ATOMIC = { IMG: true, svg: true, VIDEO: true, CANVAS: true, IFRAME: true, OBJECT: true, EMBED: true };

  // False for content the entry keeps out of view, such as closed <details>
  // sections: it still reports boxes, at positions that mean nothing.
  function shown(node) {
    var e = node.nodeType === 1 ? node : node.parentElement;
    // an element left out of the layout has no box of its own to check
    while (e && e.hasAttribute(CONTENTS)) e = e.parentElement;
    if (!e) return false;
    if (e.checkVisibility) return e.checkVisibility();
    for (var n = e; n; n = n.parentElement) {
      if (n.tagName === "DETAILS" && !n.open) {
        var s = e.closest("summary");
        if (!s || s.parentElement !== n) return false;
      }
    }
    return true;
  }

  // columns -----------------------------------------------------------------

  function countColumns() {
    var c = content();
    var size = state.vertical ? state.H : state.W;
    var extent = state.vertical ? c.scrollHeight : c.scrollWidth;
    // Trailing empty columns can appear when the last fragment ends exactly
    // on a page edge; trim pages that contain no rendered boxes.
    var pages = Math.max(1, Math.ceil((extent - 1) / size));
    while (pages > 1 && !pageHasContent(pages - 1)) pages--;
    return pages;
  }

  function pageHasContent(n) {
    // Measure the last column at its existing coordinates to avoid moving the
    // page just to inspect it. countColumns always runs with page zero shown.
    var dx = state.vertical ? 0 : n * state.W;
    var dy = state.vertical ? n * state.H : 0;
    var walker = document.createTreeWalker(el("mdict-zoom"), NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    var range = document.createRange();
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      var rects;
      if (node.nodeType === 3) {
        if (!node.data.trim() || !shown(node)) continue;
        range.selectNodeContents(node);
        rects = rectsOf(range);
      } else if (ATOMIC[node.tagName] && shown(node)) {
        rects = rectsOf(node);
      } else {
        continue;
      }
      for (var i = 0; i < rects.length; i++) {
        var r = rects[i];
        if (r.width > 0 && r.height > 0 && r.right > dx && r.bottom > dy
            && r.left < dx + state.W && r.top < dy + state.H) return true;
      }
    }
    return false;
  }

  // Ancestors that clip or take content out of flow on purpose.
  function hiddenOnPurpose(e) {
    var zoom = el("mdict-zoom");
    for (; e && e !== zoom; e = e.parentElement) {
      var cs = getComputedStyle(e);
      if (cs.position === "absolute" || cs.position === "fixed" || cs.visibility === "hidden") return true;
      if (cs.overflowX !== "visible" || cs.overflowY !== "visible") return true;
    }
    return false;
  }

  // True when columns leave text outside every page: a box that cannot be
  // fragmented and is taller (wider, for vertical text) than a page overflows
  // its column and is cut off.
  function columnsLoseText() {
    var walker = document.createTreeWalker(el("mdict-zoom"), NodeFilter.SHOW_TEXT);
    var range = document.createRange();
    var lost = 0, total = 0, slack = 4;
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      var len = node.data.trim().length;
      if (!len || !shown(node)) continue;
      total += len;
      range.selectNodeContents(node);
      var rects = rectsOf(range), out = false;
      for (var i = 0; i < rects.length && !out; i++) {
        var r = rects[i];
        if (!(r.width > 0 && r.height > 0)) continue;
        out = state.vertical ? (r.left < -slack || r.right > state.W + slack)
                             : (r.top < -slack || r.bottom > state.H + slack);
      }
      if (out && !hiddenOnPurpose(node.parentElement)) lost += len;
    }
    return lost > 0 && (lost >= 20 || lost >= total * 0.02);
  }

  // slices ------------------------------------------------------------------

  // Position along the reading axis, from the start edge of the content:
  // top down for horizontal text, right to left for vertical-rl.
  function axisSpan(r, c) {
    return state.vertical ? [c.right - r.right, c.right - r.left] : [r.top - c.top, r.bottom - c.top];
  }

  // Page start offsets: a page ends where the next one would cut a line or
  // an image in two, unless that line alone is longer than a page.
  function sliceOffsets() {
    var c = content().getBoundingClientRect();
    var extent = state.vertical ? c.width : c.height;
    var size = state.vertical ? state.W : state.H;
    var spans = [];
    var walker = document.createTreeWalker(el("mdict-zoom"), NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    var range = document.createRange();
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      var rects;
      if (node.nodeType === 3) {
        if (!node.data.trim() || !shown(node)) continue;
        range.selectNodeContents(node);
        rects = rectsOf(range);
      } else if (ATOMIC[node.tagName] && shown(node)) {
        rects = [boxOf(node)];
      } else {
        continue;
      }
      for (var i = 0; i < rects.length; i++) {
        if (rects[i].width > 0 && rects[i].height > 0) spans.push(axisSpan(rects[i], c));
      }
    }
    spans.sort(function (a, b) { return a[0] - b[0]; });
    var merged = [];
    for (var j = 0; j < spans.length; j++) {
      var sp = spans[j], last = merged[merged.length - 1];
      if (last && sp[0] < last[1] - 0.5) {
        if (sp[1] > last[1]) last[1] = sp[1];
      } else {
        merged.push([sp[0], sp[1]]);
      }
    }
    var offs = [0], start = 0, k = 0;
    while (start + size < extent - 1) {
      var end = start + size, brk = end;
      while (k < merged.length && merged[k][1] <= end) k++;
      if (k < merged.length && merged[k][0] < end && merged[k][0] > start + 1) brk = Math.floor(merged[k][0]);
      offs.push(brk);
      start = brk;
    }
    return { offs: offs, extent: extent };
  }

  function sliceEnd(n) {
    var sl = state.slices;
    return n + 1 < sl.offs.length ? sl.offs[n + 1] : sl.extent;
  }

  // both modes --------------------------------------------------------------

  function applyTransform(n) {
    var c = content();
    if (scrollable()) return;
    if (state.mode === "slices") {
      var sl = state.slices, off = sl.offs[n] || 0, cut = sl.extent - sliceEnd(n);
      if (state.vertical) {
        c.style.transform = "translateX(" + (state.W - sl.extent + off) + "px)";
        c.style.clipPath = "inset(0 " + off + "px 0 " + cut + "px)";
      } else {
        c.style.transform = "translateY(" + (-off) + "px)";
        c.style.clipPath = "inset(" + off + "px 0 " + cut + "px 0)";
      }
      return;
    }
    c.style.clipPath = "";
    c.style.transform = state.vertical
      ? "translateY(" + (-n * state.H) + "px)"
      : "translateX(" + (-n * state.W) + "px)";
  }

  // A viewer an entry's script opened over the entry (position: fixed), if one is shown.
  // It covers the page, so while it is open the pages are not moved under it: a
  // transformed ancestor would carry it off screen.
  function openOverlay() {
    var zoom = el("mdict-zoom"), list = state.overlays;
    for (var i = list.length - 1; i >= 0; i--) {
      var e = list[i];
      if (!zoom.contains(e)) { list.splice(i, 1); continue; }
      if (shown(e) && getComputedStyle(e).position === "fixed") return e;
    }
    return null;
  }

  function isHelpTooltip(overlay) {
    return overlay && overlay.classList.contains("hkoup-help-tooltip");
  }

  function dismissHelpTooltip() {
    // The export resets its trigger on an outside click. Hit the background
    // to avoid activating a control underneath the tooltip.
    el("mdict-zoom").dispatchEvent(new MouseEvent("click", { bubbles: true }));
  }

  function present() {
    applyTransform(state.page);
    if (openOverlay()) {
      content().style.transform = "none";
      content().style.clipPath = "";
    }
    drawPlayer();
  }

  // Lays the entry out in the requested pagination mode ("auto" tries columns first).
  function layout(mode) {
    state.page = 0;
    state.pictured = -1;
    state.mode = "columns";
    state.slices = null;
    document.body.classList.remove("mdict-slices");
    applyTransform(0);
    if (mode !== "slices") {
      state.pages = countColumns();
      if (mode === "columns" || !columnsLoseText()) return;
    }
    state.mode = "slices";
    document.body.classList.add("mdict-slices");
    state.slices = sliceOffsets();
    state.pages = state.slices.offs.length;
    applyTransform(0);
  }

  // Page index of a client rect measured while page `state.page` is shown.
  function pageOfRect(r) {
    var pane = state.mode === "search-pages" && scrollPane();
    if (pane) {
      var bounds = boxOf(pane), metrics = searchPageMetrics(pane);
      var offset = pane.classList.contains("mdict-inline-vertical") ? bounds.right - r.right : r.top - bounds.top;
      var findPage = Math.floor((paneScroll(pane) + offset / state.rectScale) / metrics.step);
      return Math.max(0, Math.min(state.pages - 1, findPage));
    }
    if (state.mode === "slices") {
      var pos = axisSpan(r, content().getBoundingClientRect())[0] + 0.5;
      var offs = state.slices.offs, lo = 0, hi = offs.length - 1;
      while (lo < hi) {
        var mid = (lo + hi + 1) >> 1;
        if (offs[mid] <= pos) lo = mid; else hi = mid - 1;
      }
      return lo;
    }
    if (state.vertical) {
      return Math.floor((r.top + state.page * state.H + 0.5) / state.H);
    }
    return Math.floor((r.left + state.page * state.W + 0.5) / state.W);
  }

  // How far a rect measured on the shown page moves when page p is shown.
  function shiftTo(p) {
    var pane = state.mode === "search-pages" && scrollPane();
    if (pane) {
      var metrics = searchPageMetrics(pane);
      var delta = (paneScroll(pane) - Math.min(metrics.last, p * metrics.step)) * state.rectScale;
      return pane.classList.contains("mdict-inline-vertical") ? { x: -delta, y: 0 } : { x: 0, y: delta };
    }
    if (state.mode === "slices") {
      var d = state.slices.offs[state.page] - state.slices.offs[p];
      return state.vertical ? { x: -d, y: 0 } : { x: 0, y: d };
    }
    return state.vertical ? { x: 0, y: (state.page - p) * state.H } : { x: (state.page - p) * state.W, y: 0 };
  }

  function toDevice(r) {
    var d = state.dpr;
    return {
      x0: Math.round(r.left * d), y0: Math.round(r.top * d),
      x1: Math.round(r.right * d), y1: Math.round(r.bottom * d),
    };
  }

  // The part of the viewport the shown page covers (a slice can be shorter than the viewport).
  function viewBox() {
    if (state.mode === "slices") {
      var len = sliceEnd(state.page) - state.slices.offs[state.page];
      return state.vertical ? { left: Math.max(0, state.W - len), top: 0, right: state.W, bottom: state.H }
                            : { left: 0, top: 0, right: state.W, bottom: Math.min(state.H, len) };
    }
    return { left: 0, top: 0, right: state.W, bottom: state.H };
  }

  function visible(r) {
    var v = viewBox();
    return r.width > 0 && r.height > 0 && r.right > v.left && r.bottom > v.top && r.left < v.right && r.top < v.bottom;
  }

  function findAnchor(id) {
    if (!id) return null;
    var zoom = el("mdict-zoom");
    var target = null;
    try { target = zoom.querySelector("#" + CSS.escape(id)); } catch (e) { target = null; }
    if (!target) target = zoom.querySelector('[name="' + id.replace(/"/g, '\\"') + '"]');
    // HKOUP gives each Chinese-script panel its own IDs for the same examples.
    var hidden = target && target.closest("[data-hkoup-script-source][hidden]");
    if (hidden) {
      var book = hidden.parentElement.getAttribute("data-hkoup-script-book");
      var visible = hidden.parentElement.querySelector(":scope > [data-hkoup-script-source]:not([hidden])");
      var prefix = book + "-" + hidden.getAttribute("data-hkoup-script-source") + "-";
      if (book && visible && id.indexOf(prefix) === 0) {
        var equivalent = book + "-" + visible.getAttribute("data-hkoup-script-source") + "-" + id.slice(prefix.length);
        return visible.querySelector("#" + CSS.escape(equivalent)) || visible;
      }
    }
    return target;
  }

  // Where a script of the entry tried to scroll to during a tap. The pager places the
  // pages itself (scrolling is undone), so a button that jumps to a section of the
  // entry goes to the page of that section instead.
  var jump = null;
  function noteJump(target) {
    var zoom = el("mdict-zoom");
    if (jump && target && target.nodeType === 1 && zoom && zoom.contains(target)) jump.target = target;
  }
  ["scrollIntoView", "scrollIntoViewIfNeeded"].forEach(function (name) {
    var orig = Element.prototype[name];
    if (!orig) return;
    Element.prototype[name] = function () {
      if (jump) return noteJump(this);
      return orig.apply(this, arguments);
    };
  });
  window.addEventListener("hashchange", function () {
    var id = location.hash.slice(1);
    try { id = decodeURIComponent(id); } catch (e) { /* keep it as it is */ }
    noteJump(findAnchor(id));
  });

  function pageOfElement(target) {
    if (!target) return -1;
    var rects = rectsOf(target);
    for (var i = 0; i < rects.length; i++) {
      if (rects[i].width > 0 || rects[i].height > 0) return pageOfRect(rects[i]);
    }
    // An empty anchor: use the first rendered box after it.
    var walker = document.createTreeWalker(el("mdict-zoom"), NodeFilter.SHOW_TEXT);
    walker.currentNode = target;
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!node.data.trim()) continue;
      var range = document.createRange();
      range.selectNodeContents(node);
      var rr = rectsOf(range);
      if (rr.length) return pageOfRect(rr[0]);
    }
    return -1;
  }

  function pageOfRange(range) {
    var rr = range ? rectsOf(range) : [];
    for (var i = 0; i < rr.length; i++) {
      if (rr[i].width > 0 || rr[i].height > 0) return pageOfRect(rr[i]);
    }
    return -1;
  }

  // Taps ---------------------------------------------------------------------

  // The character under a point on page `page`, as a range: the one after the caret
  // there, or the one before it (at the end of a line).
  function charAt(x, y, page) {
    var r = caretAt(x, y), node = r && r.startContainer;
    if (!node || node.nodeType !== 3) return null;
    for (var off = Math.min(r.startOffset, node.data.length - 1); off >= 0 && off >= r.startOffset - 1; off--) {
      r.setStart(node, off);
      r.setEnd(node, off + 1);
      if (pageOfRange(r) === page) return r;
    }
    return null;
  }

  function isRealLink(a) {
    var href = (a.getAttribute("href") || "").trim();
    return href !== "" && href !== "#" && !/^javascript:/i.test(href);
  }

  // The element a tap activates, when it looks interactive (links are KOReader's).
  function clickTarget(node) {
    var zoom = el("mdict-zoom");
    for (var n = node; n && n !== zoom && n.nodeType === 1; n = n.parentElement) {
      var tag = n.tagName;
      if (tag === "A" && n.hasAttribute("href")) return isRealLink(n) ? null : n;
      if (tag === "SUMMARY" || tag === "BUTTON" || tag === "LABEL" || tag === "INPUT" || tag === "SELECT") return n;
      if (n.hasAttribute("onclick") || n.getAttribute("role") === "button") return n;
      if (getComputedStyle(n).cursor === "pointer") return n;
    }
    return null;
  }

  // Child indexes from the entry root, so a tap can be replayed after a re-layout.
  function pathOf(e) {
    var zoom = el("mdict-zoom"), path = [];
    for (; e && e !== zoom; e = e.parentElement) {
      if (!e.parentElement) return null;
      path.unshift(Array.prototype.indexOf.call(e.parentElement.children, e));
    }
    return e === zoom ? path : null;
  }

  function byPath(path) {
    var e = el("mdict-zoom");
    for (var i = 0; e && i < path.length; i++) e = e.children[path[i]];
    return e || null;
  }

  // Sounds. The WebView plays none (it is off screen, and play() needs a user gesture): a tap
  // on an audio player, or one whose script plays a sound, hands the sound's sources to
  // KOReader, which plays them as it plays sound:// links.

  // A source of a sound: a path in the dictionary (from its root, still %-encoded), an http(s)
  // URL elsewhere (some dictionaries have their sounds on the web), or null.
  function soundRef(ref) {
    ref = (ref || "").trim();
    if (!ref) return null;
    var m = /^sound:\/\/(.+)$/i.exec(ref);
    if (m) return m[1];
    var u;
    try { u = new URL(ref, document.baseURI); } catch (e) { return null; }
    if (u.origin === location.origin) return u.pathname.replace(/^\/+/, "") || null;
    return /^https?:$/.test(u.protocol) ? u.href : null;
  }

  // The sources of what a media element plays, in order: its src, then its <source>s.
  function soundsOf(media) {
    var refs = [media.getAttribute("src")], out = [];
    var sources = media.getElementsByTagName("source");
    for (var i = 0; i < sources.length; i++) refs.push(sources[i].getAttribute("src"));
    for (var j = 0; j < refs.length; j++) {
      var r = soundRef(refs[j]);
      if (r && out.indexOf(r) < 0) out.push(r);
    }
    return out;
  }

  // While a tap runs, what the entry's scripts play is noted here instead of played.
  var played = null;
  if (window.HTMLMediaElement) {
    var play = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = function () {
      var list = played ? soundsOf(this) : [];
      if (!list.length) return play.apply(this, arguments);
      played.push(list);
      return Promise.resolve();
    };
  }

  // The audio player whose sound KOReader plays, drawn playing over the WebView's own controls
  // (only a sound the WebView played itself would change those): a stop button and the
  // progress KOReader reports (see MDict.player). { el, pos, dur } in milliseconds, or null.
  var playing = null;

  function clock(ms) {
    var sec = Math.floor((ms || 0) / 1000);
    return Math.floor(sec / 60) + ":" + ("0" + sec % 60).slice(-2);
  }

  // Draws the player playing when it is on the page shown (out of the entry, which e-ink mode
  // and the dictionary's CSS style), and takes the drawing off otherwise.
  function drawPlayer() {
    var box = el("mdict-player"), p = playing;
    var r = p && p.el.isConnected && shown(p.el) ? boxOf(p.el) : null;
    if (!r || !visible(r)) {
      if (box) box.style.display = "none";
      return;
    }
    if (!box) {
      box = document.createElement("mdict-player");
      box.id = "mdict-player";
      box.innerHTML = "<mdict-player-stop></mdict-player-stop><mdict-player-time></mdict-player-time>"
        + "<mdict-player-track><mdict-player-done></mdict-player-done></mdict-player-track>";
      document.body.appendChild(box);
    }
    box.style.cssText = "display: flex !important; left: " + r.left + "px !important; top: " + r.top
      + "px !important; width: " + r.width + "px !important; height: " + r.height
      + "px !important; font-size: " + Math.max(8, r.height * 0.36) + "px !important";
    box.children[1].textContent = clock(p.pos) + " / " + clock(p.dur);
    box.children[2].firstChild.style.width = (p.dur ? Math.min(100, 100 * p.pos / p.dur) : 0) + "%";
  }

  // The player's box on the page shown, in device pixels, or null.
  function playerRect(e) {
    var r = e && e.isConnected && shown(e) ? boxOf(e) : null;
    return r && visible(r) ? toDevice(r) : null;
  }

  // Clicks target like a finger would. With guard, the click's default action
  // (following a link) is cancelled after the entry's own listeners ran; returns
  // whether one of them cancelled it, i.e. took the click over.
  function activate(target, x, y, guard) {
    // pages are captured as still images: no animations
    if (window.jQuery && window.jQuery.fx) window.jQuery.fx.off = true;
    var hit = x === undefined ? null : document.elementFromPoint(x, y);
    if (!hit || !target.contains(hit)) {
      var r = boxOf(target);
      hit = target;
      x = r.left + r.width / 2;
      y = r.top + r.height / 2;
    }
    var init = { bubbles: true, cancelable: true, view: window, clientX: x, clientY: y, button: 0 };
    if (typeof PointerEvent === "function") {
      hit.dispatchEvent(new PointerEvent("pointerdown", init));
      hit.dispatchEvent(new PointerEvent("pointerup", init));
    }
    hit.dispatchEvent(new MouseEvent("mousedown", init));
    hit.dispatchEvent(new MouseEvent("mouseup", init));
    var click = new MouseEvent("click", init), taken = null;
    var keep = function (e) {
      if (e !== click) return;
      taken = e.defaultPrevented;
      e.preventDefault();
    };
    if (guard) window.addEventListener("click", keep);
    var notCancelled = hit.dispatchEvent(click);
    if (guard) window.removeEventListener("click", keep);
    return taken === null ? !notCancelled : taken;
  }

  // Whether each checkbox and radio button is checked. A tap that toggles one changes
  // nothing the observer sees, yet a :checked rule can open a section.
  function checkedState(root) {
    var inputs = root.querySelectorAll('input[type="checkbox"], input[type="radio"]'), s = "";
    for (var i = 0; i < inputs.length; i++) s += inputs[i].checked ? "1" : "0";
    return s;
  }

  // Watches the entry for changes. settle() resolves to whether it changed, once
  // the changes stop; elements added meanwhile are pushed to `added`.
  function watch(added) {
    var zoom = el("mdict-zoom");
    var changed = false, last = Date.now(), start = last, checked = checkedState(zoom);
    var seen = function (records) {
      if (!records.length) return;
      changed = true;
      last = Date.now();
      if (!added) return;
      for (var i = 0; i < records.length; i++) {
        var nodes = records[i].addedNodes;
        for (var j = 0; j < nodes.length; j++) if (nodes[j].nodeType === 1) added.push(nodes[j]);
      }
    };
    var mo = new MutationObserver(seen);
    mo.observe(zoom, { subtree: true, childList: true, attributes: true, characterData: true });
    return {
      cancel: function () { mo.disconnect(); },
      settle: async function () {
        // a click usually changes the entry at once; only when it did not, give the
        // entry's scripts a frame (animation frames can take a third of a second on e-readers)
        seen(mo.takeRecords());
        if (!changed && checkedState(zoom) === checked) await withTimeout(frame(), 400);
        while (Date.now() - last < 60 && Date.now() - start < 600) await sleep(20);
        seen(mo.takeRecords());
        mo.disconnect();
        return changed || checkedState(zoom) !== checked;
      },
    };
  }

  // Runs fn and resolves to true when it changed the entry, once the changes stop.
  function watchChanges(fn, added) {
    var w = watch(added);
    fn();
    return w.settle();
  }

  // Elements a script added that sit over the page (an image viewer): kept so the
  // pages stay put under them, and marked for e-ink mode to give them a background
  // (again after each tap: scripts may rewrite their attributes).
  function markOverlays(added) {
    for (var i = 0; i < added.length; i++) {
      var e = added[i];
      if (e.isConnected && getComputedStyle(e).position === "fixed" && state.overlays.indexOf(e) < 0) {
        state.overlays.push(e);
      }
    }
    for (var j = 0; j < state.overlays.length; j++) state.overlays[j].setAttribute("data-mdict-overlay", "");
  }

  // Milliseconds spent in each step, reported with the result for the log.
  function timer() {
    var t0 = performance.now(), last = t0, out = {};
    return {
      mark: function (name) { var n = performance.now(); out[name] = Math.round(n - last); last = n; },
      done: function () { out.total = Math.round(performance.now() - t0); return out; },
    };
  }

  // Waits for the fonts the entry's text needs. A font starts loading when laying out
  // text first needs it: lay out, and wait again until laying out asks for no more.
  // Not with document.fonts.ready, which only settles after the page next renders: on
  // e-readers the WebView can go seconds without rendering.
  async function fontsLoaded(zoom, ms) {
    if (!document.fonts || !document.fonts.forEach) return;
    var deadline = Date.now() + ms;
    for (var i = 0; i < 5; i++) {
      void zoom.offsetHeight;
      var loading = [];
      document.fonts.forEach(function (f) {
        if (f.status === "loading") loading.push(f.loaded.catch(function () {}));
      });
      if (!loading.length || Date.now() >= deadline) return;
      await withTimeout(Promise.all(loading), Math.max(0, deadline - Date.now()));
    }
  }

  async function settleLayout(opts, t) {
    var zoom = el("mdict-zoom");
    t = t || { mark: function () {} };
    inkBackgrounds(zoom);
    t.mark("ink");
    fixFonts(zoom);
    t.mark("families");
    fragmentable(zoom);
    t.mark("fragmentable");
    await waitForImages(zoom, opts.imageTimeout || 1500);
    t.mark("images");
    await fontsLoaded(zoom, opts.fontTimeout || 2000);
    t.mark("fonts");
    layout(state.pagination);
    t.mark("layout");
  }

  var TOPIC_LIST = ".t-topic-page .hkoup-word-index > .hkoup-word-sections";

  function scrollable() {
    return state.mode === "search" || state.mode === "search-pages" || state.mode === "topic";
  }

  function resultsPane() {
    var selector = state.mode === "topic" ? TOPIC_LIST : ".hkoup-word-sections, .mk-dynamic-list";
    var panes = el("mdict-zoom").querySelectorAll(selector);
    for (var i = 0; i < panes.length; i++) {
      if (!panes[i].closest("[hidden], #mdict-inline-article") &&
          (panes[i].classList.contains("mdict-inline-source") || shown(panes[i]))) return panes[i];
    }
    return null;
  }

  // The HKOUP controller captures the records present at startup. An inline
  // article arrives later, so it follows the script selected by its launcher.
  function syncInlineChineseScript(article) {
    var launcher = article.resultPane.closest(".hkoup-search[data-hkoup-script-book]");
    if (!launcher) return;
    var button = launcher.querySelector(':scope > .hkoup-script-controls button[aria-pressed="true"]');
    var script = button && button.value;
    if (script !== "sc" && script !== "tc") return;
    var scroll = article.scrollTop;
    var book = launcher.dataset.hkoupScriptBook;
    article.querySelectorAll("[data-hkoup-script-book]").forEach(function (record) {
      if (record.dataset.hkoupScriptBook !== book) return;
      var panels = record.querySelectorAll(":scope > [data-hkoup-script-source]");
      var selected = record.querySelector(':scope > [data-hkoup-script-source="' + script + '"]');
      // A record with only one script still needs to display that script.
      if (!selected) return;
      panels.forEach(function (panel) {
        var hidden = panel !== selected;
        if (panel.hidden !== hidden) panel.hidden = hidden;
      });
    });
    article.querySelectorAll("a[href][data-hkoup-fragment-sc]").forEach(function (link) {
      var url = new URL(link.href, document.baseURI);
      var fragment = link.getAttribute("data-hkoup-fragment-" + script);
      if (url.protocol === "gdlookup:") {
        if (fragment) url.searchParams.set("gdanchor", fragment);
        else url.searchParams.delete("gdanchor");
      } else {
        url.hash = fragment ? encodeURIComponent(fragment) : "";
      }
      if (link.href !== url.href) link.href = url.href;
    });
    article.scrollTop = scroll;
  }

  document.addEventListener("hkoup-script-changed", function () {
    var article = el("mdict-inline-article");
    if (article) syncInlineChineseScript(article);
    if (state.mode === "topic") sizeTopicLists(el("mdict-zoom"), resultsPane());
  });

  function scrollPane() {
    return el("mdict-inline-article") || resultsPane();
  }

  function searchBusy(zoom) {
    if (zoom.querySelector('.mk-dynamic-list[aria-busy="true"], [data-hkoup-index]:not([hidden]) .hkoup-search-pending-row')) {
      return true;
    }
    var batch = zoom.querySelector('[data-hkoup-index]:not([hidden]) [data-hkoup-batch-size]');
    if (batch && !batch.querySelector("li")) return true;
    var status = zoom.querySelector(".hkoup-search-status");
    return status && (status.textContent === "Loading…" ||
      (/^[1-9][\d,.\s]* results?$/.test(status.textContent) && !resultsPane()));
  }

  function searchArticleHref(pane) {
    if (!pane) return null;
    var zoom = el("mdict-zoom");
    var tab = zoom.querySelector('.hkoup-search > nav > [aria-selected="true"], .mk-search-tablist > [aria-selected="true"]');
    var count = tab && tab.querySelector(".hkoup-search-tab-count, .mk-search-tab-count");
    if (!count || count.textContent.trim() !== "1") return null;
    var rows = Array.prototype.filter.call(pane.querySelectorAll(".hkoup-word-list li > a, a[data-result-key]"),
      function (link) { return !link.closest("[hidden]"); });
    var href = rows.length === 1 && rows[0].getAttribute("href");
    return /^(entry|bword):\/\/[^#]+$/.test(href) ? href : null;
  }

  var inlineArticleSerial = 0;

  function noteInlineChanges(render, records) {
    // Launchers can set a class that's already present during every search.
    if (records.some(function (record) {
      return record.type !== "attributes" || record.target.getAttribute(record.attributeName) !== record.oldValue;
    })) render.revision++;
  }

  function trackInlineArticle(article) {
    var render = { id: ++inlineArticleSerial, revision: 0 };
    render.observer = new MutationObserver(function (records) { noteInlineChanges(render, records); });
    render.observer.observe(article, {
      subtree: true, attributes: true, attributeOldValue: true, childList: true, characterData: true,
    });
    [document.documentElement, document.body, el("mdict-zoom")].forEach(function (container) {
      render.observer.observe(container, { attributes: true, attributeOldValue: true });
    });
    article.inlineRender = render;
  }

  // Tie the captured first page to this article instance, its current contents
  // and its position and size in the popup.
  function inlinePageKey(article) {
    var render = article && article.inlineRender;
    if (!render || playing || openOverlay() || (document.fonts && document.fonts.status === "loading")) return;
    if (article.querySelector("iframe, video, canvas, object") ||
        article.getAnimations && article.getAnimations({ subtree: true }).length) return;
    if (Array.prototype.some.call(article.querySelectorAll("img"), function (img) {
      return !img.complete || (failed && failed.has(img));
    })) return;
    noteInlineChanges(render, render.observer.takeRecords());
    var rect = boxOf(article);
    return [render.id, render.revision, rect.left, rect.top, rect.width, rect.height,
            article.scrollWidth, article.scrollHeight].join("/");
  }

  function removeInlineArticle(article) {
    if (article.inlineRender) article.inlineRender.observer.disconnect();
    article.resultPane.classList.remove("mdict-inline-source");
    if (playing && article.contains(playing.el)) {
      playing = null;
      drawPlayer();
    }
    article.remove();
    el("mdict-inline-styles").remove();
  }

  function paneScroll(pane, offset) {
    var vertical = pane.classList.contains("mdict-inline-vertical");
    var axis = vertical ? "scrollLeft" : "scrollTop";
    if (offset !== undefined) pane[axis] = vertical ? -offset : offset;
    return vertical ? -pane[axis] : pane[axis];
  }

  // Result lists keep the export's lazy loading. Each page shows a viewport of
  // that list, so KOReader can use the same page controls as for articles.
  function searchPageMetrics(pane) {
    var vertical = pane && pane.classList.contains("mdict-inline-vertical");
    var size = pane ? (vertical ? pane.clientWidth : pane.clientHeight) : 0;
    var extent = pane ? (vertical ? pane.scrollWidth : pane.scrollHeight) : 0;
    return { step: Math.max(1, size - Math.min(24, Math.floor(size / 4))), last: Math.max(0, extent - size) };
  }

  // With KOReader's tabs mounted, the export's script switch floats over the
  // result. Use the export's overlap styling for the text on the current page.
  function updateSearchScriptOverlap(pane) {
    if (!state.search || state.search.kind !== "hkoup") return;
    var control = el("mdict-zoom").querySelector(".hkoup-search[data-hkoup-search-command] > .hkoup-script-controls");
    if (!control) return;
    control.classList.add("hkoup-script-floating");
    var bounds = control.getBoundingClientRect();
    var intersects = function (r) {
      return r.width > 0 && r.height > 0 && r.left < bounds.right && r.right > bounds.left &&
        r.top < bounds.bottom && r.bottom > bounds.top;
    };
    var overlap = false;
    if (pane && bounds.width && bounds.height) {
      var walker = document.createTreeWalker(pane, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
        acceptNode: function (node) {
          if (node.nodeType === 3) return node.data.trim() ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
          return intersects(node.getBoundingClientRect()) ? NodeFilter.FILTER_SKIP : NodeFilter.FILTER_REJECT;
        },
      });
      var range = document.createRange();
      while (walker.nextNode()) {
        range.selectNodeContents(walker.currentNode);
        if (Array.prototype.some.call(range.getClientRects(), intersects)) {
          overlap = true;
          break;
        }
      }
    }
    control.toggleAttribute("data-hkoup-overlap", overlap);
  }

  function updateSearchPages(pane, page) {
    var metrics = searchPageMetrics(pane);
    state.pages = 1 + Math.ceil(metrics.last / metrics.step);
    if (page === undefined) {
      // Keep the exact offset set by a link or a script if it jumped within an article.
      var offset = pane ? paneScroll(pane) : 0;
      page = offset > 0 && offset >= metrics.last - 1 ? state.pages - 1 : Math.round(offset / metrics.step);
    }
    state.page = Math.max(0, Math.min(state.pages - 1, page));
    state.pictured = -1;
    updateSearchScriptOverlap(pane);
    return metrics;
  }

  async function showSearchPage(page) {
    var pane = scrollPane();
    var metrics = updateSearchPages(pane, page);
    if (!pane) return false;
    paneScroll(pane, Math.min(state.page * metrics.step, metrics.last));
    // HKOUP may materialize a distant section after the scroll event. Monokakido
    // appends batches at the end of its loaded rows, extending the page count.
    var lazy = pane.hasAttribute("data-hkoup-batch-size");
    var growing = pane.matches(".mk-dynamic-list") && metrics.last - paneScroll(pane) <= 120;
    await frame();
    if (growing) {
      var selected = resultTabs().find(function (tab) { return tab.selected; });
      var rows = pane.querySelectorAll("a[data-result-key]").length;
      if (selected && rows < selected.count) {
        var until = Date.now() + 650;
        while (Date.now() < until && pane.querySelectorAll("a[data-result-key]").length === rows) await sleep(25);
        metrics = updateSearchPages(pane, state.page);
        if (pane.querySelectorAll("a[data-result-key]").length === rows) return true;
        paneScroll(pane, Math.min(state.page * metrics.step, metrics.last));
      }
    }
    if (lazy || growing) await settleScrollPane(el("mdict-zoom"));
    updateSearchPages(pane, state.page);
    return false;
  }

  function scrollPaneTo(pane, target) {
    if ((state.search && pane.id !== "mdict-inline-article") || !target || !pane.contains(target)) return false;
    var bounds = boxOf(pane), dest = boxOf(target);
    var delta = pane.classList.contains("mdict-inline-vertical") ? bounds.right - dest.right : dest.top - bounds.top;
    var old = paneScroll(pane);
    return paneScroll(pane, old + delta / (parseFloat(el("mdict-zoom").style.zoom) || 1)) !== old;
  }

  function availableHeight(zoom, pane) {
    return Math.max(1, (state.H - boxOf(pane).top - 4) / (parseFloat(zoom.style.zoom) || 1));
  }

  function setListHeight(pane, height, updateWriting) {
    pane.style.setProperty("max-height", height + "px", "important");
    if (pane.id === "mdict-inline-article") {
      var body = pane.firstElementChild;
      if (updateWriting) {
        var vertical = pane.writing === "vertical" || (pane.writing !== "horizontal" && detectVertical(body));
        pane.classList.toggle("mdict-inline-vertical", vertical);
      }
      body.style.height = pane.classList.contains("mdict-inline-vertical") ? height + "px" : "";
      return;
    }
    var rail = pane.parentElement.querySelector(".hkoup-word-letters");
    if (rail) {
      // Measure the grid track in the rail's own zoomed coordinates.
      var rowHeight = parseFloat(getComputedStyle(rail).gridTemplateRows);
      if (rowHeight > 0) {
        rail.style.setProperty("--mdict-rail-rows", Math.max(1, Math.min(rail.children.length, Math.floor(height / rowHeight))));
      }
      rail.style.maxHeight = height + "px";
    }
  }

  function sizeTopicLists(zoom, current) {
    if (!current) return;
    var height = availableHeight(zoom, current);
    zoom.querySelectorAll(TOPIC_LIST).forEach(function (pane) {
      // The hidden variant has no bounds to measure until the export shows it.
      if (pane === current) setListHeight(pane, height);
      else pane.style.setProperty("max-height", height + "px", "important");
    });
  }

  async function settleScrollPane(zoom, opts) {
    var until = Date.now() + 4500;
    async function waitForSearch() {
      var busy = opts && opts.prepareFirstPage && zoom.querySelector('.mk-dynamic-list[aria-busy="true"]');
      if (busy) {
        // Monokakido removes aria-busy once the rows are mounted. React to
        // that change without polling the offscreen WebView's timers.
        var observer;
        try {
          await withTimeout(new Promise(function (resolve) {
            observer = new MutationObserver(function () {
              if (!busy.isConnected || busy.getAttribute("aria-busy") !== "true") resolve();
            });
            observer.observe(zoom, { subtree: true, childList: true, attributes: true, attributeFilter: ["aria-busy"] });
          }), Math.max(0, until - Date.now()));
        } finally {
          observer.disconnect();
        }
      }
      while (state.search && searchBusy(zoom) && Date.now() < until) await sleep(25);
    }
    await waitForSearch();
    var switched = opts && opts.selectPopulatedTab && !searchBusy(zoom) && selectPopulatedTab();
    if (switched) await waitForSearch();
    var pane = resultsPane();
    var article = el("mdict-inline-article");
    if (article && (article.resultPane !== pane || article.dataset.href !== searchArticleHref(pane))) {
      removeInlineArticle(article);
      article = null;
    }
    if (opts && opts.inlinePageKey && !searchBusy(zoom) && opts.inlinePageKey === inlinePageKey(article)) {
      // The native header needs the new counts. The article's first page
      // already has the right pixels, so there is no frame to wait for.
      opts.reusedInlinePage = true;
      return switched;
    }
    var shownPane = article || pane;
    var status = zoom.querySelector(".hkoup-search-status");
    if (status && state.mode === "search-pages") {
      status.toggleAttribute("data-mdict-result-count", /^[\d,.\s]+ results?$/.test(status.textContent) && !!shownPane);
    }
    if (state.mode === "topic") sizeTopicLists(zoom, pane);
    else if (shownPane) setListHeight(shownPane, availableHeight(zoom, shownPane), opts && opts.updateWriting);
    if (!article && pane && pane.hasAttribute("data-hkoup-batch-size")) {
      // Resizing the pane can mount rows in the export's ResizeObserver.
      // Keep serving its requests before returning a page to KOReader.
      await frame();
      await frame();
      await waitForSearch();
    }
    inkBackgrounds(zoom);
    if (opts && opts.prepareFirstPage && !article && pane && pane.matches(".mk-dynamic-list") && !searchBusy(zoom)) {
      var selected = resultTabs().find(function (tab) { return tab.selected; });
      opts.pageReady = selected && selected.count > 0 &&
        pane.querySelectorAll("a[data-result-key]").length >= selected.count;
    }
    if (!(opts && opts.pageReady)) await frame();
    return switched;
  }

  function syncTopicScroll(pane) {
    // The Oxford listener mounts the visible rows and updates the letter rail
    // synchronously. Let it run before the host asks for a capture.
    pane.dispatchEvent(new Event("scroll"));
    inkBackgrounds(el("mdict-zoom"));
  }

  async function restoreMonokakidoRows(base, command, entry, view) {
    if (!view || !(view.scroll || view.page) || !view.rows) return;
    var key = command ? ":monokakido-search" : entry.dataset.mkSearchRoute || entry.dataset.mkSearchQuery;
    if (!key) return;
    // The export records the row count when an article link is followed.
    // Supply the same return state when KOReader rebuilds the list after a dictionary switch.
    try {
      var source = await withTimeout(fetch(new URL("manifest.js", base)).then(function (response) {
        return response.ok ? response.text() : "";
      }), 1500);
      var match = source && /^\s*monokakidoSearch\.put\(([\s\S]*)\);\s*$/.exec(source.replace(/\0+$/, ""));
      if (!match) return;
      var manifest = JSON.parse(match[1]);
      var storageKey = "monokakido-return:" + (manifest.settingsStem || manifest.stem) + "/" + key;
      var returns = {};
      returns[storageKey] = view;
      try { history.replaceState({ monokakidoReturns: returns }, ""); }
      catch (e) { sessionStorage.setItem(storageKey, JSON.stringify(view)); }
    } catch (e) { /* use the export's normal restoration if the manifest or storage is unavailable */ }
  }

  var observedSearchMatchers = new WeakSet();
  var endsIndexes = new Map();
  var mountingEndsIndex;
  var previewMatchBytes = 32768;

  function equalsMatchKey(name, tab, query, exactCase) {
    try { return JSON.stringify([name, tab, query, !!exactCase]); }
    catch (e) { return null; }
  }

  function readPreviewMatches(packed, base, query) {
    if (typeof packed !== "string" || packed.length > previewMatchBytes) return null;
    try {
      var snapshot = JSON.parse(packed);
      if (snapshot.base === base && snapshot.query === query) return new Map(snapshot.groups);
    } catch (e) { /* the preview can use normal matching */ }
    return null;
  }

  // The launcher reruns every tab's matcher even when only the selected tab
  // changes. Keep small results from work it already does in this popup.
  function reuseMonokakidoMatch(cache, name, match, receiver, args) {
    var tab = args[0], query = args[1], mode = args[2], options = args[4], exactCase = !!args[5];
    var entry = cache.find(function (item) {
      return item.tab === tab && item.name === name && item.query === query && item.mode === mode &&
        item.options === options && item.exactCase === exactCase;
    });
    if (entry && entry.result) {
      return Promise.resolve({ primary: entry.result.primary.slice(), anagrams: entry.result.anagrams.slice() });
    }
    var result = match.apply(receiver, args);
    if (!entry) {
      if (cache.length >= 32) cache.shift();
      entry = { tab: tab, name: name, query: query, mode: mode, options: options, exactCase: exactCase };
      cache.push(entry);
    }
    Promise.resolve(result).then(function (rows) {
      if (rows && Array.isArray(rows.primary) && Array.isArray(rows.anagrams) && Object.keys(rows).length === 2 &&
          rows.primary.length + rows.anagrams.length <= 512) entry.result = rows;
    }, function () { /* a failed match can be retried */ });
    return result;
  }

  // Observe the matcher while the launcher loads it. Android shares the
  // Equals rows with its preview WebView. Kindle keeps them in the active page.
  function observeMonokakidoMatcher(api) {
    if (observedSearchMatchers.has(api) || typeof api.put !== "function") return;
    var put = api.put;
    try {
      api.put = function (value) {
        var script = document.currentScript;
        if (script && /\/matcher\.js(?:[?#]|$)/.test(script.src) &&
            value && typeof value === "object" && typeof value.search === "function") {
          ["search", "rankedWord"].forEach(function (name) {
            var match = value[name];
            if (typeof match !== "function") return;
            try {
              value[name] = function (tab, query, mode, load, options, exactCase) {
                if (!Array.isArray(tab)) return match.apply(this, arguments);
                if (state.searchMatchCache) return reuseMonokakidoMatch(state.searchMatchCache, name, match, this, arguments);
                if (mode !== "equals") return match.apply(this, arguments);
                var preview = state.previewMatches;
                var cached = preview && preview.get(equalsMatchKey(name, tab, query, exactCase));
                if (cached) return Promise.resolve({ primary: cached.primary.slice(), anagrams: cached.anagrams.slice() });
                if (mountingEndsIndex && Array.isArray(tab[1]) && tab[1].includes("ends") && typeof load === "function") {
                  mountingEndsIndex.set(tab, load);
                }
                var result = match.apply(this, arguments);
                if (state.equalsMatches) state.equalsMatches.set(tab, { name: name, query: query, exactCase: exactCase, result: result });
                return result;
              };
            } catch (e) { /* a read-only matcher can still search normally */ }
          });
        }
        return put.apply(this, arguments);
      };
      observedSearchMatchers.add(api);
    } catch (e) { /* this runtime does not expose a writable loader */ }
  }

  function endsIndexAssets(tabs) {
    var assets = new Map();
    tabs.forEach(function (load, tab) {
      var source = tab[5];
      var ranges = source && Array.isArray(source.modes) && source.modes.includes("ends") ? source.ranges : tab[2];
      if (!Array.isArray(ranges)) return;
      ranges.forEach(function (range) {
        var name = Array.isArray(range) && range[2];
        // Keep the warm-up bounded for books with unusually large indexes.
        if (assets.size < 48 && typeof name === "string") assets.set(name, load);
      });
    });
    return Array.from(assets);
  }

  async function openSearch(zoom, search, reused, opts) {
    if (search.kind === "monokakido") {
      var command = zoom.querySelector("[data-mk-dynamic-command]");
      var entry = zoom.querySelector("[data-mk-search-query], [data-mk-search-route]");
      if (!window.monokakidoSearch || !(command || entry)) throw new Error("Monokakido search script did not load");
      var view = search.view;
      var stem = command ? command.getAttribute("data-mk-dynamic-command") : view && view.stem;
      // The native popup owns the query. Some Android WebViews disable session storage.
      try { history.replaceState(null, ""); } catch (e) { /* no history for this document */ }
      if (stem) try {
        // On Back the export uses its saved row count to rebuild the scrolled list.
        if (!view || typeof view.scroll !== "number") {
          sessionStorage.removeItem("monokakido-return:" + stem + "/:monokakido-search");
        }
        if (view) sessionStorage.setItem("monokakido-search:" + stem, JSON.stringify(view));
      } catch (e) { /* restore the controls after mounting */ }
      var base = new URL("monokakido-search/search.js", document.baseURI).href;
      await restoreMonokakidoRows(base, command, entry, view);
      var api = window.monokakidoSearch;
      if (opts.warmEnds && search.native) state.equalsMatches = new Map();
      if (opts.previewTab !== undefined) state.previewMatches = readPreviewMatches(opts.previewMatches, base, search.query);
      if (opts.cacheSearchMatches && search.native) state.searchMatchCache = [];
      // A later lookup can supply a snapshot even if this preview had to match normally.
      if (state.equalsMatches || opts.previewTab !== undefined || opts.cacheSearchMatches) observeMonokakidoMatcher(api);
      var useEndsIndex = state.equalsMatches && (!view || view.mode === "equals");
      if (useEndsIndex && !endsIndexes.has(base)) mountingEndsIndex = new Map();
      var ready;
      try {
        ready = await api.mount(base, { command: command, entry: entry,
          body: command || entry, query: search.query, required: true });
        if (mountingEndsIndex && mountingEndsIndex.size) endsIndexes.set(base, { tabs: mountingEndsIndex });
        state.endsIndex = useEndsIndex && endsIndexes.get(base);
      } finally {
        mountingEndsIndex = null;
      }
      if (!ready) throw new Error("Could not open Monokakido search results");
      if (view) restoreMonokakidoControls(zoom, view);
      return;
    }
    var root = zoom.querySelector("[data-hkoup-search-command]");
    var form = root && root.querySelector("form");
    var field = form && form.querySelector('input[type="search"]');
    if (!field) throw new Error("Missing HKOUP search command");
    if (reused) {
      // A new query starts with Word (or the first tab with hits), as on a fresh launcher.
      var wordTab = root.querySelector("nav > button");
      if (wordTab && wordTab.getAttribute("aria-selected") !== "true") wordTab.click();
    }
    field.value = search.query || "";
    if (!field.value) return;
    if (form.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }))) {
      throw new Error("HKOUP search script did not load");
    }
    await settleScrollPane(zoom);
    var tabs = Array.prototype.slice.call(root.querySelectorAll("nav > button"));
    var selected = tabs.find(function (tab) { return tab.getAttribute("aria-selected") === "true"; });
    function hasHits(tab) {
      var badge = tab && tab.querySelector(".hkoup-search-tab-count");
      return badge && badge.textContent !== "0";
    }
    var first = !hasHits(selected) && tabs.find(hasHits);
    var previous = search.view && tabs.find(function (tab) { return tab.value === search.view.tab; });
    if (previous || first) (previous || first).click();
  }

  function restoreMonokakidoControls(zoom, view) {
    var tab = zoom.querySelectorAll(".mk-search-tablist > button")[view.scope];
    if (tab && tab.getAttribute("aria-selected") !== "true") tab.click();
    var options = zoom.querySelectorAll("[data-mk-mode-option]:not([hidden])");
    for (var i = 0; i < options.length; i++) {
      var option = options[i];
      if (option.getAttribute("data-mk-mode-option") === view.mode && option.getAttribute("aria-pressed") !== "true") {
        option.click();
        break;
      }
    }
    var exactCase = zoom.querySelector(".mk-dynamic-pattern-case:not([hidden]) input");
    if (exactCase && typeof view.exactCase === "boolean" && exactCase.checked !== view.exactCase) exactCase.click();
  }

  function resultTabs() {
    var selector = state.search.kind === "monokakido" ? ".mk-dynamic-panel > .mk-search-tablist > button" :
      ".hkoup-search[data-hkoup-search-command] > nav > button";
    return Array.prototype.map.call(el("mdict-zoom").querySelectorAll(selector), function (button, i) {
      var badge = button.querySelector(".hkoup-search-tab-count, .mk-search-tab-count");
      var count = badge ? Number(badge.textContent.trim()) || 0 : 0;
      var label = (button.getAttribute("aria-label") || "").replace(/, \d+ results?$/, "");
      if (!label) label = button.firstChild ? button.firstChild.textContent.trim() : "";
      return { id: state.search.kind === "monokakido" ? i : button.value, label: label,
               count: count, selected: button.getAttribute("aria-selected") === "true", button: button };
    });
  }

  function selectPopulatedTab() {
    var tabs = resultTabs();
    if (tabs.some(function (tab) { return tab.selected && tab.count > 0; })) return false;
    var first = tabs.find(function (tab) { return tab.count > 0; });
    if (!first) return false;
    first.button.click();
    return true;
  }

  function matchOptions(zoom) {
    return Array.prototype.slice.call(zoom.querySelectorAll(".mk-dynamic-panel [data-mk-mode-option]:not([hidden])"));
  }

  function nativeSearchControls() {
    var zoom = el("mdict-zoom");
    var tabs = resultTabs().filter(function (tab) { return tab.count > 0; }).map(function (tab) {
      return { id: tab.id, label: tab.label, count: tab.count, selected: tab.selected };
    });
    var modes = matchOptions(zoom).map(function (option) {
      return { id: option.getAttribute("data-mk-mode-option"), label: (option.lastElementChild || option).textContent.trim(),
               selected: option.getAttribute("aria-pressed") === "true" };
    });
    var exactCase = zoom.querySelector(".mk-dynamic-panel .mk-dynamic-pattern-case:not([hidden]) input");
    return { tabs: tabs, modes: modes, caseSensitive: exactCase ? exactCase.checked : undefined };
  }

  function searchView() {
    var zoom = el("mdict-zoom"), pane = scrollPane();
    var panel = zoom.querySelector(".mk-dynamic-panel");
    var scroll = pane ? paneScroll(pane) : 0;
    if (panel) {
      var buttons = Array.prototype.slice.call(panel.querySelectorAll(".mk-search-tablist > button"));
      var scope = buttons.findIndex(function (button) { return button.getAttribute("aria-selected") === "true"; });
      var exactCase = panel.querySelector('.mk-dynamic-pattern-case input');
      var rows = pane && pane.matches(".mk-dynamic-list") ? pane.querySelectorAll("a[data-result-key]").length : 0;
      return { stem: panel.parentElement.getAttribute("data-mk-dynamic-stem"), mode: panel.getAttribute("data-mode"),
               scope: scope, exactCase: exactCase ? exactCase.checked : false, scroll: scroll, rows: rows, query: panel.dataset.query };
    }
    var tab = zoom.querySelector('.hkoup-search nav > button[aria-selected="true"]');
    return { tab: tab && tab.value, scroll: scroll };
  }

  function scrollReply(result) {
    if (state.mode === "topic") {
      var pane = scrollPane();
      result.topicScroll = pane ? pane.scrollTop : 0;
    } else {
      result.searchView = searchView();
    }
    if (state.mode === "search-pages") {
      result.pages = state.pages;
      result.page = state.page;
      result.mode = state.mode;
    }
    return result;
  }

  function entryReply(result) {
    if (state.search && !el("mdict-inline-article")) result.inlineHref = searchArticleHref(resultsPane()) || undefined;
    if (state.mode === "search-pages") {
      result.searchControls = nativeSearchControls();
      if (state.equalsMatches && state.equalsMatches.size) result.hasPreviewMatches = true;
    }
    return scrollReply(result);
  }

  var MDict = {};

  MDict.previewMatches = function (opId) {
    var captured = state.equalsMatches;
    var panel = el("mdict-zoom").querySelector(".mk-dynamic-panel");
    var query = arg(opId).query;
    if (!captured || !captured.size || !panel || panel.dataset.mode !== "equals" ||
        state.mode !== "search-pages" || state.search.query !== query) return done(opId, {});
    var entries = Array.from(captured);
    Promise.all(entries.map(function (item) {
      return Promise.resolve(item[1].result).catch(function () {});
    })).then(function (results) {
      if (captured !== state.equalsMatches) return done(opId, {});
      var groups = [], keys = 0, rows = 0;
      for (var i = 0; i < results.length; i++) {
        var result = results[i];
        if (!result || !Array.isArray(result.primary) || !Array.isArray(result.anagrams) ||
            Object.keys(result).length !== 2) continue;
        var size = result.primary.length + result.anagrams.length;
        if (rows + size > 512 || !result.primary.every(Number.isSafeInteger) ||
            !result.anagrams.every(Number.isSafeInteger)) continue;
        var tab = entries[i][0], match = entries[i][1];
        var key = equalsMatchKey(match.name, tab, match.query, match.exactCase);
        if (!key || keys + key.length > previewMatchBytes / 2) continue;
        keys += key.length;
        rows += size;
        groups.push([key, result]);
      }
      var base = new URL("monokakido-search/search.js", document.baseURI).href;
      var matches = groups.length && JSON.stringify({ base: base, query: query, groups: groups });
      done(opId, matches && matches.length <= previewMatchBytes ? { matches: matches } : {});
    }).catch(function () { done(opId, {}); });
  };

  MDict.warmEnds = function (opId) {
    var index = state.endsIndex;
    var panel = el("mdict-zoom").querySelector(".mk-dynamic-panel");
    if (!index || state.mode !== "search-pages" || !panel || panel.dataset.mode !== "equals") {
      return done(opId, { more: false });
    }
    if (!index.assets) {
      index.assets = endsIndexAssets(index.tabs);
      index.tabs = null;
    }
    var batch = index.assets.splice(0, 4);
    Promise.all(batch.map(function (asset) {
      return Promise.resolve().then(function () { return asset[1](asset[0]); }).catch(function () {});
    })).then(function () {
      // Failed loads can be retried by the export when the reader selects the mode.
      done(opId, { more: index === state.endsIndex && !!index.assets.length });
    });
  };

  function searchPreviewKey(tabId) {
    var pane = scrollPane();
    if (state.mode !== "search-pages" || state.search.kind !== "monokakido" || state.page !== 0 || !pane ||
        paneScroll(pane) !== 0 || playing || openOverlay() || searchBusy(el("mdict-zoom"))) return;
    var loadingFont = false;
    if (document.fonts && document.fonts.forEach) document.fonts.forEach(function (font) {
      if (font.status === "loading") loadingFont = true;
    });
    if (loadingFont) return;
    var view = searchView();
    var tab = resultTabs().find(function (item) { return item.selected; });
    if (!tab || tab.count !== 1 || view.mode !== "equals" || tab.id !== tabId ||
        pane.querySelector("canvas, iframe, object, video") ||
        pane.getAnimations && pane.getAnimations({ subtree: true }).length ||
        Array.prototype.some.call(pane.querySelectorAll("img"), function (img) {
          return !img.complete || (failed && failed.has(img));
        })) return;
    // The active WebView still selects the tab. Use the prepared pixels only
    // when its content, styling context, and viewport agree with the capture.
    var html = pane.innerHTML;
    if (html.length > 32768) return;
    var context = [];
    for (var node = pane; node; node = node.parentElement) {
      var attrs = Array.from(node.attributes).filter(function (a) {
        return a.name !== "id" && a.name !== "aria-labelledby" && a.name !== "style";
      }).map(function (a) { return [a.name, a.value]; }).sort();
      var panel = node.classList.contains("mk-dynamic-panel");
      var css = Array.from(node.style).filter(function (name) {
        // setListHeight supplies the list's max-height, overriding the
        // export's estimate while its tabs and results were being mounted.
        return !panel || name !== "--mk-dynamic-list-height";
      }).sort().map(function (name) {
        return [name, node.style.getPropertyValue(name), node.style.getPropertyPriority(name)];
      });
      context.push([attrs, css]);
    }
    var rect = boxOf(pane);
    var style = getComputedStyle(pane);
    return JSON.stringify([view.query, view.mode, view.exactCase, tab.id, context, html,
      state.W, state.H, state.dpr, state.pages, rect.left, rect.top, rect.width, rect.height, pane.scrollHeight,
      pane.scrollWidth, style.maxHeight, style.font, style.color, style.backgroundColor]);
  }

  function prepareArticle(container, articleLink) {
    // KOReader supplies the query field. The settings script can mount a
    // separate search runtime inside these shortcuts.
    container.querySelectorAll(".mk-article-search").forEach(function (shortcut) { shortcut.remove(); });
    if (articleLink) {
      // A selected article lives under the existing search tabs or in its own popup.
      container.querySelectorAll("[data-hkoup-entry][data-hkoup-example-query]").forEach(function (entry) {
        entry.removeAttribute("data-hkoup-example-query");
      });
    }
  }

  async function prepareSearchFirstPage(pane, previewTab) {
    await Promise.all([shownWithPictures(1500),
      previewTab !== undefined ? fontsLoaded(pane, 150) : null]);
    updateSearchPages(pane, 0);
  }

  MDict.selectSearch = function (opId) {
    if (state.mode !== "search-pages") return done(opId, { handled: false });
    var opts = arg(opId), zoom = el("mdict-zoom"), control;
    if (opts.tab !== undefined) {
      var tab = resultTabs().find(function (item) { return item.id === opts.tab && item.count > 0 && !item.selected; });
      control = tab && tab.button;
    } else if (opts.mode) {
      control = matchOptions(zoom).find(function (option) {
        return option.getAttribute("data-mk-mode-option") === opts.mode && option.getAttribute("aria-pressed") !== "true";
      });
    } else if (typeof opts.exactCase === "boolean") {
      control = zoom.querySelector(".mk-dynamic-panel .mk-dynamic-pattern-case:not([hidden]) input");
      if (control && control.checked === opts.exactCase) control = null;
    }
    if (!control) return done(opId, { handled: false });
    if (opts.mode && opts.mode !== "equals" && state.equalsMatches) state.equalsMatches.clear();
    var article = el("mdict-inline-article");
    var keep = article && opts.keepInlineArticle && state.search && state.search.kind === "monokakido" &&
      !playing && !openOverlay();
    if (article && !keep) removeInlineArticle(article);
    state.overlays = [];
    control.click();
    (async function () {
      var settle = { selectPopulatedTab: true, inlinePageKey: keep && opts.inlinePageKey,
                     prepareFirstPage: opts.prepareFirstPage };
      await settleScrollPane(zoom, settle);
      var pane = scrollPane();
      if (pane) paneScroll(pane, 0);
      updateSearchPages(pane, 0);
      if (settle.pageReady) await prepareSearchFirstPage(pane, opts.previewTab);
      var reply = entryReply({ handled: true, reusedInlinePage: settle.reusedInlinePage, pageReady: settle.pageReady });
      if (reply.pageReady && opts.previewTab !== undefined) reply.previewKey = searchPreviewKey(opts.previewTab);
      done(opId, reply);
    })().catch(function (e) { fail(opId, e); });
  };

  MDict.inlineArticle = function (opId) {
    var opts = arg(opId), pane = resultsPane();
    if (!pane || searchArticleHref(pane) !== opts.href || el("mdict-inline-article")) return done(opId, {});
    var article = document.createElement("mdict-article");
    article.id = "mdict-inline-article";
    article.dataset.href = opts.href;
    article.resultPane = pane;
    article.writing = opts.writing;
    var body = document.createElement("mdict-article-body");
    body.innerHTML = opts.html;
    prepareArticle(body, true);
    article.appendChild(body);
    var styles = document.createElement("mdict-article-styles");
    styles.id = "mdict-inline-styles";
    document.head.insertBefore(styles, el("mdict-pager-css"));
    // Keep the article outside the export's search DOM. The search script owns
    // its tabs and rows, including when it repaints after a match-mode change.
    pane.classList.add("mdict-inline-source");
    var zoom = el("mdict-zoom");
    zoom.appendChild(article);
    (async function () {
      var sheets = opts.stylesheets.map(function (href) {
        var link = document.createElement("link");
        link.rel = "stylesheet";
        link.href = href;
        var round = (opts.roundSheets || {})[href], flat = (opts.flatSheets || {})[href];
        if (round) link.setAttribute("data-mdict-round", "");
        if (flat) link.setAttribute("data-mdict-flat", "");
        var ready = loaded(link);
        styles.appendChild(link);
        return round || flat ? rewriteSheet(link) : ready;
      });
      await withTimeout(Promise.all(sheets), 1500);
      if (!HAS_ROUND || !HAS_SELECTORS) unroundStyles(body);
      await withTimeout(runScripts(body, opts), 2500);
      syncInlineChineseScript(article);
      fixFonts(body);
      setListHeight(article, availableHeight(zoom, article), true);
      inkBackgrounds(zoom);
      if (opts.scroll) paneScroll(article, opts.scroll);
      await Promise.all([fontsLoaded(body, 1000), shownWithPictures(1000)]);
      if (state.mode === "search-pages") {
        if (opts.page > 0) await showSearchPage(opts.page);
        else updateSearchPages(article, 0);
      }
      if (opts.trackInlinePage && state.search && state.search.kind === "monokakido") trackInlineArticle(article);
      var firstPage = opts.prepareFirstPage && state.page === 0 && paneScroll(article) === 0;
      done(opId, scrollReply({ pageReady: firstPage, inlinePageKey: firstPage ? inlinePageKey(article) : undefined,
        previewKey: firstPage && opts.previewTab !== undefined ? searchPreviewKey(opts.previewTab) : undefined }));
    })().catch(function (e) {
      if (article.isConnected) removeInlineArticle(article);
      fail(opId, e);
    });
  };

  MDict.setEntry = function (opId) {
    // (wall clock, for the log: how long the op waited before the page ran it)
    var startedAt = Date.now();
    var opts;
    try { opts = arg(opId); } catch (e) { return fail(opId, e); }
    (async function () {
      var t = timer();
      if (!HAS_ROUND || !HAS_SELECTORS) {
        await withTimeout(unroundSheets(), 3000);
        t.mark("rewrite");
      }
      measureViewport();
      var body = document.body;
      var zoom = el("mdict-zoom");
      var reused = opts.search && opts.search.kind === "hkoup" && state.hkoupHtml === opts.html;
      state.hkoupHtml = null;
      body.classList.remove("mdict-vertical", "mdict-slices", "mdict-native-search");
      body.classList.toggle("mdict-eink", !!opts.eink);
      state.search = opts.search || null;
      state.endsIndex = null;
      state.equalsMatches = state.previewMatches = null;
      state.searchMatchCache = null;
      body.classList.toggle("mdict-search", !!state.search);
      state.slices = null;
      content().style.transform = "";
      content().style.clipPath = "";
      zoom.style.zoom = String(opts.zoom || 1);
      state.rectScale = boxesZoomed() ? (opts.zoom || 1) : 1;
      document.documentElement.style.setProperty("--mdict-gutter", GUTTER * (opts.zoom || 1) + "px");
      var inline = el("mdict-inline-article");
      if (inline) removeInlineArticle(inline);
      if (!reused) zoom.innerHTML = opts.html || "";
      // Oxford topic pages keep a scrollable word list under the article heading.
      state.mode = state.search ? "search" : zoom.querySelector(TOPIC_LIST) ? "topic" : "columns";
      body.classList.toggle("mdict-topic", state.mode === "topic");
      prepareArticle(zoom, opts.articleLink && !state.search);
      if (!HAS_ROUND || !HAS_SELECTORS) unroundStyles(zoom);
      state.overlays = [];
      playing = null;
      drawPlayer();
      t.mark("html");
      if (!reused) await runScripts(zoom, opts);
      t.mark("scripts");
      // This exporter mounts the lists present when its script first runs. Mount
      // the new lists too when a pager document is reused for another entry.
      if (state.mode === "topic" && document.hkoupMountWordList) {
        zoom.querySelectorAll(TOPIC_LIST).forEach(function (pane) { document.hkoupMountWordList(pane); });
      }
      if (state.search) {
        await openSearch(zoom, state.search, reused, opts);
        if (state.search.kind === "hkoup") state.hkoupHtml = opts.html;
        // Monokakido inserts its search stylesheet when the panel is mounted.
        if (!HAS_ROUND || !HAS_SELECTORS) unroundStyles(zoom);
        if (state.search.native && resultTabs().some(function (tab) { return tab.selected; })) {
          state.mode = "search-pages";
          body.classList.add("mdict-native-search");
        }
      }
      if (scrollable()) {
        var settle = { selectPopulatedTab: state.mode === "search-pages", prepareFirstPage: opts.previewTab !== undefined };
        var switched = await settleScrollPane(zoom, settle);
        var view = !switched && state.search && state.search.view;
        var pane = scrollPane();
        var offset = state.search ? view && view.scroll : opts.topicScroll;
        if (pane && (offset || state.mode === "topic" && opts.anchor)) {
          if (offset) paneScroll(pane, offset);
          else scrollPaneTo(pane, findAnchor(opts.anchor));
          if (state.mode === "topic") syncTopicScroll(pane);
          else await settleScrollPane(zoom);
        }
        state.page = 0;
        state.pages = 1;
        state.vertical = false;
        state.pictured = -1;
        var previewReady = false;
        if (state.mode === "search-pages") {
          var restored = view && view.page;
          if (restored > 0) await showSearchPage(restored);
          else if (settle.pageReady && !offset) {
            await prepareSearchFirstPage(pane, opts.previewTab);
            previewReady = true;
          }
          else updateSearchPages(pane);
        }
        var index = state.endsIndex;
        var reply = entryReply({ pages: 1, mode: state.mode, scripts: !!state.search || state.scripts, ms: t.done(),
            warmEnds: state.mode === "search-pages" && !!(index && (!index.assets || index.assets.length)),
            anchorPage: state.page,
            width: Math.round(state.W * state.dpr), height: Math.round(state.H * state.dpr) });
        if (previewReady) {
          reply.pageReady = true;
          reply.previewKey = searchPreviewKey(opts.previewTab);
        }
        return done(opId, reply);
      }
      // sections the reader opened before (the entry is laid out again after a nested lookup)
      var clicks = opts.clicks || [];
      for (var i = 0; i < clicks.length; i++) {
        var c = byPath(clicks[i]);
        if (c) await watchChanges(function () { activate(c); });
      }
      t.mark("clicks");
      // scripts may finish their work in an animation frame or a resize observer
      if (state.scripts) await withTimeout(frame(), 400);
      t.mark("scriptFrame");

      var vertical = opts.writing === "vertical" ? true
        : opts.writing === "horizontal" ? false
        : detectVertical(zoom);
      state.vertical = vertical;
      state.pagination = opts.pagination || "auto";
      body.classList.toggle("mdict-vertical", vertical);
      t.mark("writing");
      await settleLayout(opts, t);
      var anchorPage = -1;
      if (opts.anchor) anchorPage = pageOfElement(findAnchor(opts.anchor));
      t.mark("anchor");
      done(opId, { pages: state.pages, vertical: vertical, mode: state.mode, anchorPage: anchorPage,
                   scripts: state.scripts, ms: t.done(), startedAt: startedAt, doneAt: Date.now(),
                   width: Math.round(state.W * state.dpr), height: Math.round(state.H * state.dpr) });
    })().catch(function (e) { fail(opId, e); });
  };

  MDict.showPage = function (opId) {
    try {
      var n = arg(opId).page | 0;
      n = Math.max(0, Math.min(state.pages - 1, n));
      // (shown again to read its links: its pictures were waited for)
      (async function () {
        if (isHelpTooltip(openOverlay())) {
          if (n === state.page) {
            await shownWithPictures(1500);
            return done(opId, { page: n, pages: state.pages });
          }
          dismissHelpTooltip();
        }
        if (state.mode === "search-pages") {
          var pending = await showSearchPage(n);
          await shownWithPictures(1500);
          var pane = scrollPane();
          var rows = pane && pane.matches(".mk-dynamic-list") ? pane.querySelectorAll("a[data-result-key]").length : undefined;
          var key = state.page === 0 && pane && paneScroll(pane) === 0 ? inlinePageKey(pane) : undefined;
          return done(opId, { page: state.page, pages: state.pages, pending: pending, rows: rows, inlinePageKey: key });
        }
        var again = n === state.page && state.pictured === n;
        state.page = n;
        present();
        // the capture waits until the WebView has drawn this state, and for the pictures on it
        if (!again) await shownWithPictures(1500);
        done(opId, { page: n });
      })().catch(function (e) { fail(opId, e); });
    } catch (e) { fail(opId, e); }
  };

  // A tap that is not on a link: activates expandable sections and the like.
  // When the entry changes it is laid out again, staying on the page of what
  // was under the finger. Taps that change nothing are left to KOReader.
  // With link: a tap on a link, offered to the entry's scripts first. It is
  // handled only when a script takes the click over (a picture link that opens
  // a viewer); otherwise KOReader follows the link.
  // The element of a viewer under a point: the last one in document order whose box holds it.
  function hitInside(root, x, y) {
    var all = root.getElementsByTagName("*"), best = root;
    for (var i = 0; i < all.length; i++) {
      var r = boxOf(all[i]);
      if (r.width > 0 && r.height > 0 && x >= r.left && x < r.right && y >= r.top && y < r.bottom && shown(all[i])) {
        best = all[i];
      }
    }
    return best;
  }

  MDict.tap = function (opId) {
    var a = arg(opId), d = state.dpr, x = a.x / d, y = a.y / d;
    var zoom = el("mdict-zoom");
    var hit = document.elementFromPoint(x, y);
    var drawn = el("mdict-player");
    if (playing && hit && drawn && drawn.contains(hit)) {
      // the player drawn playing: the tap stops its sound
      var was = playerRect(playing.el);
      playing = null;
      drawPlayer();
      return done(opId, { handled: true, same: true, stop: true, box: was });
    }
    var overlay = openOverlay();
    // Chromium before LayoutNG (the Kindle's 75) can miss a fixed viewer inside the
    // columns when hit testing: a tap within its box is on it
    if (overlay && !(hit && overlay.contains(hit))) {
      var o = boxOf(overlay);
      if (x >= o.left && x < o.right && y >= o.top && y < o.bottom) hit = hitInside(overlay, x, y);
    }
    if (hit && !zoom.contains(hit)) hit = null;
    var inOverlay = !!(hit && overlay && overlay.contains(hit));
    if (isHelpTooltip(overlay)) {
      if (!inOverlay) {
        dismissHelpTooltip();
        present();
        return done(opId, { handled: true, pages: state.pages, page: state.page, mode: state.mode });
      }
      // "See more" is an ordinary dictionary link inside the bubble.
      if (!a.link && hit.closest("a[href]")) return done(opId, { handled: false });
    }
    // an audio player: KOReader plays its sound (its own controls do nothing on a still page)
    var player = !a.link && hit && hit.closest("audio");
    var playerSounds = player ? soundsOf(player) : [];
    if (playerSounds.length) {
      playing = { el: player, pos: 0, dur: 0 };
      drawPlayer();
      return done(opId, { handled: true, same: true, sounds: playerSounds, player: true, box: playerRect(player) });
    }
    var letter = state.mode === "topic" && hit && !inOverlay &&
      hit.closest(".hkoup-word-letters a[data-hkoup-letter]");
    var topic = letter && resultsPane();
    if (topic && topic.parentElement.contains(letter)) {
      try {
        var oldScroll = paneScroll(topic);
        if (!activate(letter, x, y, true)) {
          scrollPaneTo(topic, findAnchor(letter.getAttribute("data-hkoup-letter")));
        }
        if (paneScroll(topic) === oldScroll) return done(opId, { handled: true, same: true });
        syncTopicScroll(topic);
        return done(opId, scrollReply({ handled: true, pages: 1, page: 0, mode: state.mode }));
      } catch (e) { return fail(opId, e); }
    }
    var target;
    if (a.link) target = hit && hit.closest("a[href]");
    else target = hit && (clickTarget(hit) || (inOverlay ? hit : null));
    if (!target || !zoom.contains(target)) {
      // taps on a viewer stay in it
      return done(opId, inOverlay ? { handled: true, same: true } : { handled: false });
    }
    // sections opened on the entry itself are opened again after a re-layout; viewers are not
    var path = a.link || inOverlay ? null : pathOf(target);
    var shownPage = state.page;
    // after a re-layout, the page shown is that of the character tapped: the target can
    // start pages earlier (a definition that shows or hides its translation)
    var spot = charAt(x, y, shownPage);
    if (spot && !target.contains(spot.startContainer)) spot = null;
    (async function () {
      var t = timer(), added = [];
      var w = watch(added);
      var pane = scrollable() && scrollPane();
      var previousScroll = pane && paneScroll(pane);
      var tapJump = jump = {};
      var sounds = played = [];
      // a sound a script of the entry played goes with the result
      var reply = function (res) {
        if (sounds.length) res.sounds = sounds[0];
        if (isHelpTooltip(openOverlay())) res.helpOpen = true;
        done(opId, res);
      };
      var taken;
      try {
        taken = activate(target, x, y, !!a.link);
      } catch (e) {
        jump = played = null;
        throw e;
      }
      if (a.link && !taken && !tapJump.target) {
        jump = played = null;
        w.cancel();
        return done(opId, { handled: false });
      }
      var changed = await w.settle();
      if (jump === tapJump) jump = null;
      if (played === sounds) played = null;
      t.mark("watch");
      // pages are still images: no focus rings on what a script focused
      var focused = document.activeElement;
      if (focused && focused !== document.body && focused.blur) focused.blur();
      var to = tapJump.target && tapJump.target.isConnected ? tapJump.target : null;
      var scrolled = pane && to && scrollPaneTo(pane, to);
      if (scrollable() && (changed || scrolled || pane && paneScroll(pane) !== previousScroll)) {
        if (target.closest("#mdict-inline-article")) markOverlays(added);
        await settleScrollPane(zoom, { updateWriting: changed && !!target.closest("#mdict-inline-article") });
        if (state.mode === "search-pages") updateSearchPages(scrollPane());
        return reply(entryReply({ handled: true, pages: 1, page: 0, mode: state.mode, ms: t.done() }));
      }
      if (!changed && to && !inOverlay) {
        // a button that jumps to a section: the same pages, another one shown
        var jp = pageOfElement(to);
        if (jp >= 0) return reply({ handled: true, jump: true, page: jp, pages: state.pages, ms: t.done() });
      }
      if (!changed) {
        return reply(inOverlay || a.link || sounds.length ? { handled: true, same: true } : { handled: false });
      }
      markOverlays(added);
      if (openOverlay()) {
        // the entry under a viewer has not moved: keep its pages
        inkBackgrounds(el("mdict-zoom"));
        state.page = shownPage;
        present();
        await shownWithPictures(1000);
        return reply({ handled: true, pages: state.pages, page: state.page, mode: state.mode, ms: t.done() });
      }
      await settleLayout({ imageTimeout: 1000 }, t);
      var p = to && to.isConnected ? pageOfElement(to) : -1;
      if (p < 0) p = pageOfRange(spot);
      if (p < 0 && target.isConnected) p = pageOfElement(target);
      state.page = Math.max(0, Math.min(state.pages - 1, p >= 0 ? p : shownPage));
      present();
      t.mark("page");
      // the host captures this page without showing it again (showPage)
      await shownWithPictures(1000);
      t.mark("pictures");
      var res = { handled: true, pages: state.pages, page: state.page, mode: state.mode, ms: t.done() };
      if (path) res.path = path;
      reply(res);
    })().catch(function (e) { fail(opId, e); });
  };

  MDict.scrollPane = function (opId) {
    var direction = arg(opId).direction;
    var pane = scrollable() && scrollPane();
    if (!pane) return done(opId, { handled: false });
    var previous = paneScroll(pane);
    var extent = pane.classList.contains("mdict-inline-vertical") ? pane.clientWidth : pane.clientHeight;
    if (paneScroll(pane, previous + direction * Math.max(1, extent - 24)) === previous) {
      return done(opId, { handled: false });
    }
    var result = { handled: true, pages: 1, page: 0, mode: state.mode };
    if (state.mode === "topic") {
      try {
        syncTopicScroll(pane);
        return done(opId, scrollReply(result));
      } catch (e) { return fail(opId, e); }
    }
    (async function () {
      await frame(); // the export can mount another batch on scroll
      await settleScrollPane(el("mdict-zoom"));
      if (pane.id === "mdict-inline-article") await shownWithPictures(1000);
      done(opId, scrollReply(result));
    })().catch(function (e) { fail(opId, e); });
  };

  // The boxes a tap on a link can hit: its line boxes, and the boxes of pictures
  // and blocks inside it, which can be much taller than its line.
  function linkRects(a) {
    var rects = Array.prototype.slice.call(rectsOf(a));
    var inner = a.getElementsByTagName("*");
    for (var i = 0; i < inner.length; i++) {
      var e = inner[i];
      if (!ATOMIC[e.tagName] && getComputedStyle(e).display === "inline") continue;
      if (!shown(e)) continue;
      rects = rects.concat(Array.prototype.slice.call(rectsOf(e)));
    }
    return rects;
  }

  // Links visible on the current page, with their raw href. While a viewer is
  // open, only its own links.
  MDict.links = function (opId) {
    var out = [];
    var overlay = openOverlay();
    var anchors = (overlay || el("mdict-zoom")).querySelectorAll("a[href]");
    for (var i = 0; i < anchors.length; i++) {
      var a = anchors[i];
      if (!isRealLink(a) || !shown(a)) continue; // script links are taps
      var rects = linkRects(a), text = null;
      var pane = scrollable() && a.closest(".hkoup-word-sections, .mk-dynamic-list, .hkoup-word-letters, #mdict-inline-article");
      var bounds = pane && boxOf(pane);
      for (var j = 0; j < rects.length; j++) {
        var r = rects[j];
        if (bounds) {
          var left = Math.max(r.left, bounds.left), top = Math.max(r.top, bounds.top);
          var right = Math.min(r.right, bounds.right), bottom = Math.min(r.bottom, bounds.bottom);
          r = { left: left, top: top, right: right, bottom: bottom, width: right - left, height: bottom - top };
        }
        if (!visible(r)) continue;
        var d = toDevice(r);
        d.uri = a.getAttribute("href");
        d.text = text === null ? (text = linkText(a)) : text;
        out.push(d);
      }
    }
    done(opId, out);
  };

  // A link's words without its decorations: boxed marks (an "A" badge), smaller
  // text such as homograph numbers and furigana, and hidden parts. KOReader shows
  // the text as the title of the entry the link opens.
  function transparent(color) {
    return !color || color === "transparent" || /^rgba\(.*,\s*0\)$/.test(color);
  }

  function isDecoration(e, size, bg) {
    var cs = getComputedStyle(e);
    if (cs.display === "none" || cs.visibility === "hidden") return true;
    if (e.tagName === "RT" || e.tagName === "RP" || e.tagName === "SUP" || e.tagName === "SUB") return true;
    var boxed = cs.borderTopStyle !== "none" && parseFloat(cs.borderTopWidth) > 0 &&
                cs.borderBottomStyle !== "none" && parseFloat(cs.borderBottomWidth) > 0;
    var tinted = !transparent(cs.backgroundColor) && cs.backgroundColor !== bg;
    return boxed || tinted || parseFloat(cs.fontSize) < size * 0.85;
  }

  function linkText(a) {
    var acs = getComputedStyle(a);
    var size = parseFloat(acs.fontSize) || 0, bg = acs.backgroundColor;
    var parts = [];
    (function walk(n) {
      for (var c = n.firstChild; c; c = c.nextSibling) {
        if (c.nodeType === 3) parts.push(c.nodeValue);
        else if (c.nodeType === 1 && !isDecoration(c, size, bg)) walk(c);
      }
    })(a);
    var text = parts.join("").replace(/\s+/g, " ").trim();
    if (!text) text = (a.textContent || "").replace(/\s+/g, " ").trim();
    return text.slice(0, 80);
  }

  function caretAt(x, y) {
    if (document.caretRangeFromPoint) return document.caretRangeFromPoint(x, y);
    var p = document.caretPositionFromPoint && document.caretPositionFromPoint(x, y);
    if (!p) return null;
    var r = document.createRange();
    r.setStart(p.offsetNode, p.offset);
    return r;
  }

  function segmenterFor(node) {
    var lang = "";
    for (var n = node.nodeType === 1 ? node : node.parentElement; n && !lang; n = n.parentElement) {
      lang = n.getAttribute && n.getAttribute("lang") || "";
    }
    if (typeof Intl === "undefined" || !Intl.Segmenter) return null;
    try { return new Intl.Segmenter(lang || undefined, { granularity: "word" }); } catch (e) { return null; }
  }

  function charClass(c) {
    if (!c) return null;
    if (/[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF\u3005-\u3007\u30F6]/.test(c)) return "kanji";
    if (/[\u3041-\u309F]/.test(c)) return "hira";
    if (/[\u30A0-\u30FF\u31F0-\u31FF\uFF66-\uFF9F]/.test(c)) return "kata";
    if (/[0-9A-Za-z_\u00C0-\u024F\u0370-\u03FF\u0400-\u04FF'\u2019-]/.test(c)) return "word";
    return null;
  }

  // Without Intl.Segmenter (WebView before Chromium 87): a run of one script.
  // Kanji take up to three following hiragana (okurigana); the dictionary
  // lookup tries shorter prefixes of Japanese text when the whole run is not
  // a headword.
  function scriptRun(text, off) {
    var cls = charClass(text[off]);
    if (!cls && off > 0) cls = charClass(text[--off]);
    if (!cls) return null;
    var start = off, end = off + 1;
    var max = cls === "word" ? 64 : 12;
    while (start > 0 && off - start < max && charClass(text[start - 1]) === cls) start--;
    while (end < text.length && end - start < max && charClass(text[end]) === cls) end++;
    if (cls === "kanji") {
      var tail = 0;
      while (end < text.length && tail < 3 && charClass(text[end]) === "hira") { end++; tail++; }
    }
    if (cls === "word") {
      while (end > start && /['\u2019-]/.test(text[end - 1])) end--;
      while (start < end && /['\u2019-]/.test(text[start])) start++;
    }
    return [start, end];
  }

  // Word under a point: the segment that contains the caret offset.
  function wordRange(x, y) {
    var caret = caretAt(x, y);
    if (!caret || caret.startContainer.nodeType !== 3) return null;
    var node = caret.startContainer, text = node.data, off = caret.startOffset;
    // caretRangeFromPoint returns the nearest boundary; prefer the character under the point
    var seg = segmenterFor(node);
    var start = off, end = off;
    if (seg) {
      var it = seg.segment(text);
      var s = it.containing(Math.min(off, text.length - 1));
      if (s && !s.isWordLike && off > 0) {
        var s2 = it.containing(off - 1);
        if (s2 && s2.isWordLike) s = s2;
      }
      if (!s) return null;
      start = s.index; end = s.index + s.segment.length;
    } else {
      var span = scriptRun(text, off);
      if (!span) return null;
      start = span[0]; end = span[1];
    }
    if (end <= start) return null;
    var r = document.createRange();
    r.setStart(node, start);
    r.setEnd(node, end);
    return r;
  }

  function rangeResult(range) {
    var rects = [];
    var rr = rectsOf(range);
    for (var i = 0; i < rr.length; i++) {
      if (visible(rr[i])) rects.push(toDevice(rr[i]));
    }
    return { text: range.toString().replace(/\s+/g, " ").trim(), rects: rects };
  }

  // Text under a hold (x0,y0) or between a hold and a pan end (x1,y1).
  MDict.textAt = function (opId) {
    var a = arg(opId), d = state.dpr;
    var r0 = wordRange(a.x0 / d, a.y0 / d);
    if (!r0) return done(opId, { text: "", rects: [] });
    if (a.x1 === undefined || (a.x1 === a.x0 && a.y1 === a.y0)) return done(opId, rangeResult(r0));
    var r1 = wordRange(a.x1 / d, a.y1 / d) || r0;
    var range = document.createRange();
    if (r0.compareBoundaryPoints(Range.START_TO_START, r1) <= 0) {
      range.setStart(r0.startContainer, r0.startOffset);
      range.setEnd(r1.endContainer, r1.endOffset);
    } else {
      range.setStart(r1.startContainer, r1.startOffset);
      range.setEnd(r0.endContainer, r0.endOffset);
    }
    done(opId, rangeResult(range));
  };

  // Case-insensitive search in the entry text. Returns matches grouped by page.
  // The element whose text flows together with this node's (its nearest non-inline ancestor).
  function blockOf(node, root) {
    for (var e = node.parentElement; e && e !== root; e = e.parentElement) {
      var d = getComputedStyle(e).display;
      if (d !== "inline" && d !== "contents" && d.indexOf("ruby") !== 0) return e;
    }
    return root;
  }

  MDict.find = function (opId) {
    var term = (arg(opId).term || "").toLowerCase();
    var byPage = {};
    if (term) {
      // matches may span markup (<b>こと</b>ば), so search each block's text as one string
      var root = el("mdict-zoom");
      var runs = [], run = null;
      var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      for (var node = walker.nextNode(); node; node = walker.nextNode()) {
        if (!shown(node)) continue;
        var block = blockOf(node, root);
        if (!run || run.block !== block) {
          run = { block: block, nodes: [], starts: [], text: "" };
          runs.push(run);
        }
        run.nodes.push(node);
        run.starts.push(run.text.length);
        run.text += node.data;
      }
      var nodeAt = function (rn, pos, isEnd) {
        var k = rn.starts.length - 1;
        while (k > 0 && (isEnd ? rn.starts[k] >= pos : rn.starts[k] > pos)) k--;
        return k;
      };
      for (var ri = 0; ri < runs.length; ri++) {
        var rn = runs[ri];
        var hay = rn.text.toLowerCase();
        for (var at = hay.indexOf(term); at >= 0; at = hay.indexOf(term, at + term.length)) {
          var s = nodeAt(rn, at, false), e = nodeAt(rn, at + term.length, true);
          var range = document.createRange();
          range.setStart(rn.nodes[s], at - rn.starts[s]);
          range.setEnd(rn.nodes[e], at + term.length - rn.starts[e]);
          var rr = rectsOf(range);
          for (var i = 0; i < rr.length; i++) {
            if (rr[i].width === 0 && rr[i].height === 0) continue;
            var p = pageOfRect(rr[i]);
            var shift = shiftTo(p);
            var r = rr[i];
            var dev = toDevice({ left: r.left + shift.x, top: r.top + shift.y, right: r.right + shift.x, bottom: r.bottom + shift.y });
            (byPage[p] = byPage[p] || []).push(dev);
          }
        }
      }
    }
    done(opId, byPage);
  };

  MDict.pageOfAnchor = function (opId) {
    var anchor = findAnchor(arg(opId).id);
    var pane = scrollable() && scrollPane();
    if (pane && scrollPaneTo(pane, anchor)) {
      if (state.mode === "search-pages") updateSearchPages(pane);
      if (state.search) return done(opId, scrollReply({ scrolled: true, pages: 1, page: 0 }));
      try {
        syncTopicScroll(pane);
        return done(opId, scrollReply({ scrolled: true, pages: 1, page: 0 }));
      } catch (e) { return fail(opId, e); }
    }
    done(opId, { page: pageOfElement(anchor) });
  };

  // The progress of the sound of the player drawn playing: { playing, pos, dur } (milliseconds).
  // Not playing takes the drawing off. Returns the player's box on the page shown (device
  // pixels), the part of the page to show again.
  MDict.player = function (opId) {
    var a = arg(opId), box = playerRect(playing && playing.el);
    if (!a.playing) {
      playing = null;
    } else if (playing) {
      playing.pos = a.pos || 0;
      if (a.dur) playing.dur = a.dur;
    }
    drawPlayer();
    done(opId, { box: box, playing: !!playing });
  };

  MDict.ping = function (opId) {
    measureViewport();
    done(opId, { ok: true, w: state.W, h: state.H, dpr: state.dpr, round: HAS_ROUND, selectors: HAS_SELECTORS });
  };

  window.MDict = MDict;
  measureViewport();
  unroundSheets();
  // Focus and hash changes could scroll the pager; pages are placed by transform only.
  document.addEventListener("scroll", function (e) {
    var t = e.target === document ? document.scrollingElement : e.target;
    if (scrollable() && t && el("mdict-zoom").contains(t)) return;
    if (t && (t.scrollTop || t.scrollLeft)) {
      t.scrollTop = 0;
      t.scrollLeft = 0;
    }
  }, true);
  window.addEventListener("resize", measureViewport);
})();
