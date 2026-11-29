import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { componentSnapshot } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { DebugLine, debugRing, dlog } from './DebugLog';

const DOMAIN = 0x0000;
const TAG = 'ToupingDebug';

/**
 * 运行时自检口 —— 只监听 `127.0.0.1`，给「看截图 / 拉日志 / 在页面里跑一句 JS」用。
 *
 * ## 为什么需要它
 * 投屏小站装在本机，出问题时：
 *   · `hilog` 沙盒里读不到（`hilog -x` → permission denied）；
 *   · 遥控器按坏了也截不到屏（没有 `snapshot_display`）；
 *   · 手柄问题又必须看「手机发了什么包 / webview 收到了什么」。
 * 所以在进程内留一个环 + 一个 HTTP 口，本机 `curl` 就能拿到，不依赖任何外部工具。
 *
 * ## 路由（都支持 CORS，只给本机用）
 *   GET  /debug/ping                       → {"ok":true,"t":...}
 *   GET  /debug/log?limit=200&since=<ms>    → 最近日志（since=0 表示全量）
 *   GET  /debug/shot                       → image/png（当前窗口截图）
 *   GET  /debug/stat                       → 手柄读数 + 页面地址 + 运行时长
 *   GET  /debug/eval?js=<urlencoded>        → 在 webview 里求值，回 {"ok","value"}
 *   POST /mcp                              → MCP JSON-RPC（initialize / tools/list / tools/call）
 *       tools: screenshot / logs / eval_js / pad_stats
 *
 * ⛔ 绑定 127.0.0.1：这是调试面，绝不能开到局域网（同一 Wi-Fi 谁都能 eval JS）。
 * ⛔ 不要在请求线程里直接抛异常：连接已经建立，抛出去就是客户端干等，统一回 500。
 */

const PREFERRED_PORT = 5993;
const PORT_SPAN = 10;
const MAX_BODY = 256 * 1024;

interface McpRequest {
  jsonrpc?: string;
  id?: Object;
  method?: string;
  params?: Record<string, Object>;
}

class ConnState {
  buf: Uint8Array = new Uint8Array(0);
  answered: boolean = false;
}

function reason(status: number): string {
  switch (status) {
    case 200: return 'OK';
    case 202: return 'Accepted';
    case 204: return 'No Content';
    case 400: return 'Bad Request';
    case 404: return 'Not Found';
    case 405: return 'Method Not Allowed';
    case 500: return 'Internal Server Error';
    case 503: return 'Service Unavailable';
    default: return 'OK';
  }
}

function concat(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(a.byteLength + b.byteLength);
  out.set(a, 0);
  out.set(b, a.byteLength);
  return out;
}

function indexOfCrlfCrlf(buf: Uint8Array): number {
  for (let i = 0; i + 3 < buf.byteLength; i++) {
    if (buf[i] === 13 && buf[i + 1] === 10 && buf[i + 2] === 13 && buf[i + 3] === 10) {
      return i;
    }
  }
  return -1;
}

function decodeUtf8(b: Uint8Array): string {
  if (b.byteLength === 0) {
    return '';
  }
  return new util.TextDecoder('utf-8').decodeWithStream(b);
}

function encodeUtf8(s: string): Uint8Array {
  return new util.TextEncoder().encodeInto(s);
}

/** 从 `a=1&b=2` 里取一个参数（已做 URL 解码） */
function queryOf(query: string, key: string): string {
  if (!query) {
    return '';
  }
  const parts = query.split('&');
  for (let i = 0; i < parts.length; i++) {
    const eq = parts[i].indexOf('=');
    const k = eq >= 0 ? parts[i].substring(0, eq) : parts[i];
    if (k === key) {
      const v = eq >= 0 ? parts[i].substring(eq + 1) : '';
      try {
        return decodeURIComponent(v);
      } catch (e) {
        return v;
      }
    }
  }
  return '';
}

