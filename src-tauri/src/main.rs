// 快应用桌面运行时 · Tauri v2 入口
// P0：初始化窗口 + 加载前端（web-runtime/dist），插件先挂好。
// 窗口比例锁定为 TV 端 1920×1080 = 16:9（Tauri v2 无原生 aspect-ratio 锁定，这里手动钳制）。
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod dlna;
pub mod endpoint;
pub mod http_download;
pub mod media_proxy;
// 手机手柄 UDP 5991 —— 补 Android 侧 PadModule（桌面壳没有插件）
pub mod pad;
// 手机 → 桌面壳 卡带推送 UDP 5992 —— 补 Android 侧 RomModule（手机已只走这条）
pub mod rom;
pub mod proxy;
pub mod webdav;

use tauri::{
    Emitter, LogicalPosition, LogicalSize, WebviewUrl, WebviewWindowBuilder, WindowEvent,
};

use crate::dlna::trace::dlog;

// TV 端比例：1920 / 1080 = 16:9
const TV_ASPECT: f64 = 16.0 / 9.0;

// 运行时布尔开关（devtools.json）：默认关闭。需要开启时，在项目根目录
// （或可执行文件旁）放 devtools.json：
//   { "enabled": true, "diagnostics": true }
//  - enabled:      DevTools 窗口（仅 debug 构建生效，release 不含 devtools feature）
//  - diagnostics:  投屏诊断注入（dev/release 通用；注入 diagnostics.js 捕获
//                  video error / console / 事件时间线，打回 Rust 日志文件）
// 以「项目根目录（current_dir，npm run dev 时为 desktop-runtime 根）」为权威：
// 根目录有明确声明即以它为准 —— 这样即使 target/debug 里遗留了 enabled=true，
// 也不会覆盖根目录的关闭意图（之前 devtools 关不掉的坑就源于此）。
// 仅当根目录没有 devtools.json / 无该字段时，才兜底读可执行文件旁（打包态）。
fn json_flag(flag: &str) -> bool {
    if let Ok(d) = std::env::current_dir() {
        let p = d.join("devtools.json");
        if let Ok(text) = std::fs::read_to_string(&p) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
                if let Some(b) = v.get(flag).and_then(|x| x.as_bool()) {
                    return b; // 根目录有明确声明 → 以此为最终值
                }
            }
        }
    }
    // 兜底：根目录无 devtools.json 或无该字段时，读可执行文件旁（打包态）。
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            let p = parent.join("devtools.json");
            if let Ok(text) = std::fs::read_to_string(&p) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
                    return v.get(flag).and_then(|x| x.as_bool()).unwrap_or(false);
                }
            }
        }
    }
    false
}

// DevTools 开关：仅 debug 构建生效（release 构建不含 devtools feature）。
#[cfg(debug_assertions)]
fn devtools_enabled() -> bool {
    json_flag("enabled")
}

// 投屏诊断注入开关：dev/release 通用（release 下遇到 webview 侧问题排查时开启）。
fn diagnostics_enabled() -> bool {
    json_flag("diagnostics")
}

