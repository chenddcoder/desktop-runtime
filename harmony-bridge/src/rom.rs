//! 手机 → 鸿蒙壳 · **卡带推送通道**（UDP 5992）—— 由 `src-tauri/src/rom.rs` 移植，
//! 除下面两处外逐行一致：
//!   1. `#[tauri::command]` 去掉，改由 `lib.rs` 的 `#[napi]` 导出（入参出参都是 JSON 串）；
//!   2. 落盘根由 `webdav::default_root()` 改为 `webdav::current_root()`
//!      （鸿蒙沙箱路径由 ArkTS 通过 `webdav_set_root` 传入，桌面端靠 app_data 推断）。
//! ⛔ 改协议/改落盘纪律时**必须两边同时改**，否则手机小程序在两端会得到不同结果。
//!
//! 手机 → 桌面壳 · **卡带推送通道**（UDP 5992）—— 补 Android 插件
//! `com.quicktvui.plugin.wasm` 里 `RomModule` 的能力。
//!
//! ## 为什么必须补（2026-12-06 陈兄：把 NES 最近的改动适配到桌面/鸿蒙）
//! 手机小程序（`vue-ai-wechat/utils/cast/channel.js::pushRomUdp`）已经把「投卡带」
//! 整条链路改成 **UDP 5992**，不再走 WebDAV（`config/features.js` 里 webdav 默认关）。
//! 桌面壳没有这个插件，5992 就没人监听 → 手机侧收到 ICMP port unreachable，
//! 报「电视没接包」；而 WebDAV 那条已经不发了，于是**桌面端一盘卡带都投不进来**。
//!
//! ## 协议（与 `RomModule.handle/onBegin/onData/onEnd` 逐字一致，改这里要同步手机端）
//! ```text
//!   上行  NESR BEGIN <size> <crc32hex> <chunks> <nameBase64>\n
//!         NESR DATA <seq> <off>\n<二进制正文>
//!         NESR END\n
//!         NESR PING\n
//!   下行  ROM BEGIN <ok|err> [原因]
//!         ROM ACK <seq>
//!         ROM END <ok|err> <实际crc32hex> | missing <数量> <序号,...>
//!         ROM PONG <ver> idle|busy
//! ```
//!
//! ## ⛔ 五条纪律（每条都是现场踩出来的）
//! 1. **不碰 5991**：手柄那条（`pad.rs`）只增不改，卡带另开一个 socket。
//! 2. **ack 是义务**：Wi-Fi 丢包是常态，没有 ack 重传 1MB 的盘根本传不完；
//!    收到重复 DATA 就地覆盖再 ack 一次（幂等），手机端才敢放心重传。
//! 3. **只有 CRC 对上才落盘**，落盘走 `.part → 回读比对 → rename → fsync(目录)`：
//!    半截文件绝不能让快应用看到（读出来是残字节，内核当坏卡带）。
//! 4. **落盘根与 WebDAV 同一个**（`<app_data>/es_files`），卡带放 `roms/`：
//!    页面读盘走的 `es_read_file_base64` 只允许读落盘根以内，换个目录就读不回来。
//! 5. **端口信返回值**：5992 被占就顺延（最多 10 个），页面要显示真实端口。

use std::fs::File;
use std::io::{Read, Write};
use std::net::{SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, UNIX_EPOCH};

use serde::Serialize;

/// 手机端写死的端口。被占就顺延（见 PREFERRED_PORT..+PORT_SCAN）
const PREFERRED_PORT: u16 = 5992;
const PORT_SCAN: u16 = 10;
/// 单个 UDP 报文上限：头最长 ~120 字节，正文手机端按 1200 发
const MAX_DGRAM: usize = 2048;
/// 回执最长是「缺 12 个分片的序号」，512 足够
const MAX_REPLY: usize = 512;
/// 单盘上限，与快应用 `MAX_ROM_BYTES` 一致
const MAX_SIZE: usize = 4 * 1024 * 1024;
/// 名字上限（按**字符**算，与 Java 的 `substring(0, MAX_NAME)` 对齐）
const MAX_NAME: usize = 64;
/// 中间文件后缀：永远不进列表、也永远不被 `rom_load` 读到
const PART: &str = ".part";
/// 一次会话最长存活：手机发完 BEGIN 就掉线时不能一直占着 4MB 缓冲 + 回 busy
const SESSION_TTL: Duration = Duration::from_secs(180);
/// 列表分页默认/上限（与插件同口径）
const DEFAULT_PAGE: usize = 200;
const MAX_PAGE: usize = 500;
/// 列表里最多给几个「没算过 CRC 的老文件」现算（按文件数 + 字节双闸）
const CRC_BUDGET_FILES: usize = 8;
const CRC_BUDGET_BYTES: u64 = 8 * 1024 * 1024;