function intOf(s: string, def: number): number {
  const n = Number(s);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : def;
}

export class DebugServer {
  /** 截图目标组件的 id（Index 里 Web 组件上的 `.id()`） */
  snapshotId: string = 'tvweb';
  /**
   * 手柄读数（由 Index 注入 `JSON.stringify(pad.stats())`）。
   * 不直接持有 PadUdp：这一层只做调试，别和业务对象绑死。
   */
  padStatsJson: () => string = () => '{}';
  /** 在 webview 里跑 JS（runJavaScript 的 Promise 版），Index 注入 */
  evalJs: (js: string, cb: (okValue: boolean, value: string) => void) => void =
    (js: string, cb: (okValue: boolean, value: string) => void) => {
      cb(false, 'eval bridge not installed');
    };

  private server: socket.TCPSocketServer | undefined = undefined;
  private port: number = 0;
  private startedAt: number = Date.now();
  private url: string = '';

  infoJson(): string {
    return JSON.stringify({
      ok: this.server !== undefined,
      port: this.port,
      uptimeMs: Date.now() - this.startedAt,
      logLines: debugRing.size(),
      logDropped: debugRing.dropped()
    });
  }

  async start(): Promise<number> {
    if (this.server) {
      return this.port;
    }
    const srv = socket.constructTCPSocketServerInstance();
    let bound = 0;
    let lastErr = '';
    for (let i = 0; i < PORT_SPAN; i++) {
      const p = PREFERRED_PORT + i;
      try {
        // ⛔ 只绑回环：调试口不能开到局域网
        await srv.listen({ address: '127.0.0.1', port: p, family: 1 });
        bound = p;
        break;
      } catch (e) {
        lastErr = (e as Error).message;
      }
    }
    if (bound === 0) {
      dlog('boot', `debug server bind failed: ${lastErr}`);
      return 0;
    }
    srv.on('connect', (client: socket.TCPSocketConnection) => {
      this.handleClient(client);
    });
    this.server = srv;
    this.port = bound;
    hilog.info(DOMAIN, TAG, 'debug server on 127.0.0.1:%{public}d', bound);
    dlog('boot', `debug server on 127.0.0.1:${bound}`);
    return bound;
  }

  stop(): void {
    if (this.server) {
      try {
        this.server.off('connect');
      } catch (e) {
        // 忽略
      }
      this.server = undefined;
      this.port = 0;
    }
  }

  /** 页面地址变了就记一下，/debug/stat 里能看到当前跑的是哪个快应用 */
  setUrl(url: string): void {
    this.url = url;
  }

  /* ---------------- 连接与请求解析 ---------------- */

  private handleClient(client: socket.TCPSocketConnection): void {
    const st = new ConnState();
    client.on('message', (value: socket.SocketMessageInfo) => {
      st.buf = concat(st.buf, new Uint8Array(value.message));
      if (st.buf.byteLength > 64 * 1024 + MAX_BODY) {
        this.closeClient(client);
        return;
      }
      if (st.answered) {
        return;
      }
      const headEnd = indexOfCrlfCrlf(st.buf);
      if (headEnd < 0) {
        return;
      }
      const head = decodeUtf8(st.buf.subarray(0, headEnd));
      const lines = head.split('\r\n');
      const first = lines.length > 0 ? lines[0].split(/\s+/) : [];
      if (first.length < 2) {
        st.answered = true;
        this.writeText(client, 400, 'application/json; charset=utf-8',
          '{"ok":false,"error":"bad request line"}');
        return;
      }
      const method = first[0].toUpperCase();
      const path = first[1];
      let contentLength = 0;
      for (let i = 1; i < lines.length; i++) {
        const colon = lines[i].indexOf(':');
        if (colon <= 0) {
          continue;
        }
        if (lines[i].substring(0, colon).trim().toLowerCase() === 'content-length') {
          const n = Number(lines[i].substring(colon + 1).trim());
          if (Number.isFinite(n) && n > 0) {
            contentLength = Math.min(n, MAX_BODY);
          }
        }
      }
      const bodyStart = headEnd + 4;
      if (st.buf.byteLength - bodyStart < contentLength) {
        return;
      }
      st.answered = true;
      const body = contentLength > 0 ? decodeUtf8(st.buf.subarray(bodyStart, bodyStart + contentLength)) : '';
      this.route(client, method, path, body).catch((e: Error) => {
        dlog('err', `route failed: ${e.message}`);
        this.writeText(client, 500, 'application/json; charset=utf-8',
          `{"ok":false,"error":${JSON.stringify(e.message)}}`);
      });
    });
    client.on('close', () => {
      // 客户端提前走人：迟到的响应写不出去，send 的 catch 已经吞掉
    });
  }

