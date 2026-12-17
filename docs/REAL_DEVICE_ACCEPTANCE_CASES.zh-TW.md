# Mac 實機驗收案例

本文件把[功能計畫](COMPUTER_USE_FEATURE_PLAN.zh-TW.md)中仍需在本機 Mac 驗收的項目整理成可執行案例。案例描述測試方法與目前可執行程度；它們不是通過紀錄。本文件建立時沒有執行任何真機案例。

## 狀態標籤

- **READY**：功能與測試入口已存在。只有滿足該案例列出的前置條件才可執行；此標籤不表示測試已通過。
- **BLOCKED**：功能或 runner 存在，但目前有已知環境、授權或 fixture 阻礙。阻礙排除前只記為 `SKIP`，不可把未執行解讀為通過或產品失敗。
- **NOT IMPLEMENTED**：功能或所需驗收介面尚未實作。不得以手動替代操作宣稱通過。
- **本次結果**：以下案例一律為 `NOT RUN`；正式執行時另記 `PASS`、`FAIL` 或 `SKIP` 和固定原因碼。

## 全案例安全條件

1. 全程只用合成視窗、fixture、無登入的本機測試網站，以及唯一的 `MACCONTROL-TEST-<nonce>` 標記；opt-in fixture runner 只可使用其明確內建的固定合成測試字串。不得向外部服務送測試資料、呼叫 OpenAI／Anthropic API，或使用真實使用者檔案。
2. LINE／WeChat 僅測既有搜尋欄。測試前確認欄位為空；只可暫時輸入測試標記並以 AX 讀回，清理前再次比對目前值。**不得按 Enter、Return、搜尋送出鈕、聊天送出鈕，不得發訊息、邀請、轉帳或撥打電話。**若搜尋頁面出現非測試資料，不保存畫面或內容並停止。
3. 權限或狀態必須在測試前已具備：缺少 Accessibility、Screen Recording、事件輸入授權，桌面鎖定、Screen Curtain 開啟或狀態不明時，一律 `SKIP`。不顯示權限提示、不改 TCC／系統設定、不重啟權限服務。
4. 實機操作前確認操作者可隨時接管桌面；若前景 App、游標、視窗／程序身分或測試標記不符預期，停止後續輸入。不得因結果不明而重送 click、Enter、拖曳、貼上或其他可能已送達的動作。
5. 測試期間不把截圖、OCR 原文、聊天內容、欄位值、URL/query、檔名／路徑、剪貼簿 payload、refs、screenshot IDs、browser/tab/window/process IDs 或原始錯誤寫入報告。影像只在本機記憶體內核對；測試輸出只保留下列允許的證據欄位。
6. GUI fixture 只能由其專用 opt-in runner 啟動，且應以唯一暫存 bundle ID 執行。離開時確認 fixture、MCP 子程序及暫存檔已清理；清理不明時標為 `FAIL: cleanup_unverified` 並保留路徑供操作者處理，不執行廣泛清理。

### 共用證據欄位

每次執行以固定 schema 保存：`case_id`、`result`、`reason_code`、UTC 時間、macOS 版本、MacControl app/server 版本、目標 App／瀏覽器版本（若適用）、fixture 版本、輸入路徑 enum、前置檢查布林值、capture method、影像寬高／座標空間、動作計數、readback／receiver 計數、`foreground_changed`、`pointer_moved`、`old_token_reused`、`cleanup_verified`。只加入該案列出的欄位。報告不得包含會還原測試內容或識別目標視窗的資料。

## 前置檢查與 LINE／WeChat

### ACC-PRE-01：登入桌面、TCC 與操作者安全檢查

- **狀態：READY；本次結果：SKIP（2026-12-17；`user_idle_not_confirmed`）。**
- **環境與前置條件：**登入中的一般使用者桌面；使用者明確確認桌面暫時閒置；有該專案最新本機 build 的 server。
- **操作步驟：**先呼叫 `mac_status`；檢查解鎖、Screen Curtain、display、Accessibility、Screen Recording、前景 App 與游標位置；等待短間隔後再讀一次狀態，確認前景及游標穩定。只讀取 `mac_diagnostics`，不呼叫會要求權限的工具。
- **通過／失敗判準：**所有必要狀態都有明確安全值且兩次前景／游標一致才可繼續；沒有產生輸入事件。狀態缺值、登入 session 不可見或任何授權缺失記 `SKIP`。
- **停止／安全條件：**不點系統設定、不觸發 TCC prompt。若狀態回報鎖定、簾幕非 off、前景為認證 App／System Settings 或桌面有人操作，立即停止。
- **證據欄位：**共用欄位中的 OS/server 版本、解鎖／curtain／display／TCC 布林值、前景與游標穩定布林值、reason code。

  **本次唯讀 preflight：**兩次 host `mac_status` 都回報 Accessibility 與 Screen Recording 已授權、螢幕解鎖、Screen Curtain 為 off、display 可用，前景與游標狀態穩定；host-permitted repo server 的 `mac_status` 亦回報相同桌面狀態。repo server 的唯讀 `mac_diagnostics` 回報 runtime `0.114.0`、TCC granted、ScreenCaptureKit／SkyLight 元件狀態為 `available`，但 `test_status=not_tested`；虛擬顯示器明確標為 `path_present_unverified`。它沒有提供 macOS 版本，安裝 Helper 版本仍未知。沒有擷取畫面、啟動 fixture 或送出輸入。操作者未明確確認桌面閒置，因此本案記為 `SKIP: user_idle_not_confirmed`。沒有變更 TCC 或系統設定。

### CHAT-LINE-01：LINE 搜尋欄背景 AX 寫入、讀回與清理

- **狀態：READY；本次結果：PARTIAL PASS（2026-12-17；直接 MacControl 工具探測，未執行列出的 harness）。**既有入口：[`tests/test_app_compatibility.py`](../tests/test_app_compatibility.py)、[LINE／WeChat 相容性 harness](APP_COMPATIBILITY_HARNESS.zh-TW.md)。
- **環境與前置條件：**ACC-PRE-01 通過；LINE 已由使用者開啟且留在背景；指定唯一主視窗；搜尋欄為空；能讀到 LINE 與 macOS 版本。
- **操作步驟：**以 `MACCONTROL_RUN_APP_COMPATIBILITY=1 python3 -B tests/test_app_compatibility.py line --route ax --window-state covered-same-space --mcp-server "$PWD/.build/mac-control-mcp"` 執行。確認 harness 唯一解析搜尋欄後，僅寫入短的合成標記，使用新 AX tree 獨立讀回，再只在值仍符合本次標記條件時清除並讀回空值。
- **通過／失敗判準：**搜尋欄角色／標籤唯一、寫入後讀回精確標記、清理後為空；`send_count=0`、`enter_count=0`、前景及游標未變。歧義、讀回不符或清理後非空為 `FAIL`，不可重試輸入。
- **停止／安全條件：**若原搜尋欄非空、視窗不唯一、App 版本不明或使用者切換前景，不觸碰欄位；清理時若目前內容不再是本次標記，不覆寫、不清除。
- **證據欄位：**OS/App 版本、AX route、目標唯一布林值、write/readback/cleanup 狀態、send／Enter 計數、foreground/pointer changed、cleanup verified。

  **本次實際結果：**較長的初始合成探測只讀回前綴並已清除；之後以短合成標記重測，背景 `set_value` 成功，獨立 AX tree 精確讀回，清除後再次確認空值。AX tree 在 element limit 截斷，不能證明搜尋欄唯一；背景截圖未產生可用影像，因此沒有進行視覺鍵鼠操作。操作前後前景均為 DeskIn；沒有按鍵、滑鼠、Enter、Return 或送出操作，也沒有開啟聊天室或傳送訊息。游標狀態未量測，故整案仍為部分驗收。

### CHAT-WECHAT-01：WeChat `Search` 搜尋欄背景 AX 驗收

- **狀態：READY；本次結果：AX 子測試 PASS／整體驗收 INCOMPLETE（2026-12-17；直接 MacControl 工具探測，未執行列出的 harness）。**
- **環境與前置條件：**同 CHAT-LINE-01；WeChat 搜尋欄為空且唯一，驗證角色可為 `AXTextArea`，標籤須符合 `Search`。
- **操作步驟：**以 `MACCONTROL_RUN_APP_COMPATIBILITY=1 python3 -B tests/test_app_compatibility.py wechat --route ax --window-state covered-same-space --mcp-server "$PWD/.build/mac-control-mcp"` 執行；只暫時寫入及讀回合成標記，再按 harness 條件清理。
- **通過／失敗判準：**`Search` label、角色、空值與欄位 ref 一致；讀回與清理成功，且訊息／Enter 計數為零。不得將聊天輸入框誤認為搜尋欄。
- **停止／安全條件：**搜尋欄不是空白、出現多個同名欄位、讀回不完整或前景改變時停止且不清理使用者資料。
- **證據欄位：**OS/App 版本、role/label gate 布林值、write/readback/cleanup 狀態、輸入及送出計數、foreground/pointer changed。

  **本次實際結果（2026-12-17）：**直接唯讀 AX 搜尋找到唯一標籤為 `Search` 的 `AXTextArea`，tree 顯示該欄位支援 `set_value`。以 `background:true` 寫入短合成標記後，工具回報驗證成功，另一次 AX 讀取也精確讀回；接著還原先前保存的查詢值，工具驗證及獨立讀回均吻合。沒有按 Enter／Return、點擊、操作聊天輸入框或傳送訊息。這只驗證背景 AX 欄位寫入／讀回／還原；沒有確認原查詢為空，也沒有取得 LINE／WeChat App 版本或操作者閒置確認，故不算完整驗收。操作回報 `foreground_changed=false`，但前後獨立狀態讀取所見前景 App 不一致，不能宣稱整段桌面狀態穩定。

  背景 `mac_screenshot_markup` 不論是否指定該 AX 視窗，都回報 `ACTION_UNSUPPORTED`，沒有可用影像；LINE 也遇到同類擷取失敗。目前連線的 Codex MCP 工具清單沒有 `mac_computer_use`，因此未能使用該路徑的截圖 token 做畫面判讀及鍵鼠操作。沒有改走無畫面依據的滑鼠／鍵盤操作。這是本次截圖／工具路徑未能驗收，不代表 WeChat 不支援背景操作。

### CHAT-VIS-01：WeChat 畫面 OCR 診斷，只觀察不輸入

- **狀態：READY；本次結果：NOT RUN（WeChat 背景截圖呼叫回報 `ACTION_UNSUPPORTED`，沒有影像可供 OCR 判讀）。**
- **環境與前置條件：**WeChat 已由使用者開啟；使用者提供實際 window state 和已知完整視窗像素尺寸；不切換 Space、不改視窗位置。
- **操作步驟：**僅在目前視窗確實被同一 Space 的其他視窗遮住、且已知此 WeChat 視窗完整尺寸為 2582 × 1280 像素時，執行以下唯讀診斷命令。若目前版本／視窗的實測狀態或尺寸不同，先以該次已知值替換 `--window-state`／`--baseline-pixels`；不得猜測。`--route visual` 必須提供完整視窗基準尺寸，`--window-state` 也是必要參數。

  ```sh
  MACCONTROL_RUN_APP_COMPATIBILITY=1 \
  python3 -B tests/test_app_compatibility.py wechat \
    --route visual \
    --diagnose-wechat-ocr \
    --window-state covered-same-space \
    --baseline-pixels 2582x1280 \
    --mcp-server "$PWD/.build/mac-control-mcp"
  ```

  命令只讀一張背景截圖，檢查 `Search` 候選、ROI 一致性、空欄提示與品質分類。不得加 click、type、清理、submit 或其他輸入選項。
- **通過／失敗判準：**輸出只呈現固定候選數量／品質分類，截圖保持記憶體內；確認 click/type/Enter/send 全為零。這只驗證可否安全進入視覺流程，不證明焦點或輸入相容。
- **停止／安全條件：**低信心、候選歧義、縮圖、位置不一致、空值無法證明或觀察狀態改變時立即停止；不嘗試其他 ROI 或多次點擊。
- **證據欄位：**OS/App 版本、window-state enum、capture method／尺寸、候選數量 bucket、品質 bucket、click/type/Enter/send 計數、foreground/pointer changed。

### CHAT-VIS-02：純畫面搜尋欄焦點閘門

- **狀態：BLOCKED（離線合成 classifier contract 已可執行；純畫面仍沒有獨立焦點證據並維持 fail-closed）；本次結果：NOT RUN。**
- **環境與前置條件：**只用合成 fixture。執行 `python3 -B tests/test_background_input_fixture.py --focus-visual-contract`；此 runner 編譯 fixture 的命令列 contract，將 `focused_blinking`、`unfocused_static`、`unfocused_blinking` 報告轉成確定性灰階 crop，並呼叫 app-compatibility 的 caret pixel、pixel delta、blink summary 和 evidence classifier。送入路徑的 MCP client 是 fake transport；不啟動 GUI、不擷取桌面，也不連接 LINE／WeChat 或 MCP server。
- **操作步驟：**以指定命令執行離線 contract。確認 focused 與 unfocused blinking 的候選證據一致、static control 不形成交替 blink，並確認 fake app-compatibility route 對候選像素維持 fail-closed。
- **通過／失敗判準：**caret 像素單獨不得分類為 `verified`；focused／unfocused blinking 候選證據必須相同，unfocused static 不得分類為交替 blink。fake route 的 `type_count=0`、`Enter_count=0`、`send_count=0`；任何反例以候選像素進入 `verified` 或觸發這些輸入都為 `FAIL`。
- **停止／安全條件：**此離線 contract 只測合成像素與 fake route，不代表實際 app 或桌面截圖已驗收。沒有獨立焦點訊號時，實際純畫面路徑不可送文字、Cmd+A、Backspace 或 Enter。
- **證據欄位：**synthetic scenario enum、合成幀數、ground-truth responder 布林值、pixel candidate／blink／classification enum、fake route type/Enter/send 計數；不保存影像或 OCR 內容。

### INPUT-BG-01：合成 AppKit 背景 AX 與鍵鼠接收

- **狀態：READY；本次結果：NOT RUN。**入口：[`tests/test_background_input_fixture.py`](../tests/test_background_input_fixture.py)。
- **環境與前置條件：**ACC-PRE-01 通過；`$PWD/.build/mac-control-mcp` 是新 build；測試以唯一暫存 AppKit fixture 執行。先確認桌面無人操作、前景 App 已知且游標穩定。
- **操作步驟：**依 runner 頂端範例設定 `MACCONTROL_BACKGROUND_GUI_USER_IDLE=1`、`MACCONTROL_RUN_BACKGROUND_GUI=1`、`MAC_CONTROL_SERVER`。先確認本機 protocol initialization instructions contract，再以 fixture 的空白欄位／按鈕做 AX set/readback。AX-opaque 視覺路徑從同一個精確 App 的 `mac_computer_use action=screenshot`、`background:true` 開始；檢查影像後才用該張圖的新鮮 `screenshot_id` 執行一個動作，並檢查動作回傳影像後才繼續。每次沿用同一 App／視窗／模式，不重用過期 ID；後續 type/key 也用最新的 `mac_computer_use screenshot_id` 呼叫 `action=type`／`action=key`。`mac_computer_use screenshot_id` 不可交給 legacy `mac_mouse`／`mac_key`／`mac_type_text`；次要 legacy 路徑每次輸入前都要另取新鮮 `mac_screenshot`／`mac_screenshot_markup`，且其精確 `screenshot_id` 只用於一次對應 legacy 工具呼叫。再測背景 click、Unicode type 及 Enter receiver 計數，各動作後讀取獨立 receiver receipt。可以分別執行預設 AX 路徑及 `MACCONTROL_FIXTURE_COMPUTER_USE_ONLY=1` 的 AX-opaque 視覺路徑。先通過本機 protocol contract 與合成 AppKit fixture 才進行 LINE／WeChat acceptance；real-device acceptance 仍是最後階段。
- **通過／失敗判準：**接收端逐項記錄預期值和精確事件數；背景輸入不改變實際前景 App 或實體游標；舊、錯 App、被遮蔽座標及已消耗 screenshot ID 均被拒絕。每種錯誤只有一次嘗試。
- **停止／安全條件：**TCC 缺失、cursor 不穩、前景未知、server 不在目前登入 session 或 Launch Services 找不到 fixture 時 `SKIP`。不可在真實 App 使用此組事件測試。
- **證據欄位：**OS/server/fixture 版本、capture/input route、receiver click/type/key 計數、AX readback 布林值、stale/redaction/wrong-app guard 結果、foreground/pointer changed、cleanup verified。

## 截圖、觀察、遮蔽與診斷

### OBS-01：AX tree 與視窗像素配對／解配

- **狀態：PARTIAL LOCALLY；完整 live pairing/unpairing acceptance 仍 BLOCKED。本次 live GUI 結果：NOT RUN。**純 Swift `ComputerUseObservationTests.swift` 與 `ComputerUseObservationAcceptanceTests.swift` 驗證合成 process-start/window/frame mismatch、AX timeout 與 thumbnail-only fallback。一般 `.regular` AppKit fixture 的 live runner 為 [`tests/test_computer_use_observation_integration.py`](../tests/test_computer_use_observation_integration.py)，fixture 為 [`tests/ComputerUseObservationFixture.swift`](../tests/ComputerUseObservationFixture.swift)。
- **環境與前置條件：**ACC-PRE-01 通過；專用 MCP server 已在 `$PWD/.build/mac-control-mcp`；使用者確認桌面閒置。Runner 要求 `MACCONTROL_RUN_OBSERVATION_GUI=1` 和 `MACCONTROL_OBSERVATION_USER_IDLE=1`，並先透過同一 server 只讀檢查解鎖、Screen Curtain、Screen Recording、Accessibility、display 與前景身分；preflight 不通過時不建置或啟動 fixture。每次建立唯一 bundle ID 與 `.build` 下的私有暫存目錄；fixture child 會再次驗證 opt-in 環境變數和 root sentinel，並依目前螢幕可見範圍排放兩個視窗，空間不足時安全 skip。預設 CI 只執行 gate self-test 與 default-skip 檢查，不建置或啟動 GUI。
- **操作步驟：**明確確認桌面閒置後執行：

  ```sh
  MACCONTROL_RUN_OBSERVATION_GUI=1 \
  MACCONTROL_OBSERVATION_USER_IDLE=1 \
  python3 -B tests/test_computer_use_observation_integration.py \
    --server "$PWD/.build/mac-control-mcp"
  ```

- Runner 僅對兩個合成 AppKit 視窗呼叫 `mac_computer_use action=screenshot, include_accessibility=true, background=true`，各自確認 exact PID/window 的 paired response。每個 screenshot response 的 `foreground_changed` 必須為 false、前後 app name 必須等於 preflight 名稱，且同一 client 隨後讀取 `mac_status` 確認前景 bundle ID 未變。接著只移動 fixture 自己的其中一個視窗，再確認新 frame 的 fresh observation paired。它也會停止並重啟同一唯一 fixture bundle，確認舊 PID 被拒、替代程序的新觀察仍可配對。全程不呼叫 AX action、滑鼠、鍵盤，不啟動第三方 App；fixture 控制與收據檔只寫入私有暫存目錄，不讀取使用者文件或第三方 App 資料，也不修改 TCC／系統設定。
- **通過／失敗判準與限制：**live path 驗證同一 MCP response 的 image+AX pair、兩個不同 window ID 各自配對、fixture 移動後的新 frame 重新配對、替代程序的舊 PID 被精確拒絕，以及前景 App 未變。它沒有在單次 capture 與 AX read 之間注入 process replacement、跨 window AX mismatch 或 frame race；兩個視窗各自 paired 不等於驗證錯誤視窗被拒。AX timeout 保留像素與 Stage Manager thumbnail-only capture fallback 目前僅由 production summary 的 synthetic contract 覆蓋，尚未由一般 AppKit live runner 確定性誘發。這些 live acceptance gap 解決前，OBS-01 維持 BLOCKED。
- **停止／安全條件：**preflight 不明或失敗時 `SKIP`；fixture 的 PID、window 或 frame 不符時停止；任何 capture error 不重試輸入（runner 完全不送輸入）；子程序回收不能確認時保留其私有 `.build` 目錄並回報失敗，不宣稱 cleanup 通過。輸出僅列安全的通過/失敗 enum、布林值及尺寸類別，不輸出 PID、window ID、title、AX text 或影像。
- **證據欄位：**runner gate／preflight enum、pair state/reason enum、exact PID/window match 布林值、frame changed 布林值、image/AX available 布林值、尺寸類別、screenshot token available 布林值、foreground unchanged、fixture process cleanup。