// 缩放自适应 + es_pkg 预加载：经 initialization_script 注入，不改 web-runtime 本体。
const UI_SCALE_JS: &str = include_str!("../ui_scale.js");
// 注：跨域请求代理已由「注入式 proxy_fetch.js 拦截 fetch/XHR」迁移为
// web-runtime 源码内 tauriEnv 适配模块（tauri 环境 → invoke proxy_http / http_download_*，
// Rust reqwest 发出）。此处不再注入 proxy_fetch.js。
// 投屏播放叠层脚本（注入到 web-runtime 页面，监听 dlna://play 全屏播放）。
// 通过 WebviewWindowBuilder.initialization_script 注入，不改 web-runtime 本体。
const DLNA_OVERLAY_JS: &str = include_str!("../dlna_overlay.js");
// 投屏「扫码看广告解锁」叠层：经 initialization_script 注入，不改 web-runtime 本体。
const AD_UNLOCK_JS: &str = include_str!("../ad_unlock_overlay.js");
// ⛔ 不要再注入 `app_launcher.js`（文件保留作参考）。
//    2026-11-09 实测：投屏显象（esapp-tvcast）**本身就是启动器** —— 首页左侧有
//    「首页 / 全部应用 / 游戏中心 / 设置」，页面里直接列 `/api/runtime/catalog` 的应用磁贴，
//    点击走 `nativeRouter.push({pkg})` → `EsNativeModule.launchEsPage`（web-renderer 已实现
//    跨应用 resolve/下载/重载）。再加一个左上四宫格 = 第二个入口，正是要治的那种割裂。
//    要加新应用到桌面端，正确做法是**上传到后台**（web_runtime_package），磁贴自动出现。
// 投屏诊断注入（可选，devtools.json 的 "diagnostics": true 开启；默认不注入）：
// 捕获 video error / console / 未处理异常 / video 事件时间线，经 dlna_debug_log 打回
// Rust 日志文件，并渲染常驻诊断面板 + 错误红条。排查 release webview 侧问题时开启。
const DIAGNOSTICS_JS: &str = include_str!("../diagnostics.js");
// 调试 HUD（左上 DLNA 状态条 + 右下日志面板）。
#[cfg(debug_assertions)]
const DEBUG_HUD_JS: &str = include_str!("../debug_hud.js");
// 发布版反破解 + 剔除 web-runtime 自带调试工具（右键/F12/controls-panel/drop-zone）。
// 排查期（2026-08-27）：临时不注入，保持与 dev 注入集合一致，避免「移除浮层」成为变量。
// 定位 release 播放问题后按需恢复。
#[allow(dead_code)]
const ANTI_TAMPER_JS: &str = r#"
(function () {
  // 防破解：屏蔽右键上下文菜单 + 审查元素快捷键
  document.addEventListener('contextmenu', function (e) { e.preventDefault(); });
  document.addEventListener('keydown', function (e) {
    if (e.key === 'F12') { e.preventDefault(); return; }
    if ((e.ctrlKey || e.metaKey) && e.shiftKey && (e.key === 'I' || e.key === 'i')) { e.preventDefault(); }
  });
  // 发布版剔除 web-runtime 自带的开发者调试工具（右上角 controls-panel + 拖拽加载区 drop-zone）。
  // 先用 CSS 隐藏防闪烁，再在 DOM 就绪后移除节点。
  var hideCss = '#controls-panel,#drop-zone{display:none!important}';
  var styleEl = document.createElement('style');
  styleEl.textContent = hideCss;
  (document.head || document.documentElement).appendChild(styleEl);
  function removeDevTools() {
    var cp = document.getElementById('controls-panel');
    if (cp && cp.parentNode) cp.parentNode.removeChild(cp);
    var dz = document.getElementById('drop-zone');
    if (dz && dz.parentNode) dz.parentNode.removeChild(dz);
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', removeDevTools);
  } else {
    removeDevTools();
  }
  // 阻断文件拖入 webview 触发 ZIP/目录 sideload 加载（release 不应保留此调试入口）
  window.addEventListener('dragover', function (e) { e.preventDefault(); e.stopPropagation(); }, true);
  window.addEventListener('drop', function (e) { e.preventDefault(); e.stopPropagation(); }, true);
})();
"#;

// 默认加载的快应用配置（es-app.config.json，编译期注入）。
// 想打包成另一个桌面应用（如天气），只改这个文件：{"esPackage":"cn.chenddcoder.weather","appName":"天气"}
// 后重新 cargo build 即可；dev 与 release 都通过 ui_scale.js 读 window.__ES_DEFAULT_PKG__ 生效。
const ES_APP_CONFIG_JSON: &str = include_str!("../es-app.config.json");

