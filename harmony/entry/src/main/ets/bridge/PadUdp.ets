import { socket } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { dlog } from './DebugLog';

const DOMAIN = 0x0000;
const TAG = 'ToupingPad';

/**
 * 手机手柄 · UDP 快通道 —— `src-tauri/src/pad.rs` 的 ArkTS 实现。
 *
 * 协议与小程序 `utils/cast/channel.js` 逐字一致（改了手机端就收不到）：
 *   手机 → 大屏  `seq,mask,t`        1P（旧手机只发两段）
 *               `seq,mask,t,seat`     seat = 0/1（新手机才发第 4 段）
 *               `seq,mask,t,seat,ang,rad`  v2 摇杆极坐标（成对、且必须跟在 seat 后）
 *   大屏 → 手机  `ack,seq[,seat]`     原样回传序号 + 实际座位
 *   探活         `ping` → `ack,-1,2`  第 3 段是**支持的座位数**，
 *                                    手机据此决定能不能选 2P（缺省 = 老电视，只给 1 座）
 * mask 位：bit0=A bit1=B bit2=Select bit3=Start bit4=Up bit5=Down bit6=Left bit7=Right
 *
 * ## 为什么这一层放在 ArkTS 而不是 Rust
 * 桌面端 Rust 收包后必须把按键**推给 JS**（内核跑在 JS 里的 WebWasmBackend），
 * 走的是 Tauri 的 emit。鸿蒙侧要等价，Rust 就得用 ThreadsafeFunction 回调，
 * 每包一次跨线程调度；而 ArkTS 自己收包可以直接 `runJavaScript` 推事件，
 * 少一层跳转、少一个待同步的生命周期。UDP 逻辑只有百来行，重复一次比引桥更便宜。
 *
 * ## ⛔ 与落盘通道的关系（和桌面端一致，别搞反）
 * UDP 只负责把「位图」交给页面，**不直接写内核**：页面按「位图变了才下发」写进模拟器
 * （`pad-udp.ts` 的桌面分支）。电视上是内核直收、JS 要收手，两者相反。
 */

/** 手机端写死的端口。被占就顺延（与桌面端 PORT_SCAN 一致） */
const PREFERRED_PORT: number = 5991;
const PORT_SCAN: number = 10;
/**
 * 单包上限：v2 最坏是 `9999,255,<13 位戳>,1,359,100` = 32 字节，64 仍有余量。
 * 超了直接丢（多半是别的探测器在敲 5991）。
 */
const MAX_PACKET: number = 64;
/** 多久没收到某座的包就算它下线（与 `pad-udp-const.ts::PAD_UDP_IDLE_MS` 同口径） */
const IDLE_MS: number = 3000;

export interface PadInfo {
  ok: boolean;
  port: number;
  target: string;
  error: string;
}

export interface PadStats {
  running: boolean;
  port: number;
  recv: number;
  applied: number;
  seqGap: number;
  dropped: number;
  /** 距离最近一次收包的毫秒数；**从没收到过是 0**（JS 侧判活先要求 recv > 0） */
  lastRecvAgoMs: number;
  mask: number;
  /*
   * 与插件 `PadModule.padStats()` 同名同义 —— `pad-hud-fields.ts::applyHudFields`
   * 是 `padStats` 与 `padHud` 共用的一份解析，这里名字对齐就不用给鸿蒙另写一套。
   * ⛔ 改名字要同步那份解析（桌面 Rust `pad.rs` 也是同一份口径）。
   */
  mask0: number;
  mask1: number;
  /** 每座最后的摇杆极坐标。**-1 = 还没收到过**（0 是合法值，不能当"没有"） */
  ang0: number;
  rad0: number;
  ang1: number;
  rad1: number;
  /** 每座在线（3 s 租约内） */
  seat0On: boolean;
  seat1On: boolean;
  /** 支持几座（手机据此决定能否选 2P） */
  seat2Ok: boolean;
  target: string;
  error: string;
}

/**
 * 浮层快通道：只 9 个字段、零计算（对齐插件 `PadModule.padHud()` 与桌面 `pad.rs::pad_hud`）。
 *
 * ⛔ 不在这里排空任何统计：诊断数字仍归 `stats()`（`Play.vue` 里 2 s 一拍）。
 */
export interface PadHud {
  m0: number;
  m1: number;
  /** 1P 摇杆极坐标。**-1 = 还没收到过** */
  g0: number;
  r0: number;
  on0: boolean;
  on1: boolean;
  run: boolean;
  recv: number;
  /** 距上次收包（ms）；0 = 从来没收到过 */
  ago: number;
}

