# iOS 26.6.2 / RootHide（`iphoneos-arm64e`）移植与 vPhone 一次性验收指南

> **当前验证状态：`BUILD_PASSED (UNVERIFIED ON DEVICE)`**
>
> 在真实 vPhone iOS 26.6.2（预期 Build `23G90`）或实体设备完成实测前，任何截屏、HID 输入、文本注入与 SpringBoard 注入能力均**不得**标记为 `VPHONE_VERIFIED` 或 `DEVICE_VERIFIED`。

## 1. 移植基线与兼容目标

- **基线分支**：`codex/device-observation`（commit `6e83c04`）
- **移植分支**：`port/ios26-roothide`
- **主目标**：RootHide / iOS 26.6.2（运行期实测 Build，预期 `23G90`）/ vPhone / `iphoneos-arm64e`
- **兼容目标**：Dopamine Rootless / iOS 16.1.1 (`20B101`) / `iphoneos-arm64`（保持零回归）
- **上游协议兼容**：100% 保持 24 字节大端 `IRB1` 线协议、TLS 1.2+ DER SHA-256 Pinning、`IRB_AUTH` 令牌鉴权、锁屏 fail-closed、`IRB_BINARY_JPEG=2`、`observation_supported`、`snapshot_revalidation`、`observation_wait_supported`、`stale_observation`、`frontmostBundleID`、`launch_app` 与 `insert_text`（<= 1024 UTF-16 code units），直接兼容 `Justintunsday/personal-agent-ios`（`IRB1WireCodec.swift` / `VisualObservationGuard.swift`）。

## 2. 双方案构建与路径架构

构建系统使用 **`roothide/theos`**，通过 `THEOS_PACKAGE_SCHEME` 区分两种产物：

| 方案 | 构建命令 | Debian 架构 | 包内路径前缀 | LaunchDaemon `ProgramArguments` |
| --- | --- | --- | --- | --- |
| `roothide` | `gmake -C ios package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide` | `iphoneos-arm64e` | 无（严禁包含 `var/jb/`） | `/usr/bin/iosremotebridge-opencoded` |
| `rootless` | `gmake -C ios package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless` | `iphoneos-arm64` | `/var/jb` | `/var/jb/usr/bin/iosremotebridge-opencoded` |

### 统一状态目录与动态路径解析
- **统一运行状态与日志目录**：`/var/mobile/Library/iOSRemoteBridgeOpenCode`（权限 `0700`，属主 `mobile:mobile`）。该路径在 RootHide 与 Rootless 的真实 rootfs 上均有效；`postinst` 在 RootHide `vroot` 环境下自动通过 `rootfs /var/mobile/Library/iOSRemoteBridgeOpenCode` 操作真实路径。
- **旧版 Rootless 升级兼容**：若 `/var/mobile/Library/iOSRemoteBridgeOpenCode/device-config.json` 尚不存在，且运行期检测到 `rootless` 根路径下的旧配置 `<jbroot>/var/mobile/Library/iOSRemoteBridgeOpenCode/device-config.json`，守护进程与 SpringBoard Bridge 会自动回退读取旧路径，确保既有 iOS 16.1.1 设备平滑升级。
- **ObjC 动态解析顺序**（`ios/common/IRBCommon.h`）：
  1. 弱链接 `libroothide` 的 `jbroot("/")`
  2. `dlsym` 解析 `jbroot` / `libroot_get_jbroot_prefix()` / `libroot_dyn_get_jbroot_prefix()`
  3. 当前 Mach-O 所在目录的 `.jbroot` 软链（`dladdr` + `realpath`）
  4. 扫描 `/var/containers/Bundle/Application/.jbroot-<hex>`
  5. 回退检查 `/var/jb`
- **Python 动态解析顺序**（`automation/paths.py`）：
  1. `jbroot /` CLI
  2. 向上查找 `.jbroot` 软链
  3. 扫描 `/var/containers/Bundle/Application/.jbroot-<hex>`
  4. 回退检查 `/var/jb`

## 3. 安全边界与 Entitlements 审计

### 守护进程非 root 与最小权限
- LaunchDaemon 严格维持 `UserName=mobile`、`GroupName=mobile`（UID 501）、`Umask=63`（`077`）。
- `ios/daemon/entitlements.plist` 仅包含两项最小权限：
  ```xml
  <key>platform-application</key><true/>
  <key>com.apple.private.security.container-required</key><false/>
  ```
