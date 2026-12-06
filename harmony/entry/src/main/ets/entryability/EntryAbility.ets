import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { WindowStateOptions, WindowStateStore } from 'windowstate';

const DOMAIN = 0x0000;
const TAG = 'ToupingEntry';

/** 窗口状态的 Preferences 名（与旧版手写实现同名，升级后能直接接上已有记录） */
const PREF_STORE = 'window_state';
/** 拖拽窗口时 windowSizeChange 会高频触发，攒一下再落盘 */
const SAVE_DEBOUNCE_MS = 400;
/** 手动纠正窗口比例的防抖：拖拽过程中先不动，松手后再对齐，避免和手指抢 */
const ASPECT_DEBOUNCE_MS = 260;
/** 舞台是 16:9（1920x1080），窗口跟着同比例缩放，页面才不会留黑边或被裁切 */
const ASPECT_W = 16;
const ASPECT_H = 9;
const ASPECT = ASPECT_W / ASPECT_H;

export default class EntryAbility extends UIAbility {
  private mainWin: window.Window | null = null;
  /** 尺寸/位置记忆（`libs/windowstate`）：`attach()` 里先恢复再监听 */
  private windowState: WindowStateStore | null = null;
  private aspectTimer: number = -1;
  /** 上一次回调的尺寸，用来判断用户主要拖的是宽还是高 */
  private prevWidth: number = 0;
  private prevHeight: number = 0;
  /** 连续纠正次数：resize 的尺寸语义若与预期不同，防止和系统来回拉扯 */
  private alignTries: number = 0;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'setColorMode failed: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, TAG, 'onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      const win = windowStage.getMainWindowSync();
      this.mainWin = win;
      win.on('windowSizeChange', (size: window.Size) => {
        this.onWindowSizeChange(size);
      });
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'getMainWindowSync failed: %{public}s', err.message);
    }
    this.logWindowState('stage create');

    /*
     * 窗口尺寸/位置交给 `libs/windowstate`：`attach()` 内部会立刻读记录并恢复，
     * 同时监听 windowSizeChange / windowRectChange / windowStageEvent。
     * ⛔ 必须在 loadContent 之前：恢复的 resize 要先于首帧落地。
     * ⛔ 恢复期间它自己会拦住写盘；这之前也别锁比例，锁了 resize 会被系统按比例拒掉。
     */
    const opt: WindowStateOptions = new WindowStateOptions();
    opt.storeName = PREF_STORE;
    opt.saveDebounceMs = SAVE_DEBOUNCE_MS;
    opt.logDomain = DOMAIN;
    opt.logTag = TAG;
    // 恢复收尾（成功 / 放弃 / 首启无记录）才锁 16:9
    opt.onRestored = () => {
      this.lockAspectRatio();
    };
    this.windowState = new WindowStateStore(this.context, opt);
    this.windowState.attach(windowStage);

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      try {
        const win = windowStage.getMainWindowSync();
        win.setWindowKeepScreenOn(true);
        /*
         * 沉浸式全屏 + 隐藏系统栏只在「本来就是全屏」的设备（手机/电视）上做。
         * 2in1/平板的浮动窗口里调 setWindowLayoutFullScreen 会连带改写窗口外框尺寸
         * （实测启动时窗口会被从 1930x1149 改成 1893x1148），刚恢复的宽高当场被冲掉。
         */
        if (!this.isFloatingWindow()) {
          win.setWindowLayoutFullScreen(true);
          win.setSpecificSystemBarEnabled('status', false);
          win.setSpecificSystemBarEnabled('navigationIndicator', false);
        }
      } catch (e) {
        const err = e as BusinessError;
        hilog.warn(DOMAIN, TAG, 'window setup failed: %{public}s', err.message);
      }
      hilog.info(DOMAIN, TAG, 'content loaded');
      this.logWindowState('content loaded');
    });
  }

  onWindowStageDestroy(): void {
    // detach 内部会先保存再摘监听（位置/尺寸都归它管）
    if (this.windowState !== null) {
      this.windowState.detach();
      this.windowState = null;
    }
    if (this.aspectTimer >= 0) {
      clearTimeout(this.aspectTimer);
      this.aspectTimer = -1;
    }
    if (this.mainWin) {
      try {
        this.mainWin.off('windowSizeChange');
      } catch (e) {
        const err = e as BusinessError;
        hilog.warn(DOMAIN, TAG, 'off windowSizeChange failed: %{public}s', err.message);
      }
      this.mainWin = null;
    }
    hilog.info(DOMAIN, TAG, 'onWindowStageDestroy');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onDestroy');
  }

  /** 是否正处在启动恢复期（恢复期间不对齐比例，避免把要恢复的尺寸改掉） */
  private isRestoring(): boolean {
    return this.windowState !== null && this.windowState.isRestoring();
  }

  /**
   * 锁定窗口 16:9（只约束内容区，不含标题栏）。
   *
   * 必须在恢复尺寸之后调用：先锁比例再 resize 会被系统按比例拒绝，
   * 表现就是「restore 打印成功、窗口却还是原来的大小」。
   */
  private lockAspectRatio(): void {
    const win = this.mainWin;
    if (!win || !this.isFloatingWindow() || this.isRestoring()) {
      return;
    }
    win.setAspectRatio(ASPECT).then(() => {
      hilog.info(DOMAIN, TAG, 'aspect ratio locked: 16:9');
    }).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'setAspectRatio failed (%{public}s), fallback to manual', e.message);
    });
  }

  /** 窗口尺寸变化 → 内容区对齐 16:9（落盘由 windowstate 负责） */
  private onWindowSizeChange(size: window.Size): void {
    const w = size.width;
    const h = size.height;
    if (w <= 0 || h <= 0) {
      return;
    }
    // 最大化/全屏/分屏下的尺寸不是用户要记住的「窗口大小」，也不该被改成 16:9
    if (!this.isFloatingWindow()) {
      return;
    }
    if (this.isRestoring()) {
      // 恢复过程中的尺寸变化是系统在试错，别对齐
      return;
    }

    // 始终保留手动兜底：系统锁定生效时尺寸本来就是 16:9，alignToAspect 会命中容差直接返回；
    // 而某些窗口模式下 setAspectRatio 是「resolve 成功但并未真正约束」，这里得接住
    const changedW = Math.abs(w - this.prevWidth);
    const changedH = Math.abs(h - this.prevHeight);
    this.prevWidth = w;
    this.prevHeight = h;
    this.scheduleAspectCorrect(changedW >= changedH);
  }

  /** 当前是否浮动窗口（UNDEFINED 多出现在窗口刚创建时，一并当作可用） */
  private isFloatingWindow(): boolean {
    const win = this.mainWin;
    if (!win) {
      return true;
    }
    try {
      const status = win.getWindowStatus();
      return status === window.WindowStatusType.FLOATING || status === window.WindowStatusType.UNDEFINED;
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'getWindowStatus failed: %{public}s', err.message);
      return true;
    }
  }

  private logWindowState(tag: string): void {
    const win = this.mainWin;
    if (!win) {
      return;
    }
    // getWindowStatus 在 tv 上不可用，单独包一层，别让日志把主流程带崩
    let status = -1;
    try {
      status = win.getWindowStatus() as number;
    } catch (e) {
      hilog.debug(DOMAIN, TAG, 'getWindowStatus unavailable on this device');
    }
    try {
      const p = win.getWindowProperties();
      hilog.info(DOMAIN, TAG,
        '%{public}s: rect %{public}d,%{public}d %{public}dx%{public}d, drawable %{public}dx%{public}d, status %{public}d, device %{public}s',
        tag, p.windowRect.left, p.windowRect.top, p.windowRect.width, p.windowRect.height,
        p.drawableRect.width, p.drawableRect.height, status, deviceInfo.deviceType);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'logWindowState failed: %{public}s', err.message);
    }
  }

  /**
   * 手动对齐 16:9（setAspectRatio 不可用时的兜底）。
   *
   * 以用户主要拖动的维度为准：横向拖就跟着调高度，纵向拖就跟着调宽度，
   * 否则「只想拉高」会被程序把高度改回去，感觉拖不动。
   */
  private scheduleAspectCorrect(widthDriven: boolean): void {
    if (this.aspectTimer >= 0) {
      clearTimeout(this.aspectTimer);
    }
    this.aspectTimer = setTimeout(() => {
      this.aspectTimer = -1;
      const win = this.mainWin;
      if (!win || this.isRestoring()) {
        return;
      }
      this.alignToAspect(win, widthDriven);
    }, ASPECT_DEBOUNCE_MS);
  }

  /**
   * 按 16:9 对齐当前窗口。
   *
   * 注意 setAspectRatio 约束的是「内容区（drawableRect，不含标题栏）」的比例，
   * 而 resize() 吃的是整窗尺寸，所以要用 drawableRect 反推装饰高度再加回去，
   * 否则整窗 16:9 会让内容区变成 16:(9 - 标题栏)，页面又会留边。
   */
  private alignToAspect(win: window.Window, widthDriven: boolean): void {
    if (!this.isFloatingWindow() || this.isRestoring()) {
      return;
    }
    let rectW = 0;
    let rectH = 0;
    let drawW = 0;
    let drawH = 0;
    try {
      const props = win.getWindowProperties();
      rectW = props.windowRect.width;
      rectH = props.windowRect.height;
      drawW = props.drawableRect.width;
      drawH = props.drawableRect.height;
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'getWindowProperties failed: %{public}s', err.message);
      return;
    }
    // 窗口还没开始渲染时 drawableRect 是 0x0，此时按整窗比例算会把标题栏当内容，
    // 算出来的目标尺寸是错的（会白 resize 一次），直接等下一轮尺寸回调再对齐
    if (!(drawW > 0) || !(drawH > 0)) {
      return;
    }
    const decoW = Math.max(0, rectW - drawW);
    const decoH = Math.max(0, rectH - drawH);
    let targetW = drawW;
    let targetH = Math.round(drawW / ASPECT);
    if (!widthDriven) {
      targetW = Math.round(drawH * ASPECT);
      targetH = drawH;
    }
    if (Math.abs(targetW - drawW) < 3 && Math.abs(targetH - drawH) < 3) {
      this.alignTries = 0;
      return;
    }
    const winW = targetW + decoW;
    const winH = targetH + decoH;
    hilog.info(DOMAIN, TAG, 'align window aspect: content %{public}dx%{public}d -> %{public}dx%{public}d, window %{public}dx%{public}d',
      drawW, drawH, targetW, targetH, winW, winH);
    if (this.alignTries >= 3) {
      hilog.warn(DOMAIN, TAG, 'aspect align not converged, skip resize this round');
      this.alignTries = 0;
      return;
    }
    this.alignTries++;
    setTimeout(() => {
      this.alignTries = 0;
    }, 800);
    win.resize(winW, winH).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'aspect align resize failed: %{public}s', e.message);
    });
  }
}
