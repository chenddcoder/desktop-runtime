import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** 窗口宽高与位置的持久化键 */
const PREF_WIDTH: string = 'width';
const PREF_HEIGHT: string = 'height';
const PREF_LEFT: string = 'left';
const PREF_TOP: string = 'top';
/** 0 是合法坐标，不能用 0 表示“没存过位置” */
const POS_UNKNOWN: number = -100000;

/** 可选配置；全部有默认值，直接 new WindowStateOptions() 即可 */
export class WindowStateOptions {
  /** Preferences 文件名，同一应用内保持唯一 */
  storeName: string = 'window_state';
  /** 拖拽时尺寸变化高频触发，攒一下再写盘 */
  saveDebounceMs: number = 400;
  /** 等不到窗口 SHOWN 事件时的兜底解锁时间 */
  restoreTimeoutMs: number = 3000;
  /** 恢复后校验重试次数（每次间隔 200ms） */
  restoreRetries: number = 2;
  /** 判定“已恢复到目标尺寸”的容差（px） */
  restoreTolerance: number = 4;
  /** 恢复完成后回读实际尺寸落盘的等待时间，让系统先把 resize 落地 */
  settleMs: number = 320;
  logDomain: number = 0x0000;
  logTag: string = 'WindowState';
  /**
   * 恢复收尾回调（成功、放弃、首启无记录都会走一次）。
   *
   * 给「恢复完才能做的事」用 —— 比如按最终尺寸锁窗口比例：提前锁会把
   * restore 的 resize 按比例拒掉，永远恢复不到记住的大小。
   */
  onRestored: () => void = () => {};
}

/**
 * 窗口尺寸与位置记忆。
 *
 * 只做一件事：退出时记住窗口，下次启动恢复。
 * 不限制窗口比例、不改窗口模式，最大化/全屏/分屏状态下不记录也不恢复。
 *
 * 用法（EntryAbility）：
 *   onWindowStageCreate(stage) {
 *     this.windowState = new WindowStateStore(this.context);
 *     this.windowState.attach(stage);   // 建议在 loadContent 之前
 *     stage.loadContent('pages/Index');
 *   }
 *   onWindowStageDestroy() { this.windowState?.detach(); }
 */
export class WindowStateStore {
  private ctx: common.Context;
  private opt: WindowStateOptions;
  private win: window.Window | null = null;
  private stage: window.WindowStage | null = null;

  private saveTimer: number = -1;
  private restoreTimer: number = -1;

  // 保存回调引用，detach 时只移除自己注册的监听，不影响调用方的 window 监听
  private sizeCb: ((size: window.Size) => void) | null = null;
  private rectCb: ((options: window.RectChangeOptions) => void) | null = null;
  private stageCb: ((event: window.WindowStageEventType) => void) | null = null;

  /**
   * 启动恢复窗口期：此时 windowSizeChange 只说明“默认窗口刚创建”，
   * 不是用户想要的尺寸。若这时落盘会把上次记住的宽高冲掉，
   * 表现为“关掉再开还是默认大小，怎么拖都记不住”。
   */
  private restoring: boolean = false;
  /** onRestored 只通知一次（成功/放弃/首启三条路只会走一条） */
  private restoredNotified: boolean = false;
  private stageShown: boolean = false;
  private restoreAttempt: number = 0;
  private lastEnsureTs: number = 0;

  private pendingW: number = 0;
  private pendingH: number = 0;
  private pendingL: number = POS_UNKNOWN;
  private pendingT: number = POS_UNKNOWN;

  constructor(context: common.Context, options: WindowStateOptions = new WindowStateOptions()) {
    this.ctx = context;
    this.opt = options;
  }