/* ---------------- CRC32（不引新依赖：一张表就够） ---------------- */

fn crc32(bytes: &[u8]) -> u32 {
    static TABLE: OnceLock<[u32; 256]> = OnceLock::new();
    let t = TABLE.get_or_init(|| {
        let mut t = [0u32; 256];
        for (n, slot) in t.iter_mut().enumerate() {
            let mut c = n as u32;
            for _ in 0..8 {
                c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            }
            *slot = c;
        }
        t
    });
    let mut c = 0xFFFF_FFFFu32;
    for &b in bytes {
        c = t[((c ^ b as u32) & 0xFF) as usize] ^ (c >> 8);
    }
    c ^ 0xFFFF_FFFF
}

/* ---------------- 对外返回体 ---------------- */

#[derive(Clone, Debug, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct RomInfo {
    pub ok: bool,
    pub port: u16,
    pub dir: String,
    pub error: String,
}

#[derive(Clone, Debug, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct RomStats {
    pub running: bool,
    pub port: u16,
    /// 正在收的那一盘（对应插件的 `hasSession`）
    pub has_session: bool,
    pub name: String,
    pub size: u64,
    pub got: u64,
    pub chunks: u64,
    pub percent: u64,
    pub recv: u64,
    pub acks: u64,
    pub dups: u64,
    pub bad: u64,
    pub err: String,
    /// 距最近一次收包的毫秒数；**从没收到过是 0**（JS 侧判活先要求 recv > 0）
    pub last_recv_ago_ms: u64,
    pub done_name: String,
    pub done_size: u64,
    pub done_crc: u32,
    /// 距最近一次成功落盘的毫秒数（0 = 还没有过）
    pub done_ago_ms: u64,
    pub dir: String,
}

#[derive(Clone, Debug, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct RomList {
    /// **总数**，不是本页条数（分页判据只能看它）
    pub count: u64,
    pub offset: u64,
    pub limit: u64,
    /// 下面四条是 `|` 拼串、顺序对应，长度 = 本页条数（与插件同口径，JS 一行 split 还原）
    pub names: String,
    pub sizes: String,
    pub crcs: String,
    pub mtimes: String,
    pub dir: String,
}

struct Session {
    name: String,
    size: usize,
    crc: u32,
    chunks: u64,
    buf: Vec<u8>,
    /// seq → 已收到（每个分片一个 bool；4MB/1200 最多 3496 个，比 HashSet 便宜）
    got: Vec<bool>,
    count: u64,
    started: Instant,
}

impl Session {
    fn new(name: String, size: usize, crc: u32, chunks: u64) -> Self {
        Self {
            got: vec![false; chunks as usize],
            count: 0,
            started: Instant::now(),
            name,
            size,
            crc,
            chunks,
            buf: vec![0u8; size],
        }
    }
}

struct Rt {
    running: bool,
    port: u16,
    session: Option<Session>,
    recv: u64,
    acks: u64,
    dups: u64,
    bad: u64,
    last_recv: Option<Instant>,
    last_fail: String,
    done_name: String,
    done_size: u64,
    done_crc: u32,
    done_at: Option<Instant>,
    stop: Option<Arc<AtomicBool>>,
}

impl Default for Rt {
    fn default() -> Self {
        Self {
            running: false,
            port: 0,
            session: None,
            recv: 0,
            acks: 0,
            dups: 0,
            bad: 0,
            last_recv: None,
            last_fail: String::new(),
            done_name: String::new(),
            done_size: 0,
            done_crc: 0,
            done_at: None,
            stop: None,
        }
    }
}

fn rt() -> &'static Mutex<Rt> {
    static RT: OnceLock<Mutex<Rt>> = OnceLock::new();
    RT.get_or_init(|| Mutex::new(Rt::default()))
}

fn lock() -> std::sync::MutexGuard<'static, Rt> {
    rt().lock().unwrap_or_else(|e| e.into_inner())
}