  private async route(client: socket.TCPSocketConnection, method: string, path: string,
    body: string): Promise<void> {
    if (method === 'OPTIONS') {
      this.writeText(client, 204, 'text/plain', '');
      return;
    }
    const q = path.indexOf('?');
    const route = q >= 0 ? path.substring(0, q) : path;
    const query = q >= 0 ? path.substring(q + 1) : '';

    if (route === '/debug/ping') {
      this.writeText(client, 200, 'application/json; charset=utf-8',
        `{"ok":true,"t":${Date.now()},"port":${this.port}}`);
      return;
    }
    if (route === '/debug/log') {
      const limit = intOf(queryOf(query, 'limit'), 200);
      const since = intOf(queryOf(query, 'since'), 0);
      const lines: DebugLine[] = debugRing.tail(limit, since);
      this.writeText(client, 200, 'application/json; charset=utf-8',
        JSON.stringify({ ok: true, size: debugRing.size(), dropped: debugRing.dropped(), lines: lines }));
      return;
    }
    if (route === '/debug/stat') {
      this.writeText(client, 200, 'application/json; charset=utf-8',
        `{"ok":true,"port":${this.port},"uptimeMs":${Date.now() - this.startedAt},` +
        `"url":${JSON.stringify(this.url)},"pad":${this.padStatsJson()}}`);
      return;
    }
    if (route === '/debug/shot') {
      try {
        const png = await this.shotPng();
        this.writeBinary(client, 200, 'image/png', png);
      } catch (e) {
        const err = e as Error;
        dlog('err', `shot failed: ${err.message}`);
        this.writeText(client, 500, 'application/json; charset=utf-8',
          `{"ok":false,"error":${JSON.stringify(err.message)}}`);
      }
      return;
    }
    if (route === '/debug/eval') {
      const js = queryOf(query, 'js');
      if (!js) {
        this.writeText(client, 400, 'application/json; charset=utf-8',
          '{"ok":false,"error":"js is empty"}');
        return;
      }
      this.evalJs(js, (okValue: boolean, value: string) => {
        this.writeText(client, 200, 'application/json; charset=utf-8',
          JSON.stringify({ ok: okValue, value: value }));
      });
      return;
    }    if (route === '/mcp') {
      if (method !== 'POST') {
        this.writeText(client, 405, 'application/json; charset=utf-8',
          '{"ok":false,"error":"POST only"}');
        return;
      }
      await this.mcp(client, body);
      return;
    }
    this.writeText(client, 404, 'application/json; charset=utf-8',
      `{"ok":false,"error":"no route ${route}"}`);
  }

  /* ---------------- MCP ---------------- */