  /** 开始监听并恢复上次的窗口状态；重复调用会被忽略 */
  attach(stage: window.WindowStage): void {
    if (this.win !== null) {
      return;
    }
    this.stage = stage;
    let win: window.Window;
    try {
      win = stage.getMainWindowSync();
    } catch (e) {
      const err = e as BusinessError;
      this.warn('getMainWindowSync failed: ' + err.message);
      this.stage = null;
      return;
    }
    this.win = win;

    const onSize = (size: window.Size): void => {
      this.onSizeChange(size);
    };
    this.sizeCb = onSize;
    win.on('windowSizeChange', onSize);
    const onRect = (options: window.RectChangeOptions): void => {
      this.onRectChange(options);
    };
    this.rectCb = onRect;
    // 只拖动窗口（不改尺寸）不会触发 windowSizeChange，位置靠这个事件才能存到
    try {
      win.on('windowRectChange', onRect);
    } catch (e) {
      const err = e as BusinessError;
      this.warn('on windowRectChange failed: ' + err.message);
    }

    // 窗口真正显示后校验一次：未上屏时的 resize 可能被系统直接丢掉
    const onStage = (event: window.WindowStageEventType): void => {
      if (event === window.WindowStageEventType.SHOWN) {
        this.stageShown = true;
        setTimeout(() => {
          this.ensureRestored();
        }, 80);
      }
    };
    this.stageCb = onStage;
    try {
      stage.on('windowStageEvent', onStage);
    } catch (e) {
      const err = e as BusinessError;
      this.warn('on windowStageEvent failed: ' + err.message);
    }

    this.restoredNotified = false;
    this.restore();
    // 首启没有记录（或者当前不是浮动窗口）：恢复流程根本没开始，直接通知收尾
    if (!this.restoring) {
      this.notifyRestored();
    }

    // 兜底：SHOWN 事件没来也不能永远拦着写盘
    this.restoreTimer = setTimeout(() => {
      this.restoreTimer = -1;
      if (this.restoring) {
        this.warn('restore unlock by timeout');
        this.restoring = false;
        this.notifyRestored();
      }
    }, this.opt.restoreTimeoutMs);
  }

