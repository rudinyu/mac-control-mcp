# 使用說明

[English](USAGE.md) | 繁體中文

這份說明介紹代理如何透過 mac-control-mcp 操作你的 Mac，並列出每個工具和參數。請先依照[安裝指南](INSTALL.zh-TW.md)完成設定。

Chrome、Firefox 和 Safari 的網頁操作方式，請參閱[瀏覽器 DOM 控制指南](BROWSER_CONTROL.zh-TW.md)。
讀取超過單頁上限的可見正文時，可把回傳的一次性 `next_content_cursor` 傳給下一次快照；游標只適用於未變動且仍授權的同一頁面，也不會自動捲動。
`mac_browser_navigate` 只能導覽目前頁面與目的地來源都已授權的既有分頁；導覽後或結果不明時，先重新取得快照檢查。
若呼叫端要在同一 MCP session 重用具名的多步瀏覽器流程，可用[本機瀏覽器 workflow runner](COMPUTER_WORKFLOWS.zh-TW.md)；它不包含模型迴圈或批次 MCP 工具。可選的本機時間軸只在記憶體記錄消毒後的 transport 結構事件，離線回放不會重新連線或送出輸入。

你通常不會自己呼叫這些工具，而是描述任務，讓代理選擇要用哪些工具。了解它們的運作方式，可以幫你寫出更好的指示，也比較看得懂錯誤訊息。

## 基本流程

1. 呼叫 `mac_status`，再用 `mac_list_apps` 確認目標 App。
2. 用 `mac_find` 或 `mac_ui_tree` 讀取目標 App。需要看畫面時，在 `mac_screenshot` 或 `mac_screenshot_markup` 同時指定 `app` 和 `background: true`。
3. 將控制項的 `ref`、所屬 `app` 和 `background: true` 傳給 `mac_ax_action`。可用 `set_value` 寫入欄位、`press` 按下按鈕，或用 `confirm` 操作支援確認的控制項。
4. 如果 App 沒有可用的 AX 控制項，以同一個 `app` 和 `action: "screenshot"` 呼叫 `mac_computer_use`。從圖中找出目標，傳入該圖的 `screenshot_id`、座標和 `action: "click"`。查看點擊後回傳的畫面，再決定要打字或執行哪個動作。如果先前的 AX 動作可能已經生效，先從截圖核對結果。
5. 傳訊息時，送出前先核對聊天室標頭，送出後再查看對話紀錄是否出現新的己方訊息。

指示範例：

> 打開 TextEdit，新增一份文件，輸入「會議紀錄」。

> 截圖，告訴我目前開了哪些 App。

> 錄 15 秒的螢幕影片，同時打開 Finder 並切到「下載項目」。

## 避免大部分錯誤的兩條規則

**滑鼠座標以最新的截圖為準。** `mac_screenshot` 和 `mac_screenshot_markup` 都會回傳影像尺寸。座標 `(0, 0)` 代表該顯示器或視窗影像的左上角。在 Retina 螢幕上，`full_resolution` 會以更多像素呈現同一範圍。目標移動或內容改變後請重新截圖。

**請指定目標 App。** 在背景用 `mac_find` 找到元素後，就能直接操作它的 ref。需要看畫面或依座標點擊時，再擷取背景視窗。前景操作時，`mac_mouse` 會核對點位所屬的 App 和顯示器截圖裡的視窗，`mac_scroll` 會核對游標下方的 App。有些系統面板屬於獨立程序。

沒有加 `app` 時，伺服器仍會拒絕送到代理本身所在 App（例如終端機、Claude 或 Codex）的輸入：那個 App 在前景時不送按鍵和文字，也不在它上面點擊或捲動。真的要送到那裡時，請在 `app` 寫上那個 App 的名稱。沒有加 `app` 的點擊，還需要上一張截圖時位於前景的 App 仍在前景、視窗也沒有改變。代理所在的 App 是從伺服器的上層程序找出來的，所以伺服器在 tmux 之類的工具底下執行時找不到。

在前景對特定文件使用鍵盤時，可傳入從 `mac_window list` 取得的 `window` ref，該視窗必須已取得焦點。背景鍵盤輸入可指定 `app` 和預期的 `field` ref。要寫入沒有鍵盤焦點的欄位，若它提供 `set_value`，可直接用 `mac_ax_action` 寫入。

可以在指示裡加一句：

> 每個 mac-control 工具都使用 `"app": "TextEdit"`。

## 結果

