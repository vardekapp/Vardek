import Foundation

/// Injected only into trusted top-level documents. No session key or IPC handle
/// is present in this script; native code checks the actual sending frame.
enum NativeBridgeScript {
    static let source = #"""
    (() => {
      const bridge = window.webkit.messageHandlers.vardekTransport;
      const call = (message) => bridge.postMessage(message);
      const decode = text => Uint8Array.from(atob(text || ''), c => c.charCodeAt(0));
      const encode = bytes => { let out = ''; for (const b of bytes) out += String.fromCharCode(b); return btoa(out); };
      window.fetch = async (input, init = {}) => {
        const request = input instanceof Request ? input : null;
        const url = new URL(request ? request.url : String(input), location.href);
        if (url.protocol !== 'vardek-app:' || url.host !== 'local' || url.username || url.password) throw new TypeError('Unsupported destination');
        const method = String(init.method || request?.method || 'GET').toUpperCase();
        const headers = Object.fromEntries(new Headers(init.headers || request?.headers || {}));
        let body = init.body;
        if (body === undefined && request && !['GET','HEAD'].includes(method)) body = await request.arrayBuffer();
        let bytes = new Uint8Array();
        if (typeof body === 'string') bytes = new TextEncoder().encode(body);
        else if (body instanceof ArrayBuffer) bytes = new Uint8Array(body);
        else if (ArrayBuffer.isView(body)) bytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
        else if (body != null) throw new TypeError('Unsupported request body');
        if (bytes.length > 1048576) throw new TypeError('Request too large');
        const response = await call({operation:'http',method,path:url.pathname + url.search,headers,body:encode(bytes)});
        return new Response([204,205,304].includes(response.status) ? null : decode(response.body), {status:response.status,headers:response.headers});
      };
      class NativeWebSocket extends EventTarget {
        static CONNECTING = 0; static OPEN = 1; static CLOSING = 2; static CLOSED = 3;
        readyState = 0; bufferedAmount = 0; protocol = ''; extensions = ''; binaryType = 'blob';
        constructor(url) {
          super();
          const parsed = new URL(url, location.href);
          if (!['ws:','wss:'].includes(parsed.protocol) || parsed.host !== 'local' || parsed.pathname !== '/ws' || parsed.search || parsed.hash) throw new TypeError('Unsupported socket');
          this.url = parsed.href;
          this._closed = false;
          this._pending = 0;
          this._opened = call({operation:'open'}).then(reply => {
            if (reply.status !== 204) throw new Error('Unavailable');
            if (this._closed) return call({operation:'close'});
            this.readyState = 1; this._emit('open', new Event('open')); this._poll();
          }).catch(() => this._fail());
        }
        _emit(name, event) { this.dispatchEvent(event); if (typeof this['on'+name] === 'function') this['on'+name](event); }
        async _poll() {
          if (this._closed) return;
          try {
            const reply = await call({operation:'poll'});
            if (reply.status !== 200) throw new Error('Unavailable');
            for (const data of JSON.parse(new TextDecoder().decode(decode(reply.body)))) {
              if (!this._closed) this._emit('message', new MessageEvent('message',{data}));
            }
            if (!this._closed) setTimeout(() => this._poll(), 100);
          } catch (_) { this._fail(); }
        }
        send(data) {
          if (this.readyState !== 1) throw new Error('Socket is not open');
          if (typeof data !== 'string' || data.length > 65536 || this._pending >= 16) throw new Error('Socket busy');
          this._pending++;
          call({operation:'send',body:encode(new TextEncoder().encode(data))}).then(reply => {
            if (reply.status !== 204) this._fail();
          }).catch(() => this._fail()).finally(() => this._pending--);
        }
        close() {
          if (this._closed) return;
          this._closed = true; this.readyState = 3;
          call({operation:'close'}).catch(() => {});
          this._emit('close',new Event('close'));
        }
        _fail() { if (!this._closed) { this._emit('error',new Event('error')); this.close(); } }
      }
      window.WebSocket = NativeWebSocket;
    })();
    """#
}