/** 位图 → 8 个键。顺序与 `pad-core.ts` 的 `b[]` 一致：上、下、左、右、A、B、SELECT、START */
function bitsOf(mask: number): number[] {
  return [
    (mask >> 4) & 1,
    (mask >> 5) & 1,
    (mask >> 6) & 1,
    (mask >> 7) & 1,
    mask & 1,
    (mask >> 1) & 1,
    (mask >> 2) & 1,
    (mask >> 3) & 1
  ];
}

/**
 * 解析 `seq,mask[,t[,seat[,ang,rad]]]`。
 *
 * 任何一段不合法就整包判死（宁可丢一包，也不要把错位数据当按键）：
 *   · `seq` / `mask` 或第 4 段 `seat` 不合法 → 整包丢（绝不把 2P 串到 1P）；
 *   · 第 5/6 段 `ang,rad` **只影响极坐标**，不牵连按键（坐标错了不该连按键一起丢）。
 *
 * ⛔ 三条口径（协议 §2.4）：成对才算；只能跟在 seat 后面；`ang=0` 是合法值，
 *    "没有"只认 `-1`。返回 `[seq, mask, seat, ang, rad]`（没带坐标时 ang/rad = -1）。
 */
function parsePacket(text: string): number[] | null {
  const parts = text.trim().split(',');
  if (parts.length < 2) {
    return null;
  }
  const seq = Number(parts[0].trim());
  const mask = Number(parts[1].trim());
  if (!Number.isFinite(seq) || !Number.isFinite(mask)) {
    return null;
  }
  if (!Number.isInteger(seq) || !Number.isInteger(mask)) {
    return null;
  }
  // 第 3 段是手机毫秒戳，只进日志；第 4 段才是座位，缺省 0（旧手机只发 2~3 段）
  let seat = 0;
  let ang = -1;
  let rad = -1;
  if (parts.length >= 4) {
    const v = Number(parts[3].trim());
    // 非法座位整包丢弃，绝不把 2P 串到 1P
    if (!Number.isInteger(v) || (v !== 0 && v !== 1)) {
      return null;
    }
    seat = v;
    // 第 5、6 段：成对才认；只有一半或越界都按"没带"处理（保留 -1）
    if (parts.length >= 6) {
      const a = Number(parts[4].trim());
      const r = Number(parts[5].trim());
      if (
        Number.isInteger(a) &&
        Number.isInteger(r) &&
        a >= 0 &&
        a <= 359 &&
        r >= 0 &&
        r <= 100
      ) {
        ang = a;
        rad = r;
      }
    }
  }
  return [seq, mask, seat, ang, rad];
}

function asciiOf(buf: ArrayBuffer): string | null {
  const view = new Uint8Array(buf);
  if (view.length === 0 || view.length > MAX_PACKET) {
    return null;
  }
  // 协议是纯 ASCII；出现高位字节说明不是手柄包，直接丢
  let out = '';
  for (let i = 0; i < view.length; i++) {
    const b = view[i];
    if (b === 0 || b > 127) {
      return null;
    }
    out += String.fromCharCode(b);
  }
  return out;
}

export class PadUdp {
  private udp: socket.UDPSocket | null = null;
  private port: number = 0;
  private running: boolean = false;
  /** 按座位各存一份最近位图：位图没变就不推事件（两座互不干扰） */
  private masks: number[] = [0, 0];
  /** 每座最后的摇杆极坐标（-1 = 还没收到过；0 是合法角度，不能当"没有"） */
  private angs: number[] = [-1, -1];
  private rads: number[] = [-1, -1];
  /** 每座最后一次收包时刻（3 s 租约判在线用；别拿全局 lastRecvAt 顶） */
  private seatAt: number[] = [0, 0];
  private recv: number = 0;
  private applied: number = 0;
  private seqGap: number = 0;
  private dropped: number = 0;
  private lastRecvAt: number = 0;
  /** 上一包序号；-1 = 还没收过（手机重启 seq 归零时不能算成大丢包） */
  private lastSeq: number = -1;
  private target: string = '';
  private error: string = '';
  /** 上次把 ping 写进调试环的时刻：手机 1.5s 一个 ping，不节流会刷爆日志 */
  private lastPingLog: number = 0;
  /**
   * 事件出口：由页面注入。
   * ⛔ 不要在这里直接持有 WebviewController —— 这一层要能在没有 UI 的单测里跑。
   */
  emit: (name: string, payloadJson: string) => void = () => {};

  info(): PadInfo {
    return { ok: this.running, port: this.port, target: this.target, error: this.error };
  }

