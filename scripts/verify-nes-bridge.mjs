/**
 * 桌面端验收桥（Node 侧）—— 与 dev 无关，只在验收时被 verify-web.mjs 加载。
 *
 * `verify-web.mjs --bridge scripts/verify-nes-bridge.mjs` 会把它当"Rust 后端"：
 * 页面里的 `window.__TAURI__.core.invoke(cmd, args)` → CDP binding → 这里。
 *
 * 实现与 `src-tauri/src/webdav.rs` **同一套口径**：
 *   · 默认端口 5990，被占顺延（对应 Rust 的 `PREFERRED_PORT..+40`）
 *   · URL 路径直接映射到落盘根下（`/es_files/files/a.nes` → `<root>/es_files/files/a.nes`）
 *   · PUT 成功 → emit `webdav://upload`（页面据此跳进游戏）
 *   · `es_read_file_base64` 只允许读落盘根下的文件
 *
 * ⚠️ 这里不是"再造一个后端"，而是把 Rust 的行为在 Node 里复刻一份，
 *    为了让 headless 验收能真的跑通「起端口 → 收字节 → 落盘 → 读回」。
 *    协议层与 Rust 一一对应，任何一边改了另一个必须同步。
 */
import { createServer } from 'node:http'
import { createSocket } from 'node:dgram'
import {
  mkdirSync,
  writeFileSync,
  readFileSync,
  readdirSync,
  statSync,
  rmSync,
  unlinkSync,
  // 卡带落盘五步（`.part` → fsync → 回读 → rename → fsync 目录）要这几个
  openSync,
  writeSync,
  fsyncSync,
  closeSync,
  renameSync,
} from 'node:fs'
import { networkInterfaces, tmpdir } from 'node:os'
import path from 'node:path'

const ROOT = path.join(tmpdir(), 'es-desktop-verify', 'es_files')
const PREFERRED_PORT = 5990
/** 手机手柄 UDP 端口（与 `src-tauri/src/pad.rs`、手机端 `channel.js` 同一常量） */
const PAD_PORT = 5991
/**
 * 手机投卡带 UDP 端口（与 `src-tauri/src/rom.rs::PREFERRED_PORT`、
 * 手机端 `channel.js::ROM_UDP_PORT` 同一常量）。
 * ⛔ 别再往 5990 上加：那条是 WebDAV，2026-12-05 起手机端默认关掉了。
 */
const ROM_PORT = 5992
/** 卡带落盘目录：与 Rust `rom_dir()` 同一处（`<root>/roms`），否则 `rom_load` 与页面读不到 */
const ROM_DIR = path.join(ROOT, 'roms')

let emit = async () => {}
let server = null
let boundPort = 0
let boundUrl = ''

/**
 * 流式下载会话（对应 Rust 的 `http_download_open/read/close`）。
 *
 * ⛔ 必须实现：桌面端 es_pkg 拉包走的是 `tauriEnv.tauriDownload()` → invoke
 *    http_download_open，而不是普通 fetch。少这几个命令，页面直接报
 *    「未知命令: http_download_open」，连 bundle 都进不去。
 *    分块按 base64 字符串回传 —— tauriEnv 已兼容这个形态（见其 read 分支）。
 */
const dlSessions = new Map()
let dlSeq = 0
const DL_SIZE_CAP = 8 * 1024 * 1024

export function setEmit(fn) {
  emit = fn
}

function lanIp() {
  const ifs = networkInterfaces()
  const skip = /^(lo|utun|awdl|llw|bridge|gif|stf|ipsec|tun|tap|vmenet|vmnet|anpi|pdp_ip)/
  for (const [name, addrs] of Object.entries(ifs)) {
    if (skip.test(name)) continue
    for (const a of addrs || []) {
      if (a.family === 'IPv4' && !a.internal && !a.address.startsWith('169.254.')) {
        return a.address
      }
    }
  }
  return '127.0.0.1'
}

function safeJoin(urlPath) {
  const out = [ROOT]
  for (const seg of urlPath.split('/')) {
    if (!seg || seg === '.') continue
    if (seg === '..') return null
    out.push(decodeURIComponent(seg))
  }
  return path.join(...out)
}

function xmlEscape(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
}

function propfindBody(urlPath) {
  const target = safeJoin(urlPath)
  const items = []
  if (target && statSync(target, { throwIfNoEntry: false })?.isDirectory()) {
    items.push({ href: urlPath, dir: true, size: 0 })
    for (const name of readdirSync(target)) {
      const p = path.join(target, name)
      const st = statSync(p)
      items.push({
        href: (urlPath.endsWith('/') ? urlPath : urlPath + '/') + name,
        dir: st.isDirectory(),
        size: st.size,
      })
    }
  } else if (target && statSync(target, { throwIfNoEntry: false })?.isFile()) {
    items.push({ href: urlPath, dir: false, size: statSync(target).size })
  }
  let xml =
    '<?xml version="1.0" encoding="utf-8"?>\n<D:multistatus xmlns:D="DAV:">\n'
  for (const it of items) {
    xml += `<D:response><D:href>${xmlEscape(it.href)}</D:href><D:propstat><D:prop><D:resourcetype>${
      it.dir ? '<D:collection/>' : ''
    }</D:resourcetype><D:getcontentlength>${it.size}</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n`
  }
  xml += '</D:multistatus>\n'
  return xml
}

