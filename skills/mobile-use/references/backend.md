# OpenCode mobile-use 後端

使用 OpenCode 版套件和它的私人配對檔。預設連線埠是 `7444`。
從原始碼工作樹或手機的 `$(jbroot /usr/lib/iosremotebridge-opencode)`（RootHide）／`/var/jb/usr/lib/iosremotebridge-opencode`（Rootless），
用 Python 3.9 或更新版本產生專案設定：

```sh
python3 -S -m automation.opencode --config /private/opencode/client-config.json --project /path/to/project --apply
```

需要控制時加入 `--control`。若專案已有 OpenCode 設定，省略 `--apply`
取得設定片段，再合併到該專案。重新開啟 OpenCode 後，用 `opencode mcp list`
確認 `iosremote`。實際呼叫裝置資訊和截圖即可分別核實 TLS 連線
及圖片傳遞。

連線失敗時核對 OpenCode 服務的連線埠、配對檔及手機鎖定狀態。若同一個
OpenCode 服務端點已有會話，請先釋放自己先前的會話。遇到憑證錯誤，
請核對 OpenCode 服務當初產生的配對檔。

使用支援圖片的模型，並保留 OpenCode 伺服器設定中的 `codemode: false`，
讓截圖以 MCP 的 JPEG 內容直接傳給模型。[OpenCode MCP 文件](https://opencode.ai/docs/mcp-servers/#permissions)