### OBS-02：動作結果未知後只觀察，不重送輸入

- **狀態：READY（有 opt-in 合成 receiver GUI runner）；本次結果：NOT RUN。**入口：[`tests/test_delayed_enter_observation.py`](../tests/test_delayed_enter_observation.py)。
- **環境與前置條件：**ACC-PRE-01 通過；登入中的同一桌面已解鎖、Screen Curtain 關閉，該 server 的 Screen Recording 與 Accessibility 已授權；`$PWD/.build/mac-control-mcp` 是新建 server。桌面保持閒置，測試會建置並啟動唯一 UUID 的本機合成 AppKit fixture。權限缺失、server 看不到登入桌面或 Launch Services 找不到 fixture 時只記 `SKIP`。
- **操作步驟：**執行以下 opt-in live case：

  ```sh
  MACCONTROL_RUN_DELAYED_ENTER_GUI=1 \
  MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" \
  python3 -B tests/test_delayed_enter_observation.py
  ```

  runner 在合成欄位各送一次 click、文字及 Enter。確認 Enter 回覆為 `delivered=unknown` 後，接收端延遲顯示成功標記；client 只能使用新截圖觀察，直到標記出現或期限到，不得再次送出 Enter 或其他輸入。
- **通過／失敗判準：**fixture receipt 的 click、文字、Enter 次數分別恰為 1；Enter 首次回覆為未知時尚未看見延遲標記；其後每個 MCP 呼叫都是 screenshot，截圖 ID 每次更新，期限內讀到標記且 Enter 計數始終為 1。未知結果後有任何重送、receiver 計數不符、前景變更或未在期限內觀察到標記即 `FAIL`；前置條件不成立則 `SKIP`。
- **停止／安全條件：**只對 runner 自建的合成 fixture 輸入，不操作真實 App。未知結果一律先觀察；不重播 click、type 或 Enter。preflight 失敗、目標 PID／視窗身分不符、前景意外改變或清理未完成時立即停止，不嘗試手動輸入或重試。
- **證據欄位：**OS/server/fixture 版本、`delivered=unknown` 布林值、動作 enum 與計數、receiver click/text/Enter 計數、延遲標記觀察狀態序列、fresh screenshot ID 布林值、unknown 後 screenshot/action 計數、foreground changed、fixture cleanup、skip/failure reason；不保存合成文字或截圖。

### WIN-01：已顯示視窗被遮住後仍持續更新

- **狀態：READY FOR OPT-IN（同 Space Chrome 的 live marker-under-cover runner 已存在）；本次結果：NOT RUN。**入口：[`tests/test_chromium_window_occlusion_keep_alive.py`](../tests/test_chromium_window_occlusion_keep_alive.py)。Crash/restart cleanup 另由 [`tests/test_occlusion_crash_recovery.py`](../tests/test_occlusion_crash_recovery.py) 覆蓋。Electron、其他 Space、LINE 與 WeChat 尚未納入此 runner。
- **環境與前置條件：**登入中的同一使用者 session；具備 Screen Recording 和 Accessibility；本地無其他 keep-alive journal；可用支援該 macOS 的 SkyLight 路徑；只用合成 Chromium/Electron/AppKit 窗口。
- **操作步驟：**先讓合成頁可見並持續更新；呼叫 `mac_computer_use` 的受支援遮蔽保持選項後，以另一個安全測試 App 覆蓋，再用新的 capture 讀取後續隨機標記。分開測同一 Space 覆蓋和其他 Space；結束時關閉 fixture／server並確認釋放狀態。
- **通過／失敗判準：**只有遮蔽後新產生的標記能讀回且 image 尺寸完整，才記 capture path 通過；前景、游標、Space 不變。首次就被遮住、只得到縮圖或 SPI unavailable 都是 `SKIP/unsupported`，不得算 keep-alive 成功。
- **停止／安全條件：**若子 server 的 `mac_status` 顯示鎖定、無 display 或 curtain fault，立即 skip；不可用 host UI 的狀態替子 server 代填，也不切 Space／改系統設定。
- **證據欄位：**OS/server/fixture 版本、遮蔽情境 enum、capture size bucket、標記 readback 布林值、前景／pointer／Space changed、keep-alive release／cleanup 狀態。

### HANDOFF-01：使用者接手、交還、停止佇列與本機 HID 自動暫停

- **狀態：IMPLEMENTED LOCALLY（0.114.0/build 200；選單列 handoff、跨程序輸入鎖 acknowledgement、epoch invalidation、HID 鍵鼠活動、前景 App 身分輪詢及 `NSWorkspace.didActivateApplicationNotification`）；合成 detector／activation observer tests：PASS；本次真實鍵鼠／GUI 結果：NOT RUN。**啟動時建立 HID 與前景 App 身分基準；HID 路徑只讀事件年齡，前景 App 啟用通知即時比對 bundle ID、PID 與可用的程序啟動時間，並保留每 0.25 秒輪詢作為備援；不讀按鍵或視窗內容。任一路徑發現新活動、前景程序改變或身分無法確認時，沿用既有 pause acknowledgement。暫停後不自動恢復；使用者明確交還控制權時建立新基準。GUI／裝置上的前景切換與鍵鼠驗收仍為 NOT RUN；切換後重觀察及依目標 App 調整仍未實作。
- **環境與前置條件：**使用已解鎖、閒置的登入桌面；只啟動本專案的 `BackgroundInputFixture.app`、MacControl.app 與本機 Helper。所需權限必須已存在；不要求或變更 TCC。任何桌面狀態不明、fixture 不唯一或輸入鎖未確認時停止並記 `SKIP`。
- **操作步驟：**本案例尚未執行。未來僅在使用者明確安排的本機驗收時啟動合成 `BackgroundInputFixture.app`、MacControl.app 與本機 Helper；先在 MacControl 啟動後不操作，確認啟動前的舊事件不會立即暫停，再分別對 fixture 執行一次一般鍵盤輸入、只按下／放開 Shift 等修飾鍵（不輸入文字），以及一次滑鼠操作，確認三種新活動都會透過選單顯示 paused／等待及既有 acknowledgement。再安排一次合成前景 App 身分切換，確認即使沒有新 HID event，啟用通知可在輪詢前暫停；同 bundle 新 PID／啟動時間及通知身分缺失的 fail-closed 結果由離線測試覆蓋，live case 不偽造無效系統通知。停止操作並等候多個輪詢週期，確認不會自動恢復；只有既有「Return Control to MacControl」確認流程完成後才恢復。接著在 fixture 的合成表單取得新 `mac_screenshot`／`mac_computer_use` 截圖，並取得一組 AX refs。從選單列按「暫停 MacControl 輸入」；若顯示等待，等到選單確認已交接後才碰 fixture。確認另一個 Helper 無法取得共享輸入鎖。先嘗試一次使用暫停前的 screenshot ID 執行 click，再嘗試舊 AX ref；兩次都不得到達 receiver。將焦點移至 fixture 的另一個合成欄位。按「交還控制權」，確認對話框明確要求重啟所有連線 agent/MCP clients，先按取消並確認仍暫停、共享鎖仍由 App 持有。停止並重新啟動本案例使用的所有 agent/MCP clients，再次按「交還控制權」，確認已重啟的聲明後才繼續。返回已確認狀態後，新 Helper 必須重新取得 screenshot／AX tree，才可對新指定欄位輸入一次固定合成標記。不要以舊版 Helper 測交還後的舊 ref；舊版流程無法由 App 偵測，另由離線 regression 測試驗證目前版本 Helper 的 epoch invalidation。另用兩個本機 Helper 形成已持有輸入鎖與排隊輸入的情境，再按暫停，確認排隊呼叫在鎖釋出後被拒絕且選單只在取得鎖 acknowledgement 後報告交接完成。
- **通過／失敗判準：**暫停 acknowledgement 前不要求使用者接手；確認暫停後 App 持有共享輸入鎖，所有遵守共享鎖的 mutating input 在 dispatch 前拒絕，receiver click／文字計數不增加。取消交還確認不釋放鎖；只有使用者聲明已重啟所有 agent/MCP clients 並再次確認後才可交還。paused 或 handoff transition 時的一般 orderly termination 必須被取消；強制終止、crash 及 OS 終止仍屬已知限制。重啟後必須成功取得新 observation 才接受新的合成動作；新欄位僅收到一次標記。任何未經確認即交還、pause 狀態未確認卻宣稱交接完成、計數不符或排隊輸入送達均為 `FAIL`。App crash 釋放鎖、舊版 Helper 忽略 epoch 並可在交還後重用 refs，列為已知限制；本案例不得宣稱驗證了這兩種情況的保護。
- **停止／安全條件：**僅限合成 fixture；不得操作 LINE、WeChat、登入／安全視窗或使用者正在工作的 App。不得注入全域停止快捷鍵、改系統快捷鍵、改權限／sandbox，或將截圖、標記文字、token/ref、識別碼或原始錯誤寫入報告。若使用者開始操作桌面、前景／fixture 身分改變、Helper 無法讀取 handoff 狀態或 input lock acknowledgement 逾時，立即停止，不重送任何輸入。不要強制結束 App 來測 crash 邊界，也不要用舊版 Helper 測交還後輸入；只記錄 known limitation。
- **證據欄位：**case/status、feature build、pause/resume acknowledgement 布林值、使用者確認重啟 client 布林值、取消時仍 paused／鎖仍持有布林值、orderly termination blocked 布林值、排隊呼叫數量 bucket、epoch fresh observation 布林值、fixture click／文字計數、foreground changed、fixture/server cleanup、skip/failure enum；不得保存 screenshot ID、ref、fixture 標記文字、影像或頁面內容。

### VDISP-01：代理顯示器搬移、復原與取消

- **狀態：IMPLEMENTED LOCALLY（0.99.0/build 124 提供 opt-in、App-owned restore journal／display lifecycle、Helper IPC 與 `mac_agent_display` move/restore 路徑；0.115.1/build 202 加入僅用合成 Objective-C classes 的預期 selector ABI shape／fail-closed 測試；本次 real-device 結果：NOT RUN）。**離線 injected state／IPC 測試、合成 ABI fixture 與 Swift/Objective-C 編譯檢查不會查詢真實 `CGVirtualDisplay` runtime、建立虛擬顯示器或移動視窗。真實 runtime ABI、建立成功、搬移後截圖完整度和真實裝置 GUI acceptance 都尚未驗證，因此不得標示 VDISP-01 已通過。
- **環境與前置條件：**後續由使用者在解鎖且閒置的登入桌面，使用兩個合成 AppKit fixture 視窗與可記錄原始顯示器／位置／尺寸的測試環境；先確認該 macOS runtime 可建立私有虛擬顯示器，再明確開啟選單列 opt-in。不使用 LINE、WeChat 或真實文件；不得以手動更改顯示器、拖曳視窗或第三方虛擬顯示器工具代替產品測試。
- **操作步驟：**本次未執行 GUI acceptance、私有虛擬顯示器建立或視窗搬移。未來分別測：使用者取消搬移前的請求、搬移成功後正常復原、搬移中取消、MCP 斷線及 Helper 結束後復原；每次由產品入口操作，並以新截圖確認搬移後尺寸。取消情境核對是否未搬移或已安全復原。
- **通過／失敗判準：**實機 acceptance 未完成。未來只有同一 PID／程序啟動身分／window ID 的視窗成功搬移、產生完整新截圖、舊 token 失效，且復原後原顯示器、位置與尺寸均符合搬移前記錄，才通過；取消、斷線或 Helper 結束不得留下未說明的搬移狀態。身分不明或視窗已被使用者移動時不得自動復原。
- **停止／安全條件：**不得現在手動搬移視窗來模擬功能。功能交付後若目標身分改變、使用者接手或原顯示器消失，立即停止自動復原並保留本機取回路徑；不切換使用者 Space、不拔除實體顯示器、不改系統設定。
- **證據欄位：**implementation status/build、synthetic fixture ID（匿名）、初始／結束 display-position-size 比對布林值、搬移／取消／復原狀態 enum、舊 token invalidated、完整截圖尺寸 bucket、MCP／Helper cleanup、使用者接手狀態。

## 逐 App 授權與多工作階段

### AUTH-01：逐 App 觀察／輸入授權撤銷與本機停止