const DAV_HEADERS = {
  DAV: '1,2',
  Allow: 'OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, PROPFIND',
  'MS-Author-Via': 'DAV',
}

function listFiles(dir = ROOT, base = ROOT, depth = 0, out = []) {
  if (depth > 4) return out
  let names = []
  try {
    names = readdirSync(dir)
  } catch (_e) {
    return out
  }
  for (const n of names) {
    const p = path.join(dir, n)
    const st = statSync(p)
    if (st.isDirectory()) listFiles(p, base, depth + 1, out)
    else out.push(path.relative(base, p))
  }
  return out
}

async function startWebdav() {
  if (server) return { url: boundUrl, ip: lanIp(), port: boundPort, root: ROOT, running: true }
  mkdirSync(path.join(ROOT, 'es_files'), { recursive: true })

  const handler = (req, res) => {
    const urlPath = decodeURIComponent((req.url || '/').split('?')[0])
    if (urlPath === '/__info') {
      const body = JSON.stringify({
        running: !!server,
        url: boundUrl,
        port: boundPort,
        root: ROOT,
        files: listFiles(),
      })
      res.writeHead(200, { 'Content-Type': 'application/json' })
      res.end(body)
      return
    }
    const target = safeJoin(urlPath)
    if (!target) {
      res.writeHead(403)
      res.end('forbidden')
      return
    }

    if (req.method === 'OPTIONS') {
      res.writeHead(204, DAV_HEADERS)
      res.end()
      return
    }
    if (req.method === 'PUT') {
      const chunks = []
      req.on('data', (c) => chunks.push(c))
      req.on('end', () => {
        const buf = Buffer.concat(chunks)
        mkdirSync(path.dirname(target), { recursive: true })
        writeFileSync(target, buf)
        console.log(`[bridge] PUT ${urlPath} (${buf.length} B) → ${target}`)
        emit('webdav://upload', {
          path: target,
          name: path.basename(target),
          size: buf.length,
        })
        res.writeHead(201, DAV_HEADERS)
        res.end()
      })
      return
    }
    if (req.method === 'GET' || req.method === 'HEAD') {
      try {
        const b = readFileSync(target)
        res.writeHead(200, { 'Content-Type': 'application/octet-stream' })
        res.end(req.method === 'HEAD' ? undefined : b)
      } catch (_e) {
        res.writeHead(404, DAV_HEADERS)
        res.end()
      }
      return
    }
    if (req.method === 'DELETE') {
      let ok = false
      try {
        const st = statSync(target)
        if (st.isDirectory()) rmSync(target, { recursive: true, force: true })
        else unlinkSync(target)
        ok = true
      } catch (_e) {
        ok = false
      }
      res.writeHead(ok ? 204 : 404, DAV_HEADERS)
      res.end()
      return
    }
    if (req.method === 'MKCOL') {
      mkdirSync(target, { recursive: true })
      res.writeHead(201, DAV_HEADERS)
      res.end()
      return
    }
    if (req.method === 'PROPFIND') {
      const xml = propfindBody(urlPath)
      res.writeHead(207, { ...DAV_HEADERS, 'Content-Type': 'application/xml; charset=utf-8' })
      res.end(xml)
      return
    }
    res.writeHead(405, DAV_HEADERS)
    res.end('method not allowed')
  }

  const tryListen = (port) =>
    new Promise((resolve, reject) => {
      const s = createServer(handler)
      s.once('error', reject)
      s.listen(port, '0.0.0.0', () => resolve(s))
    })

  let listener = null
  for (let p = PREFERRED_PORT; p < PREFERRED_PORT + 40; p += 1) {
    try {
      listener = await tryListen(p)
      boundPort = p
      break
    } catch (_e) {
      // 端口被占，顺延
    }
  }
  if (!listener) throw new Error('没有可用端口（5990-6029 全被占）')
  server = listener
  boundUrl = `http://${lanIp()}:${boundPort}`
  console.log(`[bridge] WebDAV 已起: ${boundUrl}  root=${ROOT}`)
  return { url: boundUrl, ip: lanIp(), port: boundPort, root: ROOT, running: true }
}

async function stopWebdav() {
  if (!server) return false
  await new Promise((r) => server.close(r))
  server = null
  boundUrl = ''
  boundPort = 0
  return true
}

/**
 * 模拟"手机那一侧"投一个卡带上来（scenario 的 `{ "bridge": "putRom" }` 用）。
 *
 * 走的是真 HTTP PUT（真端口、真 Content-Length、真落盘），不是直接改内存状态 ——
 * 这样验的是「服务端能不能收」而不是「我能不能把数据塞进去」。
 */
