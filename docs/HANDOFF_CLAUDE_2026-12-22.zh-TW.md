# mac-control-mcp 交接給 Claude

最後更新：2026-12-22

## 交接範圍

工作目錄是 `/Users/rudin_yu/codexworkspace/mac-control-mcp`。請先讀本 repo 的 `AGENTS.md`（若 checkout 沒有此檔，遵守使用者在工作串提供的全域指示）、[電腦操作功能計畫](COMPUTER_USE_FEATURE_PLAN.zh-TW.md) 和[實機驗收案例](REAL_DEVICE_ACCEPTANCE_CASES.zh-TW.md)。功能計畫和驗收文件是後續工作清單的依據；先核對實際 checkout、branch 和 `git status`，不要假設舊交接或本文件所列狀態仍是最新。

## 已完成的這個切片

使用者回報「codex-mcp-client is using Desktop」通知長時間遮住畫面。根因是 Helper 的操作提示用 AppKit panel 顯示，雖有 1.8 秒自動消失排程，但 MCP 同步呼叫佔住主執行緒時，主佇列上的計時器不能準時執行。

此切片移除 Helper-owned panel。Helper 在 `tools/call` 期間只保留 owner-only active-operation 登記及 heartbeat；MacControl.app 讀取同一 registry，以既有選單列圖示旁的橘點表示至少一筆有效登記。所有操作登記退休後，橘點應熄滅。`OperationPromptTests` 加入不需要 window ID 的登記、聚合計數及退休測試。版本更新為 **0.128.16／build 248**。

改動涉及 `Sources/MacControl/OperationPromptPresenter.swift`、`Sources/Shared/OperationPrompt.swift`、`Sources/MacControl/MacControl.swift`、`tests/OperationPromptTests.swift`、兩個 Python source-contract 測試、兩份功能／驗收文件、繁中 localization，以及 `App/Info.plist`／`App/HelperInfo.plist`。不要恢復舊 panel 或其文案。

## 驗證與交付狀態

- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh`：在隔離 snapshot 的 host-permitted context **PASS，exit 0**。一般 sandbox 首次遇到 Xcode SwiftUI macro/plugin sandbox failure；相同 toolchain 與命令重跑通過。MCP protocol 有 1 個 class 因 paused handoff 跳過；Docker 相關 8 項因本機 Docker／sandbox image 不可用跳過；opt-in GUI case 沒有執行。此為本機 CI，沒有觸發 GitHub Actions。
- 簽章版 `scripts/build-app.sh --sign`：在唯一 `/private/tmp` 快照以 Developer ID 成功建出 universal app，版本 0.128.16。編譯有既有 Swift warnings。
- 公證：**BLOCKED，沒有成功提交 Apple，也沒有 submission ID 或 DMG。**repo `scripts/notarize.sh` 使用 profile `maccontrol`，`xcrun notarytool submit` 在提交前回報 `No Keychain password item found for profile: maccontrol`。當時 active user 是 `rudin_yu`，default/search keychain 為 `~/Library/Keychains/login.keychain-db`。共用 notarization 設定檢查選到 API-key auth，但 repo 指示要求使用 Keychain profile；沒有使用 API-key fallback、沒有更改 Keychain 或權限。
- 新 build **沒有安裝**，也沒有停止正在執行的 MacControl／Helper。最後一次相關診斷曾顯示已安裝 Helper 為 0.128.15／build 247；此狀態需重新查證。操作提示的選單列橘點與 Helper 不再建立浮層，仍需要一般解鎖桌面的 synthetic fixture 驗收。最近 `mac_window list` 因 handoff paused 被拒絕，所以沒有進行 live GUI 驗收。
- repo 原有 `.build/` 約 31 GB；另有 `.DS_Store`、`clients/__pycache__/`、`tests/__pycache__/`。都不是本切片的輸出，必須保留，不可清理或覆寫。

## Claude 接手時的規則

1. 先確認這個切片的 PR／merge 和目前 main 狀態；不要重做已合併的 panel 移除。每個後續小功能完成後，先跑本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh`，再按使用者既有指示開 PR、commit、push、合併到 main，並刪除合併後的 feature branch。
2. 不要在 GitHub 上啟動 workflow CI。commit subject 使用 repo 現行的 `[skip ci]` 標記；本機 CI 結果要記清楚。
3. Safari 不在範圍。不要操作 LINE／WeChat 真實對話、真實訊息、個人檔案或剪貼簿；用 synthetic fixture 完成能離線完成的測試。實機驗收放最後，並遵守當下 handoff 狀態與 idle/preflight 規則。
4. 操作 PROMPT-01 live fixture 前先重新檢查桌面狀態。使用兩個隔離 synthetic MCP client／Helper 和 fixture app，驗證橘點亮起、並行登記期間維持亮起、最後登記退休後熄滅、沒有浮層、前景 App 與游標不變。不得用真實聊天 App 代替 fixture。
5. 公證前先由使用者修復／提供可用的 `maccontrol` Keychain profile，再用 repo 原有簽章／公證流程。不要建立或搬動憑證、改 ACL、改用 API-key auth，或為了測憑證而提交 Apple。沒有 profile 時可繼續不依賴公證的程式工作，但不能稱為 notarized release。
6. 後續 known issue 依功能計畫判定。至少包括舊版 Helper 不遞增 generation、需升級並重啟所有 Helper 才能涵蓋的 SESSION-01 stale-observation 邊界，以及外部 agent loop 不能由 MacControl 自動續接的 HANDOFF-01 限制；不要把它們寫成已完成或拿合成測試宣稱實機通過。
