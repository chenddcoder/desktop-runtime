/**
 * 运行时日志环 —— 给 `DebugServer` 的 `/debug/log` 与 MCP `logs` 工具用。
 *
 * 为什么自己存一份：
 *   沙盒里的 shell 拿不到 `hilog` 读权限（`hilog -x` 只回 permission denied），
 *   但排查手柄这类问题时又必须看到「webview 的 console + 桥调用 + UDP 收包」。
 *   所以应用自己留最近 600 条，通过 127.0.0.1 的调试口吐出来。
 *
 * 约束：
 *   · 只存字符串，超长截断（一条日志几百字就够，别把内存吃穿）；
 *   · 满了丢最旧的，`dropped` 记丢了多少，便于判断是否被刷爆；
 *   · 不在这里调 hilog —— 否则和 DebugServer 的日志互相打转。
 */

export interface DebugLine {
  /** 毫秒时间戳 */
  t: number;
  /** 来源：web / pad / invoke / boot / err */
  src: string;
  /** 正文（已截断） */
  msg: string;
}

const CAP = 600;
const MAX_MSG = 400;

export class DebugRing {
  private lines: DebugLine[] = [];
  private droppedCount: number = 0;

  push(src: string, msg: string): void {
    const text = msg.length > MAX_MSG ? msg.substring(0, MAX_MSG) + '…' : msg;
    this.lines.push({ t: Date.now(), src: src, msg: text });
    if (this.lines.length > CAP) {
      this.lines.splice(0, this.lines.length - CAP);
      this.droppedCount += 1;
    }
  }

  /**
   * 取最近日志。
   * @param limit 最多几条（从新到旧截取后按时间正序返回）
   * @param since 只取 t > since 的行；0 = 不限
   */
  tail(limit: number, since: number): DebugLine[] {
    const from = since > 0 ? this.lines.filter((l: DebugLine) => l.t > since) : this.lines;
    const n = limit > 0 ? Math.min(limit, from.length) : from.length;
    return from.slice(from.length - n);
  }

  size(): number {
    return this.lines.length;
  }

  dropped(): number {
    return this.droppedCount;
  }

  clear(): void {
    this.lines = [];
    this.droppedCount = 0;
  }
}

/** 进程内唯一实例 */
export const debugRing: DebugRing = new DebugRing();

/** 写一条调试日志（各模块统一入口） */
export function dlog(src: string, msg: string): void {
  debugRing.push(src, msg);
}