export async function putRom(opts = {}) {
  if (!server) await startWebdav()
  const name = opts.name || 'g2048.nes'
  const file = opts.file
    ? path.resolve(opts.file)
    : path.resolve(import.meta.dirname, '..', '..', 'EsApp', 'esapp-nes', 'verify', 'g2048.nes')
  const body = readFileSync(file)
  const url = `${boundUrl}/es_files/files/${name}`
  const res = await fetch(url, { method: 'PUT', body })
  return { status: res.status, size: body.length, url }
}

/**
 * 模拟手机手柄发一个包（scenario 的 `{ "bridge": "putPad" }` 用）。
 *
 * 与真机同路径：PUT 到 `es_files/files/pad/pad_<token>.json`，
 * 页面靠 `upload_success` 感知后用 `es_read_file_base64` 读回解析。
 */
export async function putPad(opts = {}) {
  if (!server) await startWebdav()
  const name = opts.name || 'pad_verify.json'
  const packet = opts.packet || { v: 1, seq: 1, t: Date.now(), b: [0, 0, 0, 0, 1, 0, 0, 0] }
  const body = Buffer.from(JSON.stringify(packet))
  const url = `${boundUrl}/es_files/files/pad/${name}`
  const res = await fetch(url, { method: 'PUT', body })
  return { status: res.status, size: body.length, url }
}

export async function listSaved() {
  return listFiles()
}

/* ---------------- 手机手柄 UDP 5991（复刻 `src-tauri/src/pad.rs`） ---------------- */

/**
 * 与 `pad.rs` 同一套口径：
 *   · 手机 → 电视 `seq,mask,t`；电视 → 手机 `ack,seq`；`ping` 回 `ack,-1`
 *   · 只在位图**变化**时推 `pad://input`（手机松手后 20Hz 发中立包，逐包推没意义）
 *   · 判活靠 `lastRecvAgoMs`，不是「recv 有没有增量」
 *
 * ⚠️ 这不是"再造一个后端"：桌面壳里跑的是 Rust 那份，这里复刻是为了让 headless
 *    验收能真的走一遍「手机发包 → 电视回执 → 位图进模拟器」。
 */
const pad = {
  sock: null,
  port: 0,
  recv: 0,
  applied: 0,
  seqGap: 0,
  dropped: 0,
  lastSeq: -1,
  lastRecvAt: 0,
  mask: 0,
  target: '',
  error: '',
}

/** 位图 → [上,下,左,右,A,B,SEL,STA]，与 `pad-core.ts` 的 `b[]` 同序 */
function bitsOf(mask) {
  return [
    (mask >> 4) & 1,
    (mask >> 5) & 1,
    (mask >> 6) & 1,
    (mask >> 7) & 1,
    mask & 1,
    (mask >> 1) & 1,
    (mask >> 2) & 1,
    (mask >> 3) & 1,
  ]
}

function padInfo() {
  return { ok: !!pad.sock, port: pad.port, target: pad.target, error: pad.error }
}

function onPadPacket(buf, rinfo) {
  const text = buf.toString('utf8').trim()
  if (!text) return
  if (text.toLowerCase() === 'ping') {
    try {
      pad.sock.send('ack,-1', rinfo.port, rinfo.address)
    } catch (_e) {
      /* 对端已走 */
    }
    return
  }
  const m = /^(-?\d+)\s*,\s*(\d+)\s*(?:,\s*-?\d+)?$/.exec(text)
  if (!m) {
    pad.dropped += 1
    return
  }
  const seq = Number(m[1])
  const mask = Number(m[2]) >>> 0
  try {
    pad.sock.send('ack,' + seq, rinfo.port, rinfo.address)
  } catch (_e) {
    /* ignore */
  }
  pad.recv += 1
  pad.lastRecvAt = Date.now()
  if (pad.lastSeq >= 0 && seq > pad.lastSeq) {
    const jump = seq - pad.lastSeq - 1
    if (jump > 0 && jump < 1000) pad.seqGap += jump
  }
  pad.lastSeq = seq
  const changed = pad.mask !== mask
  pad.mask = mask
  if (changed) pad.applied += 1
  if (changed) {
    console.log(`[bridge] pad mask=${mask} bits=${bitsOf(mask).join('')} seq=${seq}`)
    void emit('pad://input', { mask, bits: bitsOf(mask), seq })
  }
}

async function startPad() {
  if (pad.sock) return padInfo()
  for (let p = PAD_PORT; p < PAD_PORT + 10; p += 1) {
    const sock = createSocket('udp4')
    const ok = await new Promise((resolve) => {
      sock.once('error', () => resolve(false))
      sock.bind(p, '0.0.0.0', () => resolve(true))
    })
    if (!ok) {
      try {
        sock.close()
      } catch (_e) {
        /* ignore */
      }
      continue
    }
    pad.sock = sock
    pad.port = p
    sock.on('message', onPadPacket)
    console.log(`[bridge] 手柄 UDP 已起: 0.0.0.0:${p}`)
    return padInfo()
  }
  pad.error = '没有可用端口（5991-6000 全被占）'
  return padInfo()
}