/// 落盘根：与 `webdav.rs` 同一个（`<app_data>/es_files`，可被 `ES_FILES_DIR` 覆盖），
/// 卡带放它下面的 `roms/`。⛔ 别另起目录 —— 页面读盘受落盘根限制。
pub fn rom_dir() -> PathBuf {
    crate::webdav::current_root().join("roms")
}

fn dir_string() -> String {
    rom_dir().to_string_lossy().to_string()
}

/* ---------------- 名字净化（与 `RomModule.safeName` 逐条对齐） ---------------- */

fn safe_name(raw: &str) -> String {
    // 先砍路径：手机可能把 `/a/b/魂斗罗.nes` 整个发过来
    let cut = raw
        .rsplit(|c| c == '/' || c == '\\')
        .next()
        .unwrap_or(raw)
        .trim();
    let mut n: String = cut
        .chars()
        .map(|c| match c {
            '\\' | '/' | ':' | '*' | '?' | '"' | '<' | '>' | '|' => '_',
            c if (c as u32) < 0x20 => '_',
            c => c,
        })
        .collect();
    n = n.trim().to_string();
    if n.is_empty() || n == "." || n == ".." {
        n = "rom.nes".to_string();
    }
    if n.chars().count() > MAX_NAME {
        n = n.chars().take(MAX_NAME).collect();
    }
    let lower = n.to_lowercase();
    if !lower.ends_with(".nes") && !lower.ends_with(".rom") {
        n.push_str(".nes");
    }
    n
}

/* ---------------- 收包 ---------------- */

fn header_end(b: &[u8]) -> Option<usize> {
    b[..b.len().min(160)].iter().position(|&c| c == b'\n')
}

fn spawn_loop(sock: UdpSocket, stop: Arc<AtomicBool>) {
    std::thread::Builder::new()
        .name("es-rom-udp".into())
        .spawn(move || {
            let mut buf = [0u8; MAX_DGRAM];
            let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
            while !stop.load(Ordering::Relaxed) {
                let (n, peer) = match sock.recv_from(&mut buf) {
                    Ok(v) => v,
                    Err(e) => {
                        // 超时只是让循环能看见 stop 标志；顺手回收超时会话
                        if matches!(
                            e.kind(),
                            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                        ) {
                            expire_session();
                            continue;
                        }
                        lock().last_fail = format!("recv: {e}");
                        continue;
                    }
                };
                handle(&sock, peer, &buf[..n]);
            }
        })
        .ok();
}

fn expire_session() {
    let mut g = lock();
    let stale = g
        .session
        .as_ref()
        .map(|s| s.started.elapsed() >= SESSION_TTL)
        .unwrap_or(false);
    if !stale {
        return;
    }
    if let Some(s) = g.session.take() {
        g.last_fail = format!("会话超时（没收到 END，已丢弃 {}）", s.name);
    }
}

fn reply(sock: &UdpSocket, peer: SocketAddr, text: &str) {
    /* 回执最长是「缺 12 个分片序号」；超预算说明格式写错了，别悄悄发出去 */
    debug_assert!(
        text.len() <= MAX_REPLY,
        "reply 超长 {} > {}: {text}",
        text.len(),
        MAX_REPLY
    );
    let _ = sock.send_to(text.as_bytes(), peer);
}

fn handle(sock: &UdpSocket, peer: SocketAddr, pkt: &[u8]) {
    let Some(nl) = header_end(pkt) else {
        lock().bad += 1;
        return;
    };
    let head = String::from_utf8_lossy(&pkt[..nl]).to_string();
    let Some(rest) = head.strip_prefix("NESR ") else {
        // 不是我们的协议：静默丢弃（5992 上也可能有别的探测器在敲）
        lock().bad += 1;
        return;
    };
    let f: Vec<&str> = rest.trim().split(' ').filter(|s| !s.is_empty()).collect();
    let cmd = f.first().copied().unwrap_or("");
    {
        let mut g = lock();
        g.recv += 1;
        g.last_recv = Some(Instant::now());
    }
    match cmd {
        "PING" => {
            let busy = lock().session.is_some();
            reply(
                sock,
                peer,
                &format!("ROM PONG 1 {}", if busy { "busy" } else { "idle" }),
            );
        }
        "BEGIN" => on_begin(sock, peer, &f),
        "DATA" => on_data(sock, peer, &f, pkt, nl),
        "END" => on_end(sock, peer),
        _ => {
            lock().bad += 1;
        }
    }
}