/// 解析默认快应用配置；字段缺失时兜底 tvcast（投屏显象）。
///
/// 优先级：**环境变量 > 编译期 es-app.config.json > 内置默认**。
/// 加环境变量这条是为了「一份二进制跑任意快应用」：
///   验收时 `ES_APP_PKG=es.com.nes.tv ./quickapp-desktop` 就能直接拉卡带机，
///   不用改配置文件再重新编译（include_str! 是编译期的，改完必须 rebuild）。
fn es_app_config() -> (String, String) {
    let (pkg_default, name_default) = ("cn.chenddcoder.tvcast".to_string(), "投屏小站".to_string());
    let env_of = |k: &str| {
        std::env::var(k)
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let v: serde_json::Value =
        serde_json::from_str(ES_APP_CONFIG_JSON).unwrap_or(serde_json::Value::Null);
    let pkg = env_of("ES_APP_PKG")
        .or_else(|| {
            v.get("esPackage")
                .and_then(|x| x.as_str())
                .map(String::from)
        })
        .unwrap_or(pkg_default);
    let name = env_of("ES_APP_NAME")
        .or_else(|| v.get("appName").and_then(|x| x.as_str()).map(String::from))
        .unwrap_or(name_default);
    (pkg, name)
}

/// 退出桌面壳（快应用里按「返回」时调用）。
///
/// WKWebView 不支持 `window.close()`，窗口关不掉就必须回到 Rust 侧。
/// 页脚写着「返回 退出」，没有这条命令就是一个点不动的死按钮。
#[tauri::command]
fn app_exit(app: tauri::AppHandle) {
    dlog!("[desktop-runtime] app_exit");
    app.exit(0);
}

fn main() {
    tauri::Builder::default()
        // 文件选择 / 保存对话框（P1 本地导入 sideload 用）
        .plugin(tauri_plugin_dialog::init())
        // 受控文件系统访问（P1 读取本地 bundle / 写应用数据）
        .plugin(tauri_plugin_fs::init())
        // 打开外部文件 / 目录 / URL（P2 系统能力用）
        .plugin(tauri_plugin_shell::init())
        .setup(|app| {
            // 用 Rust 建窗口（而非仅 config），以便注入初始化脚本 + 锁定 16:9。
            // 开发态（debug）走 tauri.conf.json 的 devUrl（本地 serve.mjs:1420 服务本地 web-runtime/dist，
            //   自带 /proxy 端点，与 web-cli dev 行为一致；es_pkg 由 ui_scale.js 注入默认包）；
            // 发布态（release）加载内置 asset（frontendDist 打包进二进制），
            //   es_pkg 同样由 ui_scale.js 的 ensureEsPkg 用 history.replaceState 原地注入（不导航、不循环）。
            // 注意：绝不能再 External 到 runtime.chenddcoder.cn —— 那是 web-cli 的 dev runtime，
            //   AutoProxy 全代理模式会把 Tauri 自身的 ipc:// IPC 也代理，造成递归 → 内存爆炸（7GB）。
            // 默认加载哪个快应用由 es-app.config.json 的 esPackage 决定（改配置 + 重新构建即换应用）。
            let url = WebviewUrl::App("index.html".into());
            // 把默认 es_pkg 提前注入为全局变量，供 ui_scale.js 的 ensureEsPkg 读取（须先于 UI_SCALE_JS 执行）
            let (es_pkg, app_name) = es_app_config();
            let es_pkg_js = format!(
                "window.__ES_DEFAULT_PKG__ = {};",
                serde_json::to_string(&es_pkg).unwrap_or_else(|_| "\"cn.chenddcoder.tvcast\"".into())
            );
            dlog!("[desktop-runtime] default es_pkg={es_pkg} appName={app_name}");
            /*
             * resolve 基址注入（**必须**，否则桌面端 es_pkg 拉包必失败）。
             *
             * web-runtime 的 index.html 会用 `location.origin` 拼 resolve 地址，而 Tauri 的
             * origin 是 `tauri://localhost` —— 不是 http(s)，也没有后端，
             * 结果是「本地无缓存且服务器解析失败」，只能靠上次的 IndexedDB 缓存苟活。
             *
             * 为什么用 defineProperty 锁死而不是直接赋值：
             * index.html 的内联脚本**无条件**重写 `window.__CROSS_APP_RESOLVER_BASE__`，
             * 早一步赋值会被它覆盖。锁 setter（no-op）+ getter 恒返回自建后端最稳。
             * 这段跑在 document-start，早于 index.html 的任何脚本。
             */
            let resolver_js = concat!(
                "(function(){try{",
                "Object.defineProperty(window,'__CROSS_APP_RESOLVER_BASE__',{configurable:true,",
                "get:function(){return 'https://www.chenddcoder.cn'},set:function(){}});",
                "}catch(e){window.__CROSS_APP_RESOLVER_BASE__='https://www.chenddcoder.cn';}})();"
            );
            // 版本号注入：读 tauri.conf.json 的 version（package_info()），替换 overlay 脚本占位符，
            // 由 dlna_overlay.js 在右下角渲染版本角标（避免 webview 侧再走 Tauri API 权限）
            let app_version = app.package_info().version.to_string();
            let dlna_overlay_js = DLNA_OVERLAY_JS.replace("__APP_VERSION__", &app_version);
            dlog!("[desktop-runtime] app version={app_version}");
            let mut window_builder = WebviewWindowBuilder::new(app, "main", url)
                .title(&app_name)
                .inner_size(1600.0, 900.0)
                .min_inner_size(640.0, 360.0)
                .resizable(true)
                .maximizable(false)
                .fullscreen(false)
                .center()
                .initialization_script(&dlna_overlay_js)
                .initialization_script(AD_UNLOCK_JS)
                .initialization_script(&es_pkg_js)
                .initialization_script(resolver_js)
                .initialization_script(UI_SCALE_JS);
            // 调试 HUD 仅 DEBUG 构建注入（release 不注入，发布版无调试浮层）。
            #[cfg(debug_assertions)]
            {
                window_builder = window_builder.initialization_script(DEBUG_HUD_JS);
            }
            // 发布版反破解注入（屏蔽右键菜单 + 审查元素快捷键 + 移除调试面板）。
            #[cfg(not(debug_assertions))]
            {
                window_builder = window_builder.initialization_script(ANTI_TAMPER_JS);
            }
            // 投屏诊断注入（dev/release 通用；devtools.json 的 "diagnostics": true 开启）。
            if diagnostics_enabled() {
                window_builder = window_builder.initialization_script(DIAGNOSTICS_JS);
            }
            let window = window_builder
                .build()
                .expect("failed to build main window");

            // 记录上次校正后的逻辑尺寸，供拖动缩放时判断「用户拖的是哪条边」（见下方 Resized 处理）。
            let last_size = std::sync::Arc::new(std::sync::Mutex::new((0.0f64, 0.0f64)));

            // 启动即放大到「当前屏幕可用区域内最大的 16:9 内切尺寸」并居中。
            // 不调用 window.maximize()：真正最大化会把窗口拉成屏幕比例（如 16:10），
            // 导致 16:9 的 TV 内容被裁切、两侧/上下丢内容。
            // 用 scale_factor 把 PhysicalSize 换算回逻辑像素（Retina 下不可直接用物理像素）。
            if let Ok(Some(monitor)) = window.current_monitor() {
                if let Ok(scale) = window.scale_factor() {
                    if scale > 0.0 {
                        // 用工作区域（去掉菜单栏 / Dock 占用），并在该显示器内手动居中，
                        // 避免 Tauri center() 在多显示器 / 带系统栏时用合并区域算错、导致窗口偏出屏幕。
                        let work = monitor.work_area();
                        let avail_x = work.position.x as f64 / scale;
                        let avail_y = work.position.y as f64 / scale;
                        let avail_w = work.size.width as f64 / scale;
                        let avail_h = work.size.height as f64 / scale;
                        let mut w = avail_w;
                        let mut h = w / TV_ASPECT;
                        if h > avail_h {
                            h = avail_h;
                            w = h * TV_ASPECT;
                        }
                        let px = avail_x + (avail_w - w) / 2.0;
                        let py = avail_y + (avail_h - h) / 2.0;
                        let _ = window.set_size(LogicalSize::new(w, h));
                        let _ = window.set_position(LogicalPosition::new(px, py));
                        *last_size.lock().unwrap() = (w, h);
                    }
                }
            }

            // DevTools：默认关闭，由 devtools.json 的 enabled 控制（见 devtools_enabled）。
            // 仅在 debug 构建生效（release 构建不含 devtools feature）。
            #[cfg(debug_assertions)]
            if devtools_enabled() {
                window.open_devtools();
            }

            // 拖动缩放时把窗口钳回 16:9。
            // 必须以「用户拖动的那条边」所在维度为基准，否则会出现
            // 「拖右边能缩小、拖下边缩不动」的不对称——因为只改高度的拖动里，
            // 高度偏差总小于宽度偏差，旧逻辑永远把高度拉回原值。
            // 解法：记录上次校正后的尺寸，比较本次哪个维度变化更大，就以它为准
            // （拖左右边/角 → 高度跟随宽度；拖上下边 → 宽度跟随高度）。
            // Tauri v2 的 Resized 会在 set_size 后再触发一次，用 0.5px 阈值收敛，避免无限抖动。
            // 用 clone() 当接收者避免「借用+move」冲突（E0505）。
            window.clone().on_window_event({
                let last_size = last_size.clone();
                move |event| {
                if let WindowEvent::Resized(_) = event {
                    // 全屏 / 最大化时不强制比例，避免与显示器分辨率打架
                    if window.is_fullscreen().unwrap_or(false)
                        || window.is_maximized().unwrap_or(false)
                    {
                        return;
                    }
                    // inner_size() 在 Retina 下返回物理像素，必须用 scale_factor() 换算回逻辑尺寸，
                    // 否则把物理尺寸当逻辑 set 回去会让窗口尺寸指数爆炸 → NSWindow abort。
                    if let (Ok(physical), Ok(scale)) = (window.inner_size(), window.scale_factor()) {
                        if scale <= 0.0 {
                            return;
                        }
                        let w = physical.width as f64 / scale; // 逻辑宽
                        let h = physical.height as f64 / scale; // 逻辑高
                        let (pw, ph) = *last_size.lock().unwrap();
                        // 判断主导维度：变化更大的维度即用户拖动的那条边
                        let (nw, nh) = if pw <= 0.0 && ph <= 0.0 {
                            (w, w / TV_ASPECT) // 首次校正：以宽为基准维持 16:9
                        } else if (w - pw).abs() >= (h - ph).abs() {
                            (w, w / TV_ASPECT) // 宽度变化主导 → 高度跟随宽度
                        } else {
                            (h * TV_ASPECT, h) // 高度变化主导 → 宽度跟随高度
                        };
                        if (nw - w).abs() > 0.5 || (nh - h).abs() > 0.5 {
                            let _ = window.set_size(LogicalSize::new(nw, nh));
                            *last_size.lock().unwrap() = (nw, nh);
                        } else {
                            *last_size.lock().unwrap() = (w, h);
                        }
                    }
                }
            }});

            // ========== P0: 自动启动 DLNA DMR 服务端 ==========
            // DLNA 是后台服务（UDP 多播发现 + HTTP SOAP），不依赖任何 UI 页面。
            // 一旦 app 启动就让 SSDP 始终在广播，手机扫码/电视搜索等任意入口都能找到这台桌面。
            // 失败不致命（端口被占/无权限时给提示，不影响 web-runtime 加载）。
            //
            // 关键：整个 spawn 流程 100% 兜底，**任何**卡住 / 错误都会 emit 一条 status 给前端，
            // 否则错误会被静默吞掉——这是用户上一轮 DLNA 搜不到的根本原因。
            dlog!("[desktop-runtime] setup: about to spawn dlna_start");
            let dlna_emit = app.handle().clone();
            // 1) 立即发一条 starting 标记——证明 Rust 路径到了、spawn 在跑
            let _ = dlna_emit.emit(
                "dlna://status",
                serde_json::json!({
                    "ok": null, // 特殊值：表示"启动中"，前端用琥珀色徽章
                    "msg": "DLNA 启动中…",
                }),
            );
            // 2) 整体 8s 兜底：dlna_start 内部任何卡住（get_local_ip 无外网 / 端口被占 / 防火墙）都会超时退出
            tauri::async_runtime::spawn(async move {
                dlog!("[desktop-runtime] dlna spawn: entered");
                let result = tokio::time::timeout(
                    std::time::Duration::from_secs(8),
                    dlna::dlna_start(dlna_emit.clone(), Some(5001)),
                )
                .await;
                dlog!("[desktop-runtime] dlna spawn: finished, result.is_ok={}", result.is_ok());
                let payload = match result {
                    Ok(Ok(info)) => serde_json::json!({
                        "ok": true,
                        "port": info.port,
                        "uuid": info.uuid,
                        "msg": format!("DLNA 已启动 → http://*:{}/device-desc.xml", info.port),
                    }),
                    Ok(Err(e)) => {
                        dlog!("[desktop-runtime] dlna_start error: {e}");
                        serde_json::json!({ "ok": false, "error": e })
                    }
                    Err(_) => {
                        dlog!("[desktop-runtime] dlna_start TIMEOUT after 8s");
                        serde_json::json!({
                            "ok": false,
                            "error": "DLNA 启动 8s 超时（可能 1900/5001 端口被占、缺少多播路由、或防火墙拦截 UDP 239.255.255.250:1900）",
                        })
                    }
                };
                let _ = dlna_emit.emit("dlna://status", payload);
            });

            // ========== 回环流式媒体代理（已停用） ==========
            // 抖音投屏 URL（ott_cast，jump_ttl=1）是 302 一次性签名调度链接，<video> 直连
            // 可能加载失败。media_proxy（127.0.0.1:5200 带 douyin Referer 跟随 302 + 缓存
            // 稳定节点）可修复——但用户实测恢复后问题依旧，判定非代理根因（2026-08-27）。
            // 保持「不代理」（video 直连）以便对照 dev；media_proxy.rs/js 保留，如确认需要
            // 在此恢复 spawn + 注入即可。

            Ok(())
        })
        .manage(http_download::DownloadState::default())
        .invoke_handler(tauri::generate_handler![
            app_exit,
            dlna::dlna_start,
            dlna::dlna_stop,
            dlna::dlna_status,
            dlna::dlna_report_position,
            dlna::dlna_send_remote_event,
            dlna::dlna_debug_log,
            dlna::get_dlna_name,
            dlna::set_dlna_name,
            proxy::proxy_http,
            http_download::http_download_open,
            http_download::http_download_read,
            http_download::http_download_close,
            // 桌面端 WebDAV 服务（快应用投屏收包的 PC 实现）+ 落盘文件读取
            webdav::webdav_start,
            webdav::webdav_stop,
            webdav::webdav_info,
            webdav::es_read_file_base64,
            webdav::es_list_files,
            // 桌面端「自起 HTTP 服务」：补 Android 插件 com.quicktvui.plugin.endpoint
            // （留言板 host 模式 / 大屏接手机，缺了它桌面端永远离线且没有二维码）
            endpoint::endpoint_start,
            endpoint::endpoint_stop,
            endpoint::endpoint_info,
            endpoint::endpoint_reply,
            // 手机手柄 UDP 5991：VES 快应用的 PadModule 在桌面端的等价物（协议完全一致）
            pad::pad_start,
            pad::pad_stats,
            // 浮层快通道（9 字段零计算）：与插件 `PadModule.padHud()` 同形，
            // `pad-hud-fields.ts::applyHudFields` 两端共用一份解析
            pad::pad_hud,
            pad::pad_target,
            pad::pad_stop,
            pad::pad_reset,
            // 手机 → 桌面壳 卡带推送 UDP 5992：plugin-wasm 的 RomModule 在桌面端的等价物
            // （手机端已改成只走 UDP 5992，没有它桌面端一盘卡带都投不进来）
            rom::rom_start,
            rom::rom_stats,
            rom::rom_stop,
            rom::rom_list,
            rom::rom_load,
            rom::rom_delete
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