  /** 立即保存一次当前窗口状态（正常退出时也会自动保存） */
  save(): void {
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
      this.saveTimer = -1;
    }
    // 恢复期的窗口尺寸还是系统默认值，写盘会覆盖上次的记忆
    if (this.restoring) {
      return;
    }
    const win = this.win;
    if (win === null) {
      return;
    }
    let w: number = 0;
    let h: number = 0;
    let left: number = 0;
    let top: number = 0;
    try {
      const rect: window.Rect = win.getWindowProperties().windowRect;
      w = rect.width;
      h = rect.height;
      left = rect.left;
      top = rect.top;
    } catch (e) {
      const err = e as BusinessError;
      this.warn('save skipped, getWindowProperties failed: ' + err.message);
      return;
    }
    if (w <= 0 || h <= 0) {
      return;
    }
    try {
      const store: preferences.Preferences =
        preferences.getPreferencesSync(this.ctx, { name: this.opt.storeName });
      store.putSync(PREF_WIDTH, w);
      store.putSync(PREF_HEIGHT, h);
      store.putSync(PREF_LEFT, left);
      store.putSync(PREF_TOP, top);
      store.flushSync();
      hilog.info(this.opt.logDomain, this.opt.logTag, 'window state saved: %{public}d,%{public}d %{public}dx%{public}d',
        left, top, w, h);
    } catch (e) {
      const err = e as BusinessError;
      this.warn('save window state failed: ' + err.message);
    }
  }

  /** 停止监听并保存；页面销毁时调用 */
  detach(): void {
    this.save();
    if (this.restoreTimer >= 0) {
      clearTimeout(this.restoreTimer);
      this.restoreTimer = -1;
    }
    const win = this.win;
    if (win !== null) {
      try {
        if (this.sizeCb !== null) {
          win.off('windowSizeChange', this.sizeCb);
        }
        if (this.rectCb !== null) {
          win.off('windowRectChange', this.rectCb);
        }
      } catch (e) {
        const err = e as BusinessError;
        this.warn('off window listener failed: ' + err.message);
      }
    }
    const stage = this.stage;
    if (stage !== null && this.stageCb !== null) {
      try {
        stage.off('windowStageEvent', this.stageCb);
      } catch (e) {
        const err = e as BusinessError;
        this.warn('off windowStageEvent failed: ' + err.message);
      }
    }
    this.sizeCb = null;
    this.rectCb = null;
    this.stageCb = null;
    this.win = null;
    this.stage = null;
    this.restoring = false;
  }

  /** 是否正处在启动恢复期（排查“记不住”时有用） */
  isRestoring(): boolean {
    return this.restoring;
  }

  private onSizeChange(size: window.Size): void {
    if (size.width <= 0 || size.height <= 0) {
      return;
    }
    // 最大化/全屏/分屏下的尺寸不是用户要记住的“窗口大小”
    if (!this.isFloating()) {
      return;
    }
    if (this.restoring) {
      // 恢复过程中的尺寸变化是系统在试错，别记录
      return;
    }
    this.scheduleSave();
  }

  private onRectChange(options: window.RectChangeOptions): void {
    if (this.restoring || !this.isFloating()) {
      return;
    }
    this.scheduleSave();
  }

  private scheduleSave(): void {
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
    }
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1;
      this.save();
    }, this.opt.saveDebounceMs);
  }

  /** 当前是否浮动窗口（UNDEFINED 多出现在窗口刚创建时，一并当作可用） */
  private isFloating(): boolean {
    const win = this.win;
    if (win === null) {
      return true;
    }
    try {
      const status: window.WindowStatusType = win.getWindowStatus();
      return status === window.WindowStatusType.FLOATING || status === window.WindowStatusType.UNDEFINED;
    } catch (e) {
      // 个别设备（如 TV）不支持 getWindowStatus，按可用处理
      return true;
    }
  }

  /** 恢复上次退出时的窗口宽高与位置 */
  private restore(): void {
    const win = this.win;
    if (win === null || !this.isFloating()) {
      return;
    }
    let savedW: number = 0;
    let savedH: number = 0;
    let savedL: number = POS_UNKNOWN;
    let savedT: number = POS_UNKNOWN;
    try {
      const store: preferences.Preferences =
        preferences.getPreferencesSync(this.ctx, { name: this.opt.storeName });
      savedW = store.getSync(PREF_WIDTH, 0) as number;
      savedH = store.getSync(PREF_HEIGHT, 0) as number;
      savedL = store.getSync(PREF_LEFT, POS_UNKNOWN) as number;
      savedT = store.getSync(PREF_TOP, POS_UNKNOWN) as number;
    } catch (e) {
      const err = e as BusinessError;
      this.warn('read saved window state failed: ' + err.message);
      return;
    }
    if (savedW <= 0 || savedH <= 0) {
      hilog.info(this.opt.logDomain, this.opt.logTag, 'no saved window state, first launch');
      return;
    }

    this.restoring = true;
    this.restoreAttempt = 0;
    this.pendingW = savedW;
    this.pendingH = savedH;
    this.pendingL = savedL;
    this.pendingT = savedT;
    hilog.info(this.opt.logDomain, this.opt.logTag,
      'window state restoring: pos %{public}d,%{public}d size %{public}dx%{public}d', savedL, savedT, savedW, savedH);

    if (savedL > POS_UNKNOWN && savedT > POS_UNKNOWN) {
      this.moveWindow(win, savedL, savedT, 'restore');
    }
    win.resize(savedW, savedH).then(() => {
      // 窗口未上屏时 resize 可能“返回成功但实际没生效”，交给 SHOWN 后统一校验
      if (this.stageShown) {
        this.ensureRestored();
      }
    }).catch((e: BusinessError) => {
      this.warn('resize(' + savedW + ',' + savedH + ') failed, will retry on shown: ' + e.message);
    });
  }

  /** 窗口显示后校验：尺寸没到位就再 resize 一次 */
  private ensureRestored(): void {
    const win = this.win;
    const w: number = this.pendingW;
    const h: number = this.pendingH;
    if (win === null || w <= 0 || h <= 0) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastEnsureTs < 150) {
      return;
    }
    this.lastEnsureTs = now;
    try {
      const rect: window.Rect = win.getWindowProperties().windowRect;
      if (Math.abs(rect.width - w) <= this.opt.restoreTolerance &&
        Math.abs(rect.height - h) <= this.opt.restoreTolerance) {
        this.finishRestore();
        return;
      }
    } catch (e) {
      const err = e as BusinessError;
      this.warn('ensureRestored getWindowProperties failed: ' + err.message);
    }
    if (this.restoreAttempt >= this.opt.restoreRetries) {
      // 目标尺寸在当前屏幕/窗口模式下不可达（被系统 clamp），收尾时写回实际值，
      // 下次启动直接用它，不再每次白试
      this.warn('restore gave up after retries, keep actual size');
      this.finishRestore();
      return;
    }
    this.restoreAttempt++;
    if (this.pendingL > POS_UNKNOWN && this.pendingT > POS_UNKNOWN) {
      this.moveWindow(win, this.pendingL, this.pendingT, 'restore-retry');
    }
    win.resize(w, h).then(() => {
      // resize resolve 不代表尺寸已经落地，回读校验
      setTimeout(() => {
        this.ensureRestored();
      }, 200);
    }).catch((e: BusinessError) => {
      this.warn('restore retry failed: ' + e.message);
      this.cancelRestore();
    });
  }

  /**
   * 恢复收尾：解除写盘拦截 → 回读实际尺寸落盘。
   * 回读落盘是自愈：保存的尺寸不可达时系统会给一个实际值，记下来下次一次到位。
   */
  private finishRestore(): void {
    this.restoring = false;
    this.pendingW = 0;
    this.pendingH = 0;
    this.pendingL = POS_UNKNOWN;
    this.pendingT = POS_UNKNOWN;
    setTimeout(() => {
      if (this.win !== null) {
        this.save();
      }
    }, this.opt.settleMs);
    this.notifyRestored();
  }

  private cancelRestore(): void {
    this.restoring = false;
    this.pendingW = 0;
    this.pendingH = 0;
    this.pendingL = POS_UNKNOWN;
    this.pendingT = POS_UNKNOWN;
    this.notifyRestored();
  }

  /** 恢复流程结束（只通知一次）：调用方在这里做「必须等最终尺寸」的事 */
  private notifyRestored(): void {
    if (this.restoredNotified) {
      return;
    }
    this.restoredNotified = true;
    try {
      this.opt.onRestored();
    } catch (e) {
      this.warn('onRestored threw: ' + (e as Error).message);
    }
  }

  /**
   * 移动窗口到绝对坐标。
   * windowRect 是显示区域坐标，多屏时可能跨屏；优先 moveWindowToGlobal，
   * 个别设备不支持（801）时退回 moveWindowTo（相对当前屏幕原点），单屏下两者等价。
   */
  private moveWindow(win: window.Window, x: number, y: number, tag: string): void {
    // moveWindowToGlobal 是 API 13 才有；低版本直接调用会同步抛 TypeError，退回 moveWindowTo
    try {
      win.moveWindowToGlobal(x, y).catch((e: BusinessError) => {
        this.warn(tag + ' moveWindowToGlobal failed(' + e.message + '), fallback');
        this.moveWindowLocal(win, x, y, tag);
      });
    } catch (e) {
      this.moveWindowLocal(win, x, y, tag);
    }
  }

  private moveWindowLocal(win: window.Window, x: number, y: number, tag: string): void {
    win.moveWindowTo(x, y).catch((e: BusinessError) => {
      this.warn(tag + ' moveWindowTo failed: ' + e.message);
    });
  }

  private warn(message: string): void {
    hilog.warn(this.opt.logDomain, this.opt.logTag, '%{public}s', message);
  }
}