fn on_begin(sock: &UdpSocket, peer: SocketAddr, f: &[&str]) {
    /*
     * ⛔ 这里是 **5** 段（含命令名）：BEGIN / size / crc / chunks / name。
     *    写成 6 的话每一次推盘都会被拒，而手机端只看得到「电视不回 BEGIN」。
     */
    if f.len() < 5 {
        reply(sock, peer, &format!("ROM BEGIN err 参数不全 {}", f.len()));
        return;
    }
    let size: usize = match f[1].parse() {
        Ok(v) => v,
        Err(_) => {
            lock().bad += 1;
            reply(sock, peer, "ROM BEGIN err 头解析失败");
            return;
        }
    };
    let crc = u32::from_str_radix(f[2].trim(), 16).unwrap_or(0);
    let chunks: u64 = match f[3].parse() {
        Ok(v) => v,
        Err(_) => {
            lock().bad += 1;
            reply(sock, peer, "ROM BEGIN err 头解析失败");
            return;
        }
    };
    let name = match base64_decode(f[4]) {
        Some(b) => safe_name(&String::from_utf8_lossy(&b)),
        None => {
            lock().bad += 1;
            reply(sock, peer, "ROM BEGIN err 头解析失败");
            return;
        }
    };
    if size < 16 || size > MAX_SIZE {
        reply(sock, peer, &format!("ROM BEGIN err 大小超限 {size}"));
        return;
    }
    if chunks == 0 || chunks > MAX_SIZE as u64 {
        reply(sock, peer, &format!("ROM BEGIN err 分片数不对 {chunks}"));
        return;
    }
    {
        let mut g = lock();
        g.session = Some(Session::new(name.clone(), size, crc, chunks));
        g.last_fail.clear();
    }
    reply(sock, peer, &format!("ROM BEGIN ok {name}"));
}

fn on_data(sock: &UdpSocket, peer: SocketAddr, f: &[&str], pkt: &[u8], nl: usize) {
    let body = pkt.get(nl + 1..).unwrap_or(&[]);
    let mut g = lock();
    /* 先只读到 size：下面所有边界判断都不需要可变借用 */
    let Some(size) = g.session.as_ref().map(|s| s.size) else {
        drop(g);
        reply(sock, peer, "ROM DATA err nosession");
        return;
    };
    if f.len() < 3 {
        g.bad += 1;
        drop(g);
        reply(sock, peer, &format!("ROM DATA err 头不全 {}", f.len()));
        return;
    }
    let (seq, off): (i64, usize) = match (f[1].parse(), f[2].parse()) {
        (Ok(s), Ok(o)) => (s, o),
        _ => {
            g.bad += 1;
            drop(g);
            reply(sock, peer, "ROM DATA err 序号解析失败");
            return;
        }
    };
    if seq < 0 || body.is_empty() || off + body.len() > size {
        g.bad += 1;
        let msg = format!("ROM DATA err 越界 seq={seq} off={off} n={}", body.len());
        drop(g);
        reply(sock, peer, &msg);
        return;
    }
    let fresh = {
        let s = g.session.as_mut().expect("session 刚确认过");
        s.buf[off..off + body.len()].copy_from_slice(body);
        let si = seq as usize;
        let fresh = si < s.got.len() && !s.got[si];
        if si < s.got.len() {
            s.got[si] = true;
        }
        if fresh {
            s.count += 1;
        }
        fresh
    };
    if fresh {
        g.acks += 1;
    } else {
        /* 重复包：就地覆盖已经做过了，这里只记账再 ack 一次（幂等） */
        g.dups += 1;
    }
    /* 回执越早越好：手机侧 800ms 等不到就认为"没样本" */
    reply(sock, peer, &format!("ROM ACK {seq}"));
}