- **狀態：PARTIAL LOCAL IMPLEMENTATION（0.108.33/build 166；shared policy model/store、named-app screenshot／computer-use policy、六個 native input 工具、`mac_ax_action`／`mac_ax_select_text`、六個 browser route grants、列於本案例的 AX observation/menu routes、local per-app policy UI、queued-input Stop，以及 `mac_computer_use`、背景 AX `mac_type_text`、`mac_ax_action`、`mac_ax_select_text`、`mac_menu_resolve` managed policy downgrade recheck、限定的背景／前景 `mac_key` 與背景 screenshot-bound visual `mac_key`／`mac_type_text`、限定 `mac_mouse` click/right-click/double-click/drag/move、managed screenshot-bound background `mac_mouse method=sky_click` click/double-click、前景 `mac_scroll` 單一事件 dispatch 前 grant／identity recheck、前景 screenshot-bound `mac_mouse` move/click/double-click/right-click/drag event-group dispatch 前 grant／identity recheck、managed 前景 `mac_type_text` 暫存剪貼簿及 Command-V 前 grant／identity recheck、managed `mac_prepare_web_accessibility` 每個 AX flags setter 前 grant／identity recheck、screenshot-bound `mac_paste_file`／`mac_paste_clipboard` 暫存 payload 前 grant／identity recheck、managed Chrome／Firefox `mac_browser_action`、`mac_browser_navigate`、`mac_browser_download` 與 `mac_browser_tabs`、`mac_browser_snapshot`、`mac_browser_download_status` fresh grant／identity dispatch gate、非-windowed 與 window-numbered `sky_key` keyboard pair mutation 前 grant recheck；不會中斷已開始的 down/up pair，其他 tool route 尚未納入 in-flight grant recheck）；本次 live GUI 結果：NOT RUN。**對應功能計畫第 6 項。
- **本次背景 screenshot-bound visual `mac_mouse` double-click 切片：**只涵蓋 explicit `method=mouse` 和僅在 AX 確認沒有執行動作後的 auto visual fallback。派送前重新核對 `[.observation, .backgroundInput]`、原 screenshot/window 與 target/window 的 PID、process-start、bundle identity，以及已知且非 target 的 foreground；拒絕時保留 token、零事件，允許時先消耗 token 再送出完整 move 加兩組 left down/up。離線合成 contract 涵蓋 grant revoked、policy unavailable、token/window/identity 不符、foreground 不可確認，以及授權後精確事件數；沒有呼叫 MCP handler、CGEvent、GUI 或真實第三方 App。Real-device／receiver acceptance：NOT RUN。
- **本次背景 screenshot-bound visual `mac_mouse` drag grant recheck（0.108.19/build 152）：**只涵蓋 explicit `method=mouse` 與 AX 路徑明確證明沒有執行 action 後才進入的 auto visual fallback。派送前重讀精確 `[.observation, .backgroundInput]` grant，核對原 screenshot token/window ID、target/window PID、process-start、bundle identity，以及已知且非 target 的 foreground。managed 撤權、policy unavailable、token/window/target identity/screenshot-window identity 不符或 foreground 不明時，保留 token 且零事件；授權後消耗一次 token，完整派送既有 group：mouseMoved 1、leftMouseDown 1、leftMouseDragged 12、leftMouseUp 1，共 15 個事件。group 開始後不重查、不切斷、不重試。離線 synthetic contract 使用正式 route mapping、store/enforcement、SharedLock 與合成身份／事件計數，不呼叫 MCP handler、CGEvent、GUI 或真實第三方 App。Real-device／receiver acceptance：NOT RUN。
- **本次背景 screenshot-bound visual `mac_mouse` move grant recheck（0.108.20/build 153）：**只涵蓋 explicit `method=mouse` 與既有 auto route；move 的 AX helper 會在 AX hit-test／action 前以 `AXMouseUnavailable` 返回，因此 auto visual fallback 僅在已知沒有 AX action 發生時進入。派送前重讀精確 `[.observation, .backgroundInput]` grant，核對原 screenshot token/window ID、target/window PID/process-start/bundle identity，並確認 foreground 是已知且非 target 的 app。managed 撤權、policy unavailable、token/window/target identity/screenshot-window identity 不符或 foreground 不明時保留 token 且零事件；允許時消耗一次 token，派送恰好一個既有 `mouseMoved`。離線 synthetic contract 覆蓋各拒絕條件及授權後單一事件計數，不呼叫 MCP handler、CGEvent、GUI 或真實第三方 App。Real-device／receiver acceptance：NOT RUN。
- **環境與前置條件：**MacControl setup window 現有逐 App policy UI，可查看 legacy／managed／unavailable 狀態，手動刷新 regular running apps，保留已設定但未執行的 bundle IDs，並分別編輯 observation、backgroundInput、foregroundInput。legacy → managed 必須先確認；確認視窗和 managed 狀態均會說明：啟用後 managed 持續生效，可編輯 grants，但此視窗沒有切回 legacy 的開關。managed mode 對未列入／未授權 App fail closed，且所有 grants 初始拒絕。這些 UI 文案與呈現尚未做 live GUI acceptance；本次 UI 和轉換只以離線 pure editor tests 驗證。本次 browser slice 只用離線 model/store、pure browser mapping 與 fake pre-bridge dispatch gate；不啟動／啟用瀏覽器、不讀取網站。browser kind 僅映射 `chrome` → `com.google.Chrome`、`firefox` → `org.mozilla.firefox`、`safari` → `com.apple.Safari`；managed 模式要求唯一、live 且 bundle ID 完全相符的程序。`mac_browser_tabs`、`mac_browser_snapshot`、`mac_browser_download_status` 要 observation；`mac_browser_action` 要 observation + backgroundInput；`mac_browser_navigate`、`mac_browser_download` 要 backgroundInput。managed Chrome／Firefox navigate 另外保留 entry grant check，bridge dispatch 前依序重新解析 bundle ID、PID、process-start 秒／微秒並重載 policy；只接受與 entry 完全相同的唯一 live identity，route 僅需 backgroundInput，不需 observation。撤權、policy unavailable、identity 缺少／歧義／不可用／較弱或更換都在 dispatch 前阻擋；穩定授權只送出一次。managed Chrome／Firefox download 也保留 entry grant check，bridge 前依序刷新唯一 process identity 與 policy；正式 route 只要求 backgroundInput，身份或 grant 改變時零 dispatch，穩定授權時一次。Safari 與其他未納入 routes 沿用原 gate；Chrome／Firefox 的 download status 已納入 fresh process-start identity 與 observation grant recheck。未知標籤、程序身分缺少／不可用／歧義、grant 缺少或 policy unavailable 均須在 bridge dispatch 前以通用拒絕結果阻擋。瀏覽器擴充功能的 origin/site 授權仍獨立生效；Safari download 與 status 維持 unsupported，managed 模式先檢查相應 grant。Legacy 不要求瀏覽器程序身分並保留原行為。既有範圍還包含：前景 screenshot-bound `mac_mouse` 要 observation + foregroundInput，並核對 display capture 的 focused PID／process start；背景 screenshot-bound `mac_mouse` AX／mouse／sky_click 要 observation + backgroundInput；`mac_scroll` 和前景 `mac_type_text`／`mac_key` 要 foregroundInput；背景 AX/process shortcut 的 `mac_type_text`／`mac_key` 要 backgroundInput，背景 screenshot-bound visual／sky_key 要 observation + backgroundInput；`mac_paste_file`／`mac_paste_clipboard` 要最新背景視窗截圖、exact-process 身分與 observation + backgroundInput。`mac_ax_action` 的 focus／raise 要 foregroundInput，其他 action 依實際背景／前景路徑要 backgroundInput／foregroundInput；`mac_ax_select_text` 依 ref owner 是否正處於前景選擇相同 route grant。兩者在 managed／unavailable 模式都從 ref 的 live PID、process-start 身分及 bundle ID 授權。完整 live acceptance 仍需驗證 policy UI 的實際操作、mutating AX menu、撤銷／Stop、瀏覽器擴充功能與獨立 site grant 交互路徑；Chrome／Firefox navigate／download 的程序重啟／grant 撤銷實機驗收仍是 NOT RUN；僅使用合成 App 和隔離的本機測試網站，不改 TCC。
- **本次 managed Chrome／Firefox 唯讀 browser route dispatch-time grant／identity recheck（0.108.31/build 164）：**`mac_browser_tabs`、`mac_browser_snapshot` 與 `mac_browser_download_status` 保留 entry observation grant check；bridge 前依序刷新唯一 bundle ID／PID／process-start 秒／微秒 identity 和 latest policy。只有 exact identity 相同且 managed observation 仍 granted 才恰好 dispatch 一次。撤權、policy unavailable／legacy、missing／ambiguous／unavailable／weak／terminated／changed identity 都零 bridge dispatch；Safari、其他 route 和 response schema 不變。Swift fake enforcement tests 與 Python source-contract test 僅使用本機 synthetic fixtures；未啟動 browser、extension、網站或 GUI，也未呼叫 provider/API。Real-device／receiver acceptance：NOT RUN。
- **本次 Stop queued input 切片：**可用狀態的選單動作標示為「Stop Queued MacControl Input」。Stop 不取消已開始的操作；目前鎖持有者先完成，pause acknowledgement 等待共享鎖最多 15 秒。逾時後輸入仍由 paused state 封鎖，但選單不會宣稱 handoff 已確認，可等候後重新確認。確認後 queued/future mutations 在取得共享鎖並檢查 handoff state 後拒絕，之前的 screenshot／AX refs 由 epoch 失效；交還控制權仍需現有的重啟 client 確認及輸入路徑所需的新 observation，browser action 需新的同分頁 DOM snapshot。已核對 `MacControl.call` 先取得共享 input lock、讀取 handoff state，再進入工具 handler；per-app `AppAccessPolicyStore.load()` 位於各工具 handler 內。因此排隊期間撤銷 grant 會在請求取得鎖後由 handler 讀取，但本次離線 regression 只驗證 queued helper 取得鎖後讀到 paused state 並拒絕 dispatch，不宣稱已測試排隊期間撤銷 per-app grant。pause epoch 對舊 screenshot／AX observation 的失效由離線測試覆蓋；live GUI acceptance：NOT RUN。
- **本次 per-app revoke-after-queue component contract：**離線 synthetic test 使用正式 `SharedLock`、`AppAccessPolicyStore` 與 `AppAccessPolicyEnforcement`。目標 mutation 在目前 lock owner 期間確認排隊，該期間 atomically 撤銷目標 bundle ID 的 backgroundInput；排隊 request 取得鎖後才 load policy，拒絕且 dispatch count 為 0。未撤銷的控制 bundle grant 必須准許一次 dispatch。經 code review 確認 `MacControl.callTool` 在 shared lock 與 handoff gate 後才呼叫 handlers，而 per-app policy load 位於 handlers；因此此 component contract 模擬已核對的 sequencing，但沒有連接／執行實際 MCP tool handler，也不代表 live revoke-after-queue acceptance 通過。GUI／真實 App 驗收仍為 NOT RUN。
- **本機 `mac_computer_use` in-flight grant checkpoint slice（0.108.5/build 138；2026-12-15）：**一般 native event group dispatch 前，`computerUseValidate` 重新載入目前 `AppAccessPolicyStore` 並核對該 screenshot-bound 動作所需的 observation/input grants；SkyLight click 也在每個不可拆開的 mouse down/up pair 前重查。held input wait 沿用相同 validation；撤銷後如需中止 held input，走既有 best-effort release。若先前已送出事件，既有失敗路徑使 token 失效並回報 outcome unknown，不重試；第一個群組前遭拒則沒有事件送達。離線 grouped test 使用正式 `SharedLock`、store 與 enforcement，在第一群後撤銷 grant，確認第二群前拒絕且 dispatch count 不再增加；此測試不呼叫實際 MCP handler 或 CGEvent。policy read 與 OS event post 之間仍有狹窄 race，已開始的事件群組不會被硬切斷。live GUI／receiver acceptance：NOT RUN。
- **本機背景 AX `mac_type_text` in-flight grant checkpoint（0.108.6/build 139；2026-12-15）：**只涵蓋 `background:true`、沒有 `screenshot_id`、`key_method=auto` 的 AX 欄位分塊輸入。其 route 要求 `backgroundInput`；每個 Unicode chunk 的 key down/up pair 前重新讀取目前 policy。開始的 pair 一定送出 key-up；撤銷在 pair 間被觀察到時，停止下一 pair。零 pair 已送出時保留已知未送達錯誤；先前 pair 已送出時沿用 `partialBackgroundFailure` 回報 outcome unknown，不新增重試。離線 component contract 使用正式 route mapping、store、enforcement 與 shared lock，涵蓋首 pair 前撤銷的零 dispatch、首 pair 後撤銷的停止；它不呼叫實際 MCP handler 或 CGEvent。policy read 與 event post 間仍有狹窄 race；視覺／SkyLight、前景、paste 路徑與 live GUI／receiver acceptance：NOT RUN。
- **本機 `mac_ax_action` in-flight grant checkpoint（0.108.7/build 140；2026-12-15）：**只在實際 `AXUIElementSetAttributeValue`／`AXUIElementPerformAction` 前重載當前 policy，重新依 exact ref owner 的 PID、process-start 與 bundle ID 驗證身分，並依 action/background 重算 `mac_ax_action` grant。`focus`／`raise` 使用 foregroundInput，其餘 action 依當前背景／前景路徑使用 backgroundInput／foregroundInput；legacy 保留既有行為，unavailable fail closed。已經處於目標狀態的 no-op action 在 mutation gate 前返回，不多做 policy mutation check。此 recheck 不 activation、改 focus 或改前景。離線 component contract 使用正式 route mapping、store、enforcement 和 shared lock，涵蓋 entry grant 通過後於 mutation 前撤銷及 reused-PID/process-start mismatch 的零 AX-dispatch 模型；不呼叫實際 MCP handler 或 AX API。policy read 與 AX call 間仍有狹窄 race；live GUI／第三方 App acceptance：NOT RUN。
- **本機 `mac_ax_select_text` in-flight grant checkpoint（0.108.8/build 141；2026-12-15）：**在既有 `requireCurrentTextSelectionField` 驗證後、`AXUIElementSetAttributeValue(..., kAXSelectedTextRangeAttribute, ...)` 前重新載入 policy，重新確認 exact ref owner 的 PID、process-start 與 bundle ID，並依 gate 當下 target/frontmost PID 重算 backgroundInput／foregroundInput grant。grant 已撤銷、ref owner 不符、foreground 不可確認或 policy unavailable 時，拒絕早於 setter 並回報 delivered=false；legacy 維持既有行為。此 gate 不啟用 App、不改焦點或欄位文字，也不讀取／修改選取範圍。離線 component contract 使用正式 route mapping、store、enforcement 與 shared lock，覆蓋 entry grant 通過後撤銷及 reused-PID/process-start mismatch 的零模擬 dispatch；不呼叫 MCP handler 或 AX API。policy read 與 setter 間仍有狹窄 race；live GUI／第三方 App acceptance：NOT RUN。
- **本機 `mac_menu_resolve` in-flight grant checkpoint（0.108.9/build 142；2026-12-15）：**managed mode 每次中間 submenu 或最終 target AXPress 都透過 reader 專用 authorization closure，在 final pressability、owner、cancellation/deadline checks 後、`willSend`／AXPress 緊前重讀 policy，重取 `mac_menu_resolve(open_submenus, press_target)` 正式 route，確認 app PID、process-start、bundle ID、當前 frontmost 身分與 observation + foregroundInput grant。撤銷時不得送出下一次 AXPress；已有先前 AXPress 時由既有路徑回報 outcome unknown、不可重試；無先前 press 時拒絕為零 delivery。此 gate 不啟用 App、不擴大操作範圍；legacy 保留既有行為。離線 component contract 使用正式 route mapping、store/enforcement、SharedLock 與合成 process identity，驗證一次 submenu press 後撤銷阻止第二次 dispatch、`press_target` 撤銷零 dispatch，以及 process-start／bundle 不符零 dispatch；不呼叫 MCP handler 或 AX API。policy read 與 AXPress 間仍有狹窄 race；live GUI／第三方 App acceptance：NOT RUN。
- **本機 `mac_menu_resolve` managed policy downgrade fail-closed（0.108.33/build 166；2026-12-15）：**mutation-time policy 在 managed entry 後變成 legacy 或 unavailable 時，在下一個 submenu／leaf AXPress 前拒絕；首次 press 前為零 dispatch，已送出 submenu press 時阻止下一次 dispatch，並保留既有 `OUTCOME_UNKNOWN` 回報語意。Entry 即為 legacy 時保留既有行為。Swift synthetic contract 覆蓋首次 leaf press 前 downgrade、一次 submenu press 後 downgrade 與 legacy entry 的單次 dispatch；使用正式 store/enforcement、SharedLock、合成 process identity 與 dispatch counter，不呼叫 MCP handler、AX API、GUI 或第三方 App。real-device／receiver acceptance：NOT RUN。
- **本機背景 process-targeted `mac_key` in-flight grant checkpoint（0.108.10/build 143；2026-12-15）：**限定 `background:true`、`key_method=auto`、無 `screenshot_id`，含 focused AX field 與 cmd/ctrl shortcut，不含 visual screenshot、SkyLight `sky_key` 或 foreground。既有 cancellation/focus checks 後、第一個 process-targeted key-down 前重讀 policy，確認 `mac_key` no-baseline route 精確只需 backgroundInput，並比對 target PID、process-start、bundle ID 與 operation-start identity。撤銷、PID reuse/bundle mismatch 或 policy unavailable 都在第一事件前拒絕，零 dispatch；legacy 沿用既有行為。down/up pair 開始後不重查 grant、不切斷 key-up，也不增加重試。離線 component contract 使用正式 route mapping、store/enforcement、SharedLock 與 synthetic process identities，涵蓋 grant 撤銷及 identity mismatch 零模擬事件、allow 時完整 pair 計數；不呼叫 MCP handler 或 CGEvent。policy read 到 key-down 間仍有狹窄 race；live GUI／第三方 App acceptance：NOT RUN。
- **本機前景 `mac_key` in-flight grant checkpoint（0.108.11/build 144；2026-12-15）：**限定 `background:false`、`key_method=auto`、非 visual 路徑。沿用既有 target activation 與 `confirmFocus`，並在第一個 global key-down 前重讀 policy，確認正式 route 精確只需 foregroundInput；重新解析 named target、核對 target 與當下 frontmost process 的 PID、process-start、bundle ID 均符合操作開始時捕捉的身分。managed grant 撤銷、identity mismatch、另一程序取得前景或 policy unavailable 都在任何 key event 前拒絕，dispatch 為零；legacy 沿用既有行為。down/up pair 開始後不重查 grant、不切斷 key-up、不增加重試。離線 component contract 使用正式 route mapping、store/enforcement、SharedLock 與 synthetic identities，涵蓋 entry grant 後撤銷、PID/start mismatch、frontmost mismatch、unavailable 的零模擬事件及 allow 時完整 pair 計數；不呼叫 MCP handler 或 CGEvent。policy read 到 key-down 間仍有狹窄 race；live GUI／第三方 App acceptance：NOT RUN。
- **本機背景 screenshot-bound visual `mac_key` in-flight grant checkpoint（0.108.12/build 145；2026-12-15）：**限定 `background:true`、fresh `screenshot_id`、`key_method=auto` 的一般 visual route，不含 `sky_key`／SkyLight。完成 cancellation、unlock、window/responder checks 後，在唯一 key-down 前重讀 policy；要求正式 route 精確為 observation + backgroundInput，重驗 named target 和當下 capture 的 token、window ID、PID、process-start 及 bundle identity。撤權、unavailable、token 或 identity mismatch 都零 event；managed pre-dispatch 拒絕不消耗仍有效的 one-use token，授權成功後才消耗 token 並送完整 down/up pair。離線 component contract 使用正式 route mapping、store/enforcement、SharedLock 與 synthetic screenshot/process identities，驗證 revoke、PID/start/bundle mismatch、token replacement、unavailable 零模擬事件，以及 allow 時一次 token consumption 和完整 pair 計數；不呼叫 MCP handler 或 CGEvent。policy read 到 key-down 間仍有狹窄 race；live GUI／receiver acceptance：NOT RUN。
- **本次 AX observation/menu slice：**只執行離線 pure route mapping 和 fake pre-AX gate，不啟動 fixture、GUI、瀏覽器，不讀網站，也不呼叫 TCC。`mac_ui_tree`、`mac_find`、`mac_wait`、`mac_dialog_inspect`、scoped `mac_window action=list` 與 read-only `mac_menu_resolve` 要 observation；tree/search root 與 dialog owner ref 必須比對 live PID、記錄的 process-start 及 bundle ID。無 ref 路徑以解析後的實際 app bundle ID 授權，省略 `app` 時只用目前 frontmost app。managed／unavailable 下 unscoped window list-all 在列舉前拒絕；menu `open_submenus`／`press_target` 要 observation + foregroundInput；`mac_prepare_web_accessibility` 的每個旗標 setter 要 observation + backgroundInput，flag reads／readbacks、AXRole 與後續 tree 還需目前 observation grant。legacy 維持原行為。fake gate 拒絕／身分不明時 AX-read／AXPress 計數必須為零；此切片的 live GUI acceptance 為 NOT RUN。
- **操作步驟：**本次不啟動 GUI 或執行桌面操作。全功能交付後，在 MacControl 本機政策介面分別設定一個 fixture 為僅可觀察、另一個允許背景輸入；核對 native observation、background input、foreground input 和 named／display-wide screenshot 路徑。另用隔離的合成 browser/site fixture 核對 exact bundle mapping、browser grants 與 extension origin/site grants 分別生效；以多群組 `mac_computer_use` 動作在第一群完成後撤銷目標 grant，確認後續群組不送出且已送出結果如有疑義維持 unknown；以可分為多段的背景 AX `mac_type_text` 固定合成字串，分別在第一 pair 前及第一 pair 後撤銷目標 grant，確認零 dispatch 與停止後續 pair，並核對每個已開始 pair 都送出 key-up。另驗證 held down/up pair 可完成或由既有 release 收尾。輸入工作排隊後撤銷 grant，再按本機 Stop，檢查舊截圖 token，最後重新啟動 Helper 核對政策狀態。
- **通過／失敗判準：**named capture 必須在 capture 前拒絕缺少 observation grant 或未知 bundle ID；computer-use screenshot／zoom／wait_region 只需 observation grant。native input 依上述 route 分別要求 foregroundInput、observation + foregroundInput、backgroundInput 或 observation + backgroundInput，且拒絕必須早於 activation、剪貼簿變更及 event dispatch；截圖綁定路徑須確認實際目標 bundle ID、PID 與 process start identity 符合 capture。`mac_computer_use` 每個新安全 event group 前須以目前 grant 再驗證；檢查到撤銷後不得送出下一群，已完成群組不回滾，held down/up pair 必須完成或由既有 best-effort release 收尾，已送出動作若結果不明須回報 unknown 並使 token 失效，不自動重試。背景 AX `mac_type_text` 每個 Unicode down/up pair 前須重新驗證 exact target bundle 的 `backgroundInput`；撤銷後不得送出下一 pair，已開始 pair 必須完成 key-up；若先前 pair 已送出，結果須維持 unknown 且不重試。`mac_ax_action` 每次真實 AX setter／perform-action 前須依目前 policy、exact ref owner identity 與 action/background route 再驗證 grant；no-op state action 不做額外 mutation check，拒絕須早於 AX mutation，且不可隱含 activation 或焦點變更。`mac_ax_select_text` 在既有欄位驗證後、selected-range setter 前須重讀 grant，依當下 frontmost 狀態要求 exact ref owner 的 backgroundInput／foregroundInput；拒絕必須 delivered=false 且 setter dispatch 為零，不得 activation、改焦點、改文字或讀取／改動選取範圍。`mac_menu_resolve` 每次 submenu/target AXPress 前須在最後 path/process/window/foreground callback 重讀 route grant並確認 app process-start/bundle；撤銷阻止下一次 press，若已有 press 則維持 outcome unknown 且不重試。符合限定條件的背景 process-targeted `mac_key` 必須在 cancellation/focus checks 後、第一個 key-down 前重讀 `[.backgroundInput]` grant，並核對 PID/start/bundle；前景 global `mac_key` 必須在既有 focus check 後、第一個 key-down 前重讀 `[.foregroundInput]` grant，確認 target 與 frontmost PID/start/bundle 一致。兩個路徑拒絕都必須讓 down/up dispatch 為零，已開始 pair 必須完成 key-up。AX action／text selection 須證明 exact ref owner identity 與相應 route grant，且拒絕早於 AX action 或 selection setter。browser routes 須確認 exact known bundle mapping、唯一 live identity 與各 route grant；fake gate 中所有拒絕的 bridge dispatch 計數必須為零，legacy 路徑維持相容，extension origin/site 權限仍各自檢查。Safari download/status 維持 unsupported；managed／unavailable 下 display-wide screenshot 必須拒絕。Fake gate 不執行實際 capture、event、AX setter 或 browser extension request，因此本次不能宣稱實機 receiver 或網站權限交互已驗證。Stop 使舊 token 失效；已送出動作如結果未知須明確保留未知狀態，不自動重試。
- **本次背景 visual `mac_key` 通過／失敗判準：**一般 `key_method=auto` visual route 必須在唯一 key-down 前重讀 `[.observation, .backgroundInput]`，重驗指定 screenshot token、capture window ID 與 target/window PID、process-start、bundle identity；撤權、unavailable 或任一身分/token 不符時 down/up 計數皆為零，managed 預派送拒絕不得消耗仍有效 token。授權成功後才消耗 token，已開始的 down/up pair 必須完整且不重試。Fake contract 不呼叫 MCP handler 或 CGEvent；`sky_key`／SkyLight windowed route 不在此驗收切片。
- **本次背景 screenshot-bound visual `mac_mouse` click 通過／失敗判準：**只涵蓋 `backgroundVisualMouse` 的 `action=click`，含 explicit `method=mouse` 與 AX 明確 no-action 後的 auto visual fallback；不含 double/right click、drag、move 或 `sky_click`。最後 screenshot/window/geometry/focus/point checks 後、清除 token 和第一個 event 前，必須重讀 exact `[.observation, .backgroundInput]` grant，重驗 entry screenshot ID/window ID 及 target/window PID、process-start、bundle identity。managed 撤權、unavailable 或任一 token/window/process identity mismatch 時 move/down/up 計數皆為零且 token 保留；授權後消耗 token，再完整送出一組 mouseMoved、leftMouseDown、leftMouseUp，group 中不重查、不切斷、不重試。離線 component contract 只使用 synthetic identity/store/enforcement/SharedLock，不呼叫 MCP handler 或 CGEvent；policy read 到第一個 event post 間仍有狹窄 race。Live GUI／receiver acceptance：NOT RUN。
- **本次背景 screenshot-bound visual `mac_type_text` 通過／失敗判準：**限定一般 `key_method=auto` 的 `visualTypeText`（`expectedRoute == nil`），排除 `sky_key`／SkyLight windowed route。每個 Unicode down/up pair 前重讀精確 `[.observation, .backgroundInput]` grant 並核對 operation-start target PID、process-start、bundle identity；第一 pair 前另確認原 `screenshot_id`／window ID capture 尚在且一致，managed 授權後先消耗 token 再送 down。第一 pair 前撤權、unavailable、token/window 或 identity mismatch 必須零 down/up 且保留 token；pair 間撤權阻止下一 down，上一 pair 的 up 必須送完，已有事件時回報 outcome unknown 且不重試。授權三 pairs 只消耗一次 token。Legacy 保留既有派送與 token 消耗順序。離線 component contract 不呼叫 MCP handler 或 CGEvent；policy read 與 event post 間仍有狹窄 race。Live GUI／receiver acceptance：NOT RUN。
- **本次 managed screenshot-bound `sky_key` 非-windowed 通過／失敗判準：**只涵蓋 `dispatchSkyLightKeyboard` 的 `mac_key`／`mac_type_text` 呼叫者，排除 `runWindowedSkyLightRoute` 的 window-numbered visual path。每個 down/up pair 前須重讀正式 route grant `[.observation, .backgroundInput]`，並核對 target PID/process-start/bundle、capture window ID、原 foreground identity 與 responder route。首 pair 撤權、target/window/foreground/responder mismatch 或 policy unavailable 時不得送任何 keyboard event，且沿用既有 temporary-focus restoration；pair 間撤權須阻止下一 down，已開始 pair 必須完整送 key-up，有先前事件時維持 outcome unknown、不重試。Screenshot token 仍在 temporary focus setup 開始前消耗；後續拒絕不復原 token。離線 component contract 使用合成身份、正式 route mapping、store/enforcement 與 SharedLock，不呼叫 MCP handler、CGEvent、SkyLight SPI 或真實 App。policy read 到 event post 間仍有狹窄 race；live GUI／receiver acceptance：NOT RUN。
- **本次 window-numbered screenshot-bound `sky_key` 通過／失敗判準：**只涵蓋 `runWindowedSkyLightRoute` 的 `visualKey(...expectedRoute:)`／`visualTypeText(...expectedRoute:)`，不含 `expectedRoute == nil` 一般 visual route。每個 down/up pair 前重讀 `mac_key`／`mac_type_text` 正式 route grant，精確要求 `[.observation, .backgroundInput]`，並核對 screenshot ID/window ID、target PID/process-start/bundle，以及 expectedRoute 的 target/window/foreground PID 和 responder。首 pair 須確認原 capture 還在；撤權、unavailable 或任一 token/window/process/route mismatch 在首 pair 前不得送 event，也不得消耗 token。首個 key-down post 後按既有順序消耗 one-use token；pair 間撤權阻止下一 down，上一 pair 的 key-up 必須完成，已有事件時維持 outcome unknown 且不重試。Fake component contract 使用正式 mapping、store/enforcement、SharedLock 與 synthetic identity，不呼叫 MCP handler、CGEvent、SkyLight SPI 或真實 App；policy read 與 key-down post 間仍有狹窄 race。
- **本次背景 screenshot-bound visual `mac_mouse` right-click 通過／失敗判準：**只涵蓋 `backgroundVisualMouse` 的 `action=right_click`，包括 explicit `method=mouse` 和安全 auto fallback；排除 double/triple-click、drag、move、`sky_click`、前景 mouse 與 `mac_scroll`。在清除 `lastCapture`、派送第一事件前重讀正式 `mac_mouse` screenshot-baseline route，精確要求 `[.observation, .backgroundInput]`，核對 entry screenshot ID/window ID、target/window PID/process-start/bundle，並確認 foreground 是已知且非 target 的 app。managed 撤權、policy unavailable、token/window/identity mismatch 或 foreground 不明時不得清 token，也不得送 move/rightMouseDown/rightMouseUp；授權後清除 token並完整送出各一個 move、rightMouseDown、rightMouseUp，中途不重查、不切斷、不重試。離線 component contract 只使用正式 route mapping、store/enforcement、SharedLock 與 synthetic identities，不呼叫 MCP handler、CGEvent 或真實 App；policy read 到首 event post 間仍有狹窄 race。
- **本次 AX observation/menu slice 通過／失敗判準：**`mac_ui_tree`、`mac_find`、`mac_wait`、`mac_dialog_inspect`、scoped window list 與 read-only menu read 在 managed mode 都須有 observation；ref 路徑的 live PID、ref process-start 與 bundle ID 任一不符即通用拒絕，且 AX read/action 計數為零。unscoped managed window list-all 在任何 app/window enumeration 前拒絕；menu mutation 須同時有 foregroundInput，web Accessibility setup 須有 backgroundInput，兩者都仍需 observation。只有 grant 對應實際 exact bundle ID 才可通過；legacy 無條件維持既有 route。此次 fake gate 是 policy gate 的離線測試，不代表實際 AX/TCC 行為通過。
- **停止／安全條件：**不得要求或開啟 TCC 提示、切換系統權限或藉更改全域設定製造拒絕狀態。本次切片已涵蓋 `mac_menu_resolve` 的 managed grant gate 與 mutation-time recheck、local policy UI、queued-input Stop、`mac_computer_use` 群組邊界、背景 AX `mac_type_text` pair 邊界、限定的背景 process-targeted／前景 global／背景 screenshot-bound visual `mac_key` pair-boundary 與限定 `mac_mouse` click/right-click/double-click/drag/move event-groups、背景 screenshot-bound visual `mac_type_text` 與非-windowed／window-numbered `sky_key` keyboard pair 前 grant recheck、`mac_ax_action` 與 `mac_ax_select_text` mutation 前 recheck；不切斷已開始的 down/up pair，也未驗證排隊期間撤銷 grant 或實際 GUI/AX dispatch。Stop 等共享鎖最多 15 秒；逾時時狀態仍 fail closed，但不得把未確認的 handoff 當作已完成。驗收不得使用真實第三方對話、真實帳號或外部網站。若未授權事件到達任何非合成 receiver，立即停止並判 `FAIL`。
- **證據欄位：**implementation status/build、focused store／fake gate 測試結果、fixture app／browser bundle ID 比對、browser identity resolution 與 route grants、extension site grant 結果、display-wide refusal、capture／AX action／selection／bridge dispatch 計數、AX observation fake gate 的 read／AXPress 計數、實機 receiver 結果（本次未取得）、cleanup。
- **本次 window-numbered `sky_key` 實機驗收：NOT RUN。**只完成離線 policy component contract；沒有啟動 GUI、真實 App、MCP handler、CGEvent 或 SkyLight SPI，因此不能推論實際 window receiver 的送達結果。
- **本次背景 visual `mac_mouse` right-click 實機驗收：NOT RUN。**本切片只驗證離線 policy component contract，沒有啟動 GUI、MCP handler、CGEvent 或真實 App，因此沒有實際 receiver delivery evidence。
- **本次 managed 背景 screenshot-bound `mac_mouse method=sky_click` click/double-click receiver acceptance：NOT RUN（0.108.21/build 154）。**本切片只涵蓋 explicit `method=sky_click`、`background:true` 與 `action=click`／`double_click`；在所有非變動事件準備後、消耗 screenshot token、啟用 temporary target focus 或送出事件前，要求精確 `[.observation, .backgroundInput]`，並核對原 screenshot/window、target/window PID/process-start/bundle identity，以及已知且非 target 的原 foreground。managed 撤權、policy unavailable 或 token/window/process/foreground mismatch 時必須零事件並保留 token；授權時各 action 都只消耗一次 token，click 送出一組、double-click 送出兩組既有 left down/up pairs，維持原 SkyLight focus restoration。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock 與 synthetic event counters；未呼叫 MCP handler、SkyLight SPI、CGEvent、GUI 或任何真實 App，因此沒有 receiver delivery evidence。
- **本次前景 `mac_scroll` receiver acceptance：NOT RUN（0.108.22/build 155）。**只涵蓋一般前景 `mac_scroll` 的單一事件；完成原有 parse、target activation、focus／pointer 驗證及 scroll event 建立後、唯一 `event.post` 前，managed mode 重新載入正式 foreground route，要求精確 `[.foregroundInput]`，重新核對 target PID/process-start/bundle identity 及 Accessibility 確認的 frontmost receiver。撤權、policy unavailable、target identity mismatch 或 foreground 改變／不可確認時零 scroll event；允許時恰好一個既有 payload 的 scroll event。Legacy 保留原行為。離線合成 contract 使用正式 route mapping、policy store/enforcement、SharedLock 與 synthetic identity/event counter；沒有呼叫 MCP handler、CGEvent、GUI 或真實 App，因此沒有 receiver delivery evidence。
- **本次前景 screenshot-bound `mac_mouse` receiver acceptance：NOT RUN（0.108.24/build 157）。**只涵蓋一般 `background:false`、`method=auto` 的 `move`、`click`、`double_click`、`right_click` 與 `drag`；不涵蓋背景 AX／visual／SkyLight 路徑。事件 group 建立後、第一個 event post 前重新載入最新 policy，要求正式 route 精確為 `[.observation, .foregroundInput]`，重新驗證 target PID／process-start／bundle identity 及 Accessibility 確認的 frontmost receiver；managed 撤權、policy unavailable、target／foreground mismatch 或前景不可確認時零事件，legacy 維持既有行為。通過時保留原 group 事件數：move 1、click 2、double_click 4、right_click 2、drag 14；group 中不再檢查或切斷。離線 synthetic contract 使用正式 route mapping、policy store／enforcement、SharedLock 與 synthetic identity/event counter，沒有呼叫 MCP handler、CGEvent、GUI、截圖或真實 App。policy read 到第一個 event post 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed 前景 `mac_type_text` receiver acceptance：NOT RUN（0.108.25/build 158）。**只涵蓋一般 `background:false`、非 visual／SkyLight 的 clipboard paste route。暫存 clipboard 寫入前與暫存後、Command-V 前都重載正式 route `[.foregroundInput]`，並確認 operation-entry target 與 Accessibility 確認的前景 receiver PID、process-start、bundle identity 不變。managed 撤權、policy unavailable 或 target／foreground mismatch 時 Command-V event 數為零；暫存已寫入時僅在 change count 未變時還原原 clipboard，更新過的較新 clipboard 必須保留。授權時派送既有一組 Command-V down/up，pair 開始後不插入 policy check。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock、合成身份與 clipboard change count；沒有呼叫 MCP handler、NSPasteboard、CGEvent、GUI 或真實第三方 App。policy read 到 event post 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed `mac_prepare_web_accessibility` receiver acceptance：NOT RUN（0.108.26/build 159）。**只涵蓋命名 app 的兩個 AX flag setter 與隨後 tree。每個 setter 前重載正式 route `[.observation, .backgroundInput]`，比對 operation-entry 的 app PID、process-start、bundle identity；flag reads／readbacks、AXRole 與 tree 都要求目前 observation grant。撤權、unavailable 或 identity mismatch 阻止尚未執行的 setter；已成功 setter 保留 per-flag acknowledgement，不盲目 rollback。Observation grant 消失時不再送 AX read、不呼叫／回傳 tree，failure details 保留已知 partial acknowledgement；若 AXRole 尚未讀取則標示 not attempted，若後續 recheck 才拒絕則保留已讀 status/value。若 cancellation 發生在收到 setter accepted 後，錯誤會保留已知 acknowledgement 並標記 outcome unknown；accepted 不代表最終旗標效果已讀回確認，也不會 rollback。授權時仍保留既有兩個 setter 與成功結果；legacy 維持原行為。離線 synthetic contract 使用正式 route mapping、`AppAccessPolicyStore`／`AppAccessPolicyEnforcement`、`SharedLock` 與合成 process identities，涵蓋 entry grant 後撤權、第一 setter 後撤權、unavailable、PID／process-start／bundle mismatch、partial acknowledgement 及允許時兩個 setter；未呼叫 AX API、MCP handler、TCC、GUI 或真實 App。policy check 與 AX call 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 screenshot-bound `mac_paste_file`／`mac_paste_clipboard` receiver acceptance：NOT RUN（0.108.27/build 160）。**只涵蓋共用 `pastePayload` 的一般背景貼上路徑。在暫存 payload 寫入前重新載入正式 route `[.observation, .backgroundInput]`，重驗 operation-entry screenshot ID、window ID/frame、target/window PID／process-start／bundle identity，以及截圖時 captured foreground 身分；managed 撤權、policy unavailable、取消或 token/window/identity mismatch 時，clipboard staging 與 Command-V event 都為零。授權時維持單次 staging 和既有一組完整 down/up pair；staging 後原有 change-count 還原規則不變。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock 及合成身份／token／window，沒有呼叫 NSPasteboard、CGEvent、MCP handler、GUI 或真實 App。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox `mac_browser_action` receiver acceptance：NOT RUN（0.108.28/build 161）。**只涵蓋這兩種 browser 的 managed action。Entry grant／identity check 通過後，bridge 前重新解析正式唯一 live browser identity（bundle ID、PID 與 process-start 秒／微秒），再重載 policy；final gate 要求 identity 與 entry resolution 完全相同、bundle 正確且目前 `[.observation, .backgroundInput]` grant 仍允許。revoke、unavailable、identity changed/missing/ambiguous/inactive/wrong bundle 時零 bridge request；允許時恰好一次。Safari 與其他 browser route 不在範圍。離線 contract 使用共用 pure refresh helper 和 synthetic process/policy states，沒有啟動 browser、extension、site、GUI 或 provider API。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox `mac_browser_download` receiver acceptance：NOT RUN（0.108.30/build 163）。**只涵蓋這兩種 browser 的 managed download。Entry grant 通過後、bridge 前重新解析相同的唯一 live browser identity（bundle ID、PID 與 process-start 秒／微秒），再重載 policy；final gate 只要求正式 route `[.backgroundInput]`。entry 後 revoke、unavailable 或 identity missing／ambiguous／inactive／weak／replaced 時零 bridge request，穩定 grant 時一次。Safari 仍回 unsupported；download status 仍是 observation-only，兩者都不走 fresh download helper。Synthetic contract 不啟動 browser、extension、網站、GUI 或 provider API。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox 唯讀 browser routes receiver acceptance：NOT RUN（0.108.31/build 164）。**涵蓋 `mac_browser_tabs`、`mac_browser_snapshot` 與 `mac_browser_download_status`。保留 entry observation grant check；Native Messaging bridge 前依序解析唯一 live bundle ID／PID／process-start 秒／微秒 identity，再讀 latest managed policy。只有 fresh identity 與 entry 相同且 observation grant 仍有效時一次 dispatch；revoke、policy unavailable／legacy、missing／ambiguous／weak／terminated／changed identity 時為零 dispatch。Safari 不在此 gate 範圍；browser response schemas 未變。Focused Swift enforcement 與 Python source-contract checks 使用 synthetic fixtures 並通過；本次沒有啟動 browser、extension、網站、GUI 或 provider API。Real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox fresh browser gate policy downgrade receiver acceptance：NOT RUN（0.108.32/build 165）。**涵蓋 action、navigation、download 及唯讀 observation routes。入口 managed grant 與 identity 通過後，fresh helper 先重查唯一 live identity，再載入 latest policy；必須仍為 managed 且 grant 有效才 dispatch。latest policy 變成 legacy／unavailable 時 zero bridge dispatch；入口即為 legacy 的一般路徑維持原 gate。Swift synthetic enforcement 覆蓋 action／navigation／download downgrade，唯讀 routes 原已有 legacy downgrade case；Python source-contract 核對 shared managed-only helper 與 legacy fallback。Safari、browser、extension、website、GUI、provider/API 與 real-device receiver 均未執行；real-device／receiver acceptance：NOT RUN。


