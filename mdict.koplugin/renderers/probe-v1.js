// Runs in a single document with the known export matchers and no article UI.
(function () {
  "use strict";
  const modules = Object.create(null);
  const assets = new Map();
  const utf8 = new TextDecoder();
  let assetBytes = 0;

  function register(module) {
    modules[document.currentScript.dataset.mdictModule] = module;
  }

  function parseIndex(text, wrapper) {
    text = text.trim();
    if (!text.startsWith(wrapper) || !text.endsWith(");")) throw new Error("Invalid search index member");
    return JSON.parse(text.slice(wrapper.length, -2));
  }

  function cacheAsset(key, buffer, limit) {
    if (buffer.byteLength > limit || assets.has(key)) return;
    while (assetBytes + buffer.byteLength > limit) {
      const oldest = assets.keys().next().value;
      assetBytes -= assets.get(oldest).byteLength;
      assets.delete(oldest);
    }
    assets.set(key, buffer);
    assetBytes += buffer.byteLength;
  }

  // Source phrase lookup intersects the token postings, then tries the joined
  // spelling as a fallback. The probe needs just one matching row.
  async function phraseHit(words, matchingWord, matching) {
    const groups = await Promise.all(Array.from(new Set(words), async word =>
      new Set((await matchingWord(word)).map(([, row]) => row))));
    const smallest = groups.reduce((a, b) => a.size <= b.size ? a : b);
    for (const row of smallest) {
      if (groups.every(group => group.has(row))) return { primary: [row], anagrams: [] };
    }
    const fallback = await matching(words.join(""));
    return { primary: fallback.length ? [fallback[0][1]] : [], anagrams: [] };
  }

  function indexLoader(book, url, signal, cacheLimit, exactPostings, exactLemmas) {
    const wrapper = book.kind === "hkoup" ? "hkoupSearchIndex.put(" : "monokakidoSearch.put(";
    const pending = new Map();
    async function read(name, suffix = "") {
      // These files span queries. Keep their UTF-8 buffers bounded without retaining
      // the substantially larger parsed lemma maps in the WebView.
      const common = !suffix && (name === "manifest" || name.endsWith("-lemmas"));
      const key = common && book.assetVersion && book.assetVersion + "/" + name;
      const previous = key && assets.get(key);
      if (previous) {
        assets.delete(key);
        assets.set(key, previous);
        return parseIndex(utf8.decode(previous), wrapper);
      }
      const response = await fetch(url + name + ".js" + suffix, { signal });
      if (!response.ok) throw new Error("Missing search index member");
      if (!key) return parseIndex(await response.text(), wrapper);
      const buffer = await response.arrayBuffer();
      const parsed = parseIndex(utf8.decode(buffer), wrapper);
      cacheAsset(key, buffer, cacheLimit);
      return parsed;
    }
    function load(name) {
      if (!/^[a-z][a-z0-9_-]*$/.test(name)) throw new Error("Invalid search index member");
      if (!pending.has(name)) pending.set(name, read(name));
      return pending.get(name);
    }
    load.phraseHit = phraseHit;
    if (exactLemmas && book.kind === "monokakido") {
      load.lemmas = function(name, words) {
        if (!/^native-[0-9]+-lemmas$/.test(name)) return load(name);
        let query;
        try {
          query = Array.from(new Set(words), word => "equals=" + encodeURIComponent(word)).join("&");
        } catch (_) {
          return load(name);
        }
        if (query.length > 4096) return load(name);
        const suffix = "?" + query;
        const key = name + suffix;
        if (!pending.has(key)) pending.set(key, read(name, suffix));
        return pending.get(key);
      };
    }
    if (exactPostings && book.kind === "monokakido") {
      const queued = exactPostings === "batch" ? new Map() : null;
      load.equals = function(name, term) {
        if (!/^native-[0-9]+-[0-9]+$/.test(name)) return load(name);
        let suffix;
        try {
          suffix = "?equals=" + encodeURIComponent(term);
        } catch (_) {
          return load(name);
        }
        const key = name + suffix;
        if (pending.has(key)) return pending.get(key);
        if (!queued) {
          const response = read(name, suffix);
          pending.set(key, response);
          return response;
        }
        if (suffix.length > 4096) return load(name);
        let batch = queued.get(name);
        if (!batch || batch.query.length + suffix.length > 4096) {
          const fresh = { query: "" };
          fresh.response = Promise.resolve().then(() => {
            if (queued.get(name) === fresh) queued.delete(name);
            return read(name, fresh.query);
          });
          queued.set(name, fresh);
          batch = fresh;
        }
        // Phrase tokens can request the same shard in one turn. Serve their
        // rows together; the matcher still compares each key to its own term.
        batch.query += batch.query ? "&" + suffix.slice(1) : suffix;
        pending.set(key, batch.response);
        return batch.response;
      };
    }
    return load;
  }

  async function hkoup(book, manifest, load) {
    if (manifest.version !== 2) throw new Error("Unsupported HKOUP search index");
    const search = modules[book.matcher](load);
    const query = book.query.replace(/[\r\n]/g, "").trim();
    const family = search.wordFamily(query, manifest.casefold);
    const entry = await search.posting(null, manifest.lookups, family);
    if (entry && entry[0].length) return true;
    const data = { manifest };
    const phrases = await search.advancedPhrases(data, query, entry && entry[1]);
    if (phrases.some(group => group.length)) return true;
    return (await search.exampleRows(data, query)).length > 0;
  }

  async function monokakido(book, manifest, load) {
    if (manifest.version !== 1 || !manifest.tabs.length) throw new Error("Unsupported Monokakido search index");
    const matcher = modules[book.matcher];
    const nativeWord = manifest.oaldWord ? modules[book.oald] : null;
    if (manifest.oaldWord && !nativeWord) throw new Error("Missing Oxford Word matcher");
    const mode = "equals";
    const query = book.query.trim();
    const spelling = nativeWord ? query.replace(/\[[^\]]*\]\s*$/u, "").trim() : query;
    for (const tab of manifest.tabs) {
      if (!tab[1].includes(mode)) continue;
      const publisher = tab[5] && tab[5].modes.includes(mode);
      const group = nativeWord && tab[0] === "Word" && !publisher ?
        await matcher.rankedWord(tab, query, mode, load, nativeWord) :
        await matcher.search(tab, spelling, mode, load, manifest.japanesePattern);
      if (group.primary.length) return true;
    }
    return false;
  }

  function run(id) {
    const args = JSON.parse(KOBridge.arg(id));
    const controller = new AbortController();
    const result = {};
    let next = 0;
    let finished = false;
    const timer = setTimeout(finish, args.timeoutMs);
    function finish() {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      controller.abort();
      KOBridge.done(id, JSON.stringify(result));
    }
    async function work() {
      while (!finished && next < args.books.length) {
        const index = next++;
        const book = args.books[index];
        const load = indexLoader(book, args.resourcePath + (index + 1) + "/", controller.signal,
          args.cacheBytes, args.exactPostings, args.exactLemmas);
        try {
          const manifest = await load("manifest");
          const hasHits = book.kind === "hkoup" ? await hkoup(book, manifest, load) : await monokakido(book, manifest, load);
          if (!finished) result[index + 1] = hasHits;
        } catch (error) {
          // An unavailable or unrecognized index leaves the result visible.
        }
      }
    }
    const workers = Array.from({ length: Math.min(args.workers || 4, args.books.length) }, work);
    Promise.all(workers).then(finish, finish);
  }

  window.MDictProbe = { register };
  window.monokakidoSearch = { put: register };
  window.MDict = { probe: run };
})();