fn on_end(sock: &UdpSocket, peer: SocketAddr) {
    let mut g = lock();
    let Some(s) = g.session.take() else {
        drop(g);
        reply(sock, peer, "ROM END err nosession");
        return;
    };
    let missing = s.chunks.saturating_sub(s.count);
    if missing > 0 {
        g.last_fail = format!("缺 {missing}/{} 片", s.chunks);
        let list = missing_seqs(&s);
        /* 会话留着：手机端按缺失清单补片后还会再发一次 END */
        g.session = Some(s);
        drop(g);
        reply(sock, peer, &format!("ROM END err missing {missing} {list}"));
        return;
    }
    let crc = crc32(&s.buf);
    if s.crc != 0 && crc != s.crc {
        g.last_fail = format!("CRC 不符（收到 {crc:08X}，应 {:08X}）", s.crc);
        drop(g);
        reply(sock, peer, &format!("ROM END err crc {crc:08x}"));
        return;
    }
    drop(g);
    match write_rom(&s) {
        Ok(()) => {
            let mut g = lock();
            g.done_name = s.name.clone();
            g.done_size = s.size as u64;
            g.done_crc = crc;
            g.done_at = Some(Instant::now());
            g.last_fail.clear();
            drop(g);
            reply(sock, peer, &format!("ROM END ok {crc:08x}"));
        }
        Err(e) => {
            lock().last_fail = e;
            reply(sock, peer, "ROM END err write");
        }
    }
}

/// 前 12 个缺片序号，拼成 `0,5,7,...`（与插件同格式；超过 12 片由手机端整轮重发）
fn missing_seqs(s: &Session) -> String {
    let mut out: Vec<String> = Vec::new();
    for (i, got) in s.got.iter().enumerate() {
        if !*got {
            out.push(i.to_string());
            if out.len() >= 12 {
                break;
            }
        }
    }
    out.join(",")
}

/* ---------------- 落盘 ----------------
 * ① 写 `.part` + fsync  ② 回读比对长度 + CRC  ③ 原子 rename  ④ fsync(目录)
 * 少一步都不算「这盘传过来了」：强退/断电都不能留下「大小非零、内容半截」的文件。
 */

fn write_rom(s: &Session) -> Result<(), String> {
    let d = rom_dir();
    std::fs::create_dir_all(&d).map_err(|e| format!("建目录失败 {e}"))?;
    sweep_parts(&d);

    let out = d.join(&s.name);
    let tmp = d.join(format!("{}{}", s.name, PART));

    /* ① 写临时文件并刷盘 */
    {
        let mut f = File::create(&tmp).map_err(|e| format!("落盘失败 {e}"))?;
        f.write_all(&s.buf).map_err(|e| format!("落盘失败 {e}"))?;
        f.flush().ok();
        f.sync_all().map_err(|e| format!("刷盘失败 {e}"))?;
    }

    /* ② 回读校验（write 不报错 ≠ 落对了） */
    let mut back = Vec::new();
    if let Err(e) = File::open(&tmp).and_then(|mut f| f.read_to_end(&mut back)) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("回读失败 {e}"));
    }
    if back.len() != s.size {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("回读长度不符 {}≠{}", back.len(), s.size));
    }
    if crc32(&back) != crc32(&s.buf) {
        let _ = std::fs::remove_file(&tmp);
        return Err("回读 CRC 不符".to_string());
    }

    /* ③ 原子换名（同目录 rename；个别文件系统不覆盖，退化一次） */
    if std::fs::rename(&tmp, &out).is_err() {
        let _ = std::fs::remove_file(&out);
        if let Err(e) = std::fs::rename(&tmp, &out) {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("换名失败 {e}"));
        }
    }

    /* ④ 目录项也进日志（掉电后才不会「内容在、名字没了」） */
    if let Ok(dirf) = File::open(&d) {
        let _ = dirf.sync_all();
    }

    let fin = std::fs::metadata(&out).map(|m| m.len()).unwrap_or(0);
    if fin != s.size as u64 {
        return Err(format!("落盘后长度不符 {fin}≠{}", s.size));
    }
    Ok(())
}

/// 清掉上次没写完的 `.part`（强杀进程 / 断电都会留下）
fn sweep_parts(d: &Path) {
    let Ok(rd) = std::fs::read_dir(d) else {
        return;
    };
    for e in rd.flatten() {
        let p = e.path();
        if p.is_file() && p.to_string_lossy().ends_with(PART) {
            let _ = std::fs::remove_file(&p);
        }
    }
}

/* ---------------- 列表 / 读盘 ---------------- */

struct Entry {
    name: String,
    size: u64,
    mtime_ms: u64,
    path: PathBuf,
}