### SESSION-01：獨立工作階段、並行控制與可見提示

- **狀態：PARTIAL LOCALLY（0.108.57/build 190；保留每 Helper 最多 6 個 computer-use token、60 秒及 384 MiB 上限與 Helper-local `mac_status` 摘要。新 Helper 對可證明的背景 AX／唯讀觀察／指定截圖使用 input shared flock + per-process exclusive flock；不同程序可並行，同程序不同視窗序列化。Helper-local 截圖 token 與 AX refs 綁定 global epoch 和 bundle ID／PID／process-start target generation；target/global mutation 在副作用前遞增 generation，舊戳記派送前拒絕。`mac_wait` 每次 AX poll 才短暫持有 target lease，鎖外等待。舊 Helper 的 exclusive input flock 仍互通，但舊版 mutation 不會遞增 generation，完整 stale-observation 保證需所有 client Helper 升級並重啟。前景、CGEvent／實體指標、剪貼簿、browser bridge、window/display、launch、recording、curtain、menu mutation 與未知路由保持 global exclusive。Focused scheduler／session／ref tests：PASS；雙 `MacControlMCPSession` synthetic stdio fixture 與提示 policy／store tests：PASS；host-permitted 完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh`：PASS（MCP protocol 47 passed／2 environment skips）。AppKit 可見提示、capture exclusion 的 GUI 行為及真實 App／receiver／real-device acceptance：**NOT RUN**。**對應功能計畫第 7 項。
- **環境與前置條件：**新增的本機 MCP 測試只啟動兩個 `MacControlMCPSession` 子程序與 Swift synthetic handler，使用合成值，不啟動 GUI fixture、真實 App、AX messaging 或 input。最後驗收仍需兩個隔離 MCP client、兩個獨立合成 App fixture、以及同一 App 內兩個共用鍵盤焦點的測試視窗；只用本機合成文字及 receiver 計數。
- **操作步驟：**本次離線測試使用 synthetic processes 與 fixture metadata，包含不同 target generation 並行、同程序跨 window 同鎖、舊 Helper exclusive flock 雙向阻擋但不發布 generation、global epoch 使所有 observation 過期、跨 process stale screenshot-token／AX-stamp 拒絕、cancel／timeout／child exit 釋鎖、PID reuse／bundle mismatch、corrupt／missing／unsafe metadata fail-closed，以及 `mac_wait` lock plan 不持有 call-wide lease。另以兩個 production `MacControlMCPSession` 子程序連線本機 Swift synthetic MCP fixture，通過不同 target 重疊、同程序不同 window 序列化、global exclusive 雙向排序、跨 client screenshot token／AX ref 拒絕、generation invalidation，以及同時存在的 call-scoped prompt attribution 和正常／錯誤清理。fixture 使用 production scheduler、generation、token/ref registry 與 prompt IPC store，但不呼叫 MacControl MCP handler、AppKit presenter、AX messaging 或 receiver。不啟動 GUI、AX fixture app、TCC、第三方 App 或真實對話。Focused fixture compile/test 與 host-permitted 完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 均通過（MCP protocol 47 passed／2 environment skips）；GUI／real-device acceptance：NOT RUN。可見 receiver 操作、實際提示交付與輸入序列化仍須在最後階段使用隔離合成 App fixture 驗收。
- **通過／失敗判準：**registry 單元測試只判定本機 bounded token 子切片。完整驗收仍要求獨立視窗操作可並行且 receiver 內容分離；共享鍵盤焦點及全域桌面操作必須有序；跨 client token 不得接受；提示清楚指示操作者與目標位置，不取焦點、不攔截點擊，也不出現在用於判位的截圖中。單一 MCP 連線的請求仍序列化，不能據此宣稱連線內並行或第 7 項完成。
- **停止／安全條件：**不得以同一 MCP session 的順序測試宣稱工作階段隔離或並行驗收。提示意外取得焦點、跨視窗派送、receiver 計數不一致或前景／游標變更時立即停止；不將任何輸入送到真實 App。
- **證據欄位：**implementation status/build、匿名 client/session enum、fixture/window 隔離結果、dispatch／receiver 順序與計數、跨 client token 拒絕、提示可見／焦點／capture 排除布林值、foreground/pointer changed、cleanup。

**本次跨 Helper 選單列操作概覽（2026-12-16）：**`OperationPromptTests` 的合成暫存目錄測試覆蓋多 Helper 聚合、app-neutral runtime 路徑與 Application Support decoy 排除、最多 6 筆的顯示上限及 overflow count、60 秒 expiry、missing／corrupt registry fail-closed、逾期記錄唯讀保留、presentation 欄位不含 UUID／PID／window ID：PASS。`swiftc -frontend -parse` 檢查 App Swift sources：PASS。完整隔離快照 `scripts/ci.sh` 首次在 Codex sandbox 的 SwiftUI macro expansion 遇到 `sandbox_apply: Operation not permitted`；相同 toolchain 與專案路徑在 host-permitted context 重跑後，完整本機 CI：PASS，protocol tests 47 passed／2 environment skips。選單 GUI、真實 Helper／App、TCC 與 real-device acceptance：NOT RUN。

- **後續一般登入桌面的選單驗收：**以兩個隔離 synthetic Helper 在合成 fixture 執行操作，打開 MacControl.app 選單及按「Refresh Active Operations」；確認總數對應有效登記、最多顯示 6 筆且額外數量正確，每列僅顯示清理後 client 名稱、target app 名稱和背景／桌面位置。確認缺少／忙碌／損壞 registry 時是「無法讀取」，不顯示 0；UUID、PID、slot、window ID、路徑、refs、screenshot IDs 及 request content 不得出現。確認選單開啟與明確刷新可更新內容，沒有背景輪詢。
- **測試資料邊界：**missing／corrupt registry 與 Application Support decoy 只以離線 synthetic temp-directory tests 驗證；不得破壞或修改登入使用者的 runtime registry 或任何 App 的 Application Support。

### PROMPT-01：Helper 操作時可見提示

- **狀態：NOT RUN（0.108.57/build 190）。**production resolver 從 AX ref PID／bundle 或 local screenshot-session surface PID 取得 target app localized name；本機 `OperationPromptTests` 合成 policy contract 確認顯示值只能是 resolver 回傳的名稱，且 ref／screenshot token／window title／文字／檔案路徑不會作為提示 fallback。owner-only atomic slot reservation 的 8-process test 已連續 5 次通過。另有雙 `MacControlMCPSession` synthetic stdio fixture 驗證 production prompt IPC records 的跨 process client／target attribution 與 call-scoped 清理；這沒有展示 AppKit 提示，也不驗證 production MacControl handler 或 ScreenCaptureKit 畫面。實機驗收仍須在一般登入桌面使用兩個獨立合成 MCP client／Helper process，各自帶入含控制字元、空白及超長值的 `initialize.clientInfo.name`，對隔離 fixture app 呼叫背景與桌面操作。確認提示只顯示清理後的 client 名稱、fixture app 名稱及「背景／桌面」位置；缺失／清理後為空時顯示本地化 fallback；不顯示 UUID、window title、對話、輸入或檔案內容。
- **非互動與 capture 檢查：**提示可見期間，確認 Helper 與 target app 均不被啟用、前景視窗及實體指標不變、提示不取得鍵盤焦點且點擊可穿透；對 full-display 與 display-crop 截圖確認 prompt window 明確由 ScreenCaptureKit filter 排除。不要用 `.sharingType = .none` 作為排除證據。
- **生命週期與並行：**逐一確認正常回傳、fixture 取消、fixture 失敗、stdin 關閉與 SIGTERM 後提示及該 Helper 專屬 IPC record 清除；同時啟動時兩個 prompt 都可見且各自 retire 不刪除另一個 record。只用合成 client／fixture Helper 模擬硬崩潰，讓另一個 Helper 保持執行但不再呼叫 prompt，等待至少 80 秒；以私有 runtime 測試檢查過期 record 已被週期 reaper 清除，並確認仍 active 的 record 保留。另停止所有 Helper，確認孤兒檔會留在 private runtime directory，直到下一次 Helper 啟動時的清理；沒有永久背景 daemon。這些步驟不傳送訊息、不操作 LINE／WeChat 或其他真實對話、不觸發 TCC／改權限；單一 prompt window UI 的實機驗收目前仍未執行。

### VIS-01：標記截圖、人工選點與一次性 token

- **狀態：READY（限合成視窗）；本次結果：NOT RUN。**
- **環境與前置條件：**使用背景 AppKit fixture 的唯一色塊／button，取得完整新背景截圖；不在 LINE／WeChat 做此案。
- **操作步驟：**用 `mac_screenshot_markup` 設定 `include_ocr_candidates:true` 和 `number_ocr_candidates:true` 取得含本機 OCR candidate 徽章的標記圖；核對可見徽章編號、candidate `index` 和 `marker_bounds` 一一對應，再人工確認合成目標。嘗試在徽章像素 click 並拖曳穿過徽章，確認都在 dispatch 前拒絕且 receiver 計數不變；再只用同一張 image 的座標與 screenshot ID 點選合成目標，取新圖並核對 receiver marker。可另以 `mac_computer_use action=zoom` 對同一圖的局部 ROI 只讀放大，再以產品契約要求的有效新 token 操作。
- **通過／失敗判準：**徽章與 candidate 編號／邊界正確對應；徽章輸入及遮蔽區 input 都在 dispatch 前拒絕；命中唯一 synthetic target、receiver click 計數恰為 1，後續使用舊 ID 被拒絕。OCR candidate 本身不被當作輸入授權。縮圖、遮蔽區、徽章、候選歧義及不一致座標均不得 dispatch；任一徽章無法安全放置時呼叫 fail closed 且不發出新可用 token。
- **停止／安全條件：**選點前後視窗、前景、尺寸或幾何變更即停止並重新觀察；不可拿 display 座標當 window 座標。
- **證據欄位：**capture method／尺寸／coordinate-space、candidate count bucket、人工選定布林值、index／marker_bounds 對應布林值、badge click／drag refusal、receiver click count、stale-token rejection、foreground/pointer changed。

### VIS-02：以 OCR 候選索引執行背景單擊

- **狀態：READY（限合成 AppKit 視窗）；本次結果：NOT RUN。**對應 `mac_mouse.ocr_candidate_index`；實機操作仍保留到最後驗收階段。
- **環境與前置條件：**使用專案的背景 AppKit fixture，建立帶有兩個可辨識文字候選的按鈕；按鈕接收端只記錄 click 次數和固定 marker，不記文字或座標。解鎖桌面，確認 Accessibility、Screen Recording 及必要 event-post 權限已由操作者預先授予；測試不修改權限，也不使用 LINE／WeChat 或真實對話。
- **操作步驟：**先確認另一個已知 App 在前景，以 `background:true` 呼叫 `mac_screenshot_markup`，設定 `include_ocr_candidates:true`、`number_ocr_candidates:true` 和 `ocr:true`。核對畫面徽章與候選 index，選定落在按鈕原始 OCR bounds 中心的候選。用同一張截圖的 `screenshot_id` 呼叫 `mac_mouse`，一次以 `method=mouse`、另一次重新擷取後以 `method=auto` 測試；兩次均只傳 `ocr_candidate_index`，不傳 x/y。每個負向案例使用新截圖，分別測錯誤／過期 ID、未編號索引、0／小數／布林索引、座標欄位衝突、非 click action、`background:false`、`sky_click`；受保護中心點若合成視窗能穩定產生該條件則測試，否則記為 SKIP（離線 resolver fixture 已覆蓋）。
- **通過／失敗判準：**`method=mouse` 的事件位置必須對應 OCR 原 bounds 中心而非徽章；`method=auto` 只要求成功點擊合成按鈕，並依實際路由記錄 AXPress 或滑鼠結果，不要求 AXPress 回報滑鼠座標。兩種 method 的 receiver click 計數各恰為 1，輸入後舊 ID 必須拒絕。負向案例均在 AX／滑鼠事件送達前拒絕，receiver 計數維持 0。記錄前景與實體游標是否改變；MacControl 不得主動啟用目標 App 或移動實體游標。若 fixture 自行切到前景，停止後續輸入並將該次標為 App 行為，不視為背景未切換證據。不得盲目重試 outcome unknown。
- **停止／安全條件：**視窗程序／window ID／幾何、前景基線或截圖尺寸改變時立即停止並重新觀察；任何拒絕案例若 receiver 計數增加、游標移動或輸入結果不明，停止整組測試，不再嘗試相同動作。全程不使用顯示器座標、真實 App 或真實使用者內容。
- **證據欄位：**OS／fixture／server 版本、capture method／尺寸、候選數量 bucket、index-to-bounds-center 布林值、`mouse`／`auto` 固定結果 enum、receiver click counts、拒絕案例 enum、舊 ID 拒絕布林值、foreground／pointer changed、cleanup 結果。不得保存截圖、OCR 文字、實際 index、bounds、screenshot ID、PID 或 window ID。

### REGION-01：合成區域文字／像素差異與有界等待

- **狀態：BLOCKED（GUI fixture 曾在進入 wait 前因遮擋／尺寸無法證明而安全 SKIP）；本次結果：NOT RUN。**入口：[`tests/test_region_wait_gui.py`](../tests/test_region_wait_gui.py)。
- **環境與前置條件：**解鎖、閒置桌面及已授權的同登入 session server；合成 RegionWait fixture 完全位於指定 anchor window 之下且 WindowServer 能確認 z-order。
- **操作步驟：**依 runner 說明設定 `MACCONTROL_RUN_REGION_WAIT_GUI=1`、`MACCONTROL_REGION_WAIT_USER_IDLE=1` 和 `MAC_CONTROL_SERVER`。執行固定動畫停止、延遲出現測試文字與 timeout 情境；只觀察，不送鍵鼠事件。
- **通過／失敗判準：**文字／pixel evidence 只在指定 ROI 穩定後出現，期限及觀察上限有效；逾時回固定原因且不發新 screenshot ID。像素外區域動畫不影響 ROI 結果。
- **停止／安全條件：**anchor、尺寸、遮擋關係、前景 PID 或游標任一不穩，開始等待前即 skip。不得移動使用者視窗來滿足 fixture 幾何。
- **證據欄位：**OS/server/fixture、preflight geometry/z-order 布林值、capture size、observation count bucket、stop reason、是否發新 token、foreground/pointer changed。

### REGION-02：`wait_region` 分離變更區域清單

- **狀態：READY FOR FUTURE OPT-IN；本次結果：NOT RUN（本次未開啟 GUI）。**入口：[`tests/test_region_wait_gui.py`](../tests/test_region_wait_gui.py) 的 opt-in acceptance。此項延伸 REGION-01，不代表該案例的其他驗收已通過。
- **環境與前置條件：**解鎖且有人看顧的閒置桌面、已具備權限的同登入 session server，以及可完整遮在當前 anchor 視窗下的合成 RegionWait fixture。桌面、前景 PID、游標、anchor／fixture 幾何與 z-order 都必須由既有 preflight 證明；不可為測試移動使用者視窗、變更權限或開啟權限提示。
- **操作步驟：**使用 REGION-01 所列的三個 opt-in 環境旗標及本機 `.build/mac-control-mcp`。runner 對 fixture 的 patch-free `regions-baseline` 狀態取一張截圖，再以該新 ID 只呼叫一次 `wait_region`，設定 `include_pixel_diff: true`、`require_change: true` 與 `TARGET_REGION`；fixture 透過私有控制檔延遲切換為兩個分離色塊，同時持續繪製 ROI 外動畫。只讀取觀察結果，不送鍵盤、滑鼠或 HID 輸入。
- **通過／失敗判準：**成功結果必須包含恰好兩個 8 連通變更區域，順序由上到下、再由左到右；每個半開 bounds 都為正尺寸、位於請求 ROI 內、彼此不重疊；兩個正的 changed-pixel count 相加等於 aggregate count，aggregate bounds 等於兩區域 bounds 的 union，且 `regions_truncated` 為 `false`。成功 token 應是新 ID；若等待失敗，error 與 content 不得帶新 screenshot token 或 image，runner 不重試且不聲稱已有新 token。
- **停止／安全條件：**preflight 無法證明桌面閒置、anchor、遮擋、尺寸、z-order、前景或游標維持不變時，在呼叫 wait 前安全 skip；執行中出現變更、權限提示、非預期輸入或 fixture cleanup 失敗即停止並記錄固定原因。第一次 changed-region wait 發生錯誤後不得再呼叫一次來取得較佳結果。
- **允許證據：**OS／server／fixture 版本、`include_pixel_diff` 布林值、合成資料的區域數與順序、半開 bounds、像素數和 aggregate 對應布林值、`regions_truncated`、fixture tick delta、耗時、token 新舊布林值、錯誤碼與 retry count。不得保存或附上 screenshot ID、原始截圖、OCR／使用者文字、PID／window ID、前景 App 名稱或其他使用者資料。

### DIAG-01：能力與狀態診斷不觸發權限提示

- **狀態：READY；本次結果：NOT RUN。**
- **環境與前置條件：**一般本機登入桌面；可以使用 `mac_status`／`mac_diagnostics` 唯讀路徑。只觀察當前既有設定，不刻意製造缺權限情境。
- **操作步驟：**呼叫 `mac_status` 和 `mac_diagnostics`，檢查目前 TCC、擷取元件及 extension 登記狀態；不要呼叫擷取、輸入、Safari extension 或請求權限的工具。若該機原本就缺少權限，只確認診斷如實回報，不嘗試實際操作。
- **通過／失敗判準：**回報只使用 schema 的固定狀態／原因 enum；狀態未知時保持 unknown；不打開權限提示、不建立 extension 連線。Safari 登記狀態不得解讀成可達或已連線。
- **停止／安全條件：**任何權限 prompt 出現即取消並記 `FAIL: unexpected_prompt`；不得選取「允許」或變更設定。
- **證據欄位：**OS/server 版本、diagnostic fields 的固定 enum／布林值、prompt_count、extension_request_count、敏感欄位輸出檢查。

## AX 文字、選單與檔案對話框

### AX-TEXT-01：合成文字編輯器精確選取範圍／游標位置

- **狀態：BLOCKED（目前 live AX runner 尚未完成 receiver acceptance，且 Launch Services fixture 曾無法由 `NSWorkspace` 找到）；本次結果：NOT RUN。**入口：[`tests/test_ax_text_selection_gui.py`](../tests/test_ax_text_selection_gui.py)。
- **環境與前置條件：**閒置、解鎖桌面；已授權 Accessibility；server 與 fixture 必須處於同一登入 session；合成編輯器含兩處相同短句、繁中、組合字與 emoji；焦點由 fixture 自行設定並確認。
- **操作步驟：**依檔頭 opt-in flags 執行 `MACCONTROL_RUN_AX_TEXT_SELECTION_GUI=1 MACCONTROL_AX_TEXT_SELECTION_USER_IDLE=1 MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" python3 -B tests/test_ax_text_selection_gui.py`。僅操作合成欄位，選取第二個完全相同的目標範圍，再把游標放在指定 UTF-16 邊界。
- **通過／失敗判準：**receiver 確認選取 range 及前後原文，範圍不以 UTF-8 byte 或 Unicode scalar 誤算；沒有輸入或欄位值變化。無法證明目前 focused ref／tree 完整時 `SKIP`。
- **停止／安全條件：**不嘗試把背景欄位聚焦；若 LS register 成功但 app launch 回 `APP_NOT_FOUND`，直接記 blocker，不重試 register 或 reset LS database。
- **證據欄位：**OS/server/fixture 版本、UTF-16 expected/actual range match 布林值、focused ref matched、field changed、cleanup／foreground／pointer state、skip reason。