成功的呼叫會回傳一個 JSON 物件，放在結果的 `structuredContent`，也原樣放在結果的文字裡，所以不論客戶端讀哪一個，拿到的都一樣。每個工具的 `outputSchema` 列出它的欄位。需要用一句話說明的事，例如點擊送到了哪個 App，會放在 `message`。截圖工具會在 JSON 之後附上圖片。失敗的呼叫也是同樣的 JSON 文字，但沒有 `structuredContent`，請見[錯誤結果](#錯誤結果)。

## 工具參考

### `mac_status`

回報輔助使用和螢幕錄製權限、螢幕是否鎖定（`screen_locked` 和 `screen_locked_reason`）、這個伺服器程序能否連到桌面工作階段（`desktop_session_available`）、螢幕簾幕狀態（`curtain_state`）、是否因你接手控制而暫停（`input_paused`）、前景 App、主螢幕尺寸、使用中的所有顯示器（`displays`）、游標位置，以及上一張截圖的尺寸。沒有參數，也不會改變任何東西。每個工作階段都先呼叫它。

`desktop_session_available` 為 `false` 時，代表伺服器是從連不到桌面的地方啟動，例如命令沙盒或 SSH 登入。此時 `screen_locked` 為 `true` 只是為了拒絕輸入，不代表 Mac 已鎖定。請在已登入的桌面工作階段、沙盒之外啟動伺服器。

### `mac_diagnostics`

回傳只含固定欄位的本機診斷摘要：目前 MCP 程序版本、輔助使用與螢幕錄製的唯讀 TCC preflight，以及 ScreenCaptureKit 框架與 SkyLight 擷取符號是否可載入。`not_granted` 表示 preflight 未確認已有權限，不代表已確認使用者明確拒絕。只有當目前 MCP 程序的主 Bundle 識別碼與完整路徑都符合獨立安裝的 MacControlHelper.app，才會回報該程序自己的 Bundle 版本及其與 runtime 版本是否相同；其他情況維持 `unknown`。診斷只讀取目前程序的 Bundle metadata，不檢查任何 App 的 Application Support 內容。載入狀態不代表擷取已通過實測；診斷不會擷取畫面或跳出權限提示。`extension_connection_status` 仍為 `unknown`。`in_memory_registration_evidence` 是匿名、即時的程序內快照，不代表擴充功能目前可連線：Chrome／Firefox 的 `peer_registered_unverified` 表示曾完成握手登記，但斷線可能尚未被發現；`no_peer_registered` 表示目前程序沒有登記 peer。Safari 只讀取目前程序內的 poller 計數：`peer_registered_unverified` 表示快照當下計數大於零，`no_peer_registered` 表示計數為零；兩者都不證明 Safari extension 可達或仍在線。代理 owner／bridge setup 不可用、Safari setup 失敗或非阻塞快照鎖忙碌時，相應狀態為 `unknown`；Safari 快照忙碌不影響已取得的 Chrome／Firefox 結果。`virtual_display` 僅回報私有 Objective-C runtime 類別是否存在的聚合狀態：`all_present` 或 `one_or_more_missing`；缺少時只回固定 `required_runtime_class_unavailable`，不列出類別名稱或路徑。`evidence_scope` 固定為 `class_presence_only`；這不代表能建立、搬移或安全復原虛擬顯示器。`implementation_status: path_present_unverified` 表示 App/helper 程式路徑已包含，但 class presence 是唯一 runtime evidence，不代表操作可用。`test_status: not_tested` 表示虛擬顯示器建立／搬移／復原尚未驗收；純 class lookup 單元測試不會改變這個狀態。此檢查只查 runtime class，不建構物件、不呼叫私有方法、不建立或移除顯示器，也不改變視窗或 Space。客戶端審核狀態和 App 個別操作驗證也因沒有可靠的持久紀錄而標示未知。此工具在螢幕簾幕準備中、解除中或故障時仍可呼叫。報告不包含 App 名稱、視窗名稱、PID、檔案路徑、畫面或私人內容。

若要將既有診斷報告離線匯出為隱私過濾後的 JSON，請見[離線診斷匯出說明](DIAGNOSTICS_EXPORT.zh-TW.md)。

瀏覽器直接下載僅在來源頁面、目的地網站及使用者已選擇啟用的 `downloads` 權限都有效時才會開始。用 `mac_browser_download_status` 和不透明參照查看狀態；結果不含檔名或路徑。若開始結果不明，先查看瀏覽器下載管理員再重試。詳見[瀏覽器 DOM 控制](BROWSER_CONTROL.zh-TW.md)。

### `mac_list_apps` 和 `mac_launch_app`

以 `{}` 呼叫 `mac_list_apps` 可列出執行中的圖形介面 App，包含目前沒有視窗的 App。每筆提供名稱、bundle ID、PID、啟用類型，以及是否位於前景或隱藏。一般控制工具支援有 Dock 圖示的 App。此清單也包含選單列工具等輔助型 App。

將已安裝 App 的 `bundle_id` 傳給 `mac_launch_app`，例如 `{"bundle_id":"com.apple.TextEdit"}`。預設會在背景啟動。需要切到前景時才傳入 `background: false`。結果會回報實際執行的 PID 和前景狀態，可用 `mac_window list` 確認是否有視窗。

### `mac_menu_bar_extras`

用唯一的執行中 App 名稱或 bundle ID，唯讀查詢該程序公開的 `NSAccessibilityExtrasMenuBarAttribute`。包含輔助型 App，即使它沒有 Dock 圖示或一般視窗也可指定；名稱有歧義時請改用 bundle ID。結果回傳該 App 的名稱、bundle ID、PID，以及最多 32 個直接 `AXMenuBarItem` 子項從 1 起算的索引和有界標籤。標籤只讀 `AXTitle` 或 `AXDescription`，不讀 `AXValue`；回應不含 AX refs、路徑或截圖。這只列出該 App 透過公開 AX extras menu bar 暴露的項目，不列舉全系統狀態列，也不代表已驗證圖示在螢幕上的位置或可見狀態。

`status` 為 `none` 只表示這次成功完整讀取了空的直接子項清單。屬性或子項不支援、程序身分無法確認、讀取不完整、角色不符或超過上限時會回報 `unknown`／`unavailable`，不推論沒有項目。這項工具不會啟用 App、開啟選單、派送 AX 動作或擷取畫面；Safari 不支援。需要目前 MCP 程序已有輔助使用權限。

```json
{"app":"com.example.MenuBarUtility"}
```

### `mac_dock_app_item`

傳入一個精確的執行中一般 App 名稱或 bundle ID，尋找它在 Dock 中的應用程式項目。工具只讀 Dock 程序的直接輔助使用清單及其直接子項，不讀目標 App 的 UI。只有在執行中的一般 App 之間，該 App 的本地化名稱唯一，而且 Dock 只有一個相同標題的應用程式項目並回報 `AXIsApplicationRunning: true` 時，才會回報找到。這是以唯一執行中標題比對，不是 Dock 提供的 bundle 身分。證據缺少或重複時回報 `unknown`／`unavailable`；只有完整清單確定沒有符合項目才回報 `none`。

結果最多只含一個有界標題及 Dock 清單的一-based 索引，不回傳 `AXURL`、`AXValue`、檔案路徑、圖示像素或其他 Dock 項目。工具不會啟用 App、開啟 Dock 選單、派送 AX 動作、擷取截圖或改變焦點；需要輔助使用權限。

```json
{"app":"com.apple.TextEdit"}
```

### `mac_computer_use`

視窗或編輯區沒有提供可用的輔助使用元素時，可以用這個工具從畫面操作。它透過 WindowServer 找到視窗並回傳影像，每次輸入都使用這個工具最近回傳的截圖。擷取畫面需要 macOS 的螢幕錄製權限，操作滑鼠和鍵盤則需要輔助使用權限。

1. 先呼叫 `{"app":"TextEdit","action":"screenshot"}`。如果需要在多個視窗中指定目標，傳入該視窗的數字 `window_id`。
2. 從回傳圖片的左上角量出目標座標，以同一個 `app` 呼叫 `action: "click"`，並傳入該圖的 `screenshot_id`、`x` 和 `y`。工具會將圖片像素換算為視窗座標，再回傳點擊後的截圖及新 ID。如果截圖用了 `full_resolution: true`，後續動作也要沿用這個設定。
3. 從新圖確認選取了預期欄位，再用它的 ID 呼叫 `action: "type"` 並傳入 `text`。從下一張圖核對文字是否出現。每個截圖 ID 只能用於一次輸入。遇到結果不明時，重新截圖確認後再決定是否重試。

Anthropic `computer_toolset_20260801` 的 `zoom` 可在目前截圖中讀取局部細節：傳入 `region: [x0, y0, x1, y1]`，四個值都是完整視窗截圖座標中的整數；矩形採半開區間，右／下邊界可等於截圖寬高。此動作只讀，不送滑鼠、鍵盤或 AX 操作。MacControl 會在背景重新擷取同一個 PID／window／process-start 的 native-resolution 視窗，再由同一張 capture 產生 crop 和新完整視窗 token；前景需維持不變且視窗仍可安全擷取。回傳 JPEG 是 crop，只會等比例縮小、不會放大，且同時符合原完整截圖寬高及 Anthropic 圖像上限；結構化結果 `width`／`height` 和新 ID 仍對應完整視窗座標，`image_width`／`image_height` 才是 crop 圖片尺寸，因此 zoom 前後的座標基準不變。zoom 會消耗舊 ID；任何 capture、crop、身份或前景驗證失敗時都不發新 ID，舊 ID 不可重用。

如果 App 需要時間處理動作，可在輸入動作設定 `wait_after_ms`，範圍為 0 到 5000，預設為 0。事件序列只會送出一次；等待從事件送出後開始，並在同一次呼叫擷取及回傳新畫面前結束，不會重送動作。若送出後取消請求或安全檢查失敗，結果會標為未知且不會回傳新截圖 ID。點擊所設定的 `keyboard_ready` 只會綁定等待後擷取的新畫面。

若要等待截圖中的某個區域不再變動，請以該圖最新的 `screenshot_id` 呼叫 `action: "wait_region"`，並傳入像素矩形。未提供 `expected_text` 時，仍只比較像素，維持原本的 pixel-only 行為。若提供 `expected_text`（1–256 個 Unicode scalar），本機 Apple Vision OCR 只辨識指定截圖像素矩形的 crop；匹配採 Unicode 相容正規化、合併空白、忽略大小寫與變音符號的子字串比對。OCR 只在本機處理，不回傳辨識全文，也不傳到遠端；成功時會多回傳 `expected_text_observed: true`。操作會先消耗 ID，只有在區域像素持續不變達 `stable_for_ms`（100–5000，預設 500），且（若有要求）文字已出現後，才回傳新的完整視窗畫面與 ID。`require_change` 預設為 `false`。若要等舊列被新列取代，請設為 `true`：目前取樣的像素必須與已消耗的截圖不同，接著穩定滿 `stable_for_ms` 才會成功；同時提供 `expected_text` 時也仍須滿足此像素變更條件。必要條件一直不成立時，會等到完整的 `timeout_ms`，不會在 3 秒無進展後提早停止。若像素回到原畫面，包括 A→B→A 循環，都不會成功；既有循環停止條件仍可能提早終止等待。`timeout_ms` 從等待跨程序輸入鎖之前開始計時，排隊、ScreenCaptureKit 等待、OCR 和穩定判斷共用同一期限（1000–10000，預設 5000），且必須大於 `stable_for_ms`。部分公開的 WindowServer 視窗資訊呼叫是同步作業，macOS 無法中斷；若它在期限後才返回，操作會以逾時失敗且不發新截圖 ID，但整個回應可能晚於要求期限。成功時 `region_stability` 含 `status`、相對於已消耗截圖的布林值 `pixels_changed` 和觀察次數；只有 `include_text_diff` 為 true 時才加入 `text_changed`，不會公開 OCR 文字或 fingerprint。OCR 發生錯誤時會安全地失敗；設 `include_text_diff: true` 可比較已消耗截圖 ROI 與最終穩定 ROI 的本機 Vision 文字，僅回傳 `region_stability.text_changed: true|false`，且預設關閉；若同時指定 `expected_text`，每次觀察只執行一次 OCR，再共用於兩項判斷。設 `include_pixel_diff: true` 可比較已消耗 ROI 與最終穩定 ROI 的 RGBA8 像素，回傳精確的整體 `changed_pixel_count` 和完整截圖像素座標半開 `bounds`（未變更時為 `null`），另附最多 64 個 8 連通變更區域及各自的像素數與半開 bounds，依由上到下、再由左到右排序。若超過 64 個區域，`regions_truncated` 為 true；若有界區域分析暫存額度用盡，`regions` 會是空陣列且此旗標為 true，但整體 count 和 bounds 仍精確。不回傳像素資料；兩個 crop 共用 64 MiB 輸入上限，計算受既有 deadline／取消路徑約束。此選項預設關閉，pixel diff 計算失敗時不發新截圖 ID。只有像素穩定不代表已確認文字，也不代表先前的輸入已生效。逾時、取消、OCR 錯誤或身分／安全條件改變時不會回傳新截圖 ID，舊 ID 不能重用。背景等待返回前，其他代理不能操作這個 App，但仍可在背景操作其他 App；`background:false` 則會持有跨程序的輸入鎖。唯讀擷取在每個 App 各自的另一道鎖後執行：系統呼叫逾時時不會繼續佔用輸入鎖，也不能在逾時後發出截圖 ID；唯一一個背景工作可能會留到 macOS 呼叫返回，期間對同一個 App 的其他 `wait_region` 會收到 busy。若擷取方式無法遵守要求期限，操作會停止，不會改用同步私有擷取備援。

穩定判斷器停止時，錯誤會附上 `error.region_wait`，列出精確的 `stop_reason`（`timed_out`、`no_progress`、`cycle_detected`、`observation_limit` 或驗證原因）、最多 1024 的 observation／stable-observation 次數及 `needs_fresh_observation`。這些欄位不含 OCR 文字、像素或 fingerprint；既有錯誤碼與重試指引不變，失敗時也不會發出新截圖 ID。

```json
{"app":"TextEdit","action":"wait_region","screenshot_id":"mac_computer_use回傳的新ID","region":{"x":120,"y":240,"width":320,"height":90},"expected_text":"付款完成","stable_for_ms":500,"timeout_ms":5000,"require_change":true}
```

如果同一個 App 有多個執行中的副本，可使用 `mac_list_apps`（或先前結果）回報的 PID 選定其中一個，例如 `{"app":"TextEdit","action":"screenshot","pid":1234}`。省略 `pid` 時，仍依原有規則要求 App 名稱或 bundle ID 唯一。後續動作會沿用截圖固定的 PID；可以再次傳入相同 PID，但若傳入不同 PID，該截圖 token 會失效。

若背景點擊需要明確指定另一條路徑，請先取得新的截圖，再於 `click` 或 `double_click` 傳入 `method: "sky_click"`。此路徑使用 `mac_computer_use` 自己的一次性截圖 ID，並透過 SkyLight 指向截圖中的確切 PID 和視窗；它不會查詢點擊位置的 AX 元素，也不會移動實體游標。必須使用 `background: true`、已知且未變更的前景 App，並具備輔助使用、事件傳送權限及所需的執行時 SPI。系統驗證程序和目前已啟用的 Secure Event Input 會在送出前拒絕操作；點擊後也會再次檢查 Secure Event Input。如果點擊本身啟用了該功能，點擊可能已經送出，結果會標為未知。此路徑不查詢控制項的 AX 密碼屬性，因此無法辨識所有第三方密碼欄位；欄位若沒有啟用 Secure Event Input，可能與一般控制項無法區分。請勿把螢幕座標點擊當成密碼欄位辨識。對於你已確認類型的控制項，這條視覺路徑仍可作為不依賴 AX 的操作方式。這與 `mac_mouse` 的 `method: "sky_click"` 是不同路徑，兩者的截圖 ID 不能互換。事件送出不代表 App 已處理；請先查看回傳的新畫面。

截圖綁定的 `click`、`double_click` 和 `triple_click` 可傳入 `modifiers`，內容為 `cmd`、`shift`、`alt`、`ctrl` 中不重複的項目；每個 mouse-down 和 mouse-up 都套用相同旗標。`triple_click` 會送出三組左鍵按下／放開事件，click state 依序為 1、2、3。`right_click` 也接受這份清單，並將相同旗標套用於 `rightMouseDown` 與 `rightMouseUp`。`middle_click` 也接受這份清單，並將旗標套用於中心按鈕的按下與放開事件。`drag` 接受這份清單，並將相同旗標套用於 mouse-down、每個插值拖曳事件、mouse-up 和取消時的 best-effort 放開事件，背景視窗編號與可見桌面模式皆相同。`scroll` 也接受這份清單，並在背景視窗編號及可見桌面路徑的單一事件上套用相同旗標。其他動作不接受滑鼠修飾鍵。`method: "sky_click"` 只支援左鍵 `click` 和 `double_click`，不支援右鍵、中鍵或三連點；非空修飾鍵會在送出前拒絕。原有的一次性截圖 ID 與事件僅代表已送出的證據規則不變。

```json
{"app":"TextEdit","action":"right_click","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"modifiers":["ctrl"]}
```

```json
{"app":"TextEdit","action":"middle_click","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"triple_click","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"scroll","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"vertical":-3,"modifiers":["shift"]}
```

`action: "key"` 可選 `repeat`，必須是 1–100 的 exact integer（預設 1）。省略或 1 仍只送一組 key down/up，且 MacControl arguments 不增加 `repeat` 欄位。大於 1 時，同一個 MCP action 會建立指定數量的全新 down/up 事件組；每組前都重新檢查取消狀態、目標／視窗／frame、前景、鍵盤準備狀態與 Secure Event Input。`repeat` 大於 1 不可搭配 `hold_ms` 或需按住的多鍵 `keys` chord。若前幾組已送出而後續安全檢查失敗，結果為未知；截圖 ID 已消耗，系統不會自動重試。Operation timeline 只記固定 `key` action，不記 key 名稱或 repeat 數量。

截圖綁定的左鍵 `click` 或 `key` 動作可選擇傳入 `hold_ms`，按住左鍵或鍵盤輸入 1–1000 毫秒；省略時維持原本立即 down/up 行為。`key` 單一普通鍵沿用 `key` 欄位，可搭配既有的 `modifiers`。若要按住 2–4 個普通鍵，請依按下順序放入 `keys`，並且必須提供 `hold_ms`；`key` 和 `keys` 不可同時出現。可選的修飾鍵依 `cmd`、`shift`、`alt`、`ctrl` 固定順序按下，再依輸入順序按下普通鍵；等待指定時間後先以反向順序放開普通鍵，再依反向順序放開修飾鍵。空白／未知名稱、重複名稱或指向同一實體按鍵的別名、放在 `keys` 中的修飾鍵，以及超過四個普通鍵都會在送出事件前拒絕。仍不支援文字或單獨按住修飾鍵。鍵盤動作須使用回傳 `keyboard_ready: true` 的新截圖，且 Secure Event Input 必須關閉。按住期間，MacControl 會以單調時鐘期限及有界等待，每隔不超過 25 毫秒重驗取消狀態、截圖視窗身分、前景、螢幕簾幕和輸入安全條件。若任何 key-down 已送出後檢查失敗，會盡力逐一送出所有已按下按鍵與修飾鍵的 key-up，並回報結果未知；截圖 ID 已消耗，請先取得新截圖並檢查狀態，再決定下一步。其他 action 不接受 `hold_ms`；`method: "sky_click"` 不支援按住，會在送出事件前拒絕。

```json
{"app":"TextEdit","action":"click","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"hold_ms":450}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"mac_computer_use回傳的新ID","key":"enter","hold_ms":120}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"mac_computer_use回傳的新ID","key":"s","modifiers":["cmd","shift"],"hold_ms":250}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"mac_computer_use回傳的新ID","keys":["a","b","c"],"modifiers":["cmd","shift"],"hold_ms":250}
```

`drag` 沿用既有的 `x`、`y`、`to_x`、`to_y` 起終點，也可選擇傳入 `path`，包含 1–32 個依序排列的中間 `{ "x": 數字, "y": 數字 }` 點，座標使用最新確切截圖的像素。每個路點都必須在該影像內；格式錯誤、空陣列、超過上限、非有限值或越界的路徑會在送出任何事件前拒絕。伺服器只按下一次滑鼠，按住時經過每個路點與終點，最後放開一次。省略 `path` 時保留原本的直線拖曳。若按下事件送出後檢查失敗，MacControl 會盡力放開並回報結果未知；已消耗的截圖 ID 不可重用。請重新截圖並檢查狀態，再決定下一步。

```json
{"app":"TextEdit","action":"drag","screenshot_id":"mac_computer_use回傳的新ID","x":40,"y":40,"to_x":180,"to_y":100,"path":[{"x":90,"y":40},{"x":120,"y":70}],"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"click","screenshot_id":"mac_computer_use回傳的新ID","x":120,"y":80,"method":"sky_click","background":true}
```

支援的動作有 `screenshot`、Anthropic 唯讀 `zoom`、`wait_region`、`click`、`double_click`、`triple_click`、`right_click`、`middle_click`、`move`、`drag`、`scroll`、`type` 和 `key`。預設在背景操作。若 macOS 只保留縮圖，或 App 忽略背景輸入，任務允許接管可見桌面時，可用 `background: false` 重新截圖，讓目標 App 切到前景。後續輸入沿用同一模式。

若要嘗試讓被遮住的背景視窗繼續呈現，可在 `action: "screenshot"` 並設 `background: true` 時傳入 `keep_alive_when_occluded: true`；預設為 `false`。只有初始截圖通過一般驗證、符合原生尺寸，且能證明視窗有一部分可見時才會啟用。結果會回報 `occlusion_keep_alive.status`（`enabled`、`already_enabled`、`not_armed`、`unavailable` 或 `failed`），也可能附上原因。這是實驗性的盡力功能，使用執行時載入的 SkyLight SPI，不保證不同 App 或其他 Space 都能持續呈現。輔助程式結束時的清理、重新啟動時的復原，以及視窗關閉時都會嘗試還原原本設定；若共用鎖仍由另一個輔助程式持有，或無法確認程序或視窗身分，復原會保留記錄並等待重試，且不會阻塞目前持鎖的輔助程式。若 App 程序仍在執行，但 WindowServer 查詢未回傳已關閉視窗的可用資料，清理會繼續等待；只關閉視窗不一定能清除記錄，需等查詢恢復或程序結束。原本設定會在 SkyLight 設定變更後立即寫入復原記錄，因此輔助程式若剛好在兩者之間突然結束，通知可能維持停用且沒有復原記錄。此 SPI 無法將設定變更和記錄寫入合併為單一交易。

```json
{"app":"TextEdit","action":"screenshot","background":true,"keep_alive_when_occluded":true}
```

### `mac_screenshot`

預設會將指定顯示器擷取為 JPEG，在此模式指定 `app` 會先將它切到前景。要在背景查看畫面，請提供 `app`、`background: true` 和 `mac_window list` 取得的視窗 ref。這需要輔助使用和螢幕錄製權限。啟用螢幕簾幕時，省略 `app` 可擷取簾幕底下的桌面，游標操作會暫停。

當 ScreenCaptureKit 回報縮小的視窗時，工具可透過 SkyLight 再擷取同一個視窗。確認視窗身分和完整影像尺寸後，才會提供可操作的座標。幕前調度只提供縮圖時會拒絕截圖，錯誤訊息會依序列出可用的做法：先用該 App 的 AX 控制項；已開啟代理顯示器時可用 `mac_agent_display`；最後才是會把 App 切到前景的前景截圖。在 Retina 顯示器上也請直接以回傳影像的解析度選點。

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `app` | 字串 | 執行中 App 的名稱或 bundle ID。背景視窗截圖必填。 |
| `background` | 布林 | 擷取目標視窗時讓目前的 App 繼續留在前景。預設 `false`。 |
| `capture_method` | 字串 | 背景視窗預設使用 `auto`，優先透過 ScreenCaptureKit 擷取。可指定 `skylight` 向 WindowServer 取得該視窗的影像。結果會列出實際擷取方式。 |
| `window` | 字串 | 背景截圖時，用來選擇特定視窗的 AX ref。可從 `mac_window list` 取得。 |
| `display` | 整數 | `mac_status` 的 `displays` 裡顯示器的 `index`，主螢幕排第一。預設 1。之後 `mac_mouse` 使用該顯示器上的位置。 |
| `full_resolution` | 布林 | 保留 Retina 螢幕的每個像素，用來看清小字。資料量約為四倍，`mac_mouse` 這時使用它的像素位置。預設 false。 |

### `mac_screenshot_markup`

擷取方式與 `mac_screenshot` 相同，接著回傳加上標註與不透明黑色遮蔽的 PNG。座標是相對於輸出影像的 0 到 1 比例，`(0, 0)` 在左上角、`(1, 1)` 在右下角。遮蔽會蓋住截圖和它底下的所有標註；Apple Vision 會在本機辨識這些最終像素。macOS 支援時，`recognized_text` 會包含繁體中文和英文 OCR 結果。結果不會附上未處理的原始截圖。

設為 `include_ocr_candidates: true` 可另外取得 `recognized_text_candidates`。每個候選項目包含辨識文字、Vision 信心值、來源，以及相對於完整回傳影像、由左上角起算的整數像素 `bounds`。Retina 影像會使用 PNG 的實際像素尺寸。每個候選項目的 `screenshot_id` 都和回應相同，`verified` 一律為 false。候選項目只由已遮蔽的最終影像辨識，是未驗證的提示，不能證明文字或控制項正確，也不會授權輸入動作。請先查看影像；若決定操作，仍須使用同一個最新 `screenshot_id` 和影像中可見的位置。既有截圖有效期和遮蔽區點擊、拖曳限制照常生效。這個選項回傳完整影像的座標，不會裁切或放大區域。

另外設為 `number_ocr_candidates: true`（需同時設 `include_ocr_candidates: true` 和 `ocr: true`）會在影像上繪製 1 起算的編號徽章，並依由上到下、再由左到右的順序回傳每個候選項目的 `index` 和 `marker_bounds`。徽章會避開 OCR 文字範圍、遮蔽區和其他徽章；若無法安全放置任一徽章，整個標記截圖會失敗且不發出可用的輸入 token。點擊徽章像素或拖曳穿過徽章會在送出滑鼠事件前被拒絕。編號只協助將可見徽章對應到 OCR 候選，並不代表控制項已驗證。

若要點擊某個候選文字，可在同一張背景標記截圖的 `mac_mouse` 呼叫指定 `ocr_candidate_index`。這是明確選擇候選，不會自動點擊，也不會把 OCR 文字當成控制項身分。此參數只接受 `action: "click"`、`background: true`、`method: "auto"` 或 `"mouse"`，且必須帶入該次 `mac_screenshot_markup` 回傳的同一個 `screenshot_id`。索引從 1 起算，點擊位置是候選原始 OCR `bounds` 的中心，不是徽章；它必須單獨使用，不能與 `x`、`y`、`to_x` 或 `to_y` 並用。缺少、過期或未編號的候選、保護區中心及視窗身分變更都會在輸入前拒絕。呼叫結果不回傳 OCR 文字，也不改變截圖一次性授權、遮蔽區與標記保護、焦點和 App policy 檢查；送出結果仍可能未知，請勿盲目重試。

```json
{"action": "click", "ocr_candidate_index": 2, "app": "TextEdit", "background": true, "method": "mouse", "screenshot_id": "<同一張標記截圖的 ID>"}
```

若使用座標，仍可直接依回傳影像呼叫 `mac_mouse`；座標形式與候選索引互斥。點擊與拖曳仍會避開遮蔽區與編號徽章。

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `app`、`background`、`window`、`capture_method` | 同上 | 與 `mac_screenshot` 一樣，可選擇顯示器或特定 App 視窗。 |
| `display` | 整數 | `mac_status` 的顯示器索引；預設 1。 |
| `full_resolution` | 布林 | 保留顯示器的每個像素。預設 false；過大的 PNG 會被拒絕。 |
| `annotations` | 陣列，最多 50 個 | 可選的矩形和箭頭。每個項目必須有 `type`、`x1`、`y1`、`x2`、`y2`；`color` 可用 `red`、`orange`、`yellow`、`green`、`blue` 或 `white`，`line_width` 是輸出像素的 1 到 32（預設 4）。矩形取兩點的外框；箭頭由第一點指向第二點。 |
| `redactions` | 陣列，最多 50 個 | 可選的不透明黑色矩形；每個項目包含標準化的 `x`、`y`、`width`、`height`。必須有正面積且完整位於影像內。 |
| `ocr` | 布林 | 在繪製和遮蔽後執行本機 Apple Vision OCR。預設 true；設為 false 時 `recognized_text` 會是空陣列。 |
| `include_ocr_candidates` | 布林 | 回傳最多 100 個未驗證的文字候選項目及像素範圍、信心值。預設 false；必須同時設 `ocr: true`。每項文字最多 512 字元，總計最多 10,000 字元。 |
| `number_ocr_candidates` | 布林 | 為回傳的候選項目繪製編號徽章，並加入 `index` 和 `marker_bounds`。預設 false；需同時設 `include_ocr_candidates: true` 和 `ocr: true`。徽章無法安全放置時拒絕整次截圖。 |

```json
{
  "annotations": [
    {"type": "rectangle", "x1": 0.08, "y1": 0.12, "x2": 0.70, "y2": 0.48, "color": "red"},
    {"type": "arrow", "x1": 0.55, "y1": 0.75, "x2": 0.82, "y2": 0.53, "color": "yellow"}
  ],
  "redactions": [{"x": 0.74, "y": 0.10, "width": 0.18, "height": 0.08}],
  "ocr": true,
  "include_ocr_candidates": true,
  "number_ocr_candidates": true
}
```

回應一律包含 `recognized_text_candidates`；未要求時是空陣列。每個項目含 `text`、以像素表示的 `bounds`（`x`、`y`、`width`、`height`）、0 到 1 的 `confidence`、`source: "apple_vision"`、相符的 `screenshot_id`、`verified: false` 和 `text_truncated`。只有啟用 `number_ocr_candidates` 時，項目才會多出 1 起算的 `index` 和徽章像素範圍 `marker_bounds`。範圍無效、非有限值、超出影像或信心值無效的候選項目會略過。

格式錯誤、非有限數值或超出影像範圍的區域會在擷取前被拒絕。MacControl 的視覺編輯器也可用 **Control-Option-Command-5** 開啟；用 **Save PNG** 或 **Copy Image** 匯出最終影像，用 **Copy Text** 複製本機 OCR 文字。第一次擷取時，MacControl.app 會要求自己的螢幕錄製權限；這和 MCP 擷取所用的權限不同。

### `mac_request_screen_recording`

跳出 macOS 的螢幕錄製權限提示。如果 `mac_status` 回報 `"screen_recording": false`，呼叫一次，授權後重開宿主 App。

### `mac_mouse`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `action` | 字串，必填 | `move`、`click`、`double_click`、`right_click` 或 `drag` |
| `x`、`y` | 數字 | 最新截圖裡的位置：螢幕的點，加上 `full_resolution` 時則是像素；和 `ocr_candidate_index` 互斥 |
| `ocr_candidate_index` | 正整數 | 取代 `x`、`y` 的背景單擊位置；只接受同一張最新 `number_ocr_candidates: true` 標記截圖的候選索引 |
| `to_x`、`to_y` | 數字 | 終點位置，`drag` 時必填 |
| `app` | 字串 | 要操作的 App。 |
| `background` | 布林 | 使用該 App 最近一次的背景視窗截圖操作指定位置。 |
| `screenshot_id` | 字串 | 用來選擇點位的截圖 ID。`method: "mouse"` 必填。 |
| `method` | 字串 | 背景點擊預設使用 `auto`，優先使用控制項的 AX 按壓動作。`mouse` 將事件送到目標程序。`sky_click` 可在 `screenshot_id` 指定的背景視窗中送出左鍵點擊。 |

每次呼叫必須擇一提供完整的 `x`/`y` 座標組，或 `ocr_candidate_index`；後者僅用於符合上述條件的背景單擊。拖曳仍須在座標形式提供 `to_x`/`to_y`。

```json
{"action": "click", "x": 1039, "y": 2097}
{"action": "drag", "x": 400, "y": 300, "to_x": 900, "to_y": 300}
```

超出上一張截圖範圍的座標會被拒絕。還沒截過圖就呼叫 `mac_mouse` 會回報錯誤。

### `mac_scroll`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `vertical` | 整數，-20 到 20 | 捲動行數；正數往上 |
| `horizontal` | 整數，-20 到 20 | 捲動行數；正數往左 |
| `app` | 字串 | 先切到前景的 App，用法同 `mac_type_text` |

它會在游標目前的位置捲動，所以要先用 `mac_mouse` 把游標移到目標上。至少要有一個值不是 0。

```json
{"vertical": -5}
```

### `mac_type_text`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `text` | 字串，必填 | 1 到 2000 個字元；任何 Unicode 都可以，包括中文和 emoji |
| `app` | 字串 | 要輸入的執行中 App 名稱或 bundle ID，例如 `TextEdit` 或 `com.apple.TextEdit` |
| `window` | 字串 | `mac_window list` 的視窗 ref；只有它是所屬 App 的焦點視窗時才會貼上 |
| `field` | 字串 | 背景輸入可指定預期的 AX 文字欄位 ref。該欄位必須已在目標 App 內取得焦點。 |
| `background` | 布林 | 將文字事件送往指定 App，不會使用剪貼簿。 |
| `screenshot_id` | 字串 | 依畫面輸入時，使用可確認編輯欄位已選取的最新背景視窗截圖 ID，並省略 `field` 和 `window`。 |
| `key_method` | 字串 | 搭配背景視窗截圖使用 `sky_key`，可讓視窗在該 App 內暫時取得鍵盤焦點。 |

```json
{"text": "測試中文 abc", "app": "TextEdit"}
```

文字是用貼上的方式輸入：伺服器把文字放到剪貼簿、按下 Command-V，再還原你原本的剪貼簿內容。所以用注音等輸入法時也能正常輸入，模擬按鍵就做不到。如果貼上期間有其他 App 改了剪貼簿，伺服器不會覆蓋那個變更。剪貼簿內容超過 40 MB，或無法完整保存時，會取消輸入，避免你的資料遺失。

結果會寫出目標 App 和當時的焦點視窗。前景輸入會送出 Command-V，需要確認欄位內容時可再讀回。

### `mac_paste_file`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `file_path` | 字串，必填 | 使用者明確選取的一個本機 `.png` 或 `.rtf` 一般檔案之絕對路徑。拒絕符號連結和非本機磁碟區。 |
| `app` | 字串，必填 | 擁有最新背景視窗截圖的執行中 App。 |
| `background` | 必須為 `true` | 不會啟用目標 App，也不使用全域鍵盤輸入。 |
| `screenshot_id` | 字串，必填 | 最新一次以 `app` 和 `background: true` 成功呼叫 `mac_screenshot` 或 `mac_screenshot_markup` 所得的 ID。不接受桌面截圖或 `mac_computer_use` 的 ID。 |
| `field` | 字串 | 可選的目前 AX ref；必須是同一視窗中已取得焦點且非密碼的文字欄位。可以和 `screenshot_id` 一起使用。 |

PNG 限制為 16 MiB、解碼後最多 16,777,216 像素；RTF 限制為 4 MiB、解析後最多 1,000,000 個字元。送出前會檢查截圖、視窗身分、前景、欄位或視覺鍵盤回應者、權限、螢幕簾幕及安全鍵盤輸入狀態。若 AX 無法辨識欄位，請先用截圖引導的背景輸入選取欄位，再擷取新截圖，並省略 `field` 呼叫此工具。

```json
{"file_path": "/absolute/path/diagram.png", "app": "TextEdit", "background": true, "screenshot_id": "latest-window-screenshot-id"}
```

工具會保存目前剪貼簿（最多 40 MB），將選取檔案放上剪貼簿並加上暫存／隱藏標記，再對精確的背景視窗送出 Command-V。只有剪貼簿變更計數仍相同時才會還原已保存內容；觀察到較新的剪貼簿內容時，較新的剪貼簿內容會保留，並以 `clipboard_change_preserved` 回報。macOS 沒有原子化的剪貼簿 compare-and-swap，因此無法完全排除系統剪貼簿寫入附近同時發生的剪貼簿變更。結果只回傳格式和位元組數，不回傳路徑、檔名或內容。`event_posted` 不代表 App 已收到或處理貼上，`delivered` 一律為 `unknown`。只有焦點欄位的文字或游標位置確實改變時，`verified` 才是 `true`。結果不明時，先檢查目標再重試。

許多 App（包括原生 macOS App、Chrome 和 Electron App）只有在前景時才會處理 Command-V。若焦點欄位讀得到且沒有變化，呼叫會以 `OUTCOME_UNKNOWN` 失敗並說明原因；重複呼叫沒有幫助。`mac_paste_clipboard` 也一樣。

### `mac_paste_clipboard`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `format` | 必填，`png` 或 `rtf` | 指定只讀取目前剪貼簿的哪一種格式；剪貼簿必須恰有一個 item。 |
| `app` | 字串，必填 | 擁有最新背景視窗截圖的執行中 App。 |
| `background` | 必須為 `true` | 不會啟用目標 App，也不使用全域鍵盤輸入。 |
| `screenshot_id` | 字串，必填 | 最新一次以 `app` 和 `background: true` 成功呼叫 `mac_screenshot` 或 `mac_screenshot_markup` 所得的 ID。 |
| `field` | 字串 | 可選的目前 AX ref；必須是同一視窗中已取得焦點且非密碼的文字欄位。可和 `screenshot_id` 一起使用。 |

來源讀取只向單一 item 要求指定的 pasteboard type。PNG 限制為 16 MiB／16,777,216 解碼像素；RTF 限制為 4 MiB／1,000,000 解析字元。讀取前後會核對剪貼簿變更計數，並在安裝貼上 payload 前再核對一次。格式不存在、多個 item、內容無效、超過限制或讀取期間剪貼簿改變，都會在貼上前停止。

來源驗證後，工具會像 `mac_paste_file` 一樣先保存現有剪貼簿，以便貼上後還原所有格式。此保存快照會在本機讀取原剪貼簿資料；送往目標貼上的來源 payload 只取指定格式，回應不包含任何剪貼簿內容。若來源讀取後、快照前或 Command-V 前剪貼簿改變，會保留較新內容且不送事件。臨時 payload 安裝後，沿用檔案貼上流程：只有變更計數未變才還原，較新的剪貼簿更新會保留。結果只含格式、位元組數與傳遞證據；`event_posted` 不代表 App 已收到或處理貼上。

來源選取、位元組驗證與 changeCount 判斷以合成 payload 和 fake reader 離線測試；測試不存取具名或 general pasteboard。在真實的原生 macOS 文字欄，背景貼上的按鍵有送到，但被忽略。以本機網頁測試時，Chrome 與 Electron 也沒有執行貼上。Firefox 的欄位若先在前景取得焦點，可以貼上 PNG；RTF 只會貼成純文字。

### `mac_key`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `key` | 字串，必填 | 單一按鍵不加修飾鍵就能打出的字元，例如 `a`、`7`、`,` 或 `/`；或 `enter`/`return`、`tab`、`space`、`backspace`、`delete`（向後刪除，也可寫 `forwarddelete`）、`escape`/`esc`、`help`、`home`、`end`、`pageup`、`pagedown`、`left`、`right`、`up`、`down`、`f1`–`f20` |
| `modifiers` | 陣列 | `cmd`、`shift`、`alt`、`ctrl` 任意組合 |
| `app` | 字串 | 同 `mac_type_text` |
| `window` | 字串 | 同 `mac_type_text` |
| `field` | 字串 | 對使用文字欄位的背景按鍵，要求指定的 AX 欄位已取得焦點。 |
| `background` | 布林 | 直接將事件送往 `app`。請見[背景輸入](#背景輸入)。 |
| `screenshot_id` | 字串 | 依畫面送按鍵時，使用剛核對過的背景視窗截圖 ID，並省略 `field` 和 `window`。 |
| `key_method` | 字串 | 搭配最新的背景視窗截圖使用 `sky_key`，可將一般字元、游標移動鍵和編輯鍵送到所選的編輯區，也可搭配 Shift。Command、Option 或 Control 組合鍵請使用既有的快捷鍵方式。 |

```json
{"key": "n", "modifiers": ["cmd"], "app": "TextEdit"}
{"key": "enter"}
```

前景 `mac_key` 會先檢查目標。`event_posted: true` 代表已呼叫 Core Graphics 送出按鍵事件，App 是否處理仍待確認，因此回報 `verified: false`。需要再次按 Enter 時，請先用 `mac_wait`、讀回輔助使用元素或擷取背景視窗確認結果。

字元會依目前的鍵盤配置尋找對應按鍵，例如 `cmd`+`z` 在 AZERTY 和 Dvorak 上都會按下標示 Z 的鍵。非拉丁文字配置採用 macOS 的拉丁快捷鍵配置。數字代表最上排的鍵，即使在 AZERTY 也一樣。如需輸入特定數字或須使用修飾鍵的字元，可使用 `mac_type_text`，或指定底層按鍵與修飾鍵。多媒體鍵目前不支援。

### 背景輸入

加上 `background: true` 時，`mac_type_text` 和 `mac_key` 會將事件送往指定的 App 程序。App 在處理事件時可能自行切到前景。請提供 `app` 並省略 `window`。

- 輸入文字或傳送不含 `cmd`、`ctrl` 的按鍵前，先確認目標 App 的焦點在文字欄位、文字區、組合方塊或搜尋欄位。如果目前沒有焦點欄位，可用 `mac_find` 找出要操作的控制項並檢查 `actions`。有些網址列可用 `press` 進入編輯模式。執行背景 AX 按壓後，請確認焦點欄位和前景狀態再輸入。
- 文字以打字的方式送入，不經過剪貼簿，也不經過輸入法，所以中文和 emoji 會照原樣送達。
- `mac_key` 含 `cmd` 或 `ctrl` 的組合鍵會走 App 層級路徑。必須明確指定執行中的 `app`，但不需要焦點文字欄位。伺服器必須確認另一個已知 App 位於前景；事件只送到目標程序，不會啟動目標，也不會送到全域 HID。若無法確認前景 App，或目標 App 已在前景，就不會送出快捷鍵。只含 `shift` 和／或 `alt` 的組合仍使用文字欄位安全路徑，因為 `alt` 可能輸入文字。
- 程序定向的快捷鍵屬於盡力嘗試。Core Graphics 不會確認事件是否送達或 App 是否處理，因此這條路徑一律回報 `verified: false`；重試前請先查看 App。文字輸入及 `mac_key` 不含 `cmd`、`ctrl` 的組合會讀回欄位，`verified` 表示欄位是否顯示文字，或焦點欄位的文字、選取範圍是否改變。像 `end` 這種在文字區只會捲動的按鍵，也會回報 `verified: false`。
- [螢幕簾幕](#mac_curtain_status)開啟時，可以使用原有的背景鍵盤輸入。依截圖操作需要在簾幕關閉時重新擷取視窗。
- 背景點擊時，從截圖選擇遮蔽區外的可見位置，並傳入該圖的 `screenshot_id`。工具會將事件送到目標程序，透過 `CGEventSetWindowLocation` 指定視窗內的點位。macOS 有匯出這個函式，但公開 SDK 標頭沒有宣告它。系統缺少這個函式時，工具會在送出前回報。有些控制項只接受作用中視窗的點擊。看到 `event_posted: true` 後，請重新截圖確認結果，並用新圖的 ID 執行下一個依畫面判斷的動作。

遇到沒有 AX 文字欄位的自繪編輯區，先從截圖定位並點選，再擷取一張背景視窗截圖。確認編輯區後，將新圖的 `screenshot_id` 交給 `mac_type_text` 或 `mac_key`。工具會先確認視窗與前景 App，再將鍵盤事件送到目標程序。系統啟用「安全鍵盤輸入」時會拒絕操作。有些視窗會忽略背景按鍵，請從下一張截圖確認文字或動作結果。

如果編輯區需要作用中的視窗，可對畫面上的控制項指定 `method: "sky_click"`。點選後再截圖確認，將新圖的 ID 和 `key_method: "sky_key"` 交給鍵盤工具。回傳的 `key_method` 會列出實際採用的方式。`sky_key` 會透過 macOS 非公開介面，讓視窗在目標 App 裡暫時取得鍵盤焦點。若已核對自繪編輯區所屬視窗，仍無法確認該視窗取得鍵盤焦點，`windowed` 會將帶有視窗編號的按鍵直接送到該程序。MacControl 會在送出前選定方式。如果先前的點擊或按鍵可能已經生效，請先讀回結果再決定是否重試。

執行背景輔助使用動作時，請同時提供 `app`、`ref` 和 `background: true`。工具會確認 ref 屬於目標 App，而且當時有另一個已知 App 位於前景。`foreground_app_before`、`foreground_app_after` 和 `foreground_changed` 記錄操作前後的前景狀態，`null` 表示當時無法確認。若目標 App 自行切到前景，請先查看它的狀態。背景模式會拒絕 `focus` 和 `raise`。

### 使用 App 前先詢問

代理第一次讀取或操作某個 App 時，MacControl 會詢問你。代理的客戶端支援 MCP elicitation 時，詢問會出現在代理工作的對話裡；不支援時，才由 MacControl.app 在 Mac 上開啟視窗。選項相同：

- **不允許**：這個代理連線不能使用該 App。重新連線後會再問，除非已永遠允許整個螢幕。
- **這次連線允許**：這個代理連線結束前都可以使用。
- **永遠允許**：之後所有代理都可以使用。要先在 MacControl 視窗的 App 存取打開「提供『永遠允許』選項」才會出現。預設關閉，所以所有許可都在代理的連線結束時失效。關閉這個選項會移除你永遠允許的 App。

在對話裡詢問時，呼叫最多等 5 分鐘。你關閉詢問或沒有回答，呼叫就會被拒絕，不送出任何操作。選好答案後，要按「接受」（Accept）送出。按「拒絕」（Decline）等於「不允許」，即使已經選了允許也一樣。

詢問開著時，任何代理都不能使用顯示詢問的那個 App，所以其他代理無法替你回答。下列情況會改由 MacControl.app 開啟自己的視窗：

- 客戶端不支援詢問；
- 代理在 Claude 桌面版裡執行，包括 Code 分頁。2026-12-25 實測時，它收下 Claude Code 的詢問卻沒有顯示，所以 MacControl 不在那裡詢問。終端機版 Claude Code 仍會在對話裡詢問；
- 客戶端在 0.7 秒內自行拒絕了詢問；
- MacControl 無法得知客戶端在哪個 App 裡執行，例如在 tmux 底下。

你自己開發的程式也可以顯示詢問，請參考 `clients/maccontrol_ask_cli.py`。詢問要顯示在程式自己的視窗，或它所在的終端機裡，因為詢問開著時 MacControl 保護的就是那個 App。如果會顯示在其他地方，例如網頁，請不要宣告支援 elicitation。程式必須讓人來回答；MacControl 無法分辨是誰回答的。MacControl 自己的視窗也一樣：代理不能透過 MacControl 回答，但其他能點按你螢幕的程式可以。

使用 MacControl 視窗時，呼叫最多等 8 秒。沒有回答時會傳回 `PERMISSION_DENIED`，不送出任何操作；詢問會保留 30 分鐘，你回答後代理可以再試。要離開電腦時，請先允許需要的 App。

有些呼叫需要整個螢幕的許可，也就是包含所有 App：擷取整個顯示器、錄影、列出所有 App 的視窗，以及沒有指定 `app` 的滑鼠操作。指定 App 並使用 `background: true`，就只會詢問那個 App。前景的 `mac_screenshot` 擷取的是整個顯示器，即使指定 `app` 也需要整個螢幕的許可。

整個螢幕的畫面會包含你拒絕過的 App，但點按和輸入不會送到那些 App。允許終端機、工序指令編寫程式或其他能執行指令的 App，等於讓代理使用你能使用的一切。

代理不能操作 MacControl 本身：指名它的呼叫，以及會落在它視窗上的真實點按和按鍵，都會被拒絕。MacControl.app 必須執行中，才能用自己的視窗詢問。在 MacControl 視窗的「App 存取」可以用鍵盤回答目前的詢問、查看你的選擇，按「下次再問」即可收回。啟用那裡的受管理清單後，就不再詢問。你的選擇存在檔案中，以你的身分執行的其他程式仍可能修改它；對話裡的回答是否可靠，也取決於顯示詢問的客戶端。會被暫停擋下的呼叫不會詢問。

### 你使用 Mac 時，代理照常工作

這項功能需要 MacControl.app 正在執行。代理只避開你正在用的 App：

| 你的動作 | 代理的反應 |
| --- | --- |
| 在某個 App 打字、點按、拖曳、捲動，或切換到它 | 不碰那個 App，直到你停用 5 秒；若它仍在最前方則是 30 秒。其他 App 不受影響 |
| 只移動指標 | 背景工作繼續；需要真實滑鼠、鍵盤或最前方 App 的操作會等待 |
| 在 Mac 上做任何事 | 前景操作要等 30 秒沒有本機輸入；背景貼上會借用剪貼簿，要等 5 秒 |

被拒絕的呼叫會回傳 `BUSY` 和需等待的秒數，不會送出任何輸入。之後代理必須重新觀察該 App：該 App 的舊截圖與 ref 會失效，重新觀察前的操作會回傳 `STALE_SCREENSHOT`。你不需要交還控制權，也不需要重啟任何程式。若代理已結束自己的流程，仍要請它繼續。

瀏覽器以整個 App 計算，所以你使用其他分頁時代理也會等待。已經在執行的操作會先做完；在你輸入後約 0.25 秒內送出的操作，仍可能送到該 App。`mac_curtain_enable` 和 `mac_request_screen_recording` 也要等 30 秒沒有本機輸入。MacControl.app 停止回應時，代理會在 15 秒後被拒絕；MacControl.app 沒有執行時，不會追蹤你的使用狀況，代理也不會讓出。

下列情況仍會暫停所有代理，直到你從選單或 MacControl 視窗上方交還控制權：你選擇「停止已排入佇列的 MacControl 輸入」、簾幕開啟時有人使用 Mac、MacControl 無法監看本機輸入，或你使用 Mac 時仍有 0.128.21 以前的 Helper 在執行。只有最後一種需要重啟客戶端。

#### 在對話裡交還控制權

你不在電腦前時，代理可以用 `mac_request_control_return` 在對話裡問你是否結束暫停。這項功能預設關閉，沒有任何工具可以替你打開。請在 Mac 上設定：

1. 在 MacControl 視窗的「App 存取」按「停止已排入佇列的 MacControl 輸入」（右上角圖示的選單也有），讓代理無法用 MacControl 擷取畫面。暫停管不到其他程式，所以也請結束其他代理，以及分享或錄製螢幕的程式。
2. 在 MacControl 視窗的「App 存取」打開「讓我在對話裡交還控制權」。
3. 按「顯示 QR code」，用手機的驗證器 App 掃描，再輸入它顯示的號碼。

之後告訴代理你要交還控制權即可。請用手機或其他裝置回答，不要用這台 Mac 的鍵盤或滑鼠，因為一分鐘內有人用過就會拒絕。詢問先列出「維持暫停」和「都不是」，再列出十個號碼，請選驗證器 App 顯示的那一個；第二次詢問出現時，再選新的號碼。如果都不符合，例如太晚回答，請選「都不是」換一組。選錯會刪除密鑰並關閉這項功能，要重新設定才能再用，所以亂猜的程式只有百分之一的機會成功，而且沒有第二次。手機和 Mac 的時間都必須正確。不要在訊息裡把號碼告訴代理。

這會讓所有已連線的代理恢復 30 分鐘，但不會允許任何 App。時間一到，所有代理會再次暫停，之後代理可以再問你。如果當時 MacControl.app 沒有執行，操作一樣會被拒絕，但仍能讀取已允許的 App。還沒自動更新的 0.128.26 以前 Helper，在這 30 分鐘內會拒絕操作。選單會顯示再次暫停的時間。要不限時交還，請在 MacControl 視窗或選單操作；如果限時交還還沒結束，請先選「停止已排入佇列的 MacControl 輸入」。

你的回答只對當時問的那一次暫停有效。選「維持暫停」後，同一個代理連線在這次暫停中不能再問；其他情況最多可以問三次，所有代理合計最多五次。

下列情況會拒絕，並維持暫停：

- 一分鐘內有人用過鍵盤或滑鼠、螢幕簾幕開啟，或螢幕已鎖定；
- 客戶端不屬於已簽章的桌面 App。從 App 到 Helper 之間的每個程式都必須由同一個開發者簽章，且只能出現一次；Helper 的輸入和輸出也必須連到這些程式。這能擋下代理啟動來替你回答的一般腳本，以及再啟動一份的客戶端。終端機裡的客戶端和你自己開發的程式也因此不能使用；
- 客戶端不能顯示詢問，或在 0.7 秒內自行回答；
- 仍有 0.128.21 以前的 Helper 在執行，或 MacControl.app 沒有執行。

你回答後，MacControl.app 會自行再檢查一次 Mac 的狀態和客戶端的簽章。每次請求都會寫進下面的紀錄。

密鑰存在你的登入鑰匙圈，macOS 只讓 MacControl.app 不經詢問就讀取；關閉選項會刪除它。以你的身分執行的程式可以寫入 MacControl 的檔案來冒充客戶端，但仍然只能猜號碼。這些檢查擋不住：看過 QR code 的程式、以你的身分執行、並在 MacControl.app 沒有執行時換掉它的檔案和密鑰的程式，以及說服你替它選號碼的代理。

#### 代理用過哪些 App

工具讀取或操作 App 之前，Helper 會先寫一行到 `~/Library/Logs/MacControl/agent-activity.log`；寫不進去就拒絕執行。每行包含時間、代理、工具、動作名稱、App 名稱、bundle ID、程序 ID、讀取或操作、背景或前景，以及結果（包括代理為你讓出）。不含文字內容、視窗標題、座標，也不記錄你自己做了什麼。只回報 MacControl 自身狀態或列出執行中 App 的工具不會記錄。

在 MacControl 選單選擇「代理使用過的 App…」，可依 App 查看；交還控制權的請求會單獨列成一列。紀錄最多保留五個檔案，每個 5 MB。從原始碼建置的 Helper 會改寫 `agent-activity-development.log`，視窗不會顯示。以你的身分執行的其他程式仍可修改這份紀錄。

### App 相容性

背景截圖取決於 WindowServer 當下保留的視窗影像。在 2 倍顯示器上，WeChat 位於背景時，SkyLight 曾取得 1291 × 640 點視窗的完整 2582 × 1280 像素影像。幕前調度的配置改變後，同一扇視窗只取得 268 × 212 像素。LINE 的 1065 × 766 點視窗也曾只取得 214 × 222 像素。MacControl 都拒絕使用縮圖定位點擊。兩個 App 仍可透過 AX 操作搜尋欄。

`mac_list_apps` 會列出有 Dock 圖示的 App，也會列出選單列工具等輔助 App。桌面輸入工具以名稱或 bundle ID 操作有 Dock 圖示的執行中 App。Finder、Chrome 和 LINE 都能提供 AX 視窗；同一個 App 的不同視窗也可能提供不同控制項。自繪控制項若沒有 AX 動作，可從視窗截圖定位點擊，再用下一張截圖確認畫面變化。

在 macOS 27.2.1 的背景 AppKit 文件視窗，自繪編輯區收到依截圖定位的點擊、分兩次送出的完整 Unicode 文字，以及一次 Enter。另一次使用 `sky_click` 的實測中，編輯區收到一次點擊，接著透過 `windowed` 收到完整文字和一次 Enter，前景 App 全程相同。同一個控制項放在非啟用式工具面板（`NSPanel`）時，可以點擊，程序也觀察得到按鍵，但編輯區仍是空的。這種情況應先讀回畫面，再決定下一步。

LINE 26.6.0 的聊天列表搜尋欄是標為「搜尋聊天和訊息」的 `AXTextField`。WeChat 4.2.1 的搜尋欄和聊天輸入框都是 `AXTextArea`，其中搜尋欄標為 `Search`。兩個 App 的搜尋欄都已通過背景 `set_value`、獨立讀回及清空驗證。但 WeChat 4.2.1 在背景寫入或輸入文字後，不會出現搜尋結果；在前景輸入才會，離開前景後結果即消失。LINE 測試中，26 字元的查詢只讀回前 20 個字元。遇到這種情況，先看欄位實際留下的內容。

TextEdit 已驗證可接受背景文字輸入。對聊天 App，送出前先核對聊天室標頭，按下 Enter 後再查看該聊天室是否出現剛送出的訊息。

### `mac_prepare_web_accessibility`

Chrome 及 Slack、VS Code 等 Electron App 有時要等收到要求，才會建立網頁內容的 AX 樹。若只看到視窗外框，可用 App 名稱或 bundle ID 呼叫 `mac_prepare_web_accessibility`，例如 `{"app":"com.google.Chrome","max_depth":5}`。工具會向該 App 要求輔助使用支援，再回傳 AX 樹。`max_depth` 可省略，範圍與 `mac_ui_tree` 相同。`web_accessibility` 會列出各項要求的回應與讀回值。請從樹中確認是否出現需要的控制項，再用 `mac_find` 定位。一般的 `mac_ui_tree` 查詢仍是唯讀。Chrome 也可以透過擴充功能操作網頁 DOM。[瀏覽器控制](BROWSER_CONTROL.zh-TW.md)

### `mac_ui_tree`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `max_depth` | 整數，0 到 8 | 讀取深度；預設 5 |
| `root` | 字串 | 從指定的 ref 往下讀 |
| `children_offset` | 整數 | 與 `root` 一起使用，從指定的索引（從 0 起算）讀取一頁直接子元素。 |
| `app` | 字串 | 要讀取的 App；預設是前景 App |

以 JSON 回傳該 App 焦點視窗的輔助使用樹，包括每個元素的角色、標題、描述和值，以及目前取得鍵盤焦點的元素。可以用名稱找按鈕和欄位，不必靠像素位置。最多讀 200 個元素、最多 5 秒，每個值截到 200 個字元。密碼欄位的內容一律不會回傳。指定 `app` 時只讀取，不會把該 App 切到前景。

可操作的元素會提供 `ref` 和 `actions`。有子元素尚未列出的節點會提供自己的 `ref` 和 `more_children`。若要查看超過 200 個元素上限的同層項目，將該節點的 ref 當作 `root`，從 `children_offset: 0` 開始讀，再以同一個 `root` 和回傳的 `next_offset` 讀下一頁，直到 `next_offset` 為 `null`。需要某個子項目的下一層時，可用它的 ref 另查。

結果會說明讀取是否提早停止：

| 欄位 | 意義 |
| --- | --- |
| `complete` | 讀完 `max_depth` 以內的所有元素時為 `true`。只因 `max_depth` 而沒有列出的元素不會讓它變成 `false`。 |
| `truncated` | 讀取提早停止時為 `true` |
| `stopped_by` | 可能是 `element_limit`（200 個元素）、`time_limit`（5 秒）、`app_not_answering` 或 `read_error`。完整讀取時為 `null`。 |
| `elements_read` | 讀了多少個元素 |
| `unanswered` | App 在 2 秒內沒有回應的元素數，每個都標示 `"unanswered": true` |

App 停止回應時（例如忙碌或當掉），讀取會在那裡停止，不會對剩下的每個元素都等待逾時。已經讀到的元素會保留。從那之後，元素不再列出 `actions`，但子元素沒有全部列出的元素仍然有 `ref`，等 App 恢復回應後可以往下讀。

```json
{"app": "TextEdit", "max_depth": 6}
{"app": "Slack", "max_depth": 2}
{"app": "Slack", "root": "p8w2kd.7", "max_depth": 6}
```

### `mac_dialog_inspect`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `app` | 字串，必填 | 擁有該視窗 ref 的執行中 App；不會切到前景。 |
| `owner_window_ref` | 字串，必填 | 此 App 目前 `AXWindow` 的 ref，可從 `mac_window list` 或 `mac_ui_tree` 取得。 |
| `include_filenames` | 布林，選填；預設 `false` | 只有精確的 `true` 才會在穩定且 owner 已驗證的 `open_panel`，有界讀取已選取檔案的名稱。省略或設為 `false` 不讀檔名。 |

這個唯讀檢查只讀 owner window 的直接 AX 子項。同程序的直接 `AXSheet` 依目前 owner/ref 檢查接受。同程序的直接 `AXWindow` 若 subrole 是 `AXDialog`，會回報為 dialog。跨程序的直接 sheet 只有在其 `AXParent` 與該精確 owner window 比較相等，而且 child PID 的 process-start 身分能在讀取 parent 前後讀到且不變時才接受；第二次讀取 `AXIdentifier` 後，工具還會再次讀取 `AXParent`，並在該次讀取前後確認相同的 process-start 身分。owner ref／程序、候選 child PID／role 和直接子項清單也會重驗穩定性。工具只會對唯一且 owner 已確認的候選 surface 讀取 `AXIdentifier`，並重讀確認穩定。精確的 `open-panel` 和 `save-panel` 值分別對應 `open_panel` 和 `save_panel`；識別碼缺少、不支援或不認得時回報 `generic`。這些值目前只在部分 macOS 工具觀察到，Apple 不保證 App 會提供它們。完整且穩定的掃描若沒有直接 sheet 或 dialog，回傳 `none`／`none`／`none`／`false`。owner parent 不符、owner/ref process identity 不符、跨程序 parent 讀取前後的 process-start 身分改變、多個 surface，或任何跨程序的非 sheet 直接子項回傳 `unknown`，surface kind 與 panel kind 均為 unknown 且 owner match 為 null；AXParent、process-start identity 或 AX 資料無法讀取、讀取逾時，或 owner/candidate child PID 或 role、直接子項清單、subrole／identifier 變動則回傳 `unavailable`，同樣回傳未知 kind 及 null owner match。直接子項最多讀 64 個，整體讀取有時間上限。

結果必要欄位包含 `status`、`surface_kind`、`panel_kind`、`owner_match` 和檔名狀態／值欄位；已確認 owner 關係的 surface 另含既有固定視覺交接欄位。`panel_kind` 只描述精確識別碼值，不代表原生面板行為或動作效果。工具不會回傳原始識別碼。預設不做任何檔名相關 AX 讀取；只有精確 `include_filenames:true` 才會在穩定的 `open_panel` 對有界 AX 樹完整讀取兩輪，確認兩輪的 tree、選取節點身分與順序、原始檔名一致，並只從已選取的元素讀取名稱：`AXSelectedChildren`（必須是該 parent 的直接子項），以及 outline 或 table 的 `AXSelectedRows`（其他列一律不讀）。回報選取項目的 `AXList`（圖像檢視）例外，選取項目可以在直接子項之下。每個元素必須屬於面板程序，或屬於 macOS 自己的開啟／儲存面板服務，面板內容由它繪製。每個已選取元素先讀本身或內部兩層內的 `AXFilename`；沒有時，才用其中唯一 `AXTextField` 的文字，也就是面板顯示的名稱，因此隱藏的副檔名不會出現。已選取的圖示若兩者都沒有，用其中唯一有標題的 `AXImage` 的標題。兩者都沒有的已選取列（例如側邊欄資料夾）不算檔案。有兩個候選時回 `unknown`；顯示名稱含斜線時回 `unavailable`。leaf 不支援 `AXChildren` 或一般節點不支援 `AXSelectedChildren` 時會略過該節點，但原始讀取狀態仍需在兩輪一致；若全樹都沒有可讀的選取證據，回 `unavailable`。證據變動回 `unknown`，讀取失敗回 `unavailable`。`selected_filenames` 只回傳 basename；若屬性值含路徑，會移除所有路徑部分。工具不讀其他標題，也不讀描述、其他任何 `AXValue` 文字、檔案內容或檔案系統。Save 面板的目標檔名仍是 `unsupported`：沒有可穩定識別該欄位的公開 identifier 前，不會掃描一般文字欄位；也不會用已選列名稱代替 Save 目標名稱。在 macOS 27.3 的真實開啟面板列表檢視，已確認選取標示在列上、名稱顯示於文字欄；0.128.33 的這項 opt-in 也正確讀出名稱；圖像檢視當時回 `unknown`，0.128.34 起支援，並已在該環境正確讀出名稱；直欄檢視每欄都選取一個資料夾，一律回 `unknown`。它不檢查間接 panel；分開程序承載的 panel 只有在是直接子項而且 exact AXParent/process 證據完整時才會納入。`none` 只代表此精確視窗下沒有找到直接附掛的 sheet 或 dialog。工具不會啟動 App、按控制項、選檔、執行檔案操作或讀取檔案內容。沿用中央 Screen Curtain policy，在 preparing、releasing 和 fault 階段會像其他一般輔助使用讀取一樣封鎖。

### `mac_menu_resolve`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `app` | 字串，必填 | 要讀取的執行中 App 名稱或 bundle ID；不會切到前景。 |
| `path` | 1 到 16 個字串，必填 | 從選單列項目到目標項目的精確、區分大小寫標籤；每段長度為 1 到 200 個字元。 |
| `open_submenus` | 布林，選填；預設 `false` | 明確選擇逐層開啟中間子選單。指定 App 必須已在前景；這會改變可見桌面，但不會啟動 App，也不會按下最後的路徑項目。 |
| `press_target` | 布林，選填；預設 `false` | 明確選擇對最後目標送出 AXPress。必須先從新的 AXMenuBar 重新解析完整路徑，證明目標為 `AXMenuItem`、完整子項清單沒有 `AXMenu`，且支援 AXPress。指定 App 必須已在前景，PID／程序啟動時間和焦點視窗須相同；這會改變可見桌面，但不會啟動 App。 |

省略或設為 `false` 時，工具只從 App 的 `AXMenuBar` 逐層解析，並比對完整的直接子項清單。支援常見的 `AXMenuBar → AXMenuBarItem → AXMenu → AXMenuItem` 結構，並將唯一的 `AXMenu` 視為透明的子選單容器。同層重名、多個容器、容器與直屬項目混合、子項讀取不完整，或程序／樹快照改變時，都會 fail closed。

只有明確指定 `open_submenus:true` 才會嘗試開啟中間層：唯一解析出的中間選單項目必須正好公開一個 `AXMenu` 子容器，且該容器的完整子項清單為空，並支援 AXPress。每次按下後都會重新讀取選單列並重新解析下一段，同時確認程序、焦點視窗和前景身分不變；指定 App 必須原本就在前景，工具不會啟動它。若子選單已公開便不會再次按下，以免將其關閉。最後一個路徑項目永遠不會被按下。此選項會改變可見桌面；不支援在背景展開子選單。若 App 沒有公開足以證明該項目是子選單的 AX 結構，工具會拒絕展開；請使用新截圖和視覺操作路徑。

只有明確指定 `press_target:true` 才會按下最後一項。送出前會從新的 `AXMenuBar` 重新解析完整路徑，逐項核對 component、role、AX identity，並確認 registry snapshot、`target_ref` 和焦點視窗仍相同。目標角色必須恰為 `AXMenuItem`，完整直接子項清單必須可讀且沒有 `AXMenu` 子項，並且 AXPress action 可用；無法證明是 leaf 或仍是子選單時會拒絕。此操作需要指定 App 原本就在前景、同一 PID／程序啟動時間與焦點視窗，以及解鎖、Accessibility/TCC 和 Screen Curtain 安全條件；不會啟動 App。送出前檢查失敗會回報 `delivered:false`。`target_press_attempted` 為 true 後，AXPress 錯誤或安全檢查失敗都回報 `OUTCOME_UNKNOWN`，不可直接重送，應先檢查 App。若同時使用 `open_submenus:true`，中間層的 `submenu_press_attempts`／`submenu_press_acknowledged` 與最後目標的 `target_press_attempted`／`target_press_acknowledged` 分開記錄。AXPress acknowledgement 只代表 `AXUIElementPerformAction` 回傳成功，不代表 App 效果已確認；`final_leaf_activated` 保持 `false`。最後一項被執行後選單可以關閉，工具不要求舊路徑仍存在。

結果包含解析路徑、`target_ref` 和 registry 的 `snapshot`；ref 指向本次讀到的元素，不保證選單結構之後仍相同。`submenu_press_attempts` 記錄中間項目已開始呼叫 AXPress；`submenu_press_acknowledged` 記錄中間呼叫回傳成功。最後目標則用獨立的 attempt／ack 欄位回報。這些證據都不代表 App 已處理該動作。若任何 AXPress 已送出但結果或安全狀態不明，回報 `OUTCOME_UNKNOWN`；重試前先檢查 App。若 UI 已改變或 AX 無法解析，請先觀察，再用新截圖搭配 `mac_computer_use` 視覺滑鼠／鍵盤路徑重新定位。不要沿用舊 ref 或座標，也不要把按下嘗試或 AX acknowledgement 當成 App 已成功執行。`final_leaf_activated` 保持 `false`，表示 App 效果尚未驗證。

如要另外執行輔助使用動作，可將 `target_ref` 和同一個 `app` 傳給 `mac_ax_action`；該呼叫會獨立確認 ref 是否仍有效且支援指定動作。省略 `open_submenus` 與 `press_target`，或兩者都設為 `false` 時，`mac_menu_resolve` 維持唯讀。

本機可選擇執行合成 AppKit/Accessibility 選單 fixture；CI 預設只編譯 fixture 並略過桌面執行。`scripts/ci.sh` 編譯後，可用以下命令明確啟用：

```sh
MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 python3 -B tests/test_menu_path_ax_integration.py .build/menu-path-ax-integration
```

fixture binary 和同目錄的 `mac-control-mcp` server 是兩個獨立程序，各自需要 Accessibility trust。MCP 模式下，server 必須先通過 `mac_status` 的 Accessibility、解鎖和 Screen Curtain `off` preflight，否則會在啟動合成 AppKit child 前 SKIP；fixture runner 也必須有 trust 才會執行它自己的直接 AX resolver checks，但 server trust 足以單獨執行 MCP 路徑。server 通過 preflight 後，fixture 會以唯讀 MCP `mac_menu_resolve` 查詢無視窗合成 child 的 `File → Export` 路徑，核對精確 PID、角色與完整路徑，並確認沒有按下項目。若同目錄找不到 server，則沿用舊的直接 resolver 測試路徑，該路徑要求 fixture runner 自己有 trust。鎖定桌面或 Screen Curtain 非 `off` 也會在啟動 child 前 SKIP。runner 不會跳出權限提示或修改任何設定；前景 App 必須維持不變，並會回收 fixture child 和 server。

已知限制：目前 host 在 fixture 主程序已退出而只剩子程序時，可能拒絕查詢或傳送訊號到該孤立 process group。runner 會回報 `cleanup unverified`，不會宣稱子程序已清理；測試子程序會在約 0.3 秒後自行退出。主程序仍存活時的逾時清理測試已通過。

```json
{"app": "com.apple.TextEdit", "path": ["File", "Export"]}
{"app": "com.apple.TextEdit", "path": ["File", "Export", "PDF…"], "open_submenus": true}
```

### `mac_find`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `role` | 字串 | 例如 `button` 或 `AXTextField`；`AX` 前綴和大小寫都不影響 |
| `text` | 字串 | 比對標題、描述或值，不分大小寫和重音符號 |
| `exact` | 布林值 | 比對完整文字，而不是部分文字 |
| `limit` | 整數，1 到 50 | 最多回傳幾個結果；預設 20 |
| `root` | 字串 | 改在這個 ref 底下搜尋，而不是 App 的所有視窗 |
| `scope` | `windows` 或 `menubar` | `menubar` 改為搜尋 App 選單列裡的選單，而不是視窗；不能和 `root` 一起用 |
| `app` | 字串 | 要搜尋的 App；預設是前景 App |

至少要給 `role` 或 `text`。依螢幕閱讀器的順序搜尋 App 的每個視窗（焦點視窗優先），最多 5000 個元素、40 層、5 秒，比 `mac_ui_tree` 讀得深很多。結果附有 `ref` 和 `actions`，可以直接用於 `mac_ax_action`，而且 App 原有的 ref 仍然有效。結果的 `snapshot` 是這些 ref 所屬的快照。`scope` 設為 `menubar` 時，改為搜尋選單列裡的選單，這通常是執行指令最可靠的方式，例如「檔案 > 輸出」。密碼欄位的內容一律不會比對或回傳。`"complete": false` 表示搜尋被截斷，所以找不到不代表一定沒有。`stopped_by` 說明原因：

- `element_limit` 或 `time_limit`：請用 `root` 縮小範圍。
- `app_not_answering`：App 忙碌或沒有回應，搜尋在第一個沒得到回答的問題就停止，不會逐一等待每個元素。
- `read_error` 表示視窗或元素的資料未能完整讀取。
- `match_limit` 表示已達要求的筆數，而且還有元素尚未搜尋。遇到深度上限時，結果也可能是 `complete: false` 且 `stopped_by: null`。

```json
{"app": "TextEdit", "role": "button", "text": "Save"}
{"app": "TextEdit", "scope": "menubar", "role": "menuitem", "text": "Export as PDF"}
```

### `mac_wait`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `role`、`text`、`exact`、`root`、`scope`、`app` | | 與 `mac_find` 相同 |
| `state` | `present` 或 `absent` | 等到符合的元素出現（預設），或等到全部消失 |
| `timeout_seconds` | 數字，0.5 到 30 | 最多等多久；預設 10 |

大約每秒檢查四次，每次都重新查詢 App 的視窗，所以在新視窗開啟的對話框也找得到。`present` 會在元素一出現時就回傳結果和 ref。`absent` 要等到完整搜尋都找不到才回傳。時間到了就以 `TIMEOUT` 失敗；如果最後一次檢查時 App 沒有回應，就以 `APP_UNRESPONSIVE` 失敗，因為這時無法得知元素的狀態。如果 App 一直被其他代理佔用，一次都沒檢查到，就以 `BUSY` 失敗。你接手控制期間會立刻以 `SETUP_PROBLEM` 失敗。動作之後用它來等，例如等表單出現或進度指示消失，不必一直重讀 `mac_ui_tree`。

```json
{"app": "TextEdit", "role": "sheet", "timeout_seconds": 5}
{"app": "Safari", "role": "progressindicator", "state": "absent", "timeout_seconds": 20}
```

### `mac_window`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `action` | 字串，必填 | `list`、`focus`、`move`、`resize`、`minimize` 或 `restore` |
| `window` | 字串 | 來自 `list`、`mac_find` 或 `mac_ui_tree` 的視窗 ref |
| `x`、`y` | 數字 | `move` 用：新的左上角位置 |
| `width`、`height` | 數字 | `resize` 用 |
| `app` | 字串 | `list` 時是要列出的 App；其他動作沒有給 `window` 時，操作這個 App 的焦點視窗 |

`list` 會查詢焦點視窗、主視窗與輔助使用的視窗清單。如果都沒有結果，也會檢查 App 的直屬 AX 子元素。每個視窗只回傳一次，包含 App、標題、以螢幕點為單位的 `frame`、`minimized`、`main`、`focused` 和 `ref`。省略 `app` 時會查詢所有具 Dock 圖示的 App。`truncated` 表示超過 100 個視窗。若 `complete` 為 `false`，可透過 `stopped_by` 與 `failed_apps` 確認哪些資料尚未讀取。

`focus` 會還原最小化的視窗、把它移到最上層，並把它的 App 切到前景。`move` 和 `resize` 會回傳視窗和 `as_requested`；App 把視窗放到或調成不同的位置或大小時（例如為了留在螢幕內），它是 `false`。大小固定的視窗會以 `ACTION_UNSUPPORTED` 拒絕。視窗已經是要求的狀態時，`minimize` 和 `restore` 不會送出任何東西。開啟「幕前調度」（Stage Manager）時，macOS 可能會忽略這兩個動作，工具會回報 `OUTCOME_UNKNOWN`。

```json
{"action": "list", "app": "TextEdit"}
{"action": "move", "window": "m4c7tj.2", "x": 0, "y": 25}
{"action": "resize", "app": "TextEdit", "width": 900, "height": 700}
```

### `mac_agent_display`

實驗功能，預設關閉；要先在 MacControl 選單開啟「允許將視窗移到代理顯示器」。它會把一個視窗移到虛擬顯示器，以便擷取完整畫面，之後再移回。這段期間視窗會離開你的桌面。已在 macOS 27.3、單一螢幕上實機驗證，包括從幕前調度縮圖開始的視窗；多螢幕尚未驗證。App 結束或視窗關閉後，它的復原紀錄會自動清除。

| `action` | 必填 | 說明 |
| --- | --- | --- |
| `list` | 無 | 列出已保存的復原紀錄 |
| `move` | `bundle_id`、`pid`、`window_id` | 三者都取自同一次新的 `mac_window` 清單或 `mac_computer_use` 截圖。幕前調度的縮圖無法截圖，請用清單，並在搬移前用 `mac_find` 或 `mac_ui_tree` 讀取該 App；只讀清單不算重新觀察。回傳 `record_id` |
| `restore` | `record_id` | 把視窗移回原位 |

每次搬移或復原都會使先前的截圖 ID 失效，之後要重新截圖。若視窗留在虛擬顯示器上，可在 MacControl 選單選擇「復原移至代理顯示器的視窗…」；此時控制權必須在 MacControl，若你已接手控制，請先交還。

### `mac_ax_action`

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `ref` | 字串，必填 | 來自 `mac_ui_tree`、`mac_find`、`mac_wait` 或 `mac_menu_resolve`，且仍屬於同一 App 的目前 ref |
| `action` | 字串，必填 | `press`、`show_menu`、`increment`、`decrement`、`confirm`、`cancel`、`raise`、`scroll_to_visible`、`set_value`、`focus`、`select`、`deselect`、`expand`、`collapse`、`check` 或 `uncheck` |
| `value` | 字串，最多 2000 個字元 | `set_value` 要設定的文字；其他動作不能使用 |
| `app` | 字串 | 如果指定，必須是 ref 所屬的 App；`background: true` 時必填 |
| `background` | 布林 | 設為 `true` 時，必須指定與 ref 相符的 `app` 且有另一個已確認的 App 在前景，這時不接受 `focus` 或 `raise`。省略此參數且指定 `app` 時，一般動作直接走 AX，並回報操作前後的前景 App，包括目標本來就在前景的情況。 |

透過輔助使用直接操作元素，所以不需要座標，不會移動游標，不會主動啟動 App，也不會使用剪貼簿。送出前會確認 App 沒有結束或重新開啟、元素仍然存在且角色相同，而且仍支援該動作。密碼欄位不能設定。`select` 和 `deselect` 設定列或項目是否被選取；`expand` 和 `collapse` 展開或收合大綱列或展開三角形；`check` 和 `uncheck` 只在核取方塊不是要求的狀態時才按下它。這四組動作在元素已經是要求的狀態時不會送出任何東西。`scroll_to_visible` 會把元素捲動到可見範圍，主要由網頁內容提供。對存放數字的元素（例如滑桿或步進器），`set_value` 會送出數字，有限十進位數字以外的值會被拒絕。有些 App 處理輔助使用動作時可能自行切到前景；加上 `background: true` 時，mac-control 會回報動作後的前景狀態，不會嘗試切回原本的 App。

送出後，只要元素上有東西可讀，就會讀回來確認：

| 動作 | 讀回什麼 | 不符合時 |
| --- | --- | --- |
| `select`、`deselect`、`expand`、`collapse`、`check`、`uncheck` | 狀態屬性，例如 `AXSelected` | `OUTCOME_UNKNOWN` |
| `focus` | `AXFocused` | 讀到 false 時為 `OUTCOME_UNKNOWN`；元素不回報焦點時（部分網頁元素如此）不算已確認 |
| 文字的 `set_value` | `AXValue` 顯示新文字 | `OUTCOME_UNKNOWN`；許多網頁欄位需要改用 `mac_type_text` |
| 數字的 `set_value` | `AXValue` 等於該數字 | 不算已確認，因為滑桿可能四捨五入到刻度 |
| `increment`、`decrement` | `AXValue` 變大或變小 | 不算已確認，因為元素可能已經到上限或下限 |
| `press`、`show_menu`、`confirm`、`cancel`、`raise`、`scroll_to_visible` | 無；這些動作不會在元素上留下狀態 | 一律不算已確認 |

結果會說明確認了什麼。讀回的值不會出現在結果裡，因為它可能是私人內容：

```json
{"delivered": true, "verified": true, "checked": "AXSelected", "opened": [], "closed": [],
  "message": "Sent select to AXRow ref k3f9q2.12 in Finder; it is now in that state."}
```

元素已經是要求的狀態而沒有送出任何東西時，`delivered` 是 false。只有讀回 `checked` 所列的屬性而且符合時，`verified` 才是 true；是 false 時，請讀 `mac_ui_tree` 查看結果。

結果也會列出動作開啟和關閉了什麼，所以按下彈出式按鈕或使用 `show_menu` 之後，可以直接選擇選單項目：

```json
{"delivered": true, "verified": false, "checked": null,
  "opened": [{"kind": "menu", "role": "AXMenu", "ref": "aflg2p.5", "children": [
    {"role": "AXMenuItem", "title": "Apple", "ref": "aflg2p.2", "actions": ["cancel", "press", "select", "deselect"]}]}],
  "closed": [], "message": "Sent show_menu to AXPopUpButton ref aflg2p.1 in Finder. show_menu leaves no state on the element to check, so call mac_ui_tree to see the result. Opened: menu (ref aflg2p.5); its items are listed in opened, or read below its ref with mac_ui_tree root."}
```

| `kind` | 是什麼 |
| --- | --- |
| `menu` | 彈出式選單或快顯選單，位於開啟它的元素或 App 之下 |
| `sheet` | 附在視窗上的工作表 |
| `dialog` | 子角色為 `AXDialog` 或 `AXSystemDialog` 的視窗，例如警告框 |
| `popover` | 彈出框（popover） |
| `panel` | 浮動視窗，例如工具面板 |
| `window` | 其他新視窗 |

`opened` 的每一項都有 `ref` 和它的直接子元素（最多 30 個）；要看更多，就用 `mac_ui_tree` 的 `root` 從該 ref 往下讀。`closed` 的每一項有 `kind` 和 `title`。`press`、`show_menu`、`confirm` 和 `cancel` 之後會觀察變化約 0.3 秒；對選單項目的動作則約 1 秒，因為項目會先閃一下，選單才關閉。

有些 App 要等動作開啟的強制回應對話框出現後才回覆，所以 `mac_ax_action` 會回報 `OUTCOME_UNKNOWN`。這時它的 JSON 會在 `opened` 列出那個對話框，通常表示動作已經發生；請確認那是預期的對話框，因為同一時間其他程式也可能開啟對話框。

用 `mac_find` 加上 `scope` `menubar` 找到的選單項目，不必先打開選單就能按下。打開選單列的選單不會列在 `opened`，子選單也不會，因為選單項目不論子選單是否開啟都會列出它。

```json
{"ref": "k3f9q2.12", "action": "press", "app": "Calculator"}
{"ref": "h5r1zb.4", "action": "set_value", "value": "Meeting notes", "app": "TextEdit"}
```

### `mac_ax_select_text`

在可編輯的原生文字欄位選取一處精確文字，或把插入點放在它前面或後面。這只會改變欄位的選取範圍；不會輸入文字、設定欄位值或移動焦點。

| 參數 | 型別 | 說明 |
| --- | --- | --- |
| `app` | 字串，必填 | 擁有 ref 的執行中 App。 |
| `ref` | 字串，必填 | 來自 `mac_ui_tree`、`mac_find` 或 `mac_wait` 的目前文字欄位 ref。 |
| `expected_full_text` | 字串，必填 | 欄位當時完整的 `AXValue`；最多 100,000 個 UTF-16 單位。 |
| `target` | 字串，必填 | 非空的精確文字；最多 2,000 個 UTF-16 單位。 |
| `prefix`、`suffix` | 字串 | `target` 前或後緊鄰的可選精確上下文；各最多 2,000 個 UTF-16 單位。 |
| `placement` | `select`、`before` 或 `after` | 選取 target，或在其中一端設定長度為零的範圍。預設 `select`。 |

比對會逐 UTF-16 單位進行，不會把組合字和分解字正規化。target 重複時，提供足夠的緊鄰前後文，讓比對只剩一處。找不到、仍有歧義、原文已過期或會切開組合字的範圍都會被拒絕。比對最多使用 10,000,000 個 UTF-16 比較單位；欄位很長且 target 或上下文也很長時，可能會以 `INVALID_ARGS` 拒絕。

ref 必須仍指向指定程序中同一個啟用中的可編輯文字欄位。該欄位必須已是 App 的焦點 AX 元素、不是密碼欄位、提供可設定的 `AXValue` 和 `AXSelectedTextRange`，而且目前內容必須完全等於 `expected_full_text`。工具會在設定 UTF-16 範圍前檢查這些條件，接著獨立讀回範圍並再次檢查欄位狀態。欄位原文、target 和上下文都不會回傳或寫入 log。

```json
{"app":"TextEdit","ref":"k3f9q2.12","expected_full_text":"草稿：保留這句。替換這句。完成。","target":"這句","prefix":"替換","placement":"select"}
{"app":"TextEdit","ref":"k3f9q2.12","expected_full_text":"草稿：保留這句。替換這句。完成。","target":"這句","prefix":"替換","placement":"after"}
```

成功時，`delivered` 表示 AX 接受了範圍，`verified` 表示獨立讀回符合，而且原文、ref、程序、焦點和密碼狀態仍符合預期。`range_utf16` 只包含範圍位置與長度。若設定成功但讀回或後續檢查失敗，錯誤會回報 `OUTCOME_UNKNOWN` 和 `delivered: true`；重試前先檢查欄位。

Accessibility 沒有能同時比對 `AXValue` 並設定 `AXSelectedTextRange` 的原子操作。使用者或 App 仍可能在最後一次寫入前檢查和 AX setter 之間改變欄位。後續檢查會發現可觀察到的變化，但此操作無法保證選取範圍不受這段競態影響。

### `mac_curtain_status`

回報本機螢幕簾幕：`state`、`native_screen_locked`、`display_count`，以及說明代理為何暫停的 `message`（若有暫停）。沒有參數，也不會改變任何東西。

升級後，請重新開啟新版 MacControl.app，讓它恢復先前的簾幕狀態並通知 Helper。如果選單列仍在執行舊版主程式，新版 Helper 可能會回報 `fault` 並暫停輸入，直到新版主程式接手。

螢幕簾幕是 MacControl.app 蓋在每部顯示器上的黑色遮罩，讓 Mac 旁邊的人看不到代理在做什麼。`mac_curtain_enable` 可以請已在執行的 MacControl.app 蓋住所有顯示器；不會啟動 App，只有在 macOS 未鎖定且已確認每部顯示器都被遮住時才回報成功。任何工具都不能移除簾幕；只能由 Mac 前的人恢復畫面：照黑幕上的提示按住 Esc 兩秒，或按 Control-Command-B。簾幕只遮住畫面，不是 macOS 鎖定畫面，也不能阻止在 Mac 前的人使用電腦。macOS 自己的部分視窗，例如權限詢問，會顯示在簾幕上面。

| `state` | 代理能做什麼 |
| --- | --- |
| `off` | 全部，和沒有簾幕時相同 |
| `active` | 透過輔助使用讀取及操作：`mac_ui_tree`、`mac_find`、`mac_wait`、`mac_ax_action`、`mac_ax_select_text`，以及 `mac_window` 的 `list`。不帶 `app` 的 `mac_screenshot` 會顯示簾幕底下的桌面，`mac_type_text` 和 `mac_key` 可加 `background` 使用。錄影、滑鼠、捲動、其他鍵盤輸入和變更視窗會以 `ACTION_UNSUPPORTED` 失敗 |
| `preparing`、`releasing` | 簾幕正在蓋上或移除，只能用 `mac_status` 和 `mac_curtain_status`，其他工具以 `SETUP_PROBLEM` 失敗 |
| `fault` | 同上，直到在 Mac 前的人按住 Esc 或再按一次快捷鍵。伺服器無法確認簾幕時也是這個狀態：MacControl.app 停止更新狀態、遮罩沒有蓋住每部顯示器，或記錄為關閉時仍有遮罩 |

用快捷鍵開啟簾幕不會暫停代理。按其他鍵、使用滑鼠，或恢復畫面，都會把控制權交給你；代理會維持暫停，直到你從 MacControl 選單或視窗上方交還控制。快捷鍵要在約一秒內按完，按得太慢也會暫停代理。

在 MacControl 選單開啟「**有人使用這台 Mac 時鎖定**」後，黑幕不會顯示提示，按住 Esc 也不能恢復畫面。簾幕開著時只要在 Mac 上有任何鍵盤或滑鼠輸入（快捷鍵本身和修飾鍵除外），就會在約半秒內像按 Control-Command-Q 一樣鎖定 Mac。這第一個按鍵或點擊仍會送到簾幕後面的 App。之後用密碼解鎖會恢復畫面，因為能解鎖的就是你本人。其他程式送出的鍵盤或滑鼠事件也算在內，但代理的背景輸入不算。若 3 秒內沒有鎖定成功，簾幕保留，代理暫停。此設定預設關閉。

簾幕蓋上時正在進行的錄影仍可停止，但不會回傳檔案。macOS 鎖定期間，簾幕藏在鎖定畫面後，由鎖定本身的限制決定代理能做什麼。

### `mac_curtain_enable`

請已在執行的 MacControl.app 開啟螢幕簾幕。沒有參數；只有在 App 確認簾幕蓋住每部顯示器後才會回報成功。若 MacControl.app 未執行、使用者已接手控制、原生工作階段已鎖定，或無法確認完整覆蓋，要求會失敗。這是單向操作；只能在 Mac 前按住 Esc 兩秒，或按 Control-Command-B 移除簾幕。

### `mac_record_start`、`mac_record_status`、`mac_record_stop`

| 工具 | 參數 | 說明 |
| --- | --- | --- |
| `mac_record_start` | `duration_seconds`，整數，1 到 120，必填 | 開始錄製主螢幕，回傳 `recording_id` |
| `mac_record_status` | `recording_id`，必填 | 回報 `recording`、`ready` 或 `failed`；`ready` 時附上檔案路徑 |
| `mac_record_stop` | `recording_id`，必填 | 提前停止，並保留已錄下的內容 |

所有客戶端加起來一次只能有一個錄影；錄影結束前，其他客戶端的 `mac_record_start` 會以 `BUSY` 失敗。客戶端結束時，它的錄影會被停止並保留。因為 `screencapture` 需要約半秒才開始錄，錄影會比 `duration_seconds` 長約半秒；即使伺服器意外結束，錄影也會在時間到時停止。檔案是 QuickTime MOV，使用 MacControl.app 時存在 `~/Movies/MacControl/`，從原始碼建置時存在 clone 裡的 `.build/recordings/`。只有你的帳號能開啟這個資料夾。錄影不含聲音。`mac_record_stop` 會等檔案寫完，再回傳和 `mac_record_status` 相同的欄位。`screencapture` 若在要求停止後 15 秒仍未寫完，就會被結束，這段錄影會遺失；在錄影開始前就要求停止，則不會留下檔案。

## 錯誤結果

工具失敗時，結果會標示 `isError`，並且只有一段文字：格式和成功時一樣的 JSON 物件，說明句子放在 `message`：

```json
{"error": {"code": "STALE_REF", "delivered": false, "retry": "refresh", "message": "Ref k3x9.4 was replaced by snapshot q7m2 of Finder after giving out its limit of refs; read mac_ui_tree again."}}
```

它沒有 `structuredContent`，因為客戶端會拿它對照工具的 `outputSchema`，而那描述的是成功的結果。有些失敗會多加欄位，例如動作開啟了對話框時的 `opened`。`delivered` 為 `false` 表示沒有任何東西送到 App；為 `true` 表示 App 接受了動作，但之後沒有顯示預期的結果；為 `"unknown"` 表示動作已送出，但 App 沒有確認收到。`retry` 說明下一步：

| `retry` | 意思 | 錯誤碼 |
| --- | --- | --- |
| `fix` | 修改參數或參數指的對象，例如先打開 App | `INVALID_ARGS`、`APP_NOT_FOUND`、`APP_AMBIGUOUS`、`ACTION_UNSUPPORTED` |
| `refresh` | 重新執行 `mac_screenshot` 或 `mac_ui_tree`；若是選單目標，請用 `mac_menu_resolve` 重新解析精確路徑 | `STALE_SCREENSHOT`、`STALE_REF` |
| `safe` | 可以原樣再呼叫一次 | `FOCUS_LOST`、`APP_UNRESPONSIVE`、`BUSY`、`INTERNAL`、`TIMEOUT` |
| `user` | 需要使用者處理：授予權限、解鎖 Mac 或修正設定 | `PERMISSION_DENIED`、`SCREEN_LOCKED`、`SETUP_PROBLEM`、`CLIPBOARD_UNSAFE` |
| `check` | 動作可能已經發生，或已送到 App 但沒有出現預期的結果；先確認再決定要不要重做 | `OUTCOME_UNKNOWN` |

## 取消呼叫

呼叫會依抵達順序一次執行一個，所以兩個輸入動作不會交錯。每個客戶端都會啟動自己的伺服器，所以同時連接多個客戶端（例如 Claude Code 和 Codex）時，這些伺服器也會輪流：另一個伺服器正在送出輸入時，輸入呼叫最多等 10 秒，之後就以 `BUSY` 失敗，什麼都不送。你接手控制期間則不會等待，會立刻以 `SETUP_PROBLEM` 失敗。讀取類工具不必等待。客戶端取消呼叫時（例如你中止了代理），伺服器會停下它，而且不回傳結果：

- 還沒開始的呼叫不會執行。
- `mac_wait`、`mac_find`，以及等待 App 移到最前面，都會在一秒內停下。
- 輸入工具在送出前會再檢查一次。點擊、按鍵或貼上一旦送出，就不會復原。

呼叫執行期間，伺服器仍會回應客戶端的 `ping`。

## 疑難排解

| 訊息或現象 | 處理方式 |
| --- | --- |
| `Accessibility permission is missing` 或 `Screen Recording permission is missing` | 把權限給終端機 App；Claude Desktop 和 Codex App 則給 MacControlHelper.app。然後完全結束再重開那個 App。見[安裝指南第 5 節](INSTALL.zh-TW.md#5-授予-macos-權限)。 |
| `No running app with a Dock icon matches "…"` | 先打開那個 App。只有有 Dock 圖示的 App 可以指定，名稱要完全相同（不分大小寫）。 |
| `"…" matches N running apps` | 有好幾個 App 同名。改用訊息裡列出的 bundle ID。 |
| `… has focus instead of …; no input was sent` | 送出前焦點被其他 App 搶走了，沒有輸入任何東西。請代理再試一次。 |
| `The screen is locked` | Mac 鎖定，或其他使用者正在使用螢幕時，輸入會送到登入視窗，所以工具會拒絕送出。請先解鎖，再請代理繼續。背景視窗截圖也會被拒絕。整個螢幕的截圖仍可使用，但只會拍到鎖定畫面。 |
| `Could not determine which app has focus` | 輔助使用無法回報焦點所在的 App。請檢查輔助使用權限。 |
| `Call mac_screenshot before mac_mouse` 或座標被拒絕 | 先截圖，並使用那張截圖的座標。 |
| `… was not steadily in front for the last mac_screenshot`、`… window moved, resized, or changed` 或 `… is not over …` | 沒有點擊任何東西。用同一個 `app` 重新截圖，再用新截圖的座標點擊。 |
| `Unknown or expired ref`、`Expired ref … was replaced by snapshot …`、`… no longer exists or has changed`、`… the user used the app after this ref was read` 或 `… has quit or relaunched since mac_ui_tree` | 沒有送出任何動作。重新讀取 `mac_ui_tree`，或用 `mac_menu_resolve` 重新解析精確選單路徑，再改用新的 ref。 |
| `… is not a ref` | 這個值不是 ref 的格式（例如 `k3f9q2.12`）；舊版 mac-control 的 ref 長得像 `3.12`，已經不能用。重新讀取 `mac_ui_tree`，改用其中的 ref。 |
| `… may or may not have happened` | App 沒有確認動作是否完成。先讀取 `mac_ui_tree` 確認，再決定要不要重試。 |
| 點擊位置不對 | 截圖之後畫面變了。重新截圖，並指定 `app`，讓伺服器可以檢查。 |
| 文字或點擊跑到代理自己的視窗或其他 App | 沒有指定 `app`。一定要指定。 |
| 客戶端裡看不到這些工具 | 重開客戶端，再檢查設定裡的伺服器路徑。在 Claude Code 可以執行 `/mcp`。 |

## 隱私與安全

- 截圖、錄影和 UI 樹的內容，會把你畫面上的東西傳給代理使用的模型。請先關閉私人視窗。
- `mac_type_text` 會把文字短暫放到系統剪貼簿。它會把文字標示為暫時及隱藏，遵循 nspasteboard.org 慣例的剪貼簿紀錄工具會因此不儲存這些內容。其他工具，以及你其他裝置上的「通用剪貼板」仍可能取得。不要讓代理輸入密碼或其他機密資料。
- 錄影檔會留在 `~/Movies/MacControl/` 或 `.build/recordings/`，直到你刪除為止。不需要的錄影請刪掉。
- 伺服器只會讀取和操作你的桌面。它不開網路埠、不執行任意 shell 指令，只跟啟動它的客戶端溝通。
- 代理能點擊和輸入任何你能操作的東西。請保持客戶端的核准提示開啟，購買、刪除或送出訊息前，不要讓它在你沒確認的情況下執行。