  /**
   * 最小 MCP：只实现 initialize / tools/list / tools/call。
   * 用普通 JSON 响应（不是 SSE），curl 与支持 streamable-http 的客户端都能接。
   */
  private async mcp(client: socket.TCPSocketConnection, body: string): Promise<void> {
    let req: McpRequest;
    try {
      req = JSON.parse(body) as McpRequest;
    } catch (e) {
      this.writeText(client, 400, 'application/json; charset=utf-8',
        '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}');
      return;
    }
    const id = req.id === undefined ? null : req.id;
    const idJson = JSON.stringify(id);
    const method = req.method === undefined ? '' : req.method;

    // 通知（没有 id）不需要回 body，202 表示收到
    if (req.id === undefined && method.indexOf('notifications/') === 0) {
      this.writeText(client, 202, 'application/json; charset=utf-8', '');
      return;
    }

    if (method === 'initialize') {
      let pv = '2024-11-05';
      const params = req.params;
      if (params !== undefined) {
        const want = params['protocolVersion'];
        if (want !== undefined && want !== null) {
          const s = String(want);
          if (s.length > 0) {
            pv = s;
          }
        }
      }
      this.writeText(client, 200, 'application/json; charset=utf-8',
        `{"jsonrpc":"2.0","id":${idJson},"result":{` +
        `"protocolVersion":${JSON.stringify(pv)},` +
        `"capabilities":{"tools":{}},"serverInfo":{"name":"touping-debug","version":"1.0.0"}}}`);
      return;
    }
    if (method === 'ping') {
      this.writeText(client, 200, 'application/json; charset=utf-8',
        `{"jsonrpc":"2.0","id":${idJson},"result":{}}`);
      return;
    }
    if (method === 'tools/list') {
      /*
       * 直接写 JSON 字符串：这四个 schema 是静态的，用对象字面量过 ArkTS 的
       * 「对象字面量必须有显式类型」检查反而更绕。
       */
      const tools = '[{"name":"screenshot","description":"截取当前投屏小站画面（PNG）",' +
        '"inputSchema":{"type":"object","properties":{},"required":[]}},' +
        '{"name":"logs","description":"读取运行时日志（web console / 桥调用 / UDP 收包）",' +
        '"inputSchema":{"type":"object","properties":{"limit":{"type":"number"},' +
        '"since":{"type":"number"}},"required":[]}},' +
        '{"name":"eval_js","description":"在页面 webview 里执行一段 JS 并返回结果",' +
        '"inputSchema":{"type":"object","properties":{"js":{"type":"string"}},"required":["js"]}},' +
        '{"name":"pad_stats","description":"手柄 UDP 收包读数（recv/applied/seqGap/mask）",' +
        '"inputSchema":{"type":"object","properties":{},"required":[]}}]';
      this.writeText(client, 200, 'application/json; charset=utf-8',
        `{"jsonrpc":"2.0","id":${idJson},"result":{"tools":${tools}}}`);
      return;
    }
    if (method === 'tools/call') {
      const params = req.params;
      let name = '';
      let args: Record<string, Object> = {};
      if (params !== undefined) {
        const n = params['name'];
        if (n !== undefined && n !== null) {
          name = String(n);
        }
        const a = params['arguments'];
        if (a !== undefined && a !== null) {
          args = a as Record<string, Object>;
        }
      }
      if (name === 'screenshot') {
        try {
          const png = await this.shotPng();
          const b64 = new util.Base64Helper().encodeToStringSync(png);
          this.writeText(client, 200, 'application/json; charset=utf-8',
            `{"jsonrpc":"2.0","id":${idJson},"result":{"content":[` +
            `{"type":"image","data":${JSON.stringify(b64)},"mimeType":"image/png"}]}}`);
        } catch (e) {
          this.mcpToolError(client, idJson, `截图失败：${(e as Error).message}`);
        }
        return;
      }
      if (name === 'logs') {
        let limit = 200;
        let since = 0;
        const lv = Number(args['limit']);
        if (Number.isFinite(lv) && lv > 0) {
          limit = lv;
        }
        const sv = Number(args['since']);
        if (Number.isFinite(sv) && sv > 0) {
          since = sv;
        }
        const lines: DebugLine[] = debugRing.tail(limit, since);
        this.mcpText(client, idJson, JSON.stringify({ size: debugRing.size(), lines: lines }));
        return;
      }
      if (name === 'pad_stats') {
        this.mcpText(client, idJson, this.padStatsJson());
        return;
      }
      if (name === 'eval_js') {
        const rawJs = args['js'];
        const js = rawJs === undefined || rawJs === null ? '' : String(rawJs);
        if (js.length === 0) {
          this.mcpToolError(client, idJson, 'js is empty');
          return;
        }
        this.evalJs(js, (okValue: boolean, value: string) => {
          this.mcpText(client, idJson, JSON.stringify({ ok: okValue, value: value }));
        });
        return;
      }
      this.mcpToolError(client, idJson, `unknown tool: ${name}`);
      return;
    }
    this.writeText(client, 200, 'application/json; charset=utf-8',
      `{"jsonrpc":"2.0","id":${idJson},"error":{"code":-32601,"message":"method not found"}}`);
  }