### MENU-01：唯讀 `File → Export` 完整 menu path

- **狀態：FIXTURE POLICY CORRECTED；背景 `.regular` fixture 已取得 AXMenuBar，但閉合的 `File → Export` 子選單在 path index 0 回 `noMatch`，略過 production read-only assertion。明確 opt-in 的前景 mutation fixture 受 macOS `sandbox_extension_issue_file_to_process` 阻擋，未送出 AXPress；production AX/MCP acceptance：NOT RUN，KNOWN ISSUE。**入口：[`tests/test_menu_path_ax_integration.py`](../tests/test_menu_path_ax_integration.py)、[`tests/MenuPathAXIntegration.swift`](../tests/MenuPathAXIntegration.swift)。
- **一般 NSMenu production result-mapping fixture（0.116.2/build 205；2026-12-17）：**預設 `scripts/ci.sh` 執行的 `MenuPathAppKitIntegration` 使用本機 in-memory `NSMenu` 與 test-side AX reader adapter，呼叫 production `MenuPathResolver` 及 production `MenuPathToolResultMapping`。它核對精確 `File → Export` component／role／ref 和 summary、唯讀預設、逐層展開 attempts／acknowledgements、leaf attempt／acknowledgement 但不宣稱 effect 已驗證，以及 duplicate `Export` 時 ambiguity 與零 target/action effect。這不啟動 `.app`、GUI、Accessibility API、TCC 或 MCP server；不證明 production AX reader 或 `mac_menu_resolve` live handler。只有離線 fixture 驗證，不改變 MENU-01 live AX/MCP 狀態。
- **本機子程序較早的 recheck（2026-12-17；後續 host-permitted 結果見下）：**repo build 的 server 只讀 `mac_status` 回報 `accessibility=false`、`screen_recording=false`、`screen_locked=true`、`curtain_state=fault`、`display_available=false`；同時 host MacControl 回報登入桌面可用，而 MacExec `host_exec_enabled=false`。當時 runner 在啟動 fixture child 前安全跳過；沒有啟動 fixture、呼叫 `mac_menu_resolve`、變更權限或使用 host execution。該次輸出不能判定產品 AX resolver；後續 host-permitted 執行已能通過 server preflight，結果見下方。
- **本機 fake-MCP 嘗試（2026-12-14）：**整合 binary 編譯成功；fake server 完成 initialize 與 `mac_status` 後，windowless AppKit child 回報 `Could not register the background AppKit fixture.`，未到 readiness。沒有呼叫 `mac_menu_resolve`、AX API 或啟動／點擊選單；沒有要求或變更權限。child 啟動失敗，因此 fake-MCP `File → Export` 路徑未驗證。
- **fixture bootstrap retry（2026-12-14）：**runner 改為在 `.build` 附近建立唯一 `LSUIElement` app bundle，child 採 `.accessory` policy；Swift fixture compile 成功，runner tests 9/9 通過。opt-in 本機整合呼叫完成 MCP initialize 與 `mac_status`，但桌面 preflight 判定鎖屏或 Screen Curtain 非 off，回 `SKIP`，沒有啟動 child／取得 readiness／呼叫 `mac_menu_resolve`。因此不能宣稱 accessory bundle 已解決先前 `.regular` 註冊錯誤；沒有權限提示、TCC 或設定變更。
- **host-permitted 唯讀整合結果（2026-12-17）：**目前 host `mac_status` 與 repo server preflight 都回報 Accessibility 已授權、桌面解鎖、Screen Curtain off、display 可用；fixture process-level AX trust 也通過，child 已啟動。fixture 仍採 accessory policy，direct AX resolver 取得 AXMenuBar 後，在 `File → Export` 的 path index 0 回 `noMatch`；失敗發生於 MCP `mac_menu_resolve` 呼叫之前。read-only runner 正常收尾並驗證 child／server cleanup，前景未改變，沒有 AXPress、TCC prompt 或設定變更。這證明先前的 desktop/session preflight 阻擋已排除，但不能據此判定 production resolver 失敗。因正常 menu-bearing fixture 的測試可能需要切換 activation policy 或前景，本次沒有嘗試 `.regular`、啟用 fixture 或變更桌面。
- **2026-12-17 fixture policy correction：**runner 將測試 executable 包成一般 `.app`（不設 `LSUIElement`），所有 menu child 使用 `.regular`；read-only child 不呼叫 activate，mutation child 保留既有前景啟用行為。一般 fixture 在 binary validation、bundle packaging 和 child launch 前都需要 `MACCONTROL_MENU_PATH_AX_USER_IDLE=1`；mutation 仍額外要求 `MACCONTROL_RUN_MENU_PATH_AX_MUTATION_INTEGRATION=1` 與 `MACCONTROL_MENU_PATH_AX_MUTATION_USER_IDLE=1`。cleanup 僅在 fixture PID 仍是前景時才嘗試恢復原 app；若另一個 app 已成為前景，不會重新啟用原 app。這項修正後的 AX 結果見下方本機整合嘗試紀錄。
- **一般 `.regular` read-only 本機整合嘗試（2026-12-17）：**在 `/private/tmp` 的隔離專案副本中，以 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1` 執行預設 CI script。sandbox 內第一次重跑在 Xcode `SwiftUIMacros` malformed response 停止；依相同 toolchain／工作目錄的 host-permitted 重試，server desktop preflight 與 fixture process-level AX trust 通過，child 回報 background-ready，未成為前景。讀取器取得該 fixture 的 `AXMenuBar`，但 `File → Export` 在 path index 0 回 `noMatch`，所以未進入 MCP `mac_menu_resolve` assertion；沒有 AXPress、submenu 展開或 mutation。系統同時輸出 `sandbox_extension_issue_file_to_process ... Operation not permitted`。runner 正常停止並回收 child、清除暫存 `.app`，並驗證前景維持原程序；沒有 TCC prompt、設定變更或操作真實 App。這是環境／fixture 可見性 blocker，不能據此判定 production MCP resolver 有缺陷或通過；MENU-01 維持 known issue。
- **前景 mutation fixture host-permitted 嘗試（0.116.5/build 208；2026-12-17）：**在隔離副本以四個明確 idle／mutation opt-in 跑完整 `scripts/ci.sh`。背景 `.regular` child 取得 `AXMenuBar`，但閉合 `File` 子選單不可讀，所以 runner 清楚標記 production read-only MCP assertion 為 skipped，沒有呼叫該 handler。其後 mutation child 啟動時 macOS 多次回報 `sandbox_extension_issue_file_to_process ... Operation not permitted`；child 未成為 frontmost，startup guard 在第一個 AXPress 前拒絕。server 與 child 都已回收、暫存 `.app` 已清除、原前景未被搶回；沒有送出 submenu／leaf press、變更 TCC 或操作真實 App。該系統級啟動／前景阻擋列為 MENU-02 known issue，不能聲稱 production AX/MCP handler 通過。
- **最終完整 local CI 重跑（2026-12-17）：**預設 GUI opt-in 清空；sandbox 內的 `scripts/ci.sh` 在 `scripts/check-localization.sh` 編譯 SwiftUI localized strings 時，SwiftUI macro server 回 malformed response，exit 1。以同一 Xcode toolchain、同一 checkout 執行一次 host-permitted `sh scripts/ci.sh`，完整 local CI exit 0。opt-in GUI／實機案例依預設保持跳過，沒有啟動 GUI fixture；MENU-01／02 的 production AX/MCP acceptance 仍是 known issue。
- **環境與前置條件：**合成無視窗 AppKit menu fixture；同一登入 session 的 server；server 與 fixture process 的 Accessibility preflight 各自明確通過。先以 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1` opt in，再由操作者確認桌面閒置後設定 `MACCONTROL_MENU_PATH_AX_USER_IDLE=1`。mutation 另需其獨立 opt-in 和 idle attestation。
- **操作步驟：**完成 fixture build 後，以一般 runner 傳入 binary；唯讀驗收先確認 MCP `mac_status` 能證明解鎖、curtain off 及 Accessibility，再查 `File → Export`，不設 `open_submenus` 或 `press_target`。記錄 `.regular` read-only child 是否仍維持啟動前前景，以及 AXMenuBar/path 結果；若前景中途變為其他 app，cleanup 不得啟用原 app 搶回焦點。若 AXMenuBar 未公開或 path 不唯一，停止並記錄結果，不放寬 resolver。
- **通過／失敗判準：**PID/path/roles/refs 完整且一致；`press_target=false`、`open_submenus=false`，所有 press attempts 為零；fixture 和 server 都正常收尾。
- **停止／安全條件：**缺少一般 idle attestation、process-level AX denied 或 desktop 不可用時，runner 必須 `SKIP` 且不啟動 child；不得要求或修改 TCC。若清理時無法確認 fixture 已退出或前景復原狀態，回報失敗，不重試 activate 已被其他 app 取代的原前景 app。只記錄固定 path 結果，不保存 PID/ref。
- **證據欄位：**OS/server/fixture 版本、兩層 AX preflight 結果、path matched、press attempts、frontmost changed、child/server cleanup、skip reason。

