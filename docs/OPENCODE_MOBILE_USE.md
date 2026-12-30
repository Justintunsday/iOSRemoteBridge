# OpenCode CLI 的 mobile-use 服務

在同一部已越獄的 iPhone 上，主分支的 Windows 或 iOS 檢視器和 OpenCode
可以同時連線。OpenCode 預設用 `7444`，有自己的配對、憑證、LaunchDaemon、
SpringBoard 程式庫和 Unix socket。它按需擷取原始直向 JPEG。主分支的 H.264
檢視會話有獨立的生命週期。兩邊共享實體畫面和輸入焦點，請交替操作。

## 安裝及配對

1. 使用本分支的 `build-ios` 工作流程產物
   `ios-opencode-mobile-use-rootless-deb`。亦可在裝好 Theos 和 iPhoneOS SDK
   的 macOS 上執行 `gmake -C ios package FINALPACKAGE=1`。
2. 從本分支工作樹產生配對。若手機已有服務使用 `7444`，以
   `--port` 選擇另一個空閒連線埠。

   ```powershell
   py -3 -S tools/provision.py --host IPHONE_WIFI_ADDRESS
   ```

3. 用既有 SSH 將分支的 `.deb`、`device-config.json` 和 `server.p12` 傳到手機
   的私人暫存目錄。保留客戶端的 `credentials/opencode-mobile-use/client-config.json`
   供 OpenCode 使用。在手機的暫存目錄執行：

   ```sh
   sudo dpkg -i ./io.github.justintunsday.iosremotebridge.opencode_*.deb
   state=/var/mobile/Library/iOSRemoteBridgeOpenCode
   sudo install -o mobile -g mobile -m 600 device-config.json server.p12 "$state/"
   # RootHide (iOS 26 / iphoneos-arm64e):
   sudo launchctl bootstrap system "$(jbroot /Library/LaunchDaemons/io.github.justintunsday.iosremotebridge.opencode.plist)"
   # Dopamine Rootless (iOS 16.1.1 / iphoneos-arm64):
   sudo launchctl bootstrap system /var/jb/Library/LaunchDaemons/io.github.justintunsday.iosremotebridge.opencode.plist
   ```

4. 安裝或更新 SpringBoard 程式庫後需 respring 載入新版本。這一步會短暫中斷手機上已有的遠控連線。
   載入後，平常可以獨立啟停 OpenCode 的 LaunchDaemon。

## 設定 OpenCode v2

在獨立工作樹執行。設定檔只寫入目前的 OpenCode 專案。以下命令啟用輸入，
只需觀看時可省略 `--control`。

```powershell
py -3 -S -m automation.opencode --config credentials/opencode-mobile-use/client-config.json --control --apply
opencode mcp list
opencode
```

若專案已有 `opencode.json` 或 `opencode.jsonc`，省略 `--apply`，
將輸出的設定合併到該專案。全域的模型和 provider 設定仍可供此專案使用。
這份設定會讓此專案的 `iosremote` 指向分支的配對。OpenCode 會讀取本分支的
`mobile-use` skill。輸入 `@mobile-use` 可指定使用它。
[OpenCode 技能文件](https://opencode.ai/docs/skills/) · [OpenCode MCP 文件](https://opencode.ai/docs/mcp-servers/)

手機上的 OpenCode 也可使用同一套流程。Python 3.9+ 無需 pip 套件。
從 `$(jbroot /usr/lib/iosremotebridge-opencode)`（RootHide）或 `/var/jb/usr/lib/iosremotebridge-opencode`（Rootless）執行
`python3 -S -m automation.opencode`，以 `--project` 指向實際使用的 OpenCode
專案目錄，`--config` 指向手機上私人存放的客戶端配對檔。路徑使用絕對值；
若需本機回環連線（`127.0.0.1`），請以 `--allow-loopback-tls` 產生配對或以 `--bind-loopback` 啟動守護程式，詳見 `docs/IOS26_ROOTHIDE_PORT.md`。

## 畫面觀測碼

`get_device_info` 回傳 `observation_supported: true` 時，`get_screen_frame` 的
JPEG 搭配設備端產生的 16 位小寫十六進位版本。畫面像素在取樣時若有變化，版本就會遞增。
MCP 將版本放在圖片後的 JSON 文字區塊 `{"observation":"..."}`。

可把畫面版本傳給 `tap`、`double_tap`、`long_press`、`swipe`、`insert_text`
和 `type_text`。SpringBoard 會在執行輸入前再次取樣。若版本過期，工具回傳
`stale_observation`，此時請重新截圖並確認目標。取樣發生在截圖與帶觀測碼的輸入前，
兩次取樣之間出現又消失的變化可能不會被記錄。參數仍為可選，舊設備沿用客戶端的 JPEG 雜湊。

設備宣告 `observation_wait_supported: true` 時，`tap` 和 `swipe` 可以同時帶
`observation` 和 `wait_for_observation_ms`（1–2000）。設備只在有效期限內重新拍到
與原圖逐像素完全相同的畫面後執行一次。觀測已被更新、會話結束或裝置鎖定時會取消等待。

設備宣告 `snapshot_revalidation: true` 時，MCP 會在同一連線中帶上最近收到的版本。
設備仍會重新擷取並核對整張畫面。確認版本一致時，MCP 重用上一張 JPEG，並照常回傳完整的圖片與觀測碼。

支援 `binary_snapshot` 的設備可直接在 IRB1 回應中傳送 JPEG。MCP 和 Python API
繼續使用原有的圖片格式，舊客戶端可以照常取得 Base64 JSON 回應。
在配對手機的原始碼目錄執行 `python3 -m tools.profile_mobile_use --config PAIRING` 可量測擷取、逐像素核對、
編碼和回應傳輸。腳本需要設備與客戶端共用同一個單調時鐘。

## 驗證與停止

- 保持主分支檢視器在播放。OpenCode 呼叫 `get_device_info` 應回報
  `service: opencode-mobile-use`，`get_screen_frame` 應可在支援圖片的模型看到 JPEG。
  以 `disconnect` 結束 OpenCode 會話後，確認檢視器仍在播放。
- 若 `touch_ready` 為 `false`，請先在已解鎖的螢幕觸碰一下，再讀取狀態。
  文字輸入需確認 `literal_text_ready` 和畫面上的焦點。
- `opencode mcp list` 只驗證 MCP 初始化和工具目錄。可在
  `/var/mobile/Library/iOSRemoteBridgeOpenCode` 查看
  `daemon.log` 和 `bridge-status.json`（舊版 Rootless 升級未遷移時仍自動相容讀取舊路徑）。OpenCode 服務是一個端點一個會話。
- 在手機執行 `sudo launchctl bootout system/io.github.justintunsday.iosremotebridge.opencode`
  可只停止 OpenCode 服務。移除其套件用
  `sudo dpkg -r io.github.justintunsday.iosremotebridge.opencode`。