  private mcpText(client: socket.TCPSocketConnection, idJson: string, text: string): void {
    this.writeText(client, 200, 'application/json; charset=utf-8',
      `{"jsonrpc":"2.0","id":${idJson},"result":{"content":[{"type":"text","text":${JSON.stringify(text)}}]}}`);
  }

  private mcpToolError(client: socket.TCPSocketConnection, idJson: string, msg: string): void {
    this.writeText(client, 200, 'application/json; charset=utf-8',
      `{"jsonrpc":"2.0","id":${idJson},"result":{"isError":true,"content":[` +
      `{"type":"text","text":${JSON.stringify(msg)}}]}}`);
  }

  /* ---------------- 截图 ---------------- */

  /**
   * 截当前 Web 组件。
   *
   * ⛔ `waitUntilRenderFinished: true`：手柄调试常常在「按完一个键马上截」，
   *    不等一帧会把上一帧截进来，看着像按键没生效。
   */
  private async shotPng(): Promise<Uint8Array> {
    const pm: image.PixelMap = await componentSnapshot.get(this.snapshotId,
      { waitUntilRenderFinished: true });
    const packer: image.ImagePacker = image.createImagePacker();
    try {
      const buf: ArrayBuffer = await packer.packing(pm, { format: 'image/png', quality: 100 });
      return new Uint8Array(buf);
    } finally {
      try {
        pm.release();
      } catch (e) {
        // 已释放
      }
      try {
        packer.release();
      } catch (e) {
        // 已释放
      }
    }
  }

  /* ---------------- 响应 ---------------- */

  private writeText(client: socket.TCPSocketConnection, status: number, contentType: string,
    text: string): void {
    this.writeBinary(client, status, contentType, encodeUtf8(text));
  }

  private writeBinary(client: socket.TCPSocketConnection, status: number, contentType: string,
    body: Uint8Array): void {
    const head = `HTTP/1.1 ${status} ${reason(status)}\r\n` +
      `Content-Type: ${contentType}\r\n` +
      `Content-Length: ${body.byteLength}\r\n` +
      'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Headers: *\r\n' +
      'Access-Control-Allow-Methods: GET,POST,OPTIONS\r\n' +
      'Cache-Control: no-store\r\n' +
      'Connection: close\r\n\r\n';
    const all = concat(encodeUtf8(head), body);
    const ab = all.buffer.slice(all.byteOffset, all.byteOffset + all.byteLength) as ArrayBuffer;
    try {
      client.send({ data: ab })
        .then(() => this.closeClient(client))
        .catch((e: Error) => {
          hilog.debug(DOMAIN, TAG, 'send failed: %{public}s', e.message);
          this.closeClient(client);
        });
    } catch (e) {
      this.closeClient(client);
    }
  }

  private closeClient(client: socket.TCPSocketConnection): void {
    try {
      client.close();
    } catch (e) {
      // 已关闭
    }
  }
}
