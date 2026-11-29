import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ToupingDebugCfg';

const STORE = 'touping_debug';
/** 调试口（MCP / 截图 / eval）总开关。默认 **关**：装机即安静，不占端口也不给人 eval 的口子 */
const KEY_MCP = 'mcp';

const OPTIONS: preferences.Options = { name: STORE };

/**
 * 调试口开关的持久化。
 *
 * 只存一个布尔值：默认关闭，用户在「设置 → 调试」里打开后一直有效，重启也记得。
 * ⛔ 读失败一律当「关」——调试面宁可少开，不能因为一次异常读就默默放行。
 */
export function loadMcpEnabled(ctx: common.UIAbilityContext): boolean {
  try {
    const store = preferences.getPreferencesSync(ctx, OPTIONS);
    return store.getSync(KEY_MCP, false) === true;
  } catch (e) {
    const err = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'load mcp flag failed: %{public}s', err.message);
    return false;
  }
}

export function saveMcpEnabled(ctx: common.UIAbilityContext, on: boolean): void {
  try {
    const store = preferences.getPreferencesSync(ctx, OPTIONS);
    store.putSync(KEY_MCP, on);
    store.flushSync();
  } catch (e) {
    const err = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'save mcp flag failed: %{public}s', err.message);
  }
}