### MENU-02：合成 submenu 展開與 leaf receiver 計數

- **狀態：LOCAL SYNTHETIC COVERAGE ADDED（0.108.23/build 156；離線 AppKit fixture 加入 deterministic path/action cases，opt-in AX/MCP fixture 加入 receiver-backed submenu／leaf cases）；host-permitted opt-in 前景執行受系統 sandbox extension 阻擋，未進入 AXPress；real-device 與 production AX/MCP acceptance：NOT RUN，KNOWN ISSUE。**menu runner 13/13、離線 `MenuPathTests` 與 `MenuPathAppKitIntegration` 通過；完整本機 `scripts/ci.sh` 的 host-permitted 重試 exit 0，GUI opt-in 預設跳過，詳見 MENU-01 的 local CI 重跑紀錄。
- **離線重跑：**`scripts/ci.sh` 會執行 `MenuPathAppKitIntegration`：核對 `File → Export` 與 `File → More → Recent` 完整解析、唯讀預設零 target/action、只 dispatch 精確選中的 `File`／`More` intermediate、只 dispatch `Export` leaf，並驗證一個 synthetic action effect 雖有 attempt/ack，product-side receiver confirmation 仍未知且不重送。此測試只用 in-memory `NSMenu`／`NSApplication.sendAction`，不呼叫 AX、MCP 或 GUI。
- **Opt-in AX/MCP fixture 前置條件：**runner 除既有 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1` 外，還要求 `MACCONTROL_RUN_MENU_PATH_AX_MUTATION_INTEGRATION=1` 及操作者明確確認桌面閒置 `MACCONTROL_MENU_PATH_AX_MUTATION_USER_IDLE=1`；同目錄必須有本機 `mac-control-mcp`，且 server `mac_status` 證明 Accessibility、解鎖及 Screen Curtain off。合成 receiver 會成為前景並顯示自己的唯一測試視窗，收尾時嘗試還原啟動前仍存活的前景程序。缺少 idle attestation 時 runner 在 binary/package/child launch 前安全 SKIP；preflight 不安全時不啟動 child、不提示或變更權限。
- **Opt-in 操作步驟：**先對 `File → More → Recent` 設 `open_submenus=true`，核對完整 path、兩個中間項目 `File`／`More` 各一次 attempt/ack，且 leaf 尚未送出；再以新 MCP call 設 `press_target=true` 對相同合成 leaf 送一次 AXPress。`Recent` receiver 只寫一筆本地合成 receipt 並關閉自己的測試視窗，使 post-press focused-window recheck 失敗；預期 error 為 `OUTCOME_UNKNOWN`，保留 `target_press_attempted`／`target_press_acknowledged`，receipt 恰一筆。
- **本次 host-permitted opt-in 嘗試：**前置 idle／mutation attestation 與 server 桌面 preflight 通過；background fixture 的閉合 submenu 不可解析，mutation child 又受 `sandbox_extension_issue_file_to_process` 拒絕而未成為 frontmost。沒有派送任何 submenu／leaf AXPress 或產生 receiver receipt。child、server 與臨時 `.app` 清理通過，原前景未變；列為環境 known issue，未宣稱 acceptance 通過。
- **通過／失敗判準：**離線 AppKit path/action fixture 通過不代表 production AX/MCP 已驗收。未來 opt-in AX/MCP 需按上述 attempts、acknowledgements、單次 receiver receipt、unknown outcome 與 cleanup 全數核對；AXPress acknowledgement 不能單獨作為 receiver effect verified。任何已開始的 press 若結果未知，不得重送。這次 opt-in 僅到啟動前阻擋，real-device acceptance 尚未執行。
- **停止／安全條件：**只有合成 fixture 可成為前景或接收 action；不得啟動第三方 App、操作使用者對話／文件、呼叫真實 Open／Save 或使用 Safari。若桌面安全條件或 Accessibility 不足，只保留安全 SKIP；不得提示、改設定、TCC 或權限。
- **證據欄位：**focused test／CI 結果、path components／roles、submenu attempt/ack 清單、leaf attempt/ack、合成 receipt count、unknown outcome、preflight／skip reason、foreground restore 與 process/server cleanup。不要保存 PID、refs、畫面或真實 app 資料。

### DIALOG-01：開啟／儲存 panel 綁定與檔名驗證

- **狀態：KNOWN ISSUE（完整綁定 file-dialog 流程尚未交付；本機 test-only receiver contract harness 已加入）；本次本機 contract 結果：PASS；原生 panel／GUI／實機結果：NOT RUN。**現有 `mac_dialog_inspect` 僅做唯讀 owner-sheet 偵測，不分辨 Open／Save、不核對 panel selection，也不執行面板操作。下列原生 panel 流程仍未實作，只能記 `N/A: not_implemented`，不可把 contract harness 或驗收程序準備完成寫成原生 dialog 通過。
- **已知阻擋：**新的 CI receiver harness 只驗證已注入的 exact fixture URL、取消零寫入及對既有 sentinel 的 exclusive-create refusal；它不建立原生 panel，也不能證明 panel owner、Open／Save 類型、OS file selection、派送或 receiver effect。原生證據缺口補齊前仍維持 unsupported。
- **本機 contract harness：**`tests/DialogFileReceiverIntegration.swift` 在每次執行時建立由本程序擁有、權限為 0700 且有唯一 identity marker 的 UUID 暫存根目錄；只在該目錄建立 target／decoy／sentinel。Receiver 僅接受唯一且精確等於 target 的 URL；拒絕 decoy／多選；cancel 前後比較完整目錄內容且確認 write count 為零；對 sentinel 使用 `O_EXCL | O_NOFOLLOW`，確認拒絕後 bytes、目錄 manifest 與 write count 不變。清理前重新核對 root identity、權限、marker、預期檔案清單與檔案 inode；任何差異就拒絕遞迴清理。此測試由預設 `scripts/ci.sh` 執行，不啟動 AppKit／GUI、MCP server、Open／Save panel、第三方 App 或 TCC 流程。
- **環境與前置條件：**使用本次新建、唯一且可清理的測試根目錄，以及專案自有的合成 receiver App；只建立內容為固定測試 bytes 的合成輸入檔與輸出 sentinel，不使用最近項目或使用者文件。MacControl server、receiver 和 GUI fixture 必須位於同一個已解鎖登入 desktop；依序確認 server 的 display、Screen Recording、Accessibility 與 Screen Curtain 狀態，以及 fixture 所需的 process-level Accessibility trust。若任何狀態無法確認，或需要變更 TCC／權限，於啟動 fixture 或面板前 `SKIP`。執行時由操作者明確確認閒置。
- **Open panel 操作步驟：**
  1. Receiver 從唯一合成 owner window 開啟原生 Open panel；只在這個測試根目錄放置一個合成輸入檔，並以 receiver 端預先設定的隨機內容摘要作為目標識別，不把路徑或檔名寫入測試 log。
  2. 以新取得的 owner window ref 觀察 panel。必須證明 ref 仍屬於原 owner，panel 類型確實為 Open，且唯一選取項目的 identity 與合成目標完全相符；缺少任一項或出現多個候選時，輸入／確認次數必須為零。
  3. 在獨立取消子案例中取消 panel，核對 receiver 的 open count 為零、來源 bytes 未變。成功子案例只確認一次，核對 receiver 收到的合成內容摘要與預期相符，且沒有讀取其他檔案。
- **Save panel 操作步驟：**
  1. Receiver 從另一個唯一 owner window 開啟原生 Save panel，使用測試專用的新 basename；先驗證新目標不存在，並在獨立碰撞子案例建立同名 sentinel，其內容含固定、不可覆寫的測試 bytes。
  2. 必須證明 panel 類型為 Save、owner 仍是原 window，且 filename 欄位與本次預期 basename 完全相符。新檔子案例只確認一次，之後由 receiver 核對輸出內容摘要；不以 AXPress acknowledgement 代替實際寫入證據。
  3. 取消子案例核對 receiver write count 為零。碰撞子案例必須在任何「Replace／Overwrite」確認之前停止或拒絕，確認既有 sentinel bytes／摘要不變且沒有新寫入；不得按下覆寫確認。
- **負向與變動案例：**逐項注入 stale owner ref、owner PID／啟動身分變更、跨程序 parent 缺失或不符、Open／Save 類型不明、零個／多個選取候選、filename 不符、panel tree 在讀取期間變動、AX 讀取失敗與操作結果未知。每一種情況都必須 fail closed；可能已派送的操作只准重新觀察，不得重送確認、另選候選或嘗試替代路徑。這些案例使用合成 receiver，不建立真實 Open／Save panel 以外的 App 狀態。
- **通過／失敗判準：**Open 成功子案例只收到一次且內容摘要相符；Open cancel 的 receiver count 為零。Save 新檔子案例只建立預期合成輸出；Save cancel 零寫入；同名碰撞時 sentinel 保持逐 byte 相同且不發出 overwrite confirm。owner、面板種類、選取或 filename 證據任一不足時 mutation count 必須為零。否則 `FAIL`；所需登入桌面／TCC 前置條件不成立時 `SKIP`，不得以手動操作替代。
- **停止／安全條件：**只可碰觸本次新建的唯一測試根目錄和合成 receiver。遇到任何使用者文件、非測試 App、OS／TCC 權限提示、非預期路徑、跨程序歧義、既有 sentinel 內容變更或清理失敗時立即停止；不允許批准權限提示、猜測 owner、覆寫檔案或在未知結果後重送。只清理已確認由本次 case 建立且位於唯一測試根目錄中的項目。
- **證據欄位：**implementation status、case enum（open/cancel/save-new/save-cancel/save-collision/negative）、owner/type/target match 布林值、dispatch／receiver count、固定 outcome enum、合成內容摘要比對結果、sentinel unchanged、cleanup verified；不記絕對路徑、檔名、原始 AX 屬性、panel 子樹或截圖。

### DIALOG-02：合成 owner window 的唯讀 AXSheet 偵測

- **本次結果：本機整合 harness 已加入；host-permitted synthetic GUI attempt 在 owner-window discovery 時受阻；live sheet summary 與實機驗收 NOT RUN。**本切片只驗同程序的空白直接 `AXSheet` 和無 sheet 狀態。DIALOG-01 的開啟／儲存操作流程仍未實作。
- **2026-12-17 host-permitted synthetic GUI attempt：**sandbox 內的 runner 在 `DesktopSnapshot.capture` 前置條件停止，沒有啟動 fixture；相同 Xcode/toolchain 的 host-permitted 重試確認桌面未鎖、display 可用、Screen Curtain off，啟動了背景合成 child。MCP status 和 `mac_list_apps` 通過後，`mac_find` 未回傳唯一完整的合成 `AXWindow`，故沒有呼叫 `mac_dialog_inspect`、截圖、AX action 或視覺 fallback。child/server 清理成功，原前景與游標未變；這是 owner AXWindow 可見性 known issue，不代表 sheet-inspector 通過或失效。
- **2026-12-17 sandboxed opt-in follow-up：**取得使用者閒置許可並確認 macOS 未鎖、Accessibility／Screen Recording 已有權限、Screen Curtain 關閉後，執行既有 opt-in runner。runner 在 `DesktopSnapshot.capture` 因 `CGEvent` 未提供游標位置而停止，位於 MCP client/server 啟動之前；沒有啟動 AppKit fixture、MCP server 或輸入事件，也沒有修改 TCC。依使用者要求維持 sandbox，未在 sandbox 外重試；本機 GUI harness 仍未驗收。
- **Sandbox preflight runner update：**fixture runner 現在先啟動本機 MCP client，從第一個 `mac_status` 讀取游標與前景名稱／bundle，並與 `NSWorkspace` 前景核對；每個 fixture child 啟動前及清理後都重新讀取 status 比對游標與前景。直接 `CGEvent` 游標讀取已移除。這是 test-harness 調整，尚未重跑 live GUI；因此不改變 DIALOG-02 的 NOT RUN 狀態，也不解決先前 host-permitted runner 找不到唯一 AXWindow 的限制。
- **2026-12-17 host-permitted opt-in rerun：**使用者確認桌面閒置後，runner 的 MCP preflight 通過，`mac_list_apps` 確認唯一合成 child 為 inactive；但 `mac_find` 沒有回傳唯一完整的 synthetic `AXWindow`，所以沒有呼叫 `mac_dialog_inspect`、截圖、AX action 或視覺 fallback。fixture 與 server 清理路徑未回報錯誤。結束後另讀 `mac_status` 時，前景為 VirtualBox VM，而測試起跑前景為 ChatGPT；該版 runner 在 body 失敗時會略過清理後桌面檢查，無法判定這項變化來自 fixture、執行環境或外部桌面活動。未修改 TCC／系統設定。runner 現在於 fixture 清理成功後，不論測試 body 成敗都分別執行本機 `NSWorkspace` 與 MCP status 的前景／游標檢查，並合併錯誤；此修正尚未再跑 live GUI，因此保留 owner `AXWindow` discovery 與桌面狀態 known issue。
- **本機 CI 環境處理：**`scripts/ci.sh` 會編譯 `DialogInspectIntegration.swift`、跑 Python gate contract，然後呼叫 runner 的預設路徑；未設定 live GUI opt-in 時 runner 在檢查任何執行檔前退出，不會啟動 MCP server、AppKit fixture 或變更 Launch Services／TCC。既有 stdio smoke 檢查 schema、read-only 標記及額外參數在派送前遭拒；這些檢查都不代表即時 AX 驗收通過。
- **失敗路徑回歸與完整本機 CI（2026-12-17）：**新增 `--self-test`，在沒有 TCC、GUI 或 MCP server 的情況下，注入 body、前景檢查與 MCP status 錯誤，驗證清理後兩項檢查都執行並保留三種錯誤；`scripts/ci.sh` 編譯 fixture 後即執行此測試，結果 PASS。完整 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 先在 sandbox 因 `sandbox_apply`／SwiftUI macro server malformed response 失敗，再於相同 Xcode toolchain 的 host-permitted 隔離 `/private/tmp` checkout exit 0。GUI opt-in 未設定，這次 CI 沒有啟動任何 GUI fixture；不代表 DIALOG-02 live acceptance 通過。
- **Live GUI opt-in：**僅在本機使用已編譯的 `.build/dialog-inspect-integration` 與 `.build/mac-control-mcp`，同時設定 `MACCONTROL_RUN_DIALOG_INSPECT_GUI=1` 及 `MACCONTROL_DIALOG_INSPECT_USER_IDLE=I_AM_IDLE` 才會進入 live path：`MACCONTROL_RUN_DIALOG_INSPECT_GUI=1 MACCONTROL_DIALOG_INSPECT_USER_IDLE=I_AM_IDLE python3 -B tests/test_dialog_inspect_gui.py .build/dialog-inspect-integration --server .build/mac-control-mcp`。Accessibility 必須已授予；runner 只讀取現有權限，不要求提示或修改 TCC。server 的 `mac_status` 需確認桌面解鎖、display 可用且 Curtain 為 off；不符合時在建立 fixture 前安全 skip。
- **Fixture 與操作步驟：**fixture 以直接 `Process` 啟動單一合成 AppKit 程序；只建立有唯一合成標題的空白 owner window，再分別測無 sheet 與直接附掛空白同程序 `AXSheet`。確認 app 名稱只對應該 fixture PID，取得新 owner ref，以精確 app/ref 呼叫唯讀 `mac_dialog_inspect`。不建立跨程序 sheet，不按控制項、不選檔、不啟動或操作任何其他 app。前後比對 frontmost PID 與 cursor；只以啟動的 PID/process-start identity 清理子程序，身份不符就不送 signal。
- **已知平台限制：**本機 live path 尚未執行，尚未證明未啟用的 AppKit 程序能穩定把 `beginSheet` 暴露為直接 AXSheet。若 AX 結構缺失，或建立／附掛 sheet 改變 foreground 或 cursor，該次必須 FAIL 並記為環境限制；不可用 app activation、mouse/key event 或 Launch Services fallback 讓案例通過。
- **後續實機驗收步驟：**在已具 Accessibility trust 且使用者明確確認閒置的隔離 macOS 驗收身分，再測同程序 sheet、無 sheet。跨程序直屬 sheet、跨程序非 sheet、錯誤／缺少 `AXParent`、process-start 不穩定、多個 sheet 和 AX 讀取失敗仍屬後續獨立驗收案例；只接受明確合成程序，並核對 fail-closed 結果，不嘗試修復或操作 panel。
- **通過／失敗判準：**唯一、穩定、同程序的直接 `AXSheet` 回 `status=found`、`surface_kind=sheet`、`owner_match=true`。跨程序 direct sheet 只有在 `AXParent` `CFEqual` 為該精確 owner，child PID 的 process-start 身分於 parent 讀取前後可讀且相同，且 owner/ref 程序、AXWindow role 與 direct-child list 維持穩定時才可回 `found`。完整穩定且沒有直接 sheet 回 `none`／`none`／`false`。parent 不符、process-start 身分改變、多個候選或跨程序非 sheet 子項回 `unknown`；parent／process-start 無法讀取、AX 讀取逾時／失敗或 direct-child list 變動回 `unavailable`；兩種失敗時 `owner_match` 都為 null。成功回應含固定摘要欄位；只有 found 且 owner 已驗證的 sheet 或同程序 dialog 才附固定 fallback/guidance；不回傳 title、description、value、identifier、檔名、路徑、PID、window ID 或 AX 子樹。Screen Curtain preparing/releasing/fault 階段仍應封鎖此工具。
- **停止／安全條件：**若出現任何非合成視窗、真實 Open/Save panel、權限提示、跨程序歧義或需要按鈕／檔案操作，立即停止。不得選檔、按下、接受、取消或讀取檔案系統；不請求或修改 Accessibility/TCC 權限。
- **允許證據：**fixture build/version、合成案例 enum、固定摘要欄位及符合條件時的固定 fallback/guidance、ref 新鮮度布林值及工具是否被 Curtain policy 封鎖。不得留存畫面、AX 原始屬性、程序或視窗識別資訊、檔名與路徑。

### DIALOG-03：直接 AXDialog subrole 的一般分類

- **狀態：LOCAL SYNTHETIC CLASSIFIER／GUIDANCE CONTRACT TESTED；真實 AppKit AX 與背景視覺交接實機驗收：NOT RUN。**此案例不操作 `NSOpenPanel`／`NSSavePanel`；generic dialog 不判斷 Open／Save，也不暴露面板內容或執行檔案操作。
- **本機離線案例：**合成 evidence 驗證 direct same-process `AXWindow` + `AXDialog` 回 `status=found`、`surface_kind=dialog`、`owner_match=true`，並回傳固定 background screenshot handoff；合約要求同 app、`background:true` 截圖並檢視、以新 `screenshot_id` 一次執行一個背景視覺動作，每次檢視新圖；panel／目標未出現在圖中就停止、不送 input，且不重用 AX ref／ID。一般 `AXStandardWindow` 仍是 no-surface；foreign-process `AXDialog`、重複 dialog 或多個 surface fail closed；unstable read 回 `unavailable`。這只驗證 synthetic contract，不證明真實 AppKit AX 結構、Open／Save 類型或動作效果。
- **真實 GUI 後續驗收：**只在閒置、已授權的專用 macOS fixture 檢查合成 direct AXWindow 的 role/subrole 初讀與重讀一致性；不啟用視窗、不點擊、不輸入、不跟隨 guidance 截圖或操作面板，也不開啟檔案面板。AX 結構或 subrole 不可讀、變動或跨程序時不得回報已驗證 dialog；背景 visual handoff acceptance 仍 pending。
- **證據欄位：**固定 `status`／`surface_kind`／`owner_match`、唯一性與穩定性布林值、輸入計數為零；不記錄標題、檔名、路徑、AX 原始屬性或畫面。

## 瀏覽器、workflow 與 timeline

**Safari 範圍：**依使用者指示，Safari 專屬功能及其實機驗收不列為交付條件；保留既有實作，不新增 Safari-specific code。以下瀏覽器案例以 Chrome／Firefox 驗收。

### BROWSER-01：本機網站控制項快照與單次 DOM action

- **狀態：READY（Chrome／Firefox）；Safari：OUT OF SCOPE；本次結果：NOT RUN。**參考：[Browser Control](BROWSER_CONTROL.zh-TW.md)。
- **環境與前置條件：**全新隔離測試 profile；載入本專案 extension；只有 `http://127.0.0.1`／本機測試 origin；fixture 提供唯一按鈕和 receiver counter，不載入帳號資料。
- **操作步驟：**確認 extension 只授權本機 origin；呼叫 `mac_browser_tabs`、`mac_browser_snapshot`；對唯一 synthetic button 用 fresh ref 執行一次 click，再以新 snapshot 和 fixture receiver 狀態核對。Chrome、Firefox 分開記錄版本。
- **通過／失敗判準：**snapshot 只含可見控制項；ref 每次刷新；receiver count 恰為 1。未授權 origin、歧義、stale ref 或 tab identity mismatch 必須拒絕，不另開 tab、不重試。
- **停止／安全條件：**extension/site permission 未事先存在即 `SKIP`，不在測試中核准。不得導向公網、登入真實 profile 或對使用者分頁操作。
- **證據欄位：**browser/extension 版本、local-origin authorized 布林值、snapshot truncation、unique target count、receiver click count、stale-ref rejection、tab count delta。