- **`platform-application` 安全边界说明**：
  - 允许 `iosremotebridge-opencoded` 以 UID `501`（`mobile`）作为非容器化平台工具读取 `/var/mobile/Library/iOSRemoteBridgeOpenCode` 中的 `0600` 配对凭据、创建同 UID 的 `AF_UNIX` 套接字 `bridge.sock`（校验 `getpeereid` 仅接受同 UID 进程），并启动 `Network.framework` TLS 监听器。
  - **刻意未授予** `com.apple.hid.manager.user-access-device`、`task_for_pid-allow`、`com.apple.private.security.storage.AppBundles`、`com.apple.private.security.storage.AppDataContainers` 或 `com.apple.private.security.no-sandbox`。
  - **实机观察点**：若 vPhone iOS 26.6.2 在以 `mobile` 运行守护进程时于系统日志出现 `Sandbox: iosremotebridge-opencoded(...) deny(1) file-read-data /var/mobile/Library/iOSRemoteBridgeOpenCode` 或 `network-bind`，说明 RootHide 默认沙盒配置拦截了未带 `no-sandbox` 的二进制；届时应根据具体 `Sandbox: deny` 日志决定最小必要放行策略，不得盲目扩大权限。

### 安全本地回环 TLS 模式（面向同机 `personal-agent-ios`）
- **默认策略不变**：未显式开启回环选项时，守护进程保持仅绑定 `nw_interface_type_wifi`（`0.0.0.0:7444`）。
- **显式开启方式**（二选一或组合）：
  - 在 `device-config.json` 中设置 `"allow_loopback_tls": true`（允许 Wi-Fi + `127.0.0.1`，禁止蜂窝/有线/其他接口），或 `"loopback_only": true`（仅绑定 `127.0.0.1`）；
  - 或启动时传入 `--bind-loopback` / `--loopback-only`。
- **完整安全门禁**：回环连接与 Wi-Fi 连接共享同一条 `acceptNetwork:` -> TLS 1.2+ 服务端身份证书（客户端强制 DER SHA-256 Pinning）-> `IRB_AUTH` 恒定时间 SHA-256 令牌校验 -> SpringBoard `IRB_START` 锁屏 fail-closed 拦截路径，**绝不提供明文或免鉴权后门**。

## 4. iOS 26 需实机验证的高风险私有 API 清单

`IRBOpenCodeSpringBoard.dylib` 已对下表全部私有符号与类增加了运行期 `dlopen`/`dlsym`/`NSClassFromString`/`respondsToSelector:` 及 `@try/@catch` 护栏；缺失时不会导致 SpringBoard 崩溃或进入安全模式，而是通过 `get_device_info` 与 `--probe` 诚实上报降级能力字段：

| 子系统 | 依赖的私有框架 / 类 / 符号 | iOS 26 潜在风险 | 缺失时的优雅降级行为 |
| --- | --- | --- | --- |
| 屏幕按需捕获 | `QuartzCore`: `CARenderServerRenderDisplay`、`CADisplay.mainDisplay.name`、`CVPixelBufferGetIOSurface`、`UIScreen.mainScreen.nativeBounds` | 符号移除/签名变更、IOSurface 权限收紧或黑屏（安全图层/虚拟显示） | `observation_supported=false`、`snapshot_revalidation=false`、`binary_snapshot=false`、`observation_wait_supported=false`，`get_screen_frame` 返回明确错误，不崩溃 |
| 触控与物理按键 HID | `IOKit`: `IOHIDEventSystemClientCreate`、`DispatchEvent`、`CreateDigitizerEvent`、`CreateDigitizerFingerEvent`、`CreateKeyboardEvent`、`SetSenderID`、`GetSenderID`、`ScheduleWithRunLoop`、`RegisterEventCallback`；`BackBoardServices`: `BKSHIDEventSetDigitizerInfo`（只读探测） | `IOHIDEvent` 结构字段偏移变动、senderID 校验变化、SpringBoard 权限拦截 | `input_supported=false`、`input_allowed=false`，诊断字段逐符号上报缺失项 |
| 直接文本输入 | `IOKit`: `IOHIDEventCreateUnicodeEvent`（UTF-16LE） | 符号移除或 iOS 26 文本焦点管线忽略合成 Unicode 事件 | `direct_text_supported=false`，`insert_text` 返回错误且绝不静默回退到键盘扫描码 |
| 锁屏状态检测 | `SBLockScreenManager` (`sharedInstanceIfExists` / `sharedInstance` / `isUILocked`) | 类名或 selector 改名 | **严格 fail-closed**：`lock_detection_supported=false`，`locked=true`，拒绝启动任何会话 |
| 前台应用检测与启动 | `UIApplication._accessibilityFrontMostApplication`、`LSApplicationWorkspace.openApplicationWithBundleIdentifier:configuration:completionHandler:`、`FBSSystemService.openApplication:options:withResult:` | SpringBoard 前台 API 或应用启动器 selector 变更 | 自动优先 `LSApplicationWorkspace`，缺失时回退 `FBSSystemService`；均不可用时上报 `launch_app_supported=false` |