fn list_entries() -> Vec<Entry> {
    let Ok(rd) = std::fs::read_dir(rom_dir()) else {
        return Vec::new();
    };
    let mut out: Vec<Entry> = Vec::new();
    for e in rd.flatten() {
        let p = e.path();
        let Ok(md) = e.metadata() else { continue };
        if !md.is_file() {
            continue;
        }
        let name = e.file_name().to_string_lossy().to_string();
        if name.ends_with(PART) {
            continue;
        }
        let size = md.len();
        if size == 0 || size > MAX_SIZE as u64 {
            continue;
        }
        let mtime_ms = md
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        out.push(Entry {
            name,
            size,
            mtime_ms,
            path: p,
        });
    }
    /* 新→旧；mtime 相同按名字（分页才稳定） */
    out.sort_by(|a, b| {
        b.mtime_ms
            .cmp(&a.mtime_ms)
            .then_with(|| a.name.cmp(&b.name))
    });
    out
}

/* ---------------- 命令 ---------------- */

/// 起监听（幂等）。已在听时直接返回当前信息，不重复 bind。
pub fn rom_start(port: Option<u16>) -> RomInfo {
    {
        let g = lock();
        if g.running {
            return RomInfo {
                ok: true,
                port: g.port,
                dir: dir_string(),
                error: String::new(),
            };
        }
    }
    let first = port.unwrap_or(PREFERRED_PORT);
    let mut bound: Option<(UdpSocket, u16)> = None;
    let mut last_err = String::new();
    for p in first..first.saturating_add(PORT_SCAN) {
        // 绑 0.0.0.0：手机从局域网任意网卡进来，绑回环就收不到
        match UdpSocket::bind(("0.0.0.0", p)) {
            Ok(s) => {
                bound = Some((s, p));
                break;
            }
            Err(e) => last_err = format!("bind {p}: {e}"),
        }
    }
    let (sock, real_port) = match bound {
        Some(v) => v,
        None => {
            lock().last_fail = last_err.clone();
            return RomInfo {
                ok: false,
                port: 0,
                dir: dir_string(),
                error: last_err,
            };
        }
    };
    // 开机先把上次没写完的残骸清掉
    let d = rom_dir();
    if d.is_dir() {
        sweep_parts(&d);
    }
    let stop = Arc::new(AtomicBool::new(false));
    {
        let mut g = lock();
        g.running = true;
        g.port = real_port;
        g.last_fail.clear();
        g.stop = Some(stop.clone());
    }
    spawn_loop(sock, stop);
    RomInfo {
        ok: true,
        port: real_port,
        dir: dir_string(),
        error: String::new(),
    }
}

pub fn rom_stop() -> bool {
    let (stop, was) = {
        let mut g = lock();
        let was = g.running;
        let stop = g.stop.take();
        g.running = false;
        g.port = 0;
        g.session = None;
        (stop, was)
    };
    if let Some(s) = stop {
        s.store(true, Ordering::Relaxed);
    }
    was
}

/// 进度读数（首页那 400ms 的探针按拍子拉一次）
pub fn rom_stats() -> RomStats {
    let g = lock();
    let (has, name, size, got, chunks) = match g.session.as_ref() {
        Some(s) => (true, s.name.clone(), s.size as u64, s.count, s.chunks),
        None => (false, String::new(), 0, 0, 0),
    };
    RomStats {
        running: g.running,
        port: g.port,
        has_session: has,
        name,
        size,
        got,
        chunks,
        percent: if chunks > 0 { got * 100 / chunks } else { 0 },
        recv: g.recv,
        acks: g.acks,
        dups: g.dups,
        bad: g.bad,
        err: g.last_fail.clone(),
        // ⛔ 没收到过一律 0（不是 -1）：JS 侧判活先要求 recv > 0
        last_recv_ago_ms: g
            .last_recv
            .map(|t| t.elapsed().as_millis().min(u64::MAX as u128) as u64)
            .unwrap_or(0),
        done_name: g.done_name.clone(),
        done_size: g.done_size,
        done_crc: g.done_crc,
        done_ago_ms: g
            .done_at
            .map(|t| t.elapsed().as_millis().min(u64::MAX as u128) as u64)
            .unwrap_or(0),
        dir: dir_string(),
    }
}