### BROWSER-02：可見正文、同 origin 導覽與未授權 redirect

- **狀態：READY（Chrome／Firefox）；Safari：OUT OF SCOPE；本次結果：NOT RUN。**
- **環境與前置條件：**本機 web server 提供兩個同 origin 頁面和一個不在 extension 授權清單的本機 origin；頁面只含隨機合成段落、表格與 hidden sentinel。
- **操作步驟：**以 `include_content=true` 分頁讀取可見內容；同一既有 tab 導覽到第二頁並用 fresh snapshot/readback 核對；最後以 fixture redirect 嘗試跨至未授權 origin。
- **通過／失敗判準：**只有可見內容回傳；hidden/form values 不出現；cursor 單次使用、文檔變更或過期時拒絕續讀；同 origin 頁面只更新指定 tab；跨 origin 未授權後不讀取新 DOM。
- **停止／安全條件：**不連外、不放真實 cookie 或 credentials；來源、目的地權限任何未知即停止，不自動降級到畫面操作。
- **證據欄位：**browser/extension 版本、頁數／項目數 bucket、cursor error enum、tab count before/after、navigation delivered/verified 布林值、hidden-sentinel absent。

### BROWSER-03：Chrome／Firefox 本機合成下載

- **狀態：部分完成（Chrome／Firefox 離線下載與 managed dispatch-time grant／identity contract PASS；Swift enforcement contract PASS、`tests/test_browser_extension.py` 25/25；實際瀏覽器／receiver hash 尚未驗收；Safari：OUT OF SCOPE）；live 結果：NOT RUN。**
- **環境與前置條件：**隔離 browser profile；local server 提供固定小檔和完整接收端雜湊；Chrome／Firefox 的 `downloads` 權限已由使用者事先授予。
- **操作步驟：**在已授權 local origin 呼叫一次 download，使用唯讀 status 輪詢到 completed，再由本機 fixture 核對內容 hash。
- **通過／失敗判準：**Chrome／Firefox 完成狀態與 receiver hash 相符、byte count 正確、同名既有 synthetic file 保留。
- **停止／安全條件：**未預授權 downloads 時 `SKIP`，不顯示權限提示。未知開始或回覆遺失時先看隔離 profile 的 Downloads 狀態，不重送。
- **證據欄位：**browser/extension 版本、permission state、download status enum、byte count、hash matched、dispatch count。

### BROWSER-04：網頁檔案上傳

- **狀態：部分完成（安全視覺交接、production workflow gate 與本機 component-integration contract 已交付）。本機離線零派送／隱私合約 PASS（`tests/test_browser_extension.py` 26/26）；synthetic upload receiver 合約 PASS（`tests/test_synthetic_upload_receiver.py` 9/9）；`BrowserWorkflowRunner` 以同一份最新完整 snapshot 解析 submit target 與指定 file input，`file_selected:true` 才 dispatch 的單次 loopback receiver contract PASS（`tests/test_browser_upload_contract_integration.py` 3/3）。真實瀏覽器、前景視覺幾何、原生選檔器與瀏覽器端到端 receiver/hash 驗收仍 NOT RUN；既有 computer-client adapter 固定 `background:true`，其 token tests 不代表前景 chooser 操作。**
- **視覺交接離線合約：**合成 DOM fixture 核對 `input[type=file]` 的 `click` 在 DOM click 前回 `delivered:false`、`outcome_unknown:false`、`verified:false`、`fallback:"computer_use_visual"`，且不讀取或回傳本機路徑、檔名或 bytes sentinel；Swift contract fixture 只接受 `action=click`、固定 fallback enum，且三個狀態值都是精確 JSON boolean false。MCP schema 僅列出固定 fallback enum。這不是選檔或上傳通過紀錄。
- **選檔狀態離線合約：**新版 snapshot 可在 `input[type=file]` 回傳選填的 exact boolean `file_selected`，只表示 file list 是否非空。`browser_content_fixture.js`、`test_browser_extension.py`、browser workflow 與 snapshot-diff fixtures 驗證 true／false 轉換、舊版欄位省略、錯型／非 file input fail closed，且不讀取 File 物件或回傳檔名、路徑、MIME、大小、數量、bytes／內容。選取狀態不代表已送出或 receiver 收件。
- **production workflow gate 離線合約：**`WorkflowStep.act(..., require_file_selected=Locator(...))` 是明確 opt-in；action target 與 file input 必須從同一份最新、未截斷 snapshot 解析。錯誤 browser/tab、false／缺少／錯型布林值、不完整 snapshot、非 file input 或多重 locator match 都不派送 mutation；通過的結果及 timeline 不帶 file count 或檔案資料。同步與 async runner 的 synthetic tests 覆蓋相同 gate 行為。`file_selected:true` 只代表檔案清單非空，不代表上傳完成。
- **本機 MCP probe：**`MCPProtocolTests.test_01_initialize_and_tools` 因 sandbox server 回報 `screen_locked=true`、`display_available=false`、Curtain fault 而安全 SKIP；沒有切換桌面或啟動 GUI。
- **合成 receiver fixture：**只綁定 `127.0.0.1` 的 ephemeral port，使用每次新建的隨機 endpoint token；整個 multipart request body 上限為 64 KiB，且只接受一個 `file` part，只在記憶體中計數與計算 SHA-256，不寫入檔案。`test_browser_upload_contract_integration.py` 以合成瀏覽器 MCP transport 驅動 production workflow runner；Submit action 自己以同一份 fresh snapshot 確認 gate，才對此 receiver 發出一個 multipart request。另覆蓋 caller cancellation／`file_selected:false` 時零 request 與 receiver 收件後回覆遺失時不重送。這只證明 local component-integration contract，沒有操作瀏覽器、畫面座標或原生 file chooser，不是實機或瀏覽器端到端驗收。
- **環境與前置條件：**完整 browser/native chooser acceptance 尚待隔離 profile、本機合成網站與合成檔案 fixture 的真實瀏覽器驗收；不得用一般網站或使用者檔案試探 input 欄位。
- **操作步驟：**此案例目前不啟動瀏覽器、不選檔、不注入 file input、不操作原生 file chooser。未來以隔離 profile 和本機 receiver 執行時，先用最新截圖確認瀏覽器目標；`click` 回報固定視覺交接後，使用相同瀏覽器 `app`、`background:false` 的 `mac_computer_use` 新截圖和前景視覺輸入開啟原生選檔器。AX 無法確認位置時，依該張新圖以 mouse／keyboard 操作；每個動作後檢查回傳畫面，下一動作只使用最新 `screenshot_id`。先取消一次並重新 snapshot，核對新版擴充功能回報 `file_selected:false`；再重新開啟選檔器，只選使用者指定的合成 fixture，關閉面板後再 snapshot，核對唯一 file input 的 `file_selected:true`。最後只向本機 receiver 送出一次表單，獨立核對收到的內容 hash。
- **通過／失敗判準：**取消時 `file_selected:false` 且 receiver request／bytes 為零；選擇 fixture 後只觀察到 `file_selected:true`，仍須由 receiver 的單次請求與預期 hash 證明上傳成功。測試輸出不包含檔名、路徑、MIME、大小、檔案數或內容；選取布林值不能當成上傳成功證據。
- **停止／安全條件：**禁止讀取或上傳使用者路徑、cookie、真實文件；不可把 `mac_paste_file` 說成 browser upload。
- **證據欄位：**implementation／extension build、`file_selected` 布林值或缺欄狀態、local receiver count/hash、cancelled-before-send、browser profile enum；不記檔名或路徑。

### WORKFLOW-01：在真實 MCP session 上跑本機合成表單流程

- **狀態：本機 host relay synthetic E2E PASS；live known issue（真實 browser-to-MCP fixture 尚未執行）；本次 browser 結果：NOT RUN，未啟動瀏覽器。**除 38 項 Swift wire assertions 外，預設 `scripts/ci.sh` 會啟動編譯出的 production `mac-control-browser-host`，確認 test-scoped socket 繼承、Chrome hello／ready handshake，以及一筆 synthetic request/response 只轉送一次。使用說明：[Browser workflows](COMPUTER_WORKFLOWS.zh-TW.md)。
- **所需隔離 seam：**專用 MCP server 與測試瀏覽器必須使用相同的 `MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH`，另需專用 native-host manifest 和隔離 profile；socket 父目錄需預先建立為目前使用者擁有的 `0700` 目錄，listener 與 client connection 都會 fail closed 驗證。合成 E2E 只直接啟動 production host process，不證明瀏覽器啟動 host 時的環境繼承、manifest/profile 或 extension permission；它不建立 manifest、不修改瀏覽器設定。隔離 profile 的 `nativeMessaging` 與 localhost site permission 必須預先存在；runner 不要求、不自動授予權限。
- **環境與前置條件：**BROWSER-01 的隔離 profile/local origin；需有能把 `BrowserWorkflowRunner` 綁到該專案 MCP session 的本機 client。只用合成表單，送出後 receiver 只增加本機計數。
- **操作步驟：**依序執行 `locate → fill_text → wait_for_text → readback_text`；另跑取消、stale ref、zero/multiple match、action timeout 與回覆 unknown 情境。
- **通過／失敗判準：**正常流程 receiver 值和 submit counter 符合 fixture；每個 mutation 前都用 fresh snapshot；cancel/unknown 不重送，result 指出最後確定完成的 step。timeline 只保留固定 transport enum。
- **停止／安全條件：**本項維持 KNOWN ISSUE，fake tests 不代表 live browser 通過；不使用日常 browser profile、不觸發權限提示、不授予權限；未知 dispatch 後先 observe。
- **證據欄位：**browser/extension 版本、step state enum、last-confirmed step、receiver counter、action dispatch count、stale/unknown reason、timeline redaction audit。

### WORKFLOW-02：等待變更穩定與 snapshot diff opt-in

