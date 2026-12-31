// Vardek iCUE compat shim — served at /sdk/icue-shim.js
// Provides what the iCUE host does so marketplace widgets run in Vardek.
// Classic IIFE (NOT an ES module); injected into <head> of compat:"icue" widgets.
// ES2017-safe (WKWebView macOS 13).
(function () {
  "use strict";

  // ---- tr() — synchronous identity; populated async from translation.json ----
  var translations = {};
  window.tr = function (key) {
    return (translations && translations[key] != null) ? translations[key] : key;
  };

  // Load translation.json from the widget's own directory (relative fetch).
  // Format: { "en": { "translation": { key: value } } } — use first language found.
  // Non-http relative fetch → passes through to native fetch below (no shim loop).
  var _nativeFetch = window.fetch;
  _nativeFetch("translation.json").then(function (r) {
    return r.ok ? r.json() : null;
  }).then(function (data) {
    if (!data) return;
    var lang = Object.keys(data)[0];
    if (lang && data[lang] && data[lang].translation) {
      translations = data[lang].translation;
    }
  }).catch(function () { /* identity fallback stays */ });

  // ---- proxy relay helpers (mirrors widget-sdk.js; inlined — not a module) ----
  function genId() {
    return Math.random().toString(36).slice(2);
  }

  function proxyFetch(url, init) {
    init = init || {};
    return new Promise(function (resolve, reject) {
      var id = genId();
      var handler = function (event) {
        // Parent-only: a sibling widget iframe can postMessage a spoofed response.
        if (event.source !== window.parent) return;
        if (!event.data || event.data.type !== "xemd:response" || event.data.id !== id) return;
        window.removeEventListener("message", handler);
        if (event.data.error) { reject(new Error(event.data.error)); return; }
        var result = event.data.result || {};
        resolve({
          ok: result.status >= 200 && result.status < 300,
          status: result.status,
          headers: new Headers(result.headers || {}),
          json: function () { return Promise.resolve(JSON.parse(result.body)); },
          text: function () { return Promise.resolve(result.body); }
        });
      };
      window.addEventListener("message", handler);
      // ponytail: "*" required — sandboxed iframe has opaque origin 'null';
      // parent validates event.source; widgetId NEVER comes from this message.
      window.parent.postMessage({
        type: "xemd:request",
        id: id,
        method: "proxy.fetch",
        payload: {
          url: url,
          method: init.method || "GET",
          headers: init.headers || {},
          body: init.body || null
        }
      }, "*");
    });
  }

  // ---- window.fetch override — classify by RESOLVED ORIGIN, not prefix regex --
  // A prefix test on the raw string misses protocol-relative ("//host/x"),
  // uppercase ("HTTP://"), or leading-whitespace forms → all could reach
  // external hosts via native fetch, bypassing the proxy allowlist.
  // Instead, resolve against document.baseURI (the real widget file URL served
  // from the daemon, e.g. http://127.0.0.1:8137/widgets/<id>/index.html).
  // Its origin is the daemon origin, NOT the opaque "null" from location.origin
  // (sandboxed iframes), so relative widget-file fetches ("translation.json")
  // resolve to the same origin → stay native. External http(s) → proxy.
  var _selfOrigin = (function () {
    try { return new URL(document.baseURI).origin; } catch (e) { return null; }
  })();

  window.fetch = function (input, init) {
    var isRequest = (typeof input !== "string") && input && typeof input.url === "string";
    var rawUrl = isRequest ? input.url : (input || "");
    var abs;
    try { abs = new URL(rawUrl, document.baseURI); } catch (e) { abs = null; }
    if (abs && (abs.protocol === "http:" || abs.protocol === "https:") && abs.origin !== _selfOrigin) {
      // External http(s): must go through proxy relay (allowlist-confined).
      // Pass the resolved absolute href so the relay sees the real target.
      // When called with a Request object and no init, the method/headers/body
      // live on the Request — carry them across instead of degrading to a GET.
      if (isRequest && !init) {
        var headers = {};
        if (input.headers && input.headers.forEach) {
          input.headers.forEach(function (v, k) { headers[k] = v; });
        }
        var method = input.method || "GET";
        if (method === "GET" || method === "HEAD") {
          return proxyFetch(abs.href, { method: method, headers: headers });
        }
        // Body is a stream — read it (clone so the caller's Request stays usable).
        return input.clone().text().then(function (body) {
          return proxyFetch(abs.href, { method: method, headers: headers, body: body });
        });
      }
      return proxyFetch(abs.href, init);
    }
    // Widget-origin (relative / same daemon origin), data:, blob:, malformed → native.
    return _nativeFetch.apply(this, arguments);
  };

  // ---- parse data-default from iCUE meta tags --------------------------------
  // Values are JS-ish literals: 'string', true, 0, ['A','B'], etc. Parsed as
  // data only — never evaluated (widget CSP has no 'unsafe-eval', and a default
  // must not be able to run code). Anything else is kept as the raw string.
  function parseDefault(raw) {
    if (raw == null) return undefined;
    var s = String(raw).trim();
    if (s === "") return undefined;
    if (s === "true") return true;
    if (s === "false") return false;
    if (s === "null") return null;
    if (/^-?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s)) return Number(s);
    try { return JSON.parse(s); } catch (e) { /* not JSON */ }
    var json = singleToDoubleQuotes(s);
    if (json !== null) {
      try { return JSON.parse(json); } catch (e) { /* not a literal */ }
    }
    return raw;
  }

  // 'a' / ['A','B'] → "a" / ["A","B"]. null when a quote is left open.
  function singleToDoubleQuotes(s) {
    var out = "", inSingle = false;
    for (var i = 0; i < s.length; i++) {
      var c = s[i];
      if (!inSingle) {
        if (c === "'") { inSingle = true; out += '"'; } else { out += c; }
        continue;
      }
      if (c === "\\" && i + 1 < s.length) {
        var next = s[++i];
        out += next === "'" ? "'" : next === '"' ? '\\"' : "\\" + next;
      } else if (c === "'") { inSingle = false; out += '"'; }
      else if (c === '"') { out += '\\"'; }
      else { out += c; }
    }
    return inSingle ? null : out;
  }
  window.VardekIcue = { parseDefault: parseDefault };

  // Collect {name, defaultVal} from <meta name="x-icue-property"> tags.
  function collectProps() {
    var metas = document.querySelectorAll("meta[name=\"x-icue-property\"]");
    var props = [];
    for (var i = 0; i < metas.length; i++) {
      var name = metas[i].getAttribute("content");
      if (!name) continue;
      props.push({ name: name, defaultVal: parseDefault(metas[i].getAttribute("data-default")) });
    }
    return props;
  }

  // ponytail: cache collectProps() — meta tags don't change at runtime; no need
  // to re-query the DOM and re-run parseDefault on every settings update.
  var _cachedProps = null;

  // Apply Vardek settings → window[propName] (with iCUE defaults as fallback).
  function applyProps(settings) {
    if (!_cachedProps) { _cachedProps = collectProps(); }
    var props = _cachedProps;
    for (var i = 0; i < props.length; i++) {
      var p = props[i];
      var val = settings[p.name];
      window[p.name] = (val != null) ? val : p.defaultVal;
    }
  }

  // ---- init / settings-change lifecycle --------------------------------------
  var initialized = false;

  function onReady(settings) {
    applyProps(settings);
    if (!initialized) {
      initialized = true;
      if (window.icueEvents && typeof window.icueEvents.onICUEInitialized === "function") {
        window.icueEvents.onICUEInitialized();
      }
    } else {
      if (window.icueEvents && typeof window.icueEvents.onDataUpdated === "function") {
        window.icueEvents.onDataUpdated();
      }
    }
  }

  // vardek:ready fires when the parent sends {vardek:"init"} (including re-inits).
  // By this point DOMContentLoaded has already fired (vardek.js sends ready on DCL,
  // parent replies init → vardek.js dispatches vardek:ready), so icueEvents is set.
  document.addEventListener("vardek:ready", function () {
    onReady(window.Vardek ? window.Vardek.settings : {});
  });

  // If Vardek is already ready before the shim runs (unlikely but defensive).
  if (window.Vardek && window.Vardek.ready) {
    onReady(window.Vardek.settings);
  }
})();