/// 已落盘的卡带清单（分页；`|` 拼串与插件同口径）。
///
/// ⛔ 分页不只是"少传点"：`roms/` 是按上千盘设计的，一次要全量等于每页都全目录遍历。
pub fn rom_list(offset: Option<u64>, limit: Option<u64>) -> RomList {
    let all = list_entries();
    let total = all.len() as u64;
    let off = offset.unwrap_or(0).min(total) as usize;
    let lim = match limit.unwrap_or(0) {
        0 => DEFAULT_PAGE,
        v => (v as usize).min(MAX_PAGE),
    };
    let page = &all[off..all.len().min(off + lim)];

    let mut names = Vec::new();
    let mut sizes = Vec::new();
    let mut crcs = Vec::new();
    let mut mtimes = Vec::new();
    let mut budget_files = CRC_BUDGET_FILES;
    let mut budget_bytes = CRC_BUDGET_BYTES;
    for e in page {
        names.push(e.name.clone());
        sizes.push(e.size.to_string());
        mtimes.push(e.mtime_ms.to_string());
        /*
         * CRC：本页头几盘现算（文件数 + 字节双闸），其余给 0 = 「还没算」。
         * ⛔ 0 不能当校验依据，JS 侧按"未知"处理（与插件 reindex 前的老文件同口径）：
         *    NES 盘 24KB~1MB，这 8 盘最多 8MB 顺序读，页面一次 `rom_list` 感觉不到。
         */
        let mut crc = 0u32;
        if budget_files > 0 && budget_bytes >= e.size {
            if let Ok(b) = std::fs::read(&e.path) {
                crc = crc32(&b);
                budget_files -= 1;
                budget_bytes -= e.size;
            }
        }
        crcs.push(crc.to_string());
    }
    RomList {
        count: total,
        offset: off as u64,
        limit: lim as u64,
        names: names.join("|"),
        sizes: sizes.join("|"),
        crcs: crcs.join("|"),
        mtimes: mtimes.join("|"),
        dir: dir_string(),
    }
}

/// `plugin:<文件名>` → 整盘 base64（页面读卡带走这条，与插件 `romLoad` 同口径）。
pub fn rom_load(name: String) -> Result<String, String> {
    use base64::Engine as _;
    let n = safe_name(&name);
    let bytes =
        std::fs::read(rom_dir().join(&n)).map_err(|e| format!("读卡带失败 {n}: {e}"))?;
    if bytes.len() > MAX_SIZE {
        return Err(format!("卡带 {}MB，超过上限", bytes.len() / 1024 / 1024));
    }
    Ok(base64::engine::general_purpose::STANDARD.encode(bytes))
}

pub fn rom_delete(name: String) -> bool {
    std::fs::remove_file(rom_dir().join(safe_name(&name))).is_ok()
}

/* ---------------- base64 解码（头里的文件名） ---------------- */

fn base64_decode(s: &str) -> Option<Vec<u8>> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD
        .decode(s.trim())
        .ok()
}

