// Vardek xemd-compat Widget SDK — served at /sdk/widget-sdk.js
// The surface is the one of xemd, an earlier project by the same author, so older
// widget HTML files work unchanged. The parent runtime (runtime.js) relays all requests;
// the iframe never touches /api/* directly.

function genId() {
  return Math.random().toString(36).slice(2);
}

// Shared HTML-escaper. Widgets that interpolate remote/user data into innerHTML
// import this instead of hand-rolling a copy.
export function escapeHtml(str) {
  if (typeof str !== 'string') return '';
  return str.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
            .replace(/"/g, '&quot;').replace(/'/g, '&#x27;');
}

function request(method, payload) {
  return new Promise(function (resolve, reject) {
    var id = genId();
    var handler = function (event) {
      // Only the parent runtime may answer a request — a sibling widget iframe
      // can postMessage a spoofed xemd:response otherwise (matches vardek.js).
      if (event.source !== window.parent) return;
      if (event.data?.type !== 'xemd:response' || event.data.id !== id) return;
      window.removeEventListener('message', handler);
      if (event.data.error) reject(new Error(event.data.error));
      else resolve(event.data.result);
    };
    window.addEventListener('message', handler);
    // '*' required: sandboxed iframes have opaque origin 'null'.
    // The parent validates event.source before acting — widgetId is NEVER
    // supplied by the iframe; the parent attaches the trusted id it looked up.
    window.parent.postMessage({ type: 'xemd:request', id: id, method: method, payload: payload }, '*');
  });
}

export const xemd = {
  settings: {
    get() { return request('settings.get', null); }
  },
  proxy: {
    async fetch(url, init = {}) {
      const result = await request('proxy.fetch', {
        url,
        method: init.method ?? 'GET',
        headers: init.headers ?? {},
        body: init.body ?? null,
      });
      return {
        ok: result.status >= 200 && result.status < 300,
        status: result.status,
        // true when the proxy cut the body at its 1 MB cap: json() will usually fail then.
        truncated: result.truncated === true,
        headers: new Headers(result.headers ?? {}),
        json() { return Promise.resolve(JSON.parse(result.body)); },
        text() { return Promise.resolve(result.body); },
      };
    }
  },
  secrets: {
    async get(key) {
      const result = await request('secrets.get', { key });
      return result?.value ?? null;
    }
  },
  onRefresh(cb) {
    window.addEventListener('message', function (event) {
      if (event.source !== window.parent) return;
      if (event.data?.type === 'xemd:event' && event.data.name === 'refresh') cb();
    });
  },
  onSettingsChange(cb) {
    window.addEventListener('message', function (event) {
      if (event.source !== window.parent) return;
      if (event.data?.type === 'xemd:event' && event.data.name === 'settingsChange') cb(event.data.data);
    });
  },
  onPageVisibility(cb) {
    window.addEventListener('message', function (event) {
      if (event.source !== window.parent) return;
      if (event.data?.type === 'xemd:event' && event.data.name === 'pageVisibility') cb(event.data.data.visible);
    });
  },
  ready() { return request('ready', null); },
  openLink(url) { return request('openLink', { url }); }
};
