# mac-control-mcp

[English](README.md) | 繁體中文

**最簡單的方式：**[下載 MacControl.app](https://github.com/rudinyu/mac-control-mcp/releases/latest)，它會幫你安裝並連接所有東西。說明見 [docs/APP.zh-TW.md](docs/APP.zh-TW.md)。

**指南：**[MacControl.app](docs/APP.zh-TW.md) · [從原始碼安裝](docs/INSTALL.zh-TW.md) · [使用說明與工具參考](docs/USAGE.zh-TW.md) · [瀏覽器 DOM 控制](docs/BROWSER_CONTROL.zh-TW.md) · [mac-exec：在 sandbox 裡執行指令和處理檔案](docs/EXEC.zh-TW.md)

[背景操作功能計畫](docs/COMPUTER_USE_FEATURE_PLAN.zh-TW.md)

這是一個在你自己的 Mac 上執行的 MCP 伺服器，讓這台 Mac 上的 Claude Desktop、Claude Code 或 Codex 使用 macOS 的截圖、輔助使用、鍵盤、滑鼠與螢幕錄影功能。它只透過標準輸入／輸出與 MCP 主程式通信，mac-control 沒有網路監聽埠，也不提供任意 shell 指令。

這個 repo 另外還有 **mac-exec**，是一個獨立的 MCP 伺服器，預設在隔離的 Docker 容器裡執行指令和處理檔案。見 [docs/EXEC.zh-TW.md](docs/EXEC.zh-TW.md)。

## 功能

| 工具 | 功能 |
| --- | --- |
| `mac_status` | 查看顯示器、前景 App 和權限狀態 |
| `mac_list_apps` | 列出執行中的 App，包含目前沒有視窗的 App |
| `mac_launch_app` | 依 bundle ID 開啟已安裝的 App |
| `mac_curtain_status` | 回報 MacControl.app 蓋在所有顯示器上的本機螢幕簾幕狀態（見 [docs/USAGE.zh-TW.md](docs/USAGE.zh-TW.md#mac_curtain_status)） |
| `mac_curtain_enable` | 請 MacControl.app 遮住所有顯示器，不會鎖定 macOS；仍可使用支援的 App 輔助使用操作，只能在本機按住 Esc 兩秒，或按 Control-Option-Command-F12 恢復畫面 |
| `mac_request_control_return` | 在對話裡問你是否結束暫停，要先由你開啟（見 [docs/USAGE.zh-TW.md](docs/USAGE.zh-TW.md#在對話裡交還控制權)） |
| `mac_request_screen_recording` | 觸發 macOS 螢幕錄製權限提示 |
| `mac_screenshot` | 擷取顯示器或單一背景視窗，回傳 JPEG |
| `mac_screenshot_markup` | 回傳加上不透明遮蔽的標註 PNG，並在本機執行 Apple Vision OCR |
| `mac_computer_use` | AX 無法操作時，用截圖定位並操作滑鼠和鍵盤，每個動作都回傳新畫面 |
| `mac_ui_tree` | 讀取前景 App（或用 `app` 指定的 App）的輔助使用元素，遮蔽密碼欄位內容 |
| `mac_prepare_web_accessibility` | 要求指定的執行中 App 提供網頁控制項，並讀回 AX 樹 |
| `mac_find` | 依角色和文字搜尋 App 的視窗，回傳 ref |
| `mac_wait` | 等到符合的元素出現或消失 |
| `mac_ax_action` | 依 ref 操作指定的輔助使用元素。App 處理動作時可能自行切到前景 |
| `mac_window` | 列出視窗，以及聚焦、移動、調整大小、最小化或還原視窗 |
| `mac_mouse` | 移動、點擊、雙擊、右鍵點擊、拖曳 |
| `mac_scroll` | 垂直或水平捲動 |
| `mac_type_text` | 暫時放入文字並模擬 Command-V，輸入 Unicode 文字後還原剪貼簿 |
| `mac_key` | 按 Enter、方向鍵、字母鍵及 Command 等組合鍵 |
| `mac_record_start` / `mac_record_status` / `mac_record_stop` | 錄製主螢幕影片到本機 MOV 檔，單次最長 120 秒 |

如果 AX 無法操作畫面上的控制項，請以目標 `app` 和 `action: "screenshot"` 呼叫 `mac_computer_use`。從截圖找出控制項，將這張圖的 ID 和座標傳給點擊動作，再看回傳的新圖，確認欄位後才打字或按 Enter。預設在背景操作。[依截圖操作滑鼠與鍵盤](docs/USAGE.zh-TW.md#mac_computer_use)

Chrome 和 Electron App 有時要等 `mac_prepare_web_accessibility` 要求網頁輔助使用支援，才會提供更多控制項。[各 App 的操作方式](docs/USAGE.zh-TW.md#app-相容性)

MacControl.app 將錄影存到 `~/Movies/MacControl/`，從原始碼建置時則存到 `.build/recordings/`。錄影工具會回傳本機檔案路徑，只錄製影像。

請用 App 名稱或 bundle ID 指定操作目標，例如 `TextEdit` 或 `com.apple.TextEdit`。要在繼續使用其他 App 時查看目標，可呼叫 `mac_ui_tree`，或在 `mac_screenshot` 加上 `background: true` 擷取目標視窗。前景滑鼠操作會核對截圖、視窗位置和點位所屬的 App。`mac_scroll` 也會確認游標下方的 App。

iTerm2 等終端機在輔助使用文字裡用 NUL 為寬字元補位，也用它表示空白格。mac-control 會移除寬字元後的補位，將其他 NUL 轉成空格，並去除行尾空白。

`mac_ui_tree`、`mac_find` 和 `mac_wait` 會給每個可以操作的元素一個 `ref`（例如 `k3f9q2.12`），並列出它支援的動作。句點前面的部分是快照 ID，重新讀取時不會改變，所以再次讀到的元素沿用原本的 ref；它是隨機產生的，所以 mac-control 重新啟動前留下的 ref 會被拒絕，不會誤指到別的元素。`mac_ax_action` 透過輔助使用直接操作那個元素。視窗很大時，先用較小的 `max_depth` 讀 `mac_ui_tree`，再把 ref 當作 `root` 往下讀，或改用 `mac_find`。元素消失、App 結束或重新開啟，或該 App 的快照發出 5000 個 ref 之後，ref 就失效；這時工具不會送出任何動作，並要求重新讀取 `mac_ui_tree`。如果指定 `app`，必須是 ref 所屬的 App。動作送出後，只要元素上有狀態可讀，`mac_ax_action` 就會讀回確認，結果會說明是否已確認（`verified`），並列出動作開啟或關閉的選單、工作表、對話框、彈出框、面板或視窗，附上 ref。

`mac_type_text` 會短暫使用系統剪貼簿，再還原原有內容；如果在貼上期間其他程式更新了剪貼簿，它不會覆寫該更新。超過 40 MB 或無法完整保存的剪貼簿內容會讓輸入取消。這比直接送 Unicode 鍵盤事件更能配合目前的注音輸入法與各 App 文字欄位。

## 建置與測試

需要已安裝 Xcode Command Line Tools 的 macOS、Swift，以及 Python 3。

```sh
sh scripts/ci.sh
```

這會編譯 `.build/mac-control-mcp` 和 `.build/terminal-text-tests`，執行終端機文字清理的單元測試，以及不操作桌面的 MCP 協定測試。測試只在 Mac 上執行，不在 GitHub Actions 上執行。

若要在每次 commit 前自動跑同樣的檢查，clone 之後執行一次以下命令，啟用專案的 Git hook：

```sh
git config core.hooksPath .githooks
```

這個 hook 只需要上面列的工具。如果有安裝 `codex-precommit-check` 和 `claude` CLI，它會另外執行 Claude code review；沒有安裝就略過。要在某次 commit 略過 review，可設定 `CODEX_SKIP_REVIEW=1`。

## 連接 Claude Code 與 Codex

代理設定含有這份 clone 的絕對路徑，所以不放進 repo，請勿 commit。clone 之後執行以下命令產生：

```sh
sh scripts/init-agents.sh
```

它會依照 [`examples/`](examples/) 裡的範本，在專案根目錄產生下列檔案，並自動填入你的 clone 路徑。已存在的檔案會保留，加上 `--force` 才會覆蓋。

| 檔案 | 給誰用 | 範本 |
| --- | --- | --- |
| `.mcp.json` | Claude Code：為這個專案啟動 MCP 伺服器 | [`examples/mcp.json`](examples/mcp.json) |
| `CLAUDE.md` | Claude Code：告訴它使用 mac-control 及使用方式 | [`examples/CLAUDE.md`](examples/CLAUDE.md) |
| `.codex/config.toml` | Codex：為這個專案啟動 MCP 伺服器 | [`examples/codex/config.toml`](examples/codex/config.toml) |
| `AGENTS.md` | Codex：告訴它使用 mac-control 及使用方式 | [`examples/AGENTS.md`](examples/AGENTS.md) |

只有兩個 MCP 設定檔是必要的；`CLAUDE.md` 和 `AGENTS.md` 是選用的說明。兩個 MCP 設定檔都會啟動 `scripts/run-server.sh`，這個腳本會在程式缺少或源碼更新時重新編譯。`init-agents.sh` 也會印出 Claude Desktop 要用的設定（範本：[`examples/claude_desktop_config.json`](examples/claude_desktop_config.json)）。那個設定檔裡還有你其他的 server，所以請自行把它加進 `~/Library/Application Support/Claude/claude_desktop_config.json` 的 `mcpServers`，然後完全結束 Claude 再重開。

1. 在本專案目錄開始一個**新的本機** Claude Code 或 Codex 工作階段。
2. Claude Code 首次載入專案 MCP 時，請在它自己的介面中檢查並核准。Codex 需要信任此專案，才會載入 `.codex/config.toml`。
3. 在代理的 MCP 清單中確認 `mac-control` / `mac_control` 已連線，先呼叫 `mac_status`。
4. 對代理說明任務，例如：「用 mac-control 讀取目前畫面，點開 Finder，然後錄製 10 秒操作影片。」

若只想在新的終端機 Codex CLI 工作階段測試這份 clone，不改使用者層級的 MCP 設定，請執行 `sh scripts/init-agents.sh`，再從 repo 根目錄啟動 `codex`。依提示信任此專案後，Codex 會使用產生的專案層級 `.codex/config.toml`。

這份設定只作用於此專案。若要在所有專案使用，可以把相同的本機 stdio 啟動命令加入使用者層級的 MCP 設定；不要同時保留相同名稱的重複設定。

若你想在其他專案也使用，在那些專案中自行執行以下命令即可（路徑換成你的 clone 位置）。這會變更各工具的使用者層級設定，本專案的設定檔不會自動幫你變更：

```sh
codex mcp add mac_control -- /bin/sh /path/to/mac-control-mcp/scripts/run-server.sh
claude mcp add --scope user --transport stdio mac-control -- /bin/sh /path/to/mac-control-mcp/scripts/run-server.sh
```

本專案的建置程序不會執行 Claude CLI；上方第二行只供你自行選用。

## macOS 權限

`mac_status` 會顯示 `screen_recording` 和 `accessibility`。若螢幕錄製未授權，請呼叫 `mac_request_screen_recording`，並在 macOS 的提示或「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」中核准。鍵盤、滑鼠和輔助使用元素需要「系統設定 → 隱私權與安全性」中的對應權限：macOS 27 以前是「輔助使用」，macOS 27.0–27.2 是 Device Control and Data Access，macOS 27.3 起是 System & App Protection Override。若清單沒有列出負責的 App，請按「+」加入。使用 Claude Desktop 或 Codex App 時，兩個權限都要給伺服器本身（獨立安裝在 `~/Library/Application Support/MacControl/MacControlHelper.app` 的 MacControlHelper.app）；在終端機裡使用時，則給終端機 App。macOS 可能要求重啟 Claude Code、Codex 或其宿主程式後權限才生效。

伺服器需要在**已登入的 Mac 桌面工作階段**執行。CI 和某些沙盒環境沒有圖形顯示器，因此測試只驗證 MCP 協定和輸入檢查，不會實際點擊或錄影。螢幕截圖及錄影會把畫面內容交給代理；請先關閉你不想分享的私人視窗。

MacControl App 也有本機截圖編輯器：按 **Control-Option-Command-5**，或從選單列選 **Capture Screenshot…**。可儲存或複製最終 PNG，也能複製本機 OCR 文字。第一次擷取時，MacControl.app 會要求自己的螢幕錄製權限，與 MCP 伺服器的權限分開。

## 操作方式

先呼叫 `mac_status`。送出按鍵或操作控制項後，用 `mac_wait`、讀回輔助使用元素，或再截一張圖，確認預期結果。

錄影範例：呼叫 `mac_record_start` 並傳入 `{"duration_seconds":10}`，保存回傳的 `recording_id`；之後用 `mac_record_status` 查詢。狀態為 `ready` 時會回傳 MOV 檔絕對路徑。要提前結束可呼叫 `mac_record_stop`。若 macOS 尚未授權，錄影工具會回報缺少權限。