/* ---------------- 单元测试 ---------------- */

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_name_matches_plugin() {
        assert_eq!(safe_name("魂斗罗.nes"), "魂斗罗.nes");
        // 带路径 → 只留最后一段
        assert_eq!(safe_name("/sdcard/a/b/马里奥.nes"), "马里奥.nes");
        // 非法字符换成下划线
        assert_eq!(safe_name("a:b*c?.nes"), "a_b_c_.nes");
        // 没有扩展名补 .nes
        assert_eq!(safe_name("cart"), "cart.nes");
        // 空 / 点 → 兜底名
        assert_eq!(safe_name("  "), "rom.nes");
        assert_eq!(safe_name(".."), "rom.nes");
        /*
         * 超长按**字符**截断（中文按字不按字节）。
         * ⛔ 顺序必须与 Java 一致：先截到 MAX_NAME，再补 `.nes`。
         *    所以最终长度上界是 MAX_NAME + 4 = 68 —— 不是 64。
         *    改成「先补后缀再截断」就会把扩展名截掉半截（`xxx.ne`），
         *    列表里看起来像坏文件，手机上重推也认不出是同名。
         */
        let long = safe_name(&"字".repeat(80));
        assert_eq!(long, format!("{}.nes", "字".repeat(MAX_NAME)));
        assert_eq!(long.chars().count(), MAX_NAME + 4);
        /*
         * 带后缀但原名超 64 字的：截断发生在「判后缀」之前，所以原来的 `.nes`
         * 一定被截掉，最后统一补一次 —— 结果与上面完全一样（68 字、以 `.nes` 结尾）。
         * 这条与 Java 逐字一致，别"优化"成先判后缀再截断，两端落盘名就对不上了。
         */
        let with_ext = safe_name(&format!("{}.nes", "字".repeat(80)));
        assert_eq!(with_ext, long);
        assert!(with_ext.ends_with(".nes"));
    }

    #[test]
    fn crc32_known_vector() {
        // "123456789" 的标准 CRC32 = CBF43926
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
        assert_eq!(crc32(b""), 0);
    }

    #[test]
    fn header_end_respects_160_bytes() {
        let mut pkt = vec![b'A'; 200];
        assert_eq!(header_end(&pkt), None);
        pkt[10] = b'\n';
        assert_eq!(header_end(&pkt), Some(10));
    }

    #[test]
    fn missing_list_format() {
        let s = Session::new("x.nes".into(), 16, 0, 5);
        // 一个都没收到 → 全列（上限 12 之内）
        assert_eq!(missing_seqs(&s), "0,1,2,3,4");
    }

    /// 起真 socket 走完一整盘：PING → BEGIN → DATA×3 → END，
    /// 判据是「回执逐条对得上 + 文件真的落在 `ES_FILES_DIR/roms` 且内容一致」。
    ///
    /// ⛔ 直接把报文喂给 `handle()`（对端地址填测试自己那个 socket），不经过 loop 线程：
    ///    这样不用等超时、也不会与全局监听状态打架。
    /// ⛔ 落盘根走 `ES_FILES_DIR`（`webdav::default_root` 就认它），只有一个用例碰它。
    #[test]
    fn udp_session_roundtrip() {
        use base64::Engine as _;
        let root = std::env::temp_dir().join(format!(
            "qad-rom-{}-{}",
            std::process::id(),
            nanos()
        ));
        std::env::set_var("ES_FILES_DIR", &root);

        let body: Vec<u8> = (0..3000u32).map(|i| (i % 251) as u8).collect();
        let crc = crc32(&body);
        let chunk = 1200usize;
        let chunks = body.len().div_ceil(chunk);
        let name = "测试盘.nes";

        let srv = UdpSocket::bind(("127.0.0.1", 0)).unwrap();
        let cli = UdpSocket::bind(("127.0.0.1", 0)).unwrap();
        cli.set_read_timeout(Some(Duration::from_millis(1500)))
            .ok();
        let peer = cli.local_addr().unwrap();
        let mut buf = [0u8; MAX_REPLY];
        let mut expect = |want: &str| {
            let (n, _) = cli.recv_from(&mut buf).expect("该有一条回执");
            let got = String::from_utf8_lossy(&buf[..n]).to_string();
            assert_eq!(got, want);
        };

        /* PING：空闲必须回 idle（手机端靠它判"这台在不在听"） */
        handle(&srv, peer, b"NESR PING\n");
        expect("ROM PONG 1 idle");

        /* BEGIN：名字走 base64（中文要能过桥） */
        let head = format!(
            "NESR BEGIN {} {:x} {} {}\n",
            body.len(),
            crc,
            chunks,
            base64::engine::general_purpose::STANDARD.encode(name.as_bytes())
        );
        handle(&srv, peer, head.as_bytes());
        expect(&format!("ROM BEGIN ok {name}"));

        /* DATA×N：每片都要 ack */
        for (i, part) in body.chunks(chunk).enumerate() {
            let mut pkt = format!("NESR DATA {} {}\n", i, i * chunk).into_bytes();
            pkt.extend_from_slice(part);
            handle(&srv, peer, &pkt);
            expect(&format!("ROM ACK {i}"));
        }

        /* END：CRC 对上才算成 */
        handle(&srv, peer, b"NESR END\n");
        expect(&format!("ROM END ok {crc:08x}"));

        /* 盘上那份必须一字不差 */
        let disk = root.join("roms").join(name);
        let got = std::fs::read(&disk).expect("卡带没落盘");
        assert_eq!(got, body);
        assert_eq!(crc32(&got), crc);

        let _ = std::fs::remove_dir_all(&root);
        std::env::remove_var("ES_FILES_DIR");
    }

    fn nanos() -> u128 {
        std::time::SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    }
}