/**
 * 模拟手机按一下（scenario 的 `{ "bridge": "putPadUdp", "arg": { "mask": 8 } }`）。
 *
 * @param {{mask?:number, seq?:number, hold?:number}} opts
 *   `hold`（ms）> 0 时先按住再松开，让页面有机会观察到「按下 → 抬起」两个状态。
 */
export async function putPadUdp(opts = {}) {
  if (!pad.sock) await startPad()
  if (!pad.sock) throw new Error(pad.error || '手柄端口没起来')
  const mask = Number(opts.mask) || 0
  const seq = Number(opts.seq) || pad.lastSeq + 1 || 1
  const hold = Math.max(0, Number(opts.hold) || 0)

  const client = createSocket('udp4')
  const acks = []
  client.on('message', (b) => acks.push(b.toString('utf8').trim()))
  /** ⛔ 包体是 `seq,mask,t`（**序号在前**）—— 写反了电视会把 mask 当序号回执，按键全错位 */
  const send = (s, m) =>
    new Promise((resolve) => {
      client.send(s + ',' + m + ',' + Date.now(), pad.port, '127.0.0.1', () => resolve())
    })

  await send(seq, mask)
  await new Promise((r) => setTimeout(r, 120))
  if (hold > 0) {
    await new Promise((r) => setTimeout(r, hold))
    await send(seq + 1, 0)
    await new Promise((r) => setTimeout(r, 120))
  }
  try {
    client.close()
  } catch (_e) {
    /* ignore */
  }
  return { port: pad.port, mask, seq, acks, recv: pad.recv, applied: pad.applied }
}

export function padStats() {
  /*
   * 字段名与插件 `PadModule.padStats()` / Rust `pad.rs::PadStats` 同名同义 ——
   * 前端 `pad-hud-fields.ts::applyHudFields` 一份解析吃三处，⛔ 改名要同步三处。
   */
  const ago = pad.lastRecvAt ? Date.now() - pad.lastRecvAt : 0
  return {
    running: !!pad.sock,
    port: pad.port,
    recv: pad.recv,
    applied: pad.applied,
    seqGap: pad.seqGap,
    dropped: pad.dropped,
    lastRecvAgoMs: ago,
    mask: pad.mask,
    mask0: pad.mask,
    mask1: 0,
    ang0: -1,
    rad0: -1,
    ang1: -1,
    rad1: -1,
    seat0On: ago < 3000 && pad.recv > 0,
    seat1On: false,
    seat2Ok: true,
    target: pad.target,
    error: pad.error,
  }
}

/**
 * 浮层快通道（9 字段零计算）—— 复刻 `pad.rs::pad_hud` / 插件 `padHud()`。
 *
 * ⛔ 这里不做任何统计：诊断数字归 `pad_stats`（`Play.vue` 2 s 一拍）。
 */
export function padHud() {
  const ago = pad.lastRecvAt ? Date.now() - pad.lastRecvAt : 0
  return {
    m0: pad.mask,
    m1: 0,
    g0: -1,
    r0: -1,
    on0: ago < 3000 && pad.recv > 0,
    on1: false,
    run: !!pad.sock,
    recv: pad.recv,
    ago,
  }
}


/* ---------------- 手机投卡带 UDP 5992（复刻 `src-tauri/src/rom.rs`） ----------------
 *
 * 协议（上行 `NESR` / 下行 `ROM`，逐字对齐 `plugin-wasm` 的 `RomModule.java`）：
 *   NESR BEGIN <size> <crc32hex> <chunks> <nameBase64>\n
 *   NESR DATA <seq> <off>\n<binary body>
 *   NESR END\n
 *   NESR PING\n
 *   ROM BEGIN ok <name> | ROM BEGIN err <reason>
 *   ROM ACK <seq>
 *   ROM END ok <crc32hex> | ROM END err <reason> | ROM END err missing <n> <seq,...>
 *   ROM PONG <ver> idle|busy
 *
 * ⚠️ 同样不是"再造一个后端"：桌面壳跑的是 Rust 那份，这里复刻是为了让 headless
 *    验收能真的走一遍「手机推盘 → 分片 → ack → 落盘 → 列表/读回」。
 *    ⛔ 协议或落盘纪律改一边必须同步另一边（文档 `docs/NES快应用适配.md` §4）。
 */

/** 与 `rom.rs::crc32` 同一张表同一个多项式（IEEE 802.3），别换成别的变体 */
const CRC_TABLE = (() => {
  const t = new Uint32Array(256)
  for (let i = 0; i < 256; i += 1) {
    let c = i
    for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1
    t[i] = c >>> 0
  }
  return t
})()

function crc32(buf) {
  let c = 0xffffffff
  for (let i = 0; i < buf.length; i += 1) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8)
  return (c ^ 0xffffffff) >>> 0
}

/**
 * 落盘名归一 —— **必须与 Java `RomModule.safeName` / Rust `rom.rs::safe_name` 逐字一致**。
 * ⛔ 顺序是「先截 64 字符再补 `.nes`」，所以最长 68 字符。反过来会把扩展名截成 `.ne`，
 *    手机端按原名去重永远对不上（单测已钉住这条）。
 */
