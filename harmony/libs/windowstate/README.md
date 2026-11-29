# windowstate

HarmonyOS 窗口尺寸与位置记忆库。应用于 2in1 / 平板等浮动窗口场景，退出时记住窗口，
下次启动恢复。**不约束窗口比例**，也不改变窗口模式；最大化、全屏、分屏状态下不记录、不恢复。

## 用法

```ts
// entry/src/main/ets/entryability/EntryAbility.ets
import { WindowStateStore } from 'windowstate';

export default class EntryAbility extends UIAbility {
  private windowState: WindowStateStore | null = null;

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.windowState = new WindowStateStore(this.context);
    this.windowState.attach(windowStage);   // 建议在 loadContent 之前，恢复的 resize 才能先生效
    windowStage.loadContent('pages/Index');
  }

  onWindowStageDestroy(): void {
    if (this.windowState !== null) {
      this.windowState.detach();            // 保存并移除监听
      this.windowState = null;
    }
  }
}
```

## 配置

```ts
const opt = new WindowStateOptions();
opt.storeName = 'window_state';   // Preferences 文件名
opt.saveDebounceMs = 400;         // 拖拽落盘防抖
opt.restoreRetries = 2;           // 恢复后校验重试次数
opt.logTag = 'MyAppWindow';
const store = new WindowStateStore(this.context, opt);
```

## 行为说明

- 恢复时机：`attach()` 立即读取并 resize，窗口 `SHOWN` 后再校验一次（窗口未上屏时 resize 可能被系统丢弃）。
- 恢复期间（含 `restoreTimeoutMs` 兜底）不写盘，避免默认窗口尺寸覆盖上次记录。
- 记录的是系统实际给到的 `windowRect`（px），目标尺寸被系统 clamp 时下次直接用实际值（自愈）。
- 位置恢复优先 `moveWindowToGlobal`，失败退回 `moveWindowTo`。
- 只监听 `windowSizeChange` / `windowRectChange` / `windowStageEvent`，`detach()` 时全部移除。

## 复用

整个 `libs/windowstate` 目录可作为独立 HAR 复制到其他工程：

1. 拷贝目录到目标工程的 `libs/windowstate`；
2. 根 `build-profile.json5` 的 `modules` 增加
   `{ "name": "windowstate", "srcPath": "./libs/windowstate" }`；
3. 使用方模块的 `oh-package.json5` 增加 `"windowstate": "file:../libs/windowstate"`。

不需要任何权限，数据落在应用沙箱内的 Preferences。