  stats(): PadStats {
    return {
      running: this.running,
      port: this.port,
      recv: this.recv,
      applied: this.applied,
      seqGap: this.seqGap,
      dropped: this.dropped,
      // ⛔ 没收到过包一律 0（不是 -1）：JS 侧判活先要求 recv > 0
      lastRecvAgoMs: this.lastRecvAt > 0 ? Date.now() - this.lastRecvAt : 0,
      mask: this.masks[0],
      mask0: this.masks[0],
      mask1: this.masks[1],
      ang0: this.angs[0],
      rad0: this.rads[0],
      ang1: this.angs[1],
      rad1: this.rads[1],
      seat0On: this.seatOn(0),
      seat1On: this.seatOn(1),
      // 鸿蒙内核在页面 JS 里（WebWasmBackend），双打靠 padStates[1]，2 座随时可用
      seat2Ok: true,
      target: this.target,
      error: this.error
    };
  }

  /**
   * 浮层快通道（9 字段、零计算）—— 与桌面 `pad.rs::pad_hud` 逐字同形。
   *
   * ⛔ 这里**不排空采样、不算分位数、不拼字符串**：浮层 60 ms 拉一次，
   *    任何多余的开销都会让读数一次比一次旧（"浮层比手慢半拍"）。
   */
  hud(): PadHud {
    return {
      m0: this.masks[0],
      m1: this.masks[1],
      g0: this.angs[0],
      r0: this.rads[0],
      on0: this.seatOn(0),
      on1: this.seatOn(1),
      run: this.running,
      recv: this.recv,
      ago: this.lastRecvAt > 0 ? Date.now() - this.lastRecvAt : 0
    };
  }

  /**
   * 某座是否在线：3 s 租约内收到过**它自己的**包。
   *
   * ⛔ 不能拿全局 `lastRecvAt` 顶：1P 一直按着、2P 松手走人时，全局永远是"刚收到"，
   *    2P 会一直显示在线。浮层分座显示，这一条必须按座算。
   */
  private seatOn(i: number): boolean {
    const at = this.seatAt[i];
    return at > 0 && Date.now() - at < IDLE_MS;
  }

  /** 起监听（幂等）。已在听时直接返回当前信息，不重复 bind。 */
  async start(preferred: number): Promise<PadInfo> {
    if (this.running) {
      return this.info();
    }
    const first = preferred > 0 ? preferred : PREFERRED_PORT;
    let lastErr = '';
    for (let p = first; p < first + PORT_SCAN; p++) {
      const udp = socket.constructUDPSocketInstance();
      try {
        // 绑 0.0.0.0：手机在局域网里从任意网卡进来，绑回环就收不到
        await udp.bind({ address: '0.0.0.0', port: p, family: 1 });
      } catch (e) {
        const err = e as Error;
        lastErr = `bind ${p}: ${err.message}`;
        try {
          udp.off('message');
        } catch (ignore) {
          // 没挂过监听，忽略
        }
        continue;
      }
      udp.on('message', (info: socket.SocketMessageInfo) => {
        this.onPacket(udp, info);
      });
      this.udp = udp;
      this.port = p;
      this.running = true;
      this.error = '';
      hilog.info(DOMAIN, TAG, 'pad udp listening on %{public}d', p);
      dlog('pad', `listening on ${p}`);
      return this.info();
    }
    this.error = lastErr || 'no port available';
    this.running = false;
    dlog('err', `pad bind failed: ${this.error}`);
    return { ok: false, port: 0, target: this.target, error: this.error };
  }