## 5. vPhone iOS 26.6.2 一次性验收步骤

### 第 1 步：核对架构并安装 `iphoneos-arm64e.deb`
```sh
dpkg --print-architecture
# 预期输出: iphoneos-arm64e

sudo dpkg -i ./io.github.justintunsday.iosremotebridge.opencode_*_iphoneos-arm64e.deb
```

### 第 2 步：生成并安装配对凭据（推荐同机验证启用回环 TLS）
在开发机或手机工作树生成独立配对：
```sh
# 同机 personal-agent-ios / vPhone 本地验收（127.0.0.1 + TLS Pinning + IRB_AUTH）
python3 -S tools/provision.py --host 127.0.0.1 --allow-loopback-tls --output /tmp/opencode-pairing

# 安装到统一状态目录（严禁使用 /var/jb/var/mobile）
state=/var/mobile/Library/iOSRemoteBridgeOpenCode
sudo install -d -o mobile -g mobile -m 700 "$state"
sudo install -o mobile -g mobile -m 600 /tmp/opencode-pairing/device-config.json /tmp/opencode-pairing/server.p12 "$state/"
```

### 第 3 步：启动守护进程并 Respring，确认无白苹果/安全模式
```sh
sudo launchctl bootout system/io.github.justintunsday.iosremotebridge.opencode 2>/dev/null || true
sudo launchctl bootstrap system "$(jbroot /Library/LaunchDaemons/io.github.justintunsday.iosremotebridge.opencode.plist)"
sudo killall -9 SpringBoard
```
等待约 5–10 秒解锁设备后，检查 SpringBoard 进程及崩溃日志：
```sh
ps aux | grep -E 'SpringBoard|iosremotebridge-opencoded'
ls -lt /var/mobile/Library/Logs/CrashReporter/SpringBoard* 2>/dev/null | head -n 5
```

### 第 4 步：以 `mobile` 身份执行只读 `--probe` 自检
```sh
sudo -u mobile "$(jbroot /usr/bin/iosremotebridge-opencoded)" --probe
```
核对输出 JSON：
- `os.ios_version` 与 `os.ios_build`（预期 `26.6.2` / `23G90`）
- `process.uid == 501`、`process.is_mobile_uid == true`、`process.is_root == false`
- `bootstrap.scheme == "roothide"` 且 `bootstrap.jbroot` 为实际 `.jbroot-<hex>` 路径
- `paths.state_dir == "/var/mobile/Library/iOSRemoteBridgeOpenCode"` 且 `state_dir_secure == true`
- `springboard_bridge.daemon_connected == true` 且 `springboard_pid_alive == true`
- `springboard_bridge.capabilities` 各子能力真实状态

### 第 5 步：运行一键验收脚本并保存证据 JSON
在已解锁屏幕上（如需同时验证 `insert_text` 实机文本输入，请先点开备忘录等安全输入框并追加 `--live-text-test`）：
```sh
python3 -S scripts/vphone_verify_ios26.py \
  --config /tmp/opencode-pairing/client-config.json \
  --run-local-probe \
  --control \
  --output /tmp/vphone-ios26-evidence.json
```
如需额外验证锁屏 fail-closed：锁定屏幕后执行：
```sh
python3 -S scripts/vphone_verify_ios26.py \
  --config /tmp/opencode-pairing/client-config.json \
  --test-lock-reject \
  --output /tmp/vphone-ios26-lock-evidence.json
```

### 证据 JSON 输出模板
```json
{
  "schema_version": 1,
  "verification_status": "VERIFIED_ON_TARGET | PARTIAL_DEGRADED | FAILED | PROBE_ONLY",
  "timestamp_utc": "2026-12-30T00:00:00Z",
  "local_probe": {
    "dpkg_architecture": "iphoneos-arm64e",
    "daemon_probe": { "...": "output of iosremotebridge-opencoded --probe" }
  },
  "checks": {
    "tls_auth_and_device_info": { "passed": true, "ios": "26.6.2", "ios_build": "23G90", "frontmostBundleID": "com.apple.springboard" },
    "binary_snapshot": { "passed": true, "width": 1179, "height": 2556, "jpeg_bytes": 123456, "observation": "0000000000000001", "revalidation_ok": true },
    "stale_observation_guard": { "passed": true, "error": "stale_observation" },
    "valid_observation_noop_guard": { "passed": true, "state": "no_op" },
    "insert_text_boundary_reject": { "passed": true, "utf16_units_tested": 1025 },
    "insert_text_live_cjk_emoji": { "skipped": true },
    "lockscreen_fail_closed": { "skipped": true }
  }
}
```