const MAX_NAME = 64
function safeName(raw) {
  let s = String(raw || '')
  const cut = s.lastIndexOf('/')
  if (cut >= 0) s = s.slice(cut + 1)
  s = s.replace(/[\\/:*?"<>|\x00-\x1f]/g, '_').trim()
  if (!s || s === '.' || s === '..') return 'rom.nes'
  const chars = Array.from(s)
  if (chars.length > MAX_NAME) s = chars.slice(0, MAX_NAME).join('')
  if (!/\.(nes|rom)$/i.test(s)) s += '.nes'
  return s
}

/** 卡带通道状态（字段名与 `rom.rs::RomStats` 的 camelCase 序列化一致） */
const rom = {
  sock: null,
  port: 0,
  recv: 0,
  acks: 0,
  dups: 0,
  bad: 0,
  lastRecvAt: 0,
  /** 进行中的会话；`null` = 没有在传 */
  session: null,
  doneName: '',
  doneSize: 0,
  doneCrc: 0,
  doneAt: 0,
  err: '',
  dir: ROM_DIR,
}

function romInfo() {
  return { ok: !!rom.sock, port: rom.port, dir: rom.dir, error: rom.err }
}

/** 目录里的卡带（mtime 新→旧，同刻按名字升序 —— 与 Rust `list_entries` 同排序） */
function romEntries() {
  let names = []
  try {
    names = readdirSync(ROM_DIR)
  } catch (_e) {
    return []
  }
  const out = []
  for (const n of names) {
    if (n.endsWith('.part')) continue // 半截文件永远不算「一盘卡带」
    const p = path.join(ROM_DIR, n)
    let st = null
    try {
      st = statSync(p)
    } catch (_e) {
      continue
    }
    if (!st.isFile()) continue
    out.push({ name: n, path: p, size: st.size, mtimeMs: Math.floor(st.mtimeMs) })
  }
  out.sort((a, b) => (b.mtimeMs - a.mtimeMs) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
  return out
}

/**
 * 落盘五步：`.part` → fsync → 回读验长度+CRC → rename → fsync(目录)。
 * 少一步都会留下「大小非零、内容半截」的文件：快应用读到残字节 → 内核当坏卡带白屏，
 * 而目录列表里它看起来完全正常。与 Rust `write_rom()` 逐行对应。
 */
function writeRom(sess) {
  mkdirSync(ROM_DIR, { recursive: true })
  const final = path.join(ROM_DIR, sess.name)
  const part = final + '.part'
  const fd = openSync(part, 'w')
  try {
    writeSync(fd, sess.buf, 0, sess.buf.length, 0)
    fsyncSync(fd)
  } finally {
    closeSync(fd)
  }
  const back = readFileSync(part)
  if (back.length !== sess.buf.length) throw new Error(`回读长度不符 ${back.length}/${sess.buf.length}`)
  const want = sess.crc || crc32(sess.buf)
  if (crc32(back) !== want) throw new Error('回读 CRC 不符')
  renameSync(part, final)
  try {
    const dfd = openSync(ROM_DIR, 'r')
    try {
      fsyncSync(dfd)
    } finally {
      closeSync(dfd)
    }
  } catch (_e) {
    /* 某些文件系统不支持对目录 fsync：内容已经 rename 成功，不致命 */
  }
  return final
}

function reply(sock, rinfo, text) {
  if (Buffer.byteLength(text, 'utf8') > 512) throw new Error('reply 超长: ' + text)
  try {
    sock.send(text, rinfo.port, rinfo.address)
  } catch (_e) {
    /* 对端已走 */
  }
}

function onBegin(sock, rinfo, f) {
  /*
   * ⛔ 这里是 **5** 段（含命令名）：BEGIN / size / crc / chunks / name。
   *    写成 6 的话每一次推盘都会被拒，而手机端只看得到「电视不回 BEGIN」。
   */
  if (f.length < 5) {
    reply(sock, rinfo, `ROM BEGIN err 参数不全 ${f.length}`)
    return
  }
  const size = Number(f[1])
  const crc = parseInt(f[2], 16)
  const chunks = Number(f[3])
  const name = safeName(Buffer.from(f[4], 'base64').toString('utf8'))
  if (!Number.isFinite(size) || size < 16 || size > 4 * 1024 * 1024) {
    reply(sock, rinfo, `ROM BEGIN err 大小超限 ${f[1]}`)
    return
  }
  if (!Number.isFinite(chunks) || chunks === 0) {
    reply(sock, rinfo, `ROM BEGIN err 分片数不对 ${f[3]}`)
    return
  }
  rom.session = {
    name,
    size,
    crc: Number.isFinite(crc) ? crc >>> 0 : 0,
    chunks,
    buf: Buffer.alloc(size),
    got: new Array(chunks).fill(false),
    count: 0,
  }
  rom.err = ''
  reply(sock, rinfo, `ROM BEGIN ok ${name}`)
}

function onData(sock, rinfo, f, pkt, nl) {
  const body = pkt.subarray(nl + 1)
  const sess = rom.session
  if (!sess) {
    reply(sock, rinfo, 'ROM DATA err nosession')
    return
  }
  if (f.length < 3) {
    rom.bad += 1
    reply(sock, rinfo, `ROM DATA err 头不全 ${f.length}`)
    return
  }
  const seq = Number(f[1])
  const off = Number(f[2])
  if (!Number.isInteger(seq) || seq < 0 || !Number.isInteger(off) || off < 0) {
    rom.bad += 1
    reply(sock, rinfo, 'ROM DATA err 序号解析失败')
    return
  }
  if (body.length === 0 || off + body.length > sess.size || seq >= sess.got.length) {
    rom.bad += 1
    reply(sock, rinfo, `ROM DATA err 越界 seq=${seq} off=${off} n=${body.length}`)
    return
  }
  body.copy(sess.buf, off)
  /* 重复包：覆盖已经做过了，这里只记账再 ack 一次（幂等 —— 手机端丢 ack 会重发） */
  const fresh = !sess.got[seq]
  if (fresh) {
    sess.got[seq] = true
    sess.count += 1
    rom.acks += 1
  } else {
    rom.dups += 1
  }
  /* 回执越早越好：手机侧 800ms 等不到就认为「没样本」 */
  reply(sock, rinfo, `ROM ACK ${seq}`)
}

function onEnd(sock, rinfo) {
  const sess = rom.session
  if (!sess) {
    reply(sock, rinfo, 'ROM END err nosession')
    return
  }
  const missing = sess.chunks - sess.count
  if (missing > 0) {
    /* 会话留着：手机端按缺失清单补片后还会再发一次 END */
    const list = []
    for (let i = 0; i < sess.got.length && list.length < 12; i += 1) {
      if (!sess.got[i]) list.push(i)
    }
    rom.err = `缺 ${missing}/${sess.chunks} 片`
    reply(sock, rinfo, `ROM END err missing ${missing} ${list.join(',')}`)
    return
  }
  const got = crc32(sess.buf)
  if (sess.crc !== 0 && got !== sess.crc) {
    rom.session = null
    rom.err = `CRC 不符（收到 ${got.toString(16)}，应 ${sess.crc.toString(16)}）`
    reply(sock, rinfo, `ROM END err crc ${got.toString(16).padStart(8, '0')}`)
    return
  }
  try {
    writeRom(sess)
  } catch (e) {
    rom.session = null
    rom.err = String((e && e.message) || e)
    reply(sock, rinfo, 'ROM END err write')
    return
  }
  rom.session = null
  rom.doneName = sess.name
  rom.doneSize = sess.size
  rom.doneCrc = got
  rom.doneAt = Date.now()
  rom.err = ''
  reply(sock, rinfo, `ROM END ok ${got.toString(16).padStart(8, '0')}`)
}

function onRomPacket(buf, rinfo) {
  const nl = buf.indexOf(0x0a)
  if (nl < 0) {
    rom.bad += 1
    return
  }
  const head = buf.subarray(0, nl).toString('utf8')
  if (!head.startsWith('NESR ')) {
    // 不是我们的协议：静默丢弃（5992 上也可能有别的探测器在敲）
    rom.bad += 1
    return
  }
  const f = head.slice(5).trim().split(' ').filter((x) => x !== '')
  rom.recv += 1
  rom.lastRecvAt = Date.now()
  switch (f[0]) {
    case 'PING':
      reply(rom.sock, rinfo, `ROM PONG 1 ${rom.session ? 'busy' : 'idle'}`)
      return
    case 'BEGIN':
      onBegin(rom.sock, rinfo, f)
      return
    case 'DATA':
      onData(rom.sock, rinfo, f, buf, nl)
      return
    case 'END':
      onEnd(rom.sock, rinfo)
      return
    default:
      rom.bad += 1
  }
}

async function startRom() {
  if (rom.sock) return romInfo()
  mkdirSync(ROM_DIR, { recursive: true })
  for (let p = ROM_PORT; p < ROM_PORT + 10; p += 1) {
    const sock = createSocket('udp4')
    const ok = await new Promise((resolve) => {
      sock.once('error', () => resolve(false))
      sock.bind(p, '0.0.0.0', () => resolve(true))
    })
    if (!ok) {
      try {
        sock.close()
      } catch (_e) {
        /* ignore */
      }
      continue
    }
    sock.on('message', onRomPacket)
    rom.sock = sock
    rom.port = p
    rom.err = ''
    console.log(`[bridge] 卡带 UDP 已起: 0.0.0.0:${p} → ${ROM_DIR}`)
    return romInfo()
  }
  rom.err = '没有可用端口（5992-6001 全被占）'
  return romInfo()
}

function romStats() {
  const s = rom.session
  return {
    running: !!rom.sock,
    port: rom.port,
    hasSession: !!s,
    name: s ? s.name : '',
    size: s ? s.size : 0,
    got: s ? s.count : 0,
    chunks: s ? s.chunks : 0,
    percent: s && s.chunks ? Math.round((s.count / s.chunks) * 100) : 0,
    recv: rom.recv,
    acks: rom.acks,
    dups: rom.dups,
    bad: rom.bad,
    err: rom.err,
    lastRecvAgoMs: rom.lastRecvAt ? Date.now() - rom.lastRecvAt : 0,
    doneName: rom.doneName,
    doneSize: rom.doneSize,
    doneCrc: rom.doneCrc,
    doneAgoMs: rom.doneAt ? Date.now() - rom.doneAt : 0,
    dir: rom.dir,
  }
}

function romListOf(offset, limit) {
  const all = romEntries()
  const total = all.length
  const off = Math.max(0, Math.min(Number(offset) || 0, total))
  const lim = Math.min(Number(limit) || 200, 500)
  const page = all.slice(off, off + lim)
  /* CRC：本页头 8 盘现算，其余给 0 = 「还没算」（⛔ 0 不能当校验依据） */
  let budgetFiles = 8
  let budgetBytes = 8 * 1024 * 1024
  const crcs = page.map((e) => {
    if (budgetFiles <= 0 || budgetBytes < e.size) return 0
    const c = crc32(readFileSync(e.path))
    budgetFiles -= 1
    budgetBytes -= e.size
    return c
  })
  return {
    count: total,
    offset: off,
    limit: lim,
    names: page.map((e) => e.name).join('|'),
    sizes: page.map((e) => e.size).join('|'),
    crcs: crcs.join('|'),
    mtimes: page.map((e) => e.mtimeMs).join('|'),
    dir: ROM_DIR,
  }
}

/**
 * 模拟手机推一盘卡带（scenario 的 `{ "bridge": "putRomUdp" }` 用）。
 *
 * 与真机同路径：真 UDP、真分片、真等 ack、真 END。⛔ 不走 WebDAV PUT ——
 * 那条 2026-12-05 起手机端默认关掉了，用它验等于验了一条已经不存在的路。
 *
 * @param {{file?:string, name?:string, chunks?:number, loseSeqs?:number[], hold?:number}} opts
 *   `loseSeqs` 故意不发这些分片序号，用来验 `ROM END err missing ...` 的补片分支。
 */
export async function putRomUdp(opts = {}) {
  if (!rom.sock) await startRom()
  if (!rom.sock) throw new Error(rom.err || '卡带端口没起来')
  const file = opts.file
    ? path.resolve(opts.file)
    : path.resolve(import.meta.dirname, '..', '..', 'EsApp', 'esapp-nes', 'verify', 'g2048.nes')
  const body = readFileSync(file)
  const name = safeName(opts.name || path.basename(file))
  const chunk = Math.max(256, Number(opts.chunks) || 1200)
  const chunks = Math.ceil(body.length / chunk)
  const sum = crc32(body)
  const lose = new Set(opts.loseSeqs || [])

  const client = createSocket('udp4')
  const replies = []
  const waiters = []
  client.on('message', (b) => {
    const t = b.toString('utf8').trim()
    replies.push(t)
    for (const w of waiters.splice(0)) w(t)
  })
  const send = (text, bin) =>
    new Promise((resolve) => {
      const payload = bin ? Buffer.concat([Buffer.from(text, 'utf8'), bin]) : Buffer.from(text, 'utf8')
      client.send(payload, rom.port, '127.0.0.1', () => resolve())
    })
  /** 等一条匹配的回执；超时就返回 null（验收里要能分辨「没回」和「回错了」） */
  const waitFor = (re, ms) =>
    new Promise((resolve) => {
      const hit = replies.find((t) => re.test(t))
      if (hit) return resolve(hit)
      const timer = setTimeout(() => resolve(null), ms)
      const w = (t) => {
        if (re.test(t)) {
          clearTimeout(timer)
          resolve(t)
        } else {
          waiters.push(w)
        }
      }
      waiters.push(w)
    })

  const headers = [
    `NESR BEGIN ${body.length} ${sum.toString(16).padStart(8, '0')} ${chunks} ` +
      `${Buffer.from(name, 'utf8').toString('base64')}\n`,
  ]
  const begin = await (async () => {
    const p = waitFor(/^ROM BEGIN/, 1500)
    await send(headers[0])
    return p
  })()
  if (!begin || !begin.startsWith('ROM BEGIN ok')) {
    client.close()
    throw new Error('BEGIN 被拒: ' + begin)
  }

  /* 窗口 24：与手机端 `channel.js` 同节奏，太快会砸爆对端接收队列 */
  const missing = []
  for (let i = 0; i < chunks; i += 1) {
    if (lose.has(i)) {
      missing.push(i)
      continue
    }
    const off = i * chunk
    const piece = body.subarray(off, Math.min(off + chunk, body.length))
    const ack = waitFor(new RegExp('^ROM ACK ' + i + '$'), 1200)
    await send(`NESR DATA ${i} ${off}\n`, piece)
    const got = await ack
    if (!got) throw new Error(`分片 ${i} 没有 ack`)
  }

  const endP = waitFor(/^ROM END/, 2000)
  await send('NESR END\n')
  const end = await endP
  client.close()
  return {
    name,
    size: body.length,
    crc: sum,
    chunks,
    missing,
    endReply: end,
    replies: replies.length,
  }
}

export async function invoke(cmd, args) {
  switch (cmd) {
    case 'proxy_http': {
      // 与 desktop-runtime/src-tauri/src/proxy.rs 同契约：{req:{url,method,headers,body_base64}}
      const req = (args && args.req) || {}
      const init = { method: req.method || 'GET', headers: req.headers || {} }
      if (req.body_base64) init.body = Buffer.from(req.body_base64, 'base64')
      try {
        const resp = await fetch(req.url, init)
        const buf = Buffer.from(await resp.arrayBuffer())
        const headers = {}
        resp.headers.forEach((v, k) => {
          headers[k] = v
        })
        return JSON.stringify({
          status: resp.status,
          headers,
          bodyBase64: buf.toString('base64'),
        })
      } catch (e) {
        return JSON.stringify({
          status: 502,
          headers: {},
          bodyBase64: Buffer.from(String((e && e.message) || e)).toString('base64'),
        })
      }
    }
    case 'http_download_open': {
      const url = String((args && args.url) || '')
      const headers = (args && args.headers) || {}
      const resp = await fetch(url, { headers })
      const buf = Buffer.from(await resp.arrayBuffer())
      const sessionId = 'dl-' + (++dlSeq).toString(16).padStart(16, '0')
      dlSessions.set(sessionId, { buf, off: 0 })
      const hdrs = {}
      resp.headers.forEach((v, k) => {
        hdrs[k] = v
      })
      return { sessionId, status: resp.status, headers: hdrs, totalBytes: buf.length }
    }
    case 'http_download_read': {
      const sid = String((args && args.sessionId) || '')
      const s = dlSessions.get(sid)
      // 会话已结束/已关闭 → 返回空串，前端按 byteLength===0 收尾（与 Rust 幂等语义一致）
      if (!s) return ''
      const size = Math.min(Number((args && args.size) || 1048576) || 1048576, DL_SIZE_CAP)
      const chunk = s.buf.subarray(s.off, s.off + size)
      s.off += chunk.length
      if (s.off >= s.buf.length) dlSessions.delete(sid)
      return chunk.toString('base64')
    }
    case 'http_download_close': {
      dlSessions.delete(String((args && args.sessionId) || ''))
      return null
    }
    case 'webdav_start':
      return startWebdav()
    case 'webdav_info':
      return {
        url: boundUrl,
        ip: boundUrl ? lanIp() : '',
        port: boundPort,
        root: ROOT,
        running: !!server,
      }
    case 'webdav_stop':
      return stopWebdav()
    case 'es_read_file_base64': {
      const p = path.resolve(String((args && args.path) || ''))
      if (!p.startsWith(ROOT)) throw new Error('拒绝读取落盘目录之外的文件')
      return readFileSync(p).toString('base64')
    }
    case 'es_list_files':
      return listFiles()
    case 'pad_start':
      return startPad()
    case 'pad_stats':
      return padStats()
    case 'pad_target':
      pad.target = String((args && args.target) || '')
      return true
    case 'pad_stop': {
      const was = !!pad.sock
      if (pad.sock) {
        try {
          pad.sock.close()
        } catch (_e) {
          /* 已关 */
        }
      }
      pad.sock = null
      pad.port = 0
      pad.mask = 0
      return was
    }
    case 'pad_hud':
      return padHud()
    /* ---- 手机投卡带 UDP 5992（与 `rom.rs` 的命令面同形） ---- */
    case 'rom_start':
      return startRom()
    case 'rom_stats':
      return romStats()
    case 'rom_list':
      return romListOf(args && args.offset, args && args.limit)
    case 'rom_load': {
      const n = safeName(String((args && args.name) || ''))
      const p = path.join(ROM_DIR, n)
      if (!p.startsWith(ROM_DIR)) throw new Error('拒绝读取卡带目录之外的文件')
      return readFileSync(p).toString('base64')
    }
    case 'rom_delete': {
      const n = safeName(String((args && args.name) || ''))
      try {
        unlinkSync(path.join(ROM_DIR, n))
        return true
      } catch (_e) {
        return false
      }
    }
    case 'rom_stop': {
      const was = !!rom.sock
      if (rom.sock) {
        try {
          rom.sock.close()
        } catch (_e) {
          /* 已关 */
        }
      }
      rom.sock = null
      rom.port = 0
      rom.session = null
      return was
    }
    case 'pad_reset':
      pad.recv = 0
      pad.applied = 0
      pad.seqGap = 0
      pad.dropped = 0
      pad.lastSeq = -1
      pad.mask = 0
      pad.lastRecvAt = 0
      return true
    default:
      throw new Error('未知命令: ' + cmd)
  }
}