  private onPacket(udp: socket.UDPSocket, info: socket.SocketMessageInfo): void {
    const text = asciiOf(info.message);
    if (text === null) {
      this.dropped += 1;
      return;
    }
    /*
     * ⛔ 不能把 `info.remoteInfo` 直接当 NetAddress 用：SocketRemoteInfo.family 是字符串
     * ('IPv4'/'IPv6')，而 send() 要的 NetAddress.family 是数字（1/2）。类型不兼容，
     * 编译期就报错 —— 必须显式转换一次。
     */
    const peer: socket.NetAddress = {
      address: info.remoteInfo.address,
      port: info.remoteInfo.port,
      family: info.remoteInfo.family === 'IPv6' ? 2 : 1
    };
    // 探活：只回执，不碰按键（手机用它判「这台电视在不在听」）
    // 第 3 段 = 支持的座位数，新手机据此决定能不能选 2P（缺这段就是老电视）
    if (text.trim().toLowerCase() === 'ping') {
      const now = Date.now();
      if (now - this.lastPingLog > 5000) {
        this.lastPingLog = now;
        dlog('pad', `ping from ${peer.address}:${peer.port} -> ack,-1,2`);
      }
      this.reply(udp, 'ack,-1,2', peer);
      return;
    }
    const parsed = parsePacket(text);
    if (parsed === null) {
      this.dropped += 1;
      dlog('err', `bad pad packet: ${text.trim()}`);
      return;
    }
    const seq = parsed[0];
    const mask = parsed[1];
    const seat = parsed[2];
    /* -1 = 这一包没带（成对规则见 parsePacket） */
    const ang = parsed[3];
    const rad = parsed[4];
    // 先回执再记状态：手机侧 800ms 超时回收，回执越早越好。
    // 带回实际座位，手机据此显示「已坐上 1P/2P」。
    this.reply(udp, `ack,${seq},${seat}`, peer);

    this.recv += 1;
    this.lastRecvAt = Date.now();
    // 序号缺口：只在确实前进时算，手机重启（seq 归零）不能算丢包
    if (this.lastSeq >= 0 && seq > this.lastSeq) {
      const jump = seq - this.lastSeq - 1;
      if (jump > 0 && jump < 1000) {
        this.seqGap += jump;
      }
    }
    this.lastSeq = seq;
    const changed = this.masks[seat] !== mask;
    this.masks[seat] = mask;
    if (ang >= 0 && rad >= 0) {
      this.angs[seat] = ang;
      this.rads[seat] = rad;
    }
    /* 每座各自的收包时刻：3 s 租约判在线不能拿全局的顶 */
    this.seatAt[seat] = Date.now();
    /*
     * 极坐标要不要推事件：只看"这一包带了没带"，**不看位图变没变**。
     * ⛔ 摇杆在死区边缘来回时钟方向不变（mask 一直是同一个方向位），只按 changed
     *    推的话杆头会僵在第一次的角度上。手机端对"值没变"的包会省略第 5/6 段，
     *    所以**带坐标的包本身就是变化信号**。
     * 松手后手机仍按 20Hz 发中立包（mask=0、不带坐标）——那些才是要挡掉的噪音。
     */
    if (!changed && ang < 0) {
      return;
    }
    if (changed) {
      this.applied += 1;
    }
    // 端到端排查的关键一行：哪个座位、什么位图、序号多少（SELECT=4、START=8）
    dlog('pad', `seat=${seat} mask=${mask} seq=${seq} ang=${ang} rad=${rad}`);
    this.emit(
      'pad://input',
      JSON.stringify({
        mask: mask,
        bits: bitsOf(mask),
        seq: seq,
        seat: seat,
        /* 没带坐标时给 null，JS 侧据此不覆盖上一次的杆头位置 */
        ang: ang >= 0 ? ang : null,
        rad: rad >= 0 ? rad : null
      })
    );
  }

  private reply(udp: socket.UDPSocket, data: string, peer: socket.NetAddress): void {
    try {
      udp.send({ data: data, address: peer }).catch((err: Error) => {
        hilog.debug(DOMAIN, TAG, 'ack send failed: %{public}s', err.message);
      });
    } catch (e) {
      // send 失败不影响按键：手机侧重发即可
    }
  }

  /** 目标实例（桌面端没有 wasm 实例概念，只记录给页面显示） */
  setTarget(target: string): boolean {
    this.target = target;
    return true;
  }

  /** 收端口。下次 `start` 会重新 bind。 */
  stop(): boolean {
    const was = this.running;
    if (this.udp) {
      try {
        this.udp.off('message');
      } catch (e) {
        // 没挂过监听
      }
      try {
        this.udp.close();
      } catch (e) {
        // 已关闭
      }
      this.udp = null;
    }
    this.running = false;
    this.port = 0;
    this.masks = [0, 0];
    this.angs = [-1, -1];
    this.rads = [-1, -1];
    this.seatAt = [0, 0];
    return was;
  }

  /** 归零读数（换一局时调；不清 target/port） */
  reset(): boolean {
    this.recv = 0;
    this.applied = 0;
    this.seqGap = 0;
    this.dropped = 0;
    this.lastSeq = -1;
    this.masks = [0, 0];
    /* ⛔ 极坐标回 -1（"还没收到过"），不是 0：0 是合法角度（正右/回中），
       回 0 会让浮层把杆头画到正右满行程，比不画更糟（协议 §2.4） */
    this.angs = [-1, -1];
    this.rads = [-1, -1];
    this.seatAt = [0, 0];
    this.lastRecvAt = 0;
    return true;
  }
}