- **狀態：KNOWN ISSUE（sync／async fake-transport 整合、穩定性、opt-in diff、隱私與失敗路徑測試已完成並合併；WORKFLOW-01 的 socket seam 與 production Native Messaging host→synthetic broker E2E 已完成，但 browser-launched host、browser profile／manifest、extension 與 MCP fixture 尚未做端到端驗收）；本次結果：NOT RUN，未啟動瀏覽器。**參考：[PR #77](https://github.com/rudinyu/mac-control-mcp/pull/77)。
- **環境與前置條件：**僅在 WORKFLOW-01 的隔離 bridge seam 與 live fixture ready，且相關實作已完成 review/validation 後執行；baseline 和 changed controls 全是合成資料。
- **操作步驟：**讓 fixture 依序呈現 baseline、一次 changed、連續兩次相同 changed；另測 refs 更新但內容不變、A→B→A cycle、截斷、URL/tab mismatch、transport error、timeout/cancel。
- **通過／失敗判準：**只有穩定且相容的完整快照才輸出安全 `added`／`removed` controls；輸出不得含 refs、URL、title、browser/tab IDs、hash、unchanged items。cycle／錯誤結果不得有 diff；timeline 永不含 diff。
- **停止／安全條件：**本項依 WORKFLOW-01 保持 KNOWN ISSUE；不得測真實網站或包含真實頁面文字，也不得使用未驗證分支作為 live mutation 前置條件。
- **證據欄位：**fixture scenario enum、observation count、added/removed safe-item counts、excluded-field scan、timeline diff absent、stop reason。

### TL-01：本機 transport timeline 與離線 replay 不派送

- **狀態：PASS（離線 synthetic/fake transport 與 redacted-frame contract，85 項測試）；live MCP session、live screenshot source 與實機結果仍 NOT RUN。**本機執行 `python3 -B tests/test_maccontrol_operation_timeline.py` 85 項全數通過，覆蓋 versioned JSON、v1/v2/v3 相容、v4 RGBA／bounded RGB/RGBA PNG／caller-selected MCP image block 遮罩、default-off sync／async markup capture、event association、五種 row filters、tEXt／sRGB／eXIf metadata stripping、orientation absent/1 規則、typed object／exact mapping、strict bounded base64、invalid block failure atomicity、frame JSON/HTML 匯入匯出、clear、allowlisted metadata、sanitized replay 與 replay 零派送；沒有呼叫 provider/API、真實 browser 或 GUI。這只證明 caller-supplied pixel contract，不驗證實際 screenshot 或遮罩座標。
- **環境與前置條件：**只用本機合成 MCP response、RGBA bytes 與受限格式 PNG bytes；不接 live screenshot source、不使用 provider SDK/API。
- **操作步驟：**啟用 `OperationTimeline`；以合成 transport 建立固定 action event；明確傳入 RGBA bytes、受限 RGB/RGBA PNG，或 caller 選定的單一 MCP-style ImageContent（attribute object 或 exact three-key mapping），並提供像素 mask rectangle，確認先遮罩再輸出 canonical PNG。另以 sync／async fake `mac_screenshot_markup` transport 分別驗證預設關閉（不讀 redactions 或 image payload）及明確 opt-in（非空 normalized redactions、相符尺寸、唯一 PNG）；檢查 JSON 匯入／匯出、HTML frame、clear 和 `replay()`。以合成 block metadata／PNG metadata／pixel sentinel 核對輸出不保留來源資料；以 invalid MIME/type/base64、extra mapping field 和 over-limit data 確認 timeline 狀態不變。
- **通過／失敗判準：**輸出 masked PNG 只關聯既有 event，且不含 source ancillary metadata；`sRGB` 僅接受 intent 0–3，eXIf Orientation 僅接受 absent/1，其餘方向值或 malformed TIFF fail closed；ImageContent 只接受 `image`／`image/png` 和有界 canonical padded base64，caller 明確選擇 block、提供 masks；default-off transport 不讀 redactions 或 image payload；opt-in transport 只考慮成功的 `mac_screenshot_markup`、明確遮蔽參數和唯一 PNG，不掃描其他工具結果或自動擷取 screenshot；任何無效 block 或尺寸失敗都不改變 timeline；mask 像素在匯出／匯入後仍是固定不透明黑色，大小與數量上限 fail closed；v1/v2/v3 未修改 round-trip 保持相容；重播只回傳 sanitized events，transport call count 不增加。
- **停止／安全條件：**本項只用 synthetic pixels；不得擷取或保存 real screenshot、OCR、頁面內容、app/window/tab IDs、ref、source PNG metadata 或原始 exception。Live source、native UI 和 real-device acceptance 保留後續另行授權驗收。
- **證據欄位：**schema version、event/frame count、mask/pixel/PNG/JSON limits、enum allowlist check、replay dispatch count delta。

### TL-02：含遮蔽畫面的完整視覺 timeline UI

- **狀態：PARTIAL（metadata 靜態 HTML renderer、經驗證的 masked PNG 與預設關閉的 sync／async `mac_screenshot_markup` opt-in capture 已有本機 synthetic fixture；live screenshot 擷取、native UI 與真機 acceptance 仍 NOT RUN）。**`OperationTimeline.to_html()` 只輸出有界、自包含、無 JavaScript HTML；若 timeline 有 caller 明確附加且驗證通過的 frame，會嵌入其 masked PNG，不讀取 raw pixels 或自動擷取。native transport 選項預設關閉；啟用時要求成功 response、明確非空 normalized redactions、相符尺寸和唯一 PNG image block，其他 OCR／文字 metadata 不讀取，frame 再由既有 API 遮黑並關聯此次 transport event。
- **環境與前置條件：**只以合成 RGBA／PNG 和 fake MCP response fixture 驗證遮罩、預設隱私、sync／async transport 關聯及 renderer；沒有操作真實 GUI 或呼叫第三方對話。完整案例仍待產品提供 live capture source、遮蔽政策、保存期限、刪除操作及可驗收的 native UI。
- **操作步驟：**目前只在本機合成 fixture 上驗證靜態 metadata＋masked PNG HTML；不擷取桌面或 real screenshot。完整實機案例待 live source 和 native UI ready 後另行執行。
- **通過／失敗判準：**已完成子切片符合 allowlist、escaping、輸出上限、無 script／外部資源，並只嵌入已驗證的 masked PNG；完整 TL-02 仍記 `N/A: not_implemented`，未來另驗收 live capture、遮罩位置、預覽、匯出、刪除與 replay 零 dispatch。
- **停止／安全條件：**不得把 synthetic fixture 視為 live screenshot 遮罩驗收；未完成政策與 native UI 前，不保存 real screenshot、OCR 或聊天內容。
- **證據欄位：**implementation status、UI/build version、synthetic/live source type、redaction/export/delete/replay policy verdict。

## 手勢、剪貼簿與 provider adapters

### GESTURE-01：修飾鍵點擊、拖曳路徑與限時按住

- **狀態：BLOCKED（實作與離線事件計畫存在；合成 GUI receiver acceptance 曾被 Launch Services `APP_NOT_FOUND` 阻擋）；本次結果：NOT RUN。**入口：[背景輸入 fixture](../tests/test_background_input_fixture.py)。
- **環境與前置條件：**已確認可由 `mac_launch_app` 找到唯一暫存 fixture；合成清單／畫布有固定選取及筆畫計數；server 與 fixture 位於同一登入 desktop。
- **操作步驟：**先測 modifier click down/up mask，再測經過三個 synthetic waypoints 的 drag；分別以 hold_ms 測 click/key，取消前確認有 receiver reset。每次都使用 fresh screenshot ID；取消後執行一個乾淨 baseline click 檢查是否殘留按鍵或滑鼠按下。
- **通過／失敗判準：**接收端 modifier mask、選取範圍、路點／單條筆畫、按下／放開次數和 hold duration 均與 case 一致；取消後所有代理持有輸入都釋放；失敗回報 unknown outcome 且不重送。
- **停止／安全條件：**若 fixture LS registration 成功但 `mac_launch_app` 回 `APP_NOT_FOUND`，直接 `SKIP`，不重置 Launch Services、不反覆登記；不得改在真實 App 驗收。
- **證據欄位：**OS/server/fixture 版本、gesture enum、receiver event counts、modifier mask match、release verified、cancel reason、foreground/pointer changed、cleanup。

### CLIP-01：合成 PNG／RTF 貼上與接收端驗證

- **狀態：BLOCKED（paste API 與 synthetic payload tests 存在，live receiver fixture 受 Launch Services 已知問題影響）；本次結果：NOT RUN。**
- **環境與前置條件：**合成 AppKit receiver 可正常啟動；唯一合成 PNG／RTF 位於本次 `.build` 暫存目錄；接收欄位已確認焦點且不是密碼欄位；操作者準備了可安全還原的測試剪貼簿。
- **操作步驟：**用最新 screenshot token 對 fixture 貼一次 PNG，再貼一次有固定 bold marker 的 RTF；receiver 檢查解碼 pixel hash 和 attributed text style。另在測試中途由另一個受控 fixture 改變剪貼簿，檢查不覆蓋較新資料。
- **通過／失敗判準：**receiver 收到正確 image/style；結果不回傳 payload/path；clipboard 只在 changeCount 未變時還原；焦點改變、拒絕讀取或格式超限時送出次數為零。
- **停止／安全條件：**不得使用使用者文件或一般 clipboard 內容；若無法確認 clipboard 原值／測試值或 Launch Services 無法啟動 receiver，立即 skip。macOS 無 compare-and-swap，並行剪貼簿變更時不宣稱可完全避免極窄競態。
- **證據欄位：**格式 enum、byte/pixel count bucket、receiver hash/style match、delivered/verified bool、clipboard changeCount changed、restore result、focus changed、cleanup。

### CLIP-02：`mac_paste_clipboard` 單一合成來源與變更保護

- **狀態：BLOCKED（來源與變更保護已有離線測試，尚無可安全保留操作者原 clipboard 的 live receiver runner）；本次結果：NOT RUN。**
- **環境與前置條件：**CLIP-01 的 synthetic receiver 已可啟動；使用專用測試使用者，或操作者已確認一般 pasteboard 只含可丟棄的單一合成 PNG／RTF item。不得先備份／輸出使用者原 clipboard 內容。
- **操作步驟：**在專用測試帳戶放入一個 synthetic PNG 或 RTF item；確認其 type 和 item count，不讀出／記錄 payload。以新 screenshot token 對合成 receiver 呼叫一次 `mac_paste_clipboard`。另在隔離 case 中讓 fixture 在讀取與貼上之間把 clipboard 換成另一個 synthetic item，驗證 changeCount 防護。
- **通過／失敗判準：**恰好一個指定格式的 item 才可貼上；receiver 驗證像素 hash 或固定 formatting；多 item、缺格式、超限／無效內容或變更的 changeCount 在 paste dispatch 前拒絕，且保留較新的 synthetic clipboard。測試結束後清空專用測試 pasteboard，不觸碰其他使用者 session。
- **停止／安全條件：**不是專用測試使用者、pasteboard 含非合成內容、內容 item 數不明或新值可能屬於使用者時立即停止，不清空、不還原、不覆寫。macOS 沒有 compare-and-swap，競態限制須保留在結果中。
- **證據欄位：**format enum、item count、changeCount changed、pre-dispatch rejection reason、receiver hash/style match、paste dispatch count、test-account flag、cleanup verified；不記 payload、檔名或 clipboard 文字。

### ADAPTER-01：OpenAI／Claude 格式的本機合成 request mapping

- **狀態：READY FOR OPT-IN；本次結果：NOT RUN（本次只執行離線 fake tests，未啟動 MCP server、GUI 或 AppKit fixture）。**入口：[本機 adapter runner](../tests/test_computer_client_gui.py)。
- **環境與前置條件：**使用隔離的 UUID-scoped `BackgroundInputFixture` 和本機 MCP session，以手寫 provider-shaped JSON 驗證；不安裝 SDK、不設定 API key、不連 provider 網路。執行需設定 `MACCONTROL_RUN_ADAPTER_GUI=1`、`MACCONTROL_ADAPTER_GUI_USER_IDLE=1` 和 `MAC_CONTROL_SERVER`，並由該 server 確認桌面解鎖、display、既有 Screen Recording／Accessibility、Screen Curtain off、已知前景與穩定游標；缺少或無法確認任何條件時，fixture 不會登記或啟動。
- **操作步驟：**OpenAI adapter 取得合成視窗 screenshot，以新 token 做一次 Shift-click 並檢查它回傳的新 screenshot。Anthropic adapter 先以成功的 `mouse_move` 設定虛擬游標，在 matching `left_mouse_up` 前依序送 `left_mouse_down` 和零至多個 `mouse_move`；receiver 在 up 前不得收到 click／drag 事件。另以至少三個 `mouse_move` 點（前兩點為中間 waypoint，最後一點為終點）做一次 segmented drag；matching up 後檢查只 dispatch 一個完整 drag、路徑順序正確且回傳新 screenshot。確認 toolset 仍停用 `cursor_position`。獨立 pixel inspector 與 receiver receipt 核對操作。Malformed input、orphan／duplicate gesture、stale token、waypoint limit、取消、timeout 與 no-retry 由離線 adapter tests 覆蓋。
- **通過／失敗判準：**OpenAI 收到一次 Shift-click；Anthropic 的未完成 down／move 階段為零 receiver 輸入，完成後只出現預期的一次 click 或 drag，mouse down/up 計數與 waypoint 順序完全符合該完整手勢，且 matching up 消耗當前 screenshot token 並回傳不同的新圖。`cursor_position` 必須保持 disabled。全程前景與實體游標不變；MacControl 對輸入仍回報 posted/unverified，不將 transport return 當成 UI 已驗證。
- **停止／安全條件：**沒有 idle 確認、MCP preflight 不安全或 Launch Services 無法解析唯一暫存 bundle 時立即 skip，並清理已登記／啟動的唯一 fixture；不請求或變更 TCC。若 MCP 在 fixture 啟動後失聯，只在 macOS 回報的 executable path 與 UUID 暫存 fixture 完全相符時才送終止訊號；無法確認時不送訊號並回報清理未驗證。macOS 的 PID path check 與 POSIX signal 之間仍有極短 TOCTOU 競態，沒有可用的原子 PID signal handle。禁止真實 provider API、帳戶、憑證、遠端 endpoint 或第三方 App。
- **證據欄位：**guard／preflight 結果、是否啟動 fixture、adapter action enum、MacControl dispatch 數、up 前 receiver event count、click／drag／waypoint 數量與順序 match、modifier mask match、新圖尺寸、`cursor_position` disabled、前景／游標變更與 cleanup；不記 screenshot、token、provider call/tool IDs、座標或 payload。離線 `tests/test_computer_client.py` 本次 135 tests 通過；live adapter-to-AppKit acceptance 為 NOT RUN。

### ADAPTER-02：OpenAI／Claude SDK、MCP session、模型迴圈與 API 相容性

- **狀態：部分驗證（本機 repository-built MacControl server 的 sync／async stdio `initialize`／`initialized`／`tools/list` discovery：PASS；fake-process sync／async contract：PASS；官方 SDK 對注入式 mock transport 的離線 request／response probe：PASS）。一般 Python 環境 focused suite 結果：6 個 fake-client tests PASS、4 個 optional SDK integration tests SKIP（optional packages 缺少）；使用具備版本 `openai 3.69.1`、`anthropic 2.21.0`、`httpx2 2.18.1` 的臨時環境重跑後，10 tests 全部 PASS。真實 provider／模型／API、GUI 與 real-device acceptance：NOT RUN，不可據此宣稱相容或完成第 19 項。**離線入口：`python3 -B tests/test_maccontrol_provider_sdk.py`、`python3 -B tests/test_maccontrol_openai_loop.py`、`python3 -B tests/test_maccontrol_anthropic_loop.py`、`python3 -B tests/test_maccontrol_mcp_session.py`；built-server discovery：`python3 -B tests/test_maccontrol_mcp_server_discovery.py .build/mac-control-mcp`。
- **環境與前置條件：**fake contract 使用合成 callback 與 repo 內 fake stdio process。本機 MCP integration 只啟動 repo 的 `.build/mac-control-mcp`，sync 與 async session 各確認 `initialize`、`notifications/initialized`、`tools/list`，不呼叫任何 `tools/call` handler。官方 SDK offline probe 使用 genuine sync／async clients，explicit synthetic placeholder API key、`httpx2.MockTransport`、`base_url` 指向 loopback `127.0.0.1:1` 且 `trust_env=False`；所有請求只到 mock handler，沒有外部 provider network。固定 probe 組合為上述三個 package versions；一般環境若 optional packages 不在，只有這四個整合案例 skip，fake-client contract tests 照常執行。未操作 GUI。Safari 不屬於本次驗收範圍。
- **操作步驟：**SDK offline suite 比對送出 request body 與 callback request 完全相同，並驗證 OpenAI Responses 回應的 `computer_call.type`、`call_id`、`actions[0].type=screenshot` 及 Anthropic `tool_use.toolset_name` 經官方 SDK model normalization 後仍存在。其他離線 loop tests 涵蓋初始 request、截圖／動作／終態續接、ID/result matching、有界停止、callback／adapter 錯誤及 async cancellation。Fake MCP session tests 驗證 sync／async result mapping、typed tools/list、tool schema／pagination、annotation type、timeout／cancellation poison、early exit 與 close/reap。Built-server integration 僅驗證工具列舉、schema 與 annotation hints。
- **通過／失敗判準：**sync／async OpenAI 與 Anthropic 各自必須只經注入的 `httpx2.MockTransport` 收到恰好一個 request，request JSON 必須等於 callback 原始 mapping，response normalization 必須保留指定 tool fields；任何依賴缺失只可 skip optional SDK cases。這只驗證列出的 SDK versions 與 mock transport 的本機序列化／解析，不證明真實 provider compatibility。Sync／async 本機 real-server discovery 另須訊息序列恰為 initialize、initialized notification、tools/list，包含指定工具名與 object input schema，保留 `mac_dialog_inspect` 唯讀及 `mac_menu_resolve` mutation hints，且精確子程序確實退出。真實 `tools/call`、provider／模型／API、GUI 與 real-device acceptance 保持 `NOT RUN`。Loop bound stop 必須 `completed=false`，不得在無法續交結果時派送；MCP timeout／cancellation／protocol error 必須 no-retry 並 fail closed。
- **停止／安全條件：**不得讀取、顯示、匯出或寫入真實 credential；只用 synthetic placeholder key。SDK mock clients 僅允許 loopback base URL、注入式 `httpx2.MockTransport` 與 `trust_env=False`；不得連真實 provider 或產生 API 費用。Real-device acceptance 保留為最後階段，並須另有安全條件與明確授權。
- **證據欄位：**記錄精確本機測試命令／結果、optional cases 的 skip 原因、SDK／transport package versions、request body match、response tool-field match、sync／async 與 fake MCP child reap 狀態。不得保存 credential、command payload、prompt、圖片、tool arguments／IDs、stdout／stderr、完整 annotations 或 schema 原文。真實 provider／模型／API 結果未執行。

## 已知阻礙與重跑規則

- **登入 session 可見性：**本機 Codex sandbox 啟動的獨立 server 曾回報 `screen_locked=true`、`display_available=false`、`curtain_state=fault`，看不到 host MCP 工具所在的登入桌面。此時只 `SKIP`；host UI 狀態不可代替該 server 的 preflight，不得更改 sandbox 或繞過核准。
- **Menu fixture process AX：**`MenuPathAXIntegration` 自己的 process-level `AXIsProcessTrusted()` 與 server 的 Accessibility 狀態分開。前者不可用時 runner 應在啟動 fixture child 前 `SKIP`；不得為 fixture 要求新權限或改 TCC。
- **Launch Services 暫存 App：**已知 `LSRegisterURL` 回傳成功後，`NSWorkspace.urlsForApplications(withBundleIdentifier:)` 仍可能找不到暫存 bundle，`mac_launch_app` 回 `APP_NOT_FOUND`。停止該案、記 blocker 並做安全清理；不要反覆登記、reset/重建 Launch Services database 或更動系統設定。
- **Safari scope：**依使用者指示，Safari download tracking、browser upload 與其他 Safari-specific browser work 均不列入後續交付或實機驗收；既有程式碼維持不變。
- **純視覺焦點：**目前 LINE／WeChat 的可視焦點證據不足；畫面上 caret 樣像素變化不能證明欄位已聚焦。純視覺正式路徑停止後，不打字、不選取、不清理、不按 Enter。AX 驗證路徑與 pure visual 路徑分別記錄。
- **遮蔽／區域等待：**SkyLight private SPI、Stage Manager thumbnail、WindowServer 幾何與遮擋證明依 macOS/桌面狀態改變。任何不可證明情況屬 `SKIP/unsupported`，不能要求操作者移動視窗或切換 Space 以湊通過。
- **剪貼簿競態：**macOS 不提供 pasteboard compare-and-swap；只在受控測試剪貼簿中使用 synthetic payload。若 changeCount 改變，不還原舊 payload，也不重送貼上。
- **測試結果保存：**`PASS` 只限該 OS/App/browser/fixture 組合與當次條件。報告不含 image/text payload，失敗時記固定 reason code、計數和清理狀態；未測項目保持 `NOT RUN`，不可由離線 unit tests 推論為實機通過。
