# Mac 實機驗收案例

本文件把[功能計畫](COMPUTER_USE_FEATURE_PLAN.zh-TW.md)中仍需在本機 Mac 驗收的項目整理成可執行案例。案例描述測試方法與目前可執行程度；它們不是通過紀錄。本文件建立時沒有執行任何真機案例。

## 狀態標籤

- **READY**：功能與測試入口已存在。只有滿足該案例列出的前置條件才可執行；此標籤不表示測試已通過。
- **BLOCKED**：功能或 runner 存在，但目前有已知環境、授權或 fixture 阻礙。阻礙排除前只記為 `SKIP`，不可把未執行解讀為通過或產品失敗。
- **NOT IMPLEMENTED**：功能或所需驗收介面尚未實作。不得以手動替代操作宣稱通過。
- **本次結果**：每個案例記錄截至文件更新時最近一次驗收結果；沒有實際執行者標為 `NOT RUN`，每次實際嘗試另記 `PASS`、`FAIL` 或 `SKIP` 和固定原因碼。

## 尚未實機測試的清單（2026-12-26，核對到 0.128.66，實測後更新）

本清單取代各案例裡零散的「NOT RUN」作為總覽；測完一項就從這裡移除，並在案例內寫下結果。離線測試通過不算在內，Safari 不在範圍。同一案例可能列出多項。

**目前沒有待測項目；其餘都在下方的「暫不測」。**

### 暫不測（4 項）

| 編號 | 案例 | 還沒測的部分 | 原因 |
|---|---|---|---|
| 24 | ADAPTER-02 | 真實 OpenAI／Claude API | 使用者決定先不測（2026-12-26）；會產生費用，並把測試資料送到外部 |
| 27 | AUTH-01 | 選「維持暫停」後，同一次暫停不再詢問 | 2026-12-26 再試：Claude Code 不能顯示 MacControl 的詢問（`ACTION_UNSUPPORTED`），維持暫停；ChatGPT 自己的審核會先擋下。目前沒有可用的用戶端 |
| 28 | CHAT-VIS-02 | 只靠畫面判斷搜尋欄焦點 | 設計上仍拒絕輸入，沒有可測的功能 |
| 29 | MENU-02 | 送出展開子選單的動作 | macOS 27.3 的原生選單在讀取時就會填入內容，工具不需要展開 |

### 0.128.54 與外掛 1.0.2 已修正的問題

2026-12-25 在隔離的 Chrome 159 與 Firefox 162、外掛 1.0.0、已安裝的 0.128.53 找到。已在 0.128.54（build 286）與外掛 1.0.2 修正。**2026-12-25 已實機確認全部 6 項：Chrome 159 確認第 1、3、4、5、6 項，Firefox 162 確認第 1、2、3、4、6 項：**

1. **下載追蹤無法啟用（Chrome、Firefox）。**`downloads` API 要先有權限才會出現，外掛卻先檢查 API 才開放授權按鈕。現在依 manifest 判斷是否支援；權限已開但 API 還沒出現時，回 `unavailable` 並請使用者把外掛關閉再開啟。Chrome 與 Firefox 都已確認可啟用並完成下載。
2. **Firefox 不能使用帶連接埠的網站。**[Firefox 不支援帶連接埠的比對規則](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/Match_patterns)；已在真實的 Firefox 162 引擎確認，不含連接埠的規則能比對任何連接埠。現在向 Firefox 要求整個主機，外掛另外記住使用者在小視窗選擇的完整位址，只使用這些位址。Firefox 已實機確認：選擇的連接埠在換頁後仍可用，同一主機的另一個連接埠在導覽、下載與轉址時都被拒絕。
3. **背景截取附在視窗上的面板時，畫面與座標不符。**原因是系統把面板與它所附的視窗畫在一起再縮小，任何 App 都可能發生。現在附屬視窗超出目標範圍時只畫目標視窗，並在訊息說明；已在 Chrome 與 Firefox 的選檔面板確認背景與前景截圖的位置相同。背景點擊仍不會讓這個面板反應，工具回報結果未知；要用 `background:false` 操作。
4. **文字欄、選單與檔案欄的名稱是空的。**瀏覽器對這些欄位預設使用 `overflow: clip`，外掛誤以為名稱被裁切。已在真實的 Chrome 159 與 Firefox 162 引擎（無視窗模式）確認：舊版名稱是空的，新版讀得到，欄位內容與密碼欄仍不回傳。Chrome 與 Firefox 都已實機確認。
5. **同一瀏覽器開著兩個程序時，拒絕訊息會誤導。**現在說明有多個程序、請結束多餘的，並表示沒有送出任何動作；瀏覽器沒有開啟時也會明說。
6. **成功的網頁快照附上錯誤訊息。**現在回「Page snapshot read.」。

另外修正授權後沒有連線的問題。外掛 1.0.1 在 Chrome 實測仍會發生：已在執行的背景程式在授權後拿不到 `connectNative`，要重開瀏覽器才會連線。外掛 1.0.2 在授權後自動重新載入一次，之後打開小視窗也會重試；2026-12-25 在全新設定檔確認，授權後不必重開 Chrome 就連線。Firefox 162 同日也確認授權後自動連線（以暫時附加元件載入）。

0.128.53 的兩項訊息修正已在 2026-12-25 實機確認，見 AUTH-01；其中沒有指定 App 的 `mac_scroll` 回覆只有離線測試，未在實機確認。

### 需要使用者時的建議順序

編號對應上面的清單。每一輪開始前由代理準備好合成視窗，使用者照畫面上的提示操作。

1. **對話裡的詢問（10、11）與兩個代理同時輸入（9）：**已於 2026-12-26 測完。
2. **控制權剩下的部分（2）：**輸入進行中停止；停止由代理按，使用者最後交還一次。
3. **會改變設定的項目（3、6、7、17）：**每一項開始前先說明會改什麼、怎麼還原，並個別取得同意。

### 42 個案例的整體狀態

- **主要步驟已實機測完（30 個）：**VDISP-01、GESTURE-01、PROMPT-01、ACC-PRE-01、CHAT-LINE-01、OBS-02、VIS-01、VIS-02、REGION-01、REGION-02、AX-TEXT-01、MENU-01、DOCK-01、DIALOG-02、DIALOG-03、CLIP-01、TL-01、TL-02、TIMELINE-01、INPUT-BG-01、OBS-01、WIN-01、CURTAIN-01、BROWSER-01、BROWSER-02、BROWSER-03、BROWSER-04、DIAG-01、WORKFLOW-01、WORKFLOW-02。ACC-PRE-01 是每次測試前的檢查；CHAT-LINE-01 的搜尋欄輸入與讀回，另由 CHAT-OPEN-01 在 LINE 26.7.0 通過；CLIP-01 測完的結論是，原生 App 在背景通常不處理 Command-V，工具會如實回報。
- **部分通過（8 個）：**CHAT-WECHAT-01、CHAT-OPEN-01、HANDOFF-01、AUTH-01、MENU-02、DIALOG-01、CLIP-02、SESSION-01。
- **還沒有實機結果（2 個）：**CHAT-VIS-02、ADAPTER-02。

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

- **畫面鎖定時的拒絕（2026-12-25，已公證安裝的 0.128.51／build 283，macOS 27.3，合成小程式，Mac 真的鎖定）：PASS。**
  - `mac_screenshot`（預設與 `skylight`）、`mac_screenshot_markup`、`mac_computer_use` 截圖、背景 `mac_key`、`mac_type_text`、`mac_ax_action` 與 `mac_launch_app` 都回 `SCREEN_LOCKED`、`delivered=false`；小程式沒有收到任何點擊或按鍵。
  - `mac_mouse` 因為沒有截圖而先回 `STALE_SCREENSHOT`；`mac_window move` 因為鎖定時讀不到視窗而回 `APP_NOT_FOUND`。兩者都沒有送出操作，但沒有走到鎖定檢查。
  - `mac_find` 在鎖定時仍讀得到選單項目，包括系統「最近使用的項目」名稱；目前的設計只在鎖定時停止輸入與擷取，沒有停止唯讀的 AX 讀取。使用者決定維持現狀（2026-12-25）。
  - 沒有測前景輸入（避免落到登入畫面）、整個螢幕的截圖，以及簾幕。
- **狀態：READY；最近結果：SKIP（2026-12-20；`screen_locked`）。**
- **環境與前置條件：**登入中的一般使用者桌面；使用者明確確認桌面暫時閒置；有該專案最新本機 build 的 server。
- **執行位置：**GUI runner 與它啟動的 server 必須在命令沙盒外（host-permitted）執行。`mac_status` 的 `desktop_session_available=false` 代表該程序連不到桌面，記 `SKIP: no_desktop_session`；不代表 Mac 已鎖定，在同一沙盒內重試不會改變結果。
- **操作步驟：**先呼叫 `mac_status`；檢查 `desktop_session_available`、解鎖、Screen Curtain、display、Accessibility、Screen Recording、前景 App 與游標位置；等待短間隔後再讀一次狀態，確認前景及游標穩定。只讀取 `mac_diagnostics`，不呼叫會要求權限的工具。
- **通過／失敗判準：**所有必要狀態都有明確安全值且兩次前景／游標一致才可繼續；沒有產生輸入事件。狀態缺值、登入 session 不可見或任何授權缺失記 `SKIP`。
- **停止／安全條件：**不點系統設定、不觸發 TCC prompt。若狀態回報鎖定、簾幕非 off、前景為認證 App／System Settings 或桌面有人操作，立即停止。
- **證據欄位：**共用欄位中的 OS/server 版本、解鎖／curtain／display／TCC 布林值、前景與游標穩定布林值、reason code。

  **本次唯讀 preflight：**兩次 host `mac_status` 都回報 Accessibility 與 Screen Recording 已授權、螢幕解鎖、Screen Curtain 為 off、display 可用，前景與游標狀態穩定；host-permitted repo server 的 `mac_status` 亦回報相同桌面狀態。repo server 的唯讀 `mac_diagnostics` 回報 runtime `0.114.0`、TCC granted、ScreenCaptureKit／SkyLight 元件狀態為 `available`，但 `test_status=not_tested`；虛擬顯示器明確標為 `path_present_unverified`。它沒有提供 macOS 版本，安裝 Helper 版本仍未知。沒有擷取畫面、啟動 fixture 或送出輸入。操作者未明確確認桌面閒置，因此本案記為 `SKIP: user_idle_not_confirmed`。沒有變更 TCC 或系統設定。

  **2026-12-20 唯讀 preflight：**MacControl `mac_status` 回報 `screen_locked=true`、前景為 `loginwindow`；Accessibility 與 Screen Recording 為 true、Screen Curtain 為 off、display 可用。依安全前置條件立即 `SKIP: screen_locked`；沒有啟動 GUI／fixture、讀取目標 App，或送出 AX、滑鼠、鍵盤操作。沒有改變權限或系統設定。

### CHAT-LINE-01：LINE 搜尋欄背景 AX 寫入、讀回與清理

- **2026-12-23（0.128.35／build 267）：NOT RUN。**LINE 的使用詢問需要使用者本人回答，詢問未獲回答，工具回 `PERMISSION_DENIED`，沒有讀取或送出任何內容。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：READY；本次結果：PARTIAL PASS（2026-12-17；直接 MacControl 工具探測，未執行列出的 harness）。**既有入口：[`tests/test_app_compatibility.py`](../tests/test_app_compatibility.py)、[LINE／WeChat 相容性 harness](APP_COMPATIBILITY_HARNESS.zh-TW.md)。
- **環境與前置條件：**ACC-PRE-01 通過；LINE 已由使用者開啟且留在背景；指定唯一主視窗；搜尋欄為空；能讀到 LINE 與 macOS 版本。
- **操作步驟：**先以 `run_native_search_recipe_with_visual_handoff(..., recipe_name="line", app="LINE", value=<合成標記>)` 使用既有 MCP session 執行；記錄 `mac_find.app_version` 及 call sequence。只有版本精確為配方觀察值 `26.6.0` 時才允許一次背景 `set_value`、等待與獨立讀回，並以新 AX tree 清除標記。若版本為 `null`、缺欄或不同，應只取得一張同 App 背景截圖且 `action_attempted=false`；先檢視影像，畫面不可用或搜尋欄不明確即停止，不送視覺輸入。
- **通過／失敗判準：**搜尋欄角色／標籤唯一、寫入後讀回精確標記、清理後為空；`send_count=0`、`enter_count=0`、前景及游標未變。歧義、讀回不符或清理後非空為 `FAIL`，不可重試輸入。
- **停止／安全條件：**若原搜尋欄非空、視窗不唯一、App 版本不明或使用者切換前景，不觸碰欄位；清理時若目前內容不再是本次標記，不覆寫、不清除。
- **證據欄位：**OS/App 版本、`mac_find.app_version` 與配方版本比對結果、AX／visual handoff route、目標唯一布林值、tool call sequence、write/readback/cleanup 狀態、send／Enter 計數、foreground/pointer changed、cleanup verified。

  **本次實際結果：**較長的初始合成探測只讀回前綴並已清除；之後以短合成標記重測，背景 `set_value` 成功，獨立 AX tree 精確讀回，清除後再次確認空值。AX tree 在 element limit 截斷，不能證明搜尋欄唯一；背景截圖未產生可用影像，因此沒有進行視覺鍵鼠操作。操作前後前景均為 DeskIn；沒有按鍵、滑鼠、Enter、Return 或送出操作，也沒有開啟聊天室或傳送訊息。游標狀態未量測，故整案仍為部分驗收。

  **追加唯讀探測（2026-12-17）：**以完整視窗搜尋找到同一個標籤與空值，但 `mac_find.complete=false`、`stopped_by=read_error`，因此沒有寫入。隨後 `mac_screenshot(background:true)` 因 ScreenCaptureKit 視窗 owner／完整 frame 無法與 AX 視窗相符而回 `ACTION_UNSUPPORTED`；沒有影像、滑鼠或鍵盤操作。LINE／macOS 版本、欄位唯一性及游標穩定性仍未驗證。

  **2026-12-22 即時 UI 重查：**桌面解鎖、Screen Curtain 為 off，LINE 在前景。依記錄中的精確 `搜尋聊天和訊息`／`AXTextField` 查找沒有命中；只讀列出 `AXTextField` 則有兩個未標記欄位，無法安全分辨搜尋框與其他輸入欄。`mac_find.app_version` 未提供，精確標籤等待 5 秒與 10 秒都逾時。僅檢視遮蔽其他區域的全解析度截圖，露出的 LINE 視窗只顯示 LINE 標誌，沒有可見搜尋欄。沒有點擊、輸入、按鍵或送出；此輪不是 AX 或視覺輸入通過，搜尋欄／視覺 fallback 仍未驗收。

### CHAT-WECHAT-01：WeChat `Search` 搜尋欄背景 AX 驗收

- **最近實機結果（2026-12-24，macOS 27.3，WeChat 4.2.1，0.128.37／build 269，直接使用工具，未執行列出的 harness）：欄位寫入、讀回與清除 PASS；在背景觸發搜尋 FAIL。沒有開啟對話、沒有按 Enter 或送出。**使用者本人已在 MacControl 允許使用 WeChat；視窗完整顯示，前景 App 全程是 Claude。
  - 完整 AX 搜尋（`complete:true`）找到唯一且為空的 `Search` `AXTextArea`；背景視窗截圖可用。
  - `set_value` 寫入合成文字並讀回相符，但左側聊天清單沒有依文字篩選。
  - 改用 `sky_click` 點擊搜尋欄後，以 `mac_type_text` 背景輸入：游標出現，文字讀回相符，但約 10 秒後清單仍未改變，也沒有出現結果視窗。
  - 為排除查無結果，再以同一方式輸入 WeChat 內建的「File Transfer」，結果相同。
  - 因此目前不能在背景用 WeChat 的搜尋結果找到對話；「文字已寫入」不等於「已搜尋」。
  - **前景對照（同日，經使用者同意讓 WeChat 短暫在最前面）：**在背景輸入文字後才切到前景，仍沒有結果。清空後，在前景以 AX 設定搜尋欄焦點，再用同一個 `mac_type_text` 輸入「File Transfer」，出現獨立的結果視窗（368×504 點）；AX 可完整讀取該視窗，並找到唯一名稱相符的 `AXStaticText`。
  - **更正（同日再次唯讀檢查）：上述相符的一列是「Internet search results」區段的網路搜尋建議，不是對話；該次搜尋沒有列出名為「File Transfer」的對話。**因此名稱唯一且完全相符，在 WeChat 不足以證明是對話，還必須核對所在區段；只看名稱會點錯。
  - 結果視窗是一個 `AXList`，區段標題與各列都是沒有動作的 `AXStaticText`，依畫面順序排列；AX 沒有標示哪些是區段標題。視窗會隨結果陸續出現而變高。
  - **聯絡人結果（同日，以使用者指定的測試對話搜尋，只讀不點）：**相符的聯絡人在「Contacts」區段，剛好一列；同樣的文字也出現在「Internet search results」區段。聊天輸入框的 AX 標題就是目前開啟的對話名稱，可用來核對開啟了哪個對話。群組區段的標題還沒看到。
  - **點擊結果 BLOCKED（0.128.37）：**WeChat 在最前面時，`sky_click` 依設計拒絕；結果視窗在浮動層（第 3 層），`mac_computer_use` 的前景截圖只接受一般層級的視窗，也拒絕。兩次都沒有送出點擊。程式已修改為可在前景點擊呼叫端指定的浮動視窗，並新增前景流程（`clients/maccontrol_chat_foreground.py`）；**實測結果見下一項。**
  - **前景模式 PASS（0.128.38，2026-12-24，WeChat 4.2.1 英文介面，一次）：**以使用者指定的聯絡人對話執行 `open_chat_conversation_in_foreground`，回報 `draft_ready`、`match_count=1`、`title_verified=true`、`previous_app_restored=true`、`sent=false`。同名的網路搜尋建議沒有被選中。點擊後結果視窗立即關閉，工具因此回報 `OUTCOME_UNKNOWN`；流程沒有重按，改由訊息欄名稱確認已開啟正確的對話。草稿讀回相符，測後選取並以退格鍵清空，搜尋欄也是空的；沒有按 Enter 或送出訊息。
  - **中途切換 App PASS（同日）：**名稱輸入後把 Finder 切到最前面，流程以 `chat_app_not_in_front` 停止，沒有點擊或寫入草稿，Finder 留在最前面（`previous_app_restored=null`），搜尋欄已空。
  - **真實時鐘 PASS（同日，第二次完整執行）：**改用真實時鐘，結果等待上限 30 秒，再次回報 `draft_ready`，並切回原本在最前面的 Finder。呼叫仍由測試程式轉送，每次約 0.6 秒；等待期間有一段約 32 秒的轉送停頓，因此這輪不能證明整段在時限內完成。依每次呼叫的實測時間推算，等待結果穩定約需 8 秒，低於預設的 10 秒。該對話在這次之前已開啟（`already_open=true`）。
  - **發現：**聯絡人從搜尋開啟過後，下次搜尋改列在「Most used」區段，不再出現在「Contacts」。當時未列出這個標題，流程沒有把它當成相符的對話。範例已加入「Most used」，並補上離線測試。
  - **群組對話 PASS（同日，使用者指定的群組）：**群組列在「Group Chats」區段，剛好一列；同名的網路搜尋建議和提到該名稱的聊天記錄都沒有被選中。回報 `draft_ready`、`already_open=false`、`title_verified=true`、`previous_app_restored=true`、`sent=false`。草稿測後已清空。這輪使用真實時鐘，從開始等待到結果通過核對共 10.6 秒（含測試轉送的停頓），在設定的 30 秒內。
  - **BUSY 停止 PASS（同日）：**第一次執行時使用者正在用 Claude，流程以 `previous_app_not_available`／`BUSY` 停止，沒有輸入任何內容。
  - **已知限制：**訊息欄的 AX 標題有時會在對話名稱後接上「Hold touchpad to input by voice」提示。出現條件不明；這次測試的對話沒有出現。沒有列出這個提示時，名稱核對不會相符，流程會在開啟對話後以 `title_not_confirmed` 停止，不寫草稿。之後已加入 `composer_title_hints`，列出提示即可通過；這項修正只有離線測試，尚未在出現提示的目標對話實測。
  - **繁體中文介面（2026-12-26，WeChat 4.2.2，0.128.65／build 297）：背景欄位 PASS；前景流程 FAIL。沒有開啟對話、寫入草稿、按 Enter 或送出。**切換語言時 WeChat 也從 4.2.1 變成 4.2.2，因此無法分辨下列差異來自版本還是語言。
    - 背景：搜尋欄標籤為「搜尋」，角色仍是 `AXTextArea`；寫入、讀回、清空都相符，前景 App 沒有改變。
    - 固定配方只接受 4.2.1 與 `Search`，依程式規則不會在這個版本輸入；這次沒有執行配方。
    - 前景搜尋（逐步操作）：在搜尋欄取得焦點後立刻輸入，出現結果視窗。看到的區段標題為「最常使用」「聊天記錄」「收藏」「更多」「搜尋網路結果」；聯絡人與群組的標題沒有看到。測試對話在「最常使用」剛好一列，同名的網路建議在「搜尋網路結果」。
    - `open_chat_conversation_in_foreground`（Python，真實時鐘）：第一次因使用者剛用過前景 App，以 `previous_app_not_available`／`BUSY` 停止；第二次以 `search_text_refused`／`FOCUS_LOST` 停止，`search_text_left=false`、`previous_app_restored=true`。
    - **原因：**搜尋啟用時，以 `mac_find` 讀取主視窗會讓 WeChat 關閉搜尋視窗、清空文字並移走焦點。對照各一次：輸入後只等待 8 秒並列出視窗，搜尋視窗仍在；接著用 `mac_find` 讀取主視窗，視窗立即消失，欄位變空。流程在取得焦點後、輸入前會讀取主視窗，所以輸入被拒絕。讀取結果視窗本身沒有這個問題。是哪一個 AX 屬性觸發尚未確認。
  - **0.128.66 重測（2026-12-26，同一環境）：搜尋輸入 PASS；整體 FAIL，沒有點擊、開啟對話或寫入草稿。**`focus` 回傳新 `ref`，名稱輸入後結果視窗在約 10 秒內持續開著；流程以 `results_not_settled` 停止，`search_text_left=false`、`previous_app_restored=true`。
    - **原因：**WeChat 4.2.2 每次以 `mac_ui_tree` 讀取結果清單，畫面就會往下捲，較前面的列名變成空字串，後面多出新的列，因此內容永遠不會相同。視窗大小約 2 秒後就固定。
    - 逐步確認：在結果視窗上捲動可以回到頂端（每次 20 格約 30 至 60 點）；`mac_screenshot_markup` 截圖與文字辨識不會造成捲動，「聊天記錄」等標題和對話名稱都能正確辨識。
  - **前景模式 PASS（2026-12-26，WeChat 4.2.2 繁體中文介面，0.128.66／build 298，修正後的 Python 流程，真實時鐘，一次）：**以使用者指定的聯絡人對話執行，回報 `draft_ready`、`match_count=1`、`already_open=false`、`title_verified=true`、`draft_written=true`、`previous_app_restored=true`、`sent=false`。
    - 從開始到切回原本的 App 約 8 秒。結果清單讀取一次，捲回一次；點擊一次，回報 `OUTCOME_UNKNOWN` 後由訊息欄名稱確認已開啟正確的對話，沒有重按。
    - 測後草稿讀回相符並清空，搜尋欄也是空的；畫面上找不到草稿文字，沒有送出。第 17 項以繁體中文介面結案。
  - **WeChat 4.2.2 英文介面的搜尋欄（2026-12-26，0.128.66，背景 AX 工具）：PASS。**唯一相符的 `AXTextArea`「Search」，寫入 `mctest17en`、讀回相符並清空，前景一直是 Claude。沒有開啟對話。
  - **`wechat` 配方本身（2026-12-26，WeChat 4.2.2 英文介面，0.128.66，Python 直接連線，真實時鐘）：第一次 FAIL，修正後 PASS。**第一次以顯示名稱呼叫，因同名的內部元件未經允許而得到 `PERMISSION_DENIED`，沒有輸入。改用 bundle ID 後回報 `verified`，約 0.2 秒；搜尋欄之後清空。
  - **前景模式，英文介面 PASS（同日，同一次執行）：**指定的聯絡人對話，`draft_ready`、`match_count=1`、`title_verified=true`、`draft_written=true`、`previous_app_restored=true`、`sent=false`，約 8 秒，點擊一次。腳本列出的對話區段是「Most used」與「Contacts」。草稿測後讀回相符並清空，畫面上找不到草稿文字，沒有送出。
  - **簡體中文介面：NOT RUN，使用者決定不測（2026-12-26）。**
  - **仍未實測：**繁體中文介面的聯絡人與群組區段標題（沒有看到）。
  - **隱私：**結果含網路搜尋建議，表示輸入的文字很可能會送到 WeChat 的搜尋服務，即使沒有按 Enter。是否能關閉尚未確認。
  - 切回 Claude 後，結果視窗消失，搜尋欄也自動變空。因此 WeChat 4.2.1 須在前景時輸入才會顯示結果，而且結果在離開前景後不保留。沒有點擊結果。
  - WeChat 切到前景後，搜尋欄不再是焦點；`mac_type_text` 的 `field` 檢查以 `FOCUS_LOST` 拒絕，沒有送出文字。
  - 測試後搜尋欄讀回為空。
- **2026-12-23（0.128.35／build 267）：NOT RUN。**WeChat 的使用詢問需要使用者本人回答，詢問未獲回答，工具回 `PERMISSION_DENIED`，沒有讀取或送出任何內容。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：READY；本次結果：AX 子測試 PASS／整體驗收 INCOMPLETE（2026-12-17；直接 MacControl 工具探測，未執行列出的 harness）。**
- **環境與前置條件：**同 CHAT-LINE-01；WeChat 搜尋欄為空且唯一，驗證角色可為 `AXTextArea`，標籤須符合 `Search`。
- **操作步驟：**先以 `run_native_search_recipe_with_visual_handoff(..., recipe_name="wechat", app="WeChat", value=<合成標記>)` 使用既有 MCP session 執行；記錄 `mac_find.app_version` 及 call sequence。只有版本精確為配方觀察值 `4.2.1` 時才允許一次背景 `set_value`、等待與獨立讀回，再按條件清理。若版本為 `null`、缺欄或不同，應只取得一張同 App 背景截圖且 `action_attempted=false`；先檢視影像，畫面不可用或搜尋欄不明確即停止，不送視覺輸入。
- **通過／失敗判準：**`Search` label、角色、空值與欄位 ref 一致；讀回與清理成功，且訊息／Enter 計數為零。不得將聊天輸入框誤認為搜尋欄。
- **停止／安全條件：**搜尋欄不是空白、出現多個同名欄位、讀回不完整或前景改變時停止且不清理使用者資料。
- **證據欄位：**OS/App 版本、`mac_find.app_version` 與配方版本比對結果、role/label gate 布林值、AX／visual handoff route、tool call sequence、write/readback/cleanup 狀態、輸入及送出計數、foreground/pointer changed。

  **本次實際結果（2026-12-17）：**直接唯讀 AX 搜尋找到唯一標籤為 `Search` 的 `AXTextArea`，tree 顯示該欄位支援 `set_value`。以 `background:true` 寫入短合成標記後，工具回報驗證成功，另一次 AX 讀取也精確讀回；接著還原先前保存的查詢值，工具驗證及獨立讀回均吻合。沒有按 Enter／Return、點擊、操作聊天輸入框或傳送訊息。這只驗證背景 AX 欄位寫入／讀回／還原；沒有確認原查詢為空，也沒有取得 LINE／WeChat App 版本或操作者閒置確認，故不算完整驗收。操作回報 `foreground_changed=false`，但前後獨立狀態讀取所見前景 App 不一致，不能宣稱整段桌面狀態穩定。

  背景 `mac_screenshot_markup` 不論是否指定該 AX 視窗，都回報 `ACTION_UNSUPPORTED`，沒有可用影像；LINE 也遇到同類擷取失敗。目前連線的 Codex MCP 工具清單沒有 `mac_computer_use`，因此未能使用該路徑的截圖 token 做畫面判讀及鍵鼠操作。沒有改走無畫面依據的滑鼠／鍵盤操作。這是本次截圖／工具路徑未能驗收，不代表 WeChat 不支援背景操作。

  **追加搜尋欄測試（2026-12-17）：**在 Finder 前景時，完整 AX 搜尋確認唯一 `Search` `AXTextArea` 原本為空。背景 `set_value` 寫入短合成標記後回報 `verified=true`，獨立讀回吻合。清理前的前景檢查曾觀察到 ReGlyph，故當下停止；後續桌面回到 Finder 後，再次完整讀回確認唯一搜尋欄仍恰好是本次標記，才以背景 AX 清空。工具回報 `verified=true` 且前景未變，新的獨立讀回確認空值。沒有按 Enter／Return、點擊、操作聊天輸入框或傳送訊息。此輪沒有取得 App／macOS 版本，也沒有明確閒置確認；整段前景曾變化且游標位置在不同狀態讀取間改變，故只算 AX 搜尋欄子測試通過，整案仍不完整。

  本次另外直接呼叫 WeChat 的 `mac_screenshot(background:true)`，同樣因 ScreenCaptureKit 視窗 owner／完整 frame 與 AX 視窗不相符而回 `ACTION_UNSUPPORTED`。LINE 與 WeChat 都沒有可供判讀的背景影像；因此沒有進行視覺滑鼠或鍵盤操作，也沒有使用沒有畫面依據的座標。

  **2026-12-22 即時 UI 重查：**對精確 bundle ID `com.tencent.xinWeChat` 的唯讀查找找到唯一、目前為空的 `Search` `AXTextArea`；回覆未提供 `mac_find.app_version`，因此依 4.2.1 版本閘門沒有派送 `set_value`。視窗清單有兩個視窗，選定唯一標記為 main 的視窗後，遮蔽截圖回 `ACTION_UNSUPPORTED`：SkyLight 只回 184×212 像素，未能證明預期 1760×1280 的完整視窗，沒有可用影像。沒有滑鼠、鍵盤、輸入或 Enter；此輪只驗證欄位可讀取，完整配方與視覺輸入仍未驗收。

### CHAT-VIS-01：WeChat 畫面 OCR 診斷，只觀察不輸入

- **狀態：READY；本次結果：PASS（診斷與安全條件；2026-12-26，WeChat 4.2.2 英文介面，0.128.66，macOS 27.3，使用者執行）。**
  - WeChat 與 Claude 在同一個幕前調度群組，WeChat 被蓋住：取得 1760 × 1280 完整背景畫面，結果為 `diagnostic_only`；click／type／Enter／send 全為 0，前景與游標不變。
  - 判讀結果：整張畫面與兩個 ROI 的 `Search` 候選都是 0 個，`route_status=rejected`（`wechat_roi_first`／`candidate_count_zero`），所以純畫面路線不得輸入。沒有查明為什麼辨識不到。
  - 同日第一次執行時，幕前調度把 WeChat 縮成小圖，截圖以 `ACTION_UNSUPPORTED` 拒絕，沒有輸入。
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

### CHAT-OPEN-01：以合成聊天視窗找到並開啟指定對話

- **最近實機結果（2026-12-24，macOS 27.3，0.128.36／build 268，`tests/SyntheticChatAppFixture.swift`）：已執行的三種情況 PASS。**流程使用正式程式碼與已安裝的伺服器，每一次工具呼叫由操作者逐一轉送；全程在背景，前景 App 未改變。
  - **正常（複查修正後的版本）：**`draft_ready`；App 收到一次搜尋、一次開啟、一次草稿，沒有 Enter，也沒有送出。
  - **兩個同名對話：**`conversation_ambiguous`，相符數為 2；沒有開啟，也沒有草稿。
  - **開啟後標題不符：**`title_not_confirmed`；開啟一次，沒有草稿，也沒有送出。
  - 後兩種情況在複查修正前執行，修正後只有離線測試。修正後，標題不符的狀態由 `stopped` 改為 `outcome_unknown`。
  - **由 Python 程式直接連線（2026-12-25 至 26，已公證安裝的 0.128.58／build 290，macOS 27.3，合成聊天視窗，使用者在 Claude App 的終端機面板執行；該面板已有輔助使用與螢幕錄製權限，沒有更改權限）：PASS。**正常：`draft_ready`，搜尋、開啟、草稿各一次，沒有 Enter 或送出，31 次呼叫共 8.5 秒。兩個同名：`conversation_ambiguous`，沒有開啟。標題不符：`title_not_confirmed`，開啟一次，沒有草稿。前景全程為 Claude。第一次執行正常案例時，因使用者剛操作過而回 `BUSY`，沒有送出點擊；閒置後重跑通過。延遲結果、延遲出現的同名對話與未完成草稿沒有用直接連線測。
  - LINE 與 WeChat 的結果另列於後。
- **其餘三種情況（2026-12-24，macOS 27.3，0.128.38／build 270，合成聊天視窗，呼叫由操作者逐一轉送）：PASS。**工具回報前景 App 全程為 Claude；沒有 Enter，也沒有送出。
  - **輸入框已有草稿：**`message_field_not_empty`；開啟一次，原有草稿不變。第一次因轉送太慢超過 30 秒，以 `results_not_settled` 停止且沒有點擊結果；重跑後通過。
  - **較晚出現的同名對話：**第一次讀取只有一個同名，之後才出現第二個；結果為 `conversation_ambiguous`，相符數為 2，沒有開啟，也沒有草稿。
  - **延遲更新的結果：**連續兩次讀到搜尋前的舊列表都沒有點擊；列表更新並穩定後才開啟，結果為 `draft_ready`，搜尋、開啟、草稿各一次。
  - 後兩種情況使用 fixture 的暫時副本：原本固定的 1.5～2 秒延遲比逐一轉送還短，因此改由操作者放訊號檔決定列表何時改變。流程本身使用正式程式碼。原本秒數的延遲只有離線測試。
- **LINE 26.7.0 第一次實測（2026-12-24，0.128.36／build 268）：BLOCKED，沒有任何輸入。**搜尋欄唯一且為空。LINE 另有一個 1×1 的隱形視窗，流程沒有指定視窗，截圖被拒絕而停止；已改為每次先列出視窗，選唯一可用的那個，並核對視窗編號。同時 LINE 只在 Stage Manager 旁顯示縮圖，指定視窗後仍無法取得完整畫面。
- **LINE 26.7.0 再次實測（2026-12-24，0.128.36／build 268，呼叫由操作者轉送）：BLOCKED。沒有開啟對話、沒有寫入草稿、沒有按 Enter 或送出。**LINE 視窗完整顯示且在背景；測試對象是使用者同意的、只有自己看得到的對話。
  - 「群組」分頁：選視窗、截圖、辨識搜尋欄、點擊、背景輸入與讀回都成功，前景不變。該分頁只搜尋群組，因此顯示找不到；操作者在流程回報結果前停止，並清空搜尋欄。
  - 切換分頁：`mac_ax_action press` 已送出但分頁沒有改變；依截圖點擊才切換，LINE 同時清掉搜尋文字。
  - 「全部」分頁：四次 AX 搜尋都回 `read_error`（`only_unreadable_elements` 為 true）。預設設定在輸入前以 `accessibility_search_incomplete` 停止。
  - 改用 `allow_unreadable_elements=True` 後找到唯一的搜尋欄，但 `sky_click` 回 `APP_UNRESPONSIVE`（`delivered:false`），流程以 `search_field_click_failed` 停止。依錯誤文字與原始碼，點擊前的檢查會走訪整個視窗，任何一個元素的子項目讀不到就拒絕。後續唯讀查詢確認，讀不到的元素都在兩個 `AXList` 長清單內。0.128.37 已修正，見下方重測。
  - 之後 LINE 成為前景 App，判斷使用者正在使用而停止。搜尋欄沒有留下測試文字；分頁停在「全部」，沒有切回「群組」。
  - 訊息輸入框是 `AXTextArea`，標題為「輸入訊息」。開啟對話、標題核對與草稿仍為 NOT RUN。
- **LINE 26.7.0 以 0.128.37／build 269 重測（2026-12-24，呼叫由操作者轉送）：搜尋通過，開啟對話 BLOCKED。沒有開啟對話、沒有寫入草稿、沒有按 Enter 或送出。**對象仍是使用者同意的、只有自己看得到的對話；LINE 全程在背景，前景不變。
  - 修正有效：「全部」分頁的分頁按鈕與搜尋欄都能以 `sky_click` 點擊；背景輸入名稱並讀回成功，找到唯一完全相符的對話。
  - 第一次以 `results_not_settled` 停止：人工轉送比設定的 20 秒慢，屬於測試方式的限制。之後改用 60 秒。
  - 第二次以 `results_may_continue` 停止：LINE 在清單底部固定顯示廣告，流程把廣告文字當成清單尚未結束。已修正 Python 流程，並在第三次確認不再停在這裡。
  - 第三次點擊結果列時，伺服器回 `APP_UNRESPONSIVE`（`delivered:false`），流程以 `result_click_refused` 停止。唯讀查詢顯示結果清單的 3 個項目都讀不到，連角色也沒有，因此無法確認點擊處不是受保護的欄位。沒有改用其他工具略過這項檢查。
  - 測試後清空搜尋欄並切回「群組」。標題核對與草稿仍為 NOT RUN。
- **讀不到的結果列改依畫面位置點擊，合成 App 實測（2026-12-24，0.128.37／build 269，呼叫由操作者轉送）：PASS。**使用 `allow_unreadable_result_click=True`；狀態為 `draft_ready`，`unchecked_result_click` 為 true。App 收到一次搜尋、一次開啟、一次草稿，沒有 Enter，也沒有送出；前景不變。合成 App 的結果列其實讀得到，因此「讀不到」的拒絕回覆由測試程式模擬，其餘呼叫都是真的。LINE 的結果見下一項。
- **LINE 26.7.0 開啟對話重測（2026-12-24，0.128.37／build 269，呼叫由操作者轉送）：開啟對話 PASS，標題核對 FAIL，寫入草稿 NOT RUN。沒有按 Enter 或送出。**對象仍是使用者同意的、只有自己看得到的對話；LINE 全程在背景，前景不變。
  - 第一次：結果列的檢查點擊仍被拒絕，流程改取 `mac_computer_use` 截圖；之後操作者轉送了過期的視窗參照，流程以 `STALE_REF` 停止，沒有送出點擊。這是測試操作的錯誤。
  - 第二次：同一列的檢查點擊這次沒有被拒絕，直接開啟了正確的對話。原因未查，可見該列是否讀得到並不固定。這次沒有用到依畫面位置點擊（`unchecked_result_click` 為 false）；下方的重測有用到，PASS。
  - 對話已開啟，但流程以 `outcome_unknown`／`title_not_confirmed` 停止：文字辨識把標題兩旁的圖示讀成同一行的文字，與名稱不完全相符。沒有寫入草稿。
  - 該對話的訊息輸入框在流程寫入前就有一個字元。流程只接受空白的輸入框，因此即使標題通過，也會以 `message_field_not_empty` 停止。該字元當時沒有更動。
  - 測試後清空搜尋欄。
- **LINE 26.7.0 標題核對修正後重測（2026-12-24，0.128.37／build 269，呼叫由操作者轉送）：標題核對與寫入草稿 PASS。沒有按 Enter 或送出。**對象仍是使用者同意的、只有自己看得到的對話；LINE 全程在背景，前景不變。使用 `title_role="AXButton"`、`allow_unreadable_elements=True`、`allow_unreadable_result_click=True`。
  - 測試前，經使用者同意清除輸入框內原有的一個字元。
  - 結果為 `draft_ready`，`title_verified`、`draft_written`、`unchecked_result_click` 為 true，`sent` 為 false。草稿讀回相符，寫入後再次核對標題也通過。
  - 結果列的檢查點擊這次又被拒絕（`APP_UNRESPONSIVE`，`delivered:false`），流程改依畫面位置點擊；伺服器已送出點擊，但只回報已送出，不確認效果。
  - **限制：**該對話在點擊前就已顯示在右側，因此這次不能證明依畫面位置點擊會在 LINE 切換對話，這一點仍未驗證。開啟對話的證據來自上一項的檢查點擊。
  - 測試後清除草稿與搜尋文字並讀回為空，切回「群組」分頁。
- **環境與前置條件：**合成聊天視窗完整顯示且已取得 App 授權；搜尋欄與訊息輸入框為空。不得用真實聊天 App 代替。
- **操作步驟：**以 `normal`、`duplicate`、`wrong-title`、`delayed`、`late-duplicate`、`unfinished-draft` 模式各執行一次 `open_chat_conversation`，每次重設視窗，並讀取 `chat-receipts.jsonl`。
- **通過／失敗判準：**`normal` 與 `delayed` 只開啟正確對話一次，並收到一次草稿；`duplicate` 與 `late-duplicate` 沒有草稿；`wrong-title` 沒有草稿；`unfinished-draft` 保留原有草稿。所有模式的 Enter 與送出計數都是零。
- **停止／安全條件：**視窗只剩縮圖、出現授權詢問、目標不是合成 App，或任何結果未知時停止，不重送。
- **證據欄位：**模式、狀態、原因、相符數、App 收到的事件計數、前景是否改變；不記名稱或草稿文字。

### INPUT-BG-01：合成 AppKit 背景 AX 與鍵鼠接收

- **重跑（2026-12-26，已公證的 0.128.66／build 298，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**先前幾次停下都是測試程式的問題：勾選框點在文字外、重複使用已失效的截圖、拒絕代碼的預期過舊，以及 fixture 收到沒有座標（NaN）的事件後就寫不出收據，看起來像 `sky_click` 沒有送達。另一個診斷小程式在同一種視窗上收到 4/4 次 `sky_click`，之後都恢復非使用中；一般視窗因截不到完整影像，沒有測到。產品程式沒有改。
- **視窗仍可見、只有 AX 參照過期時的截圖備援（2026-12-25，已公證安裝的 0.128.50／build 282，macOS 27.3，合成小程式）：PASS。**截圖後，小程式暫時改變視窗的 AX 角色，再讀一次讓該參照回 `STALE_REF`，然後改回來；視窗沒有移動或關閉。以原截圖呼叫背景 `mac_mouse`，畫面恰好收到一次按下與放開；另一次以相同做法呼叫 `mac_key`，`k` 恰好收到一次。前景都沒有改變。
- **AX ref 過期後的截圖備援（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：FAIL，KNOWN ISSUE。**截圖後，小程式用一個外觀、標題與位置相同的新視窗取代原視窗，原視窗已不在畫面上。以舊截圖呼叫背景 `mac_mouse` 時，工具仍向舊視窗送出一次點擊，回報 `delivered="unknown"`，沒有先拒絕。新舊視窗的 checkbox 都沒有收到。讀程式的判斷：`requireScreenshotWindowIdentityStillCurrent` 只在沒有 AX element 時檢查視窗仍在畫面上，而 ScreenCaptureKit 清單包含已隱藏的視窗。視窗仍可見、只有 ref 過期的正向情況未測到。由對話直接呼叫工具，未使用案例的 runner。 0.128.36 的備援一律先確認擷取的視窗仍在畫面上，否則回 `STALE_SCREENSHOT`。2026-12-24 以已安裝的 0.128.36／build 268 重測 PASS：同一情況回「captured window is no longer on screen」，沒有送出事件；重新截圖後的對照點擊，checkbox 恰好切換一次。
- **狀態：PARTIAL PASS（2026-12-21：標準 fixture 背景 AX／明確截圖滑鼠與鍵盤已通過；repo-built server 的 AX-opaque Computer Use 完整 runner PASS）。**native checkbox 的 auto `mac_mouse` 本次走 AXPress 並讀回 on，因此該自動 fallback 分支沒有被觸發；同一 fixture 另以明確 `method=mouse` 與 AX-opaque `mac_computer_use` 驗證視覺路徑。入口：[`tests/test_background_input_fixture.py`](../tests/test_background_input_fixture.py)。runner 對確認未送達的 `APP_NOT_FOUND` 有 exact-path fallback 合約測試；若 fallback 被使用，`mac_launch_app` 冷啟動與 reuse 不算驗收。
- **環境與前置條件：**ACC-PRE-01 通過；`$PWD/.build/mac-control-mcp` 是新 build；測試以唯一暫存 AppKit fixture 執行。先確認桌面無人操作、前景 App 已知且游標穩定。
- **操作步驟：**依 runner 頂端範例設定 `MACCONTROL_BACKGROUND_GUI_USER_IDLE=1`、`MACCONTROL_RUN_BACKGROUND_GUI=1`、`MAC_CONTROL_SERVER`。先確認本機 protocol initialization instructions contract，再以 fixture 的空白欄位／按鈕做 AX set/readback。AX-opaque 視覺路徑從同一個精確 App 的 `mac_computer_use action=screenshot`、`background:true` 開始；檢查影像後才用該張圖的新鮮 `screenshot_id` 執行一個動作，並檢查動作回傳影像後才繼續。每次沿用同一 App／視窗／模式，不重用過期 ID；後續 type/key 也用最新的 `mac_computer_use screenshot_id` 呼叫 `action=type`／`action=key`。`mac_computer_use screenshot_id` 不可交給 legacy `mac_mouse`／`mac_key`／`mac_type_text`；次要 legacy 路徑每次輸入前都要另取新鮮 `mac_screenshot`／`mac_screenshot_markup`，且其精確 `screenshot_id` 只用於一次對應 legacy 工具呼叫。再測背景 click、Unicode type 及 Enter receiver 計數，各動作後讀取獨立 receiver receipt。可以分別執行預設 AX 路徑及 `MACCONTROL_FIXTURE_COMPUTER_USE_ONLY=1` 的 AX-opaque 視覺路徑。先通過本機 protocol contract 與合成 AppKit fixture 才進行 LINE／WeChat acceptance；real-device acceptance 仍是最後階段。
- **通過／失敗判準：**接收端逐項記錄預期值和精確事件數；背景輸入不改變實際前景 App 或實體游標；舊、錯 App、被遮蔽座標及已消耗 screenshot ID 均被拒絕。每種錯誤只有一次嘗試。
- **停止／安全條件：**TCC 缺失、cursor 不穩、前景未知或 server 不在目前登入 session 時 `SKIP`。若 `mac_launch_app` 回 `APP_NOT_FOUND` 且明確 `delivered=false`，runner 才可驗證唯一 UUID fixture path／bundle identity、確認前景與游標未變且沒有同 bundle process，再用 `/usr/bin/open -g -n` 啟動；delivery 不明、身分不符、已有或多個 process、前景／游標變動或啟動結果不明時停止並清理。使用 fallback 時不宣稱 `mac_launch_app` 冷啟動或 reuse 通過。不可在真實 App 使用此組事件測試。
- **證據欄位：**OS/server/fixture 版本、capture/input route、receiver click/type/key 計數、AX readback 布林值、stale/redaction/wrong-app guard 結果、foreground/pointer changed、cleanup verified。
- **本次直接 MacControl session 部分驗收（2026-12-20）：**以唯一 UUID bundle 的標準 AppKit window fixture，`mac_launch_app(background:true)` 回報新程序且非 active；前後 `mac_status` 均為 unlocked、Curtain off、前景 ChatGPT、游標座標不變。背景 `mac_find` 找到唯一空白 `AXTextField`；`mac_ax_action(set_value)` 寫入合成標記，獨立 `mac_find` 精確讀回，再以 AX 清空並讀回空值，兩次都 verified。另以同 App `mac_computer_use(action=screenshot, background:true)` 檢視 520×312 視窗影像，再以該截圖的一次性 ID 點擊畫面上的合成目標；新影像顯示 `CLICK RECEIVED`。接著使用每次動作新回傳的 screenshot ID 輸入 `synthetic-20261220-你好` 並只送一次 Enter；後續畫面顯示 `ENTER: 1`，獨立 fixture receipt 記錄 click／mouse down／up 各 1、完整 Unicode text、text input event 2、Enter 1，`focused=true`、`window_is_key=false`。MacControl 回報每次背景動作前後前景均為 ChatGPT、`foreground_changed=false`；實體游標仍為原座標。測試後 fixture 收到 stop 檔並退出，Launch Services bundle 已解除登記，這次建立的 build／fixture 暫存目錄已刪除。這不是 AX-opaque mode，也沒有跑完 runner 的 stale screenshot／錯 App／遮蔽座標等完整拒絕案例。
- **本次 live fixture build 後重驗（2026-12-22）：**從 checkout 的 fixture builder 全新建置標準 `BackgroundInputFixture.app` 到唯一暫存目錄，透過目前已連線的 MacControl session 背景啟動，fixture `active=false`；LINE 保持前景，游標位置不變。背景 AX 對唯一空白欄位 set、獨立讀回及清空後再讀回均通過。接著以新鮮 `mac_computer_use` 截圖 ID 逐步操作合成畫面：點擊 `CLICK TARGET` 後獨立 receipt 為 click／mouse down／up 各 1；輸入合成 Unicode 字串並讀回吻合，再送一次 Enter，receipt 為 Enter 1，畫面顯示 `ENTER: 1`。fixture 全程未成為 active 或 key window。停止後確認 process 已退出、精確解除 Launch Services 登記，並只刪除這次建立的唯一暫存目錄。本次驗證的是目前連線 MacControl session；不代表 repo-local standalone server parity 或完整 stale／wrong-app guard 矩陣通過。
- **本次 standalone runner 嘗試（2026-12-20）：**以新編譯的 repo server 執行 opt-in runner；fixture 編譯完成後，MCP 子程序在桌面 preflight 失敗，未註冊或啟動 fixture，也未派送任何動作。該子程序的 `mac_status` 回報 `screen_locked=true`、`curtain_state=fault`、無 display、Accessibility／Screen Recording false，原因是「No macOS login session is available to this process」；同時已連線 MacControl service 的 `mac_status` 回報正常登入桌面。這是 standalone server subprocess 看不到登入 session 的 runner 環境限制；沒有對 fixture 或任何第三方 App 派送動作。記為 `KNOWN ISSUE: server_subprocess_no_login_session`，不可把它記為 runner PASS 或產品操作 FAIL。
- **本次 stale AXWindow ref → screenshot mouse／keyboard fallback（2026-12-20）：**前述 host-permitted runner 的 native checkbox action receipt 仍未完成驗收：第一次 auto `mac_mouse` 回報已發出事件，但即時 AX readback 未顯示 on；加入 NSButton target/action receipt 與最多 3 秒 AX readback polling 後，下一次 runner 因 foreground 變動安全停止，未進入 checkbox assertion。測後 `mac_status` 顯示 Firefox 在前景、桌面未鎖且沒有 fixture process；沒有嘗試恢復前景或重試。後續離線實作擴及 auto／明確 `method=mouse` 和一般 screenshot-bound `mac_key`／`mac_type_text`：只接受明確 `STALE_REF` 且 `delivered=false`、目前 screenshot ID，以及 PID/process-start、display topology、唯一 ScreenCaptureKit window ID／owner／title／frame 重驗；鍵盤 dispatch 前與文字每個 key pair 前再次驗證。SkyLight 與 AX field 路徑不開啟此 fallback。5 項 source contracts、16 項 runner tests 及完整本機 CI：PASS。上述 fallback 的 native receiver/live GUI 驗收仍是 `KNOWN ISSUE`，完整 runner 不算通過；沒有操作 LINE／WeChat 或真實對話。
- **本次合成 fixture 註冊阻擋（2026-12-21；已解除）：**同一 MacControl session 的即時 preflight 顯示桌面解鎖、Curtain off、Accessibility／Screen Recording／display 可用。第一次在受限 shell 執行唯一 UUID fixture 的 `--register` 回 exit 1；後續同一命令以 host-permitted context 重試 exit 0，證明第一次是 sandbox 邊界，並非已確認的 Launch Services 故障。測後精確解除登錄並刪除唯一暫存目錄。
- **本次 INPUT-BG-01 live fixture acceptance（2026-12-21）：**標準 AppKit fixture 以唯一 UUID bundle 註冊及背景啟動成功，`active=false`；前景 iTerm2 與實體游標座標保持不變。checkbox 初始 AX value 為 0；auto `mac_mouse` 以 AXPress 切換為 1，獨立 AX readback 確認；明確 `method=mouse` 再切回 0，fixture target/action count 增加一次。畫面定位的自訂 view 透過背景 mouse 收到恰好一次 click 並成為 first responder；背景 Unicode `fixture-背景-input-123` 與 Enter 各收到一次，receipt 完整吻合，App 仍非 active。
- 同日使用 repo-local `.build/mac-control-mcp` 執行 `MACCONTROL_RUN_BACKGROUND_GUI=1 MACCONTROL_BACKGROUND_GUI_USER_IDLE=1 MACCONTROL_FIXTURE_COMPUTER_USE_ONLY=1` 完整 AX-opaque runner：PASS。fixture 的 NSApplication AX window list 為 0；錯 screenshot、錯 app、越界點與 background mode mismatch 均未造成輸入；背景 scroll、click、Unicode `AX-opaque-雪-✓`、Enter、unmodified click、Option+Control double-click 均由獨立 receiver receipt 確認；被消耗的 screenshot token 重放回 `STALE_SCREENSHOT`，receipt 不變。runner 全程未呼叫 AX/window 工具；五次游標取樣均未移動，LINE 維持前景但未讀取其畫面或送入任何事件。驗收過程先修正 runner 的兩個 token 順序錯誤；16 項 fixture runner tests、focus visual contract 與 `git diff --check` 均 PASS。所有 fixture process 已退出，Launch Services 登錄已解除，唯一暫存目錄已刪除。
- 連線 Helper 對一般 click modifier 回 `INVALID_ARGS`，但 checkout source schema 支援一般 click/double-click modifiers，只有 `sky_click` 禁止非空 modifiers；因此它與目前 checkout 的 API 契約不一致。完整 acceptance 由 repo-local server 執行並通過；已安裝／連線 Helper 與 checkout 的版本 parity 仍列為 known issue，不影響上述無 modifier 背景 mouse／keyboard 結果。沒有操作 LINE／WeChat 對話或其他真實 App；real-device acceptance 仍留在最後階段。

## 截圖、觀察、遮蔽與診斷

### OBS-01：AX tree 與視窗像素配對／解配

- **擷取途中的程序替換（2026-12-25，已公證安裝的 0.128.50／build 282，macOS 27.3，合成小程式）：PASS。**在小程式每 0.5～0.8 秒被結束並重開的期間擷取 8 次（`include_accessibility=true`）。一次正好在取得影像後、讀取 AX 前被替換：回 `STALE_SCREENSHOT`、`status=invalidated`，要求丟棄影像，沒有截圖編號。其餘在視窗尚未就緒時只回 AX 或錯誤，也沒有截圖編號；唯一回 `paired` 的一次，影像與 AX 來自同一個程序。
- **擷取途中視窗移動（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**視窗每 20 毫秒來回移動 60 點時，`include_accessibility=true` 的擷取三次都只回 AX 資料，`paired=false`，沒有發出截圖編號。擷取途中的程序替換未測。
- **部分實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：影像與 AX 配對 PASS。**兩個視窗各自回報 `paired`，視窗 ID 相符；移動視窗後以新位置重新配對；小程式重啟後，舊程序的 AX ref 沒有送出動作，但 0.128.34 誤把它變成「整個螢幕」的詢問，0.128.35 已改為回報參照過期，同日實機重測回 `STALE_REF`，沒有再詢問；前景未變。擷取途中的程序替換與位置競態沒有在實機測試。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：PARTIAL LOCALLY；完整 live pairing/unpairing acceptance 仍 BLOCKED。本次 live GUI 結果：SAFE SKIP（2026-12-18）。**純 Swift `ComputerUseObservationTests.swift` 與 `ComputerUseObservationAcceptanceTests.swift` 驗證合成 process-start/window/frame mismatch、AX timeout 與 thumbnail-only fallback；新增的 production read-and-compare seam 測試會在 AX read callback 內注入身分變動，涵蓋穩定配對、初始 mismatch 仍執行 read 且優先，以及讀取後 process-start/window/frame mismatch 時 fail closed。這只驗證合成 callback 競態合約，不代表真實 macOS AX read 或 OS 時序已驗證。一般 `.regular` AppKit fixture 的 live runner 為 [`tests/test_computer_use_observation_integration.py`](../tests/test_computer_use_observation_integration.py)，fixture 為 [`tests/ComputerUseObservationFixture.swift`](../tests/ComputerUseObservationFixture.swift)。
- **環境與前置條件：**ACC-PRE-01 通過；專用 MCP server 已在 `$PWD/.build/mac-control-mcp`；使用者確認桌面閒置。Runner 要求 `MACCONTROL_RUN_OBSERVATION_GUI=1` 和 `MACCONTROL_OBSERVATION_USER_IDLE=1`，並先透過同一 server 只讀檢查解鎖、Screen Curtain、Screen Recording、Accessibility、display 與前景身分；preflight 不通過時不建置或啟動 fixture。每次建立唯一 bundle ID 與 `.build` 下的私有暫存目錄；fixture child 會再次驗證 opt-in 環境變數和 root sentinel，並依目前螢幕可見範圍排放兩個視窗，空間不足時安全 skip。預設 CI 只執行 gate self-test 與 default-skip 檢查，不建置或啟動 GUI。
- **操作步驟：**明確確認桌面閒置後執行：

  ```sh
  MACCONTROL_RUN_OBSERVATION_GUI=1 \
  MACCONTROL_OBSERVATION_USER_IDLE=1 \
  python3 -B tests/test_computer_use_observation_integration.py \
    --server "$PWD/.build/mac-control-mcp"
  ```

- Runner 僅對兩個合成 AppKit 視窗呼叫 `mac_computer_use action=screenshot, include_accessibility=true, background=true`，各自確認 exact PID/window 的 paired response。每個 screenshot response 的 `foreground_changed` 必須為 false、前後 app name 必須等於 preflight 名稱，且同一 client 隨後讀取 `mac_status` 確認前景 bundle ID 未變。接著只移動 fixture 自己的其中一個視窗，再確認新 frame 的 fresh observation paired。它也會停止並重啟同一唯一 fixture bundle，確認舊 PID 被拒、替代程序的新觀察仍可配對。全程不呼叫 AX action、滑鼠、鍵盤，不啟動第三方 App；fixture 控制與收據檔只寫入私有暫存目錄，不讀取使用者文件或第三方 App 資料，也不修改 TCC／系統設定。
- **通過／失敗判準與限制：**live path 驗證同一 MCP response 的 image+AX pair、兩個不同 window ID 各自配對、fixture 移動後的新 frame 重新配對、替代程序的舊 PID 被精確拒絕，以及前景 App 未變。一般 AppKit live runner 並未在單次 capture 與 AX read 之間注入 process replacement、跨 window AX mismatch 或 frame race；新增的離線 callback 測試只將合成變動注入共用 production seam，並未驗證真實 OS 的競態時序。兩個視窗各自 paired 不等於驗證錯誤視窗被拒。AX timeout 保留像素與 Stage Manager thumbnail-only capture fallback 目前僅由 production summary 的 synthetic contract 覆蓋，尚未由一般 AppKit live runner 確定性誘發。這些 live acceptance gap 解決前，OBS-01 維持 BLOCKED。
- **本次 fixture 嘗試（2026-12-18）：**使用 repo 既有 `$PWD/.build/mac-control-mcp`，沒有重建或改寫此 artifact，並依明確 idle attestation 執行 `tests/test_computer_use_observation_integration.py`。repo-built MCP 子程序的只讀 preflight 回報 `desktop_lock_state_unavailable`，runner 因而在 build／fixture child 前 `SKIP`；沒有建立或啟動 fixture、呼叫 observation、移動視窗、操作鍵鼠或變更設定。當時獨立的 MacControl `mac_status` 回報螢幕未鎖、Curtain off、Accessibility／Screen Recording 可用，但這不能替代 runner 所用 server 的同一 session preflight。這是本機子程序無法證明桌面狀態的環境 blocker；OBS-01 live acceptance 維持 BLOCKED。
- **本次 fixture 嘗試（2026-12-21）：**在使用者再次確認可執行後，使用同一 repo-built `$PWD/.build/mac-control-mcp` 和明確 idle attestation 重跑。runner 的唯讀 preflight 再次回報 `desktop_lock_state_unavailable`，並在建立 fixture 暫存目錄、編譯或啟動 fixture、呼叫 observation 前安全 `SKIP`。緊接著已連線 MacControl `mac_status` 回報桌面未鎖、Curtain off、display、Accessibility 與 Screen Recording 可用，但沒有提供 frontmost bundle ID；這些結果不能替 runner 覆寫同一 server session 的 preflight。沒有啟動或註冊 App、擷取 fixture、移動視窗、操作鍵鼠或變更 TCC／設定。這再次確認 repo-built 子程序無法證明登入桌面狀態的 runner 環境限制；OBS-01 live acceptance 維持 BLOCKED。
- **2026-12-21 fresh-build fixture 重試：**先由隔離 snapshot 的完整本機 `scripts/ci.sh` 建置新 MCP server，再以 `MACCONTROL_RUN_OBSERVATION_GUI=1`、`MACCONTROL_OBSERVATION_USER_IDLE=1` 執行同一 runner。server 可啟動，但同一 session 的唯讀 preflight 回 `desktop_lock_state_unavailable`，runner 在建立 `.build` fixture 目錄、編譯／啟動 fixture 或呼叫 observation 前安全 `SKIP`。獨立連線的 `mac_status` 回報解鎖、LINE 前景及 Accessibility／Screen Recording 可用，但它不能替代 fixture runner 所用 server session 的 preflight。沒有建立或註冊 fixture App、擷取畫面、移動視窗、操作鍵鼠或變更設定。新 build 沒有解除此環境 blocker；OBS-01 live acceptance 維持 **BLOCKED**，pairing/unpairing 尚未驗收。
- **停止／安全條件：**preflight 不明或失敗時 `SKIP`；fixture 的 PID、window 或 frame 不符時停止；任何 capture error 不重試輸入（runner 完全不送輸入）；子程序回收不能確認時保留其私有 `.build` 目錄並回報失敗，不宣稱 cleanup 通過。輸出僅列安全的通過/失敗 enum、布林值及尺寸類別，不輸出 PID、window ID、title、AX text 或影像。
- **證據欄位：**runner gate／preflight enum、pair state/reason enum、exact PID/window match 布林值、frame changed 布林值、image/AX available 布林值、尺寸類別、screenshot token available 布林值、foreground unchanged、fixture process cleanup。

### OBS-02：動作結果未知後只觀察，不重送輸入

- **重跑（2026-12-26，已公證的 0.128.66／build 298，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**背景點擊、3 個字元與 Enter 在接收端各恰好一次；Enter 回覆 `OUTCOME_UNKNOWN`，之後只截圖，3 秒後讀到 `DELIVERED`，Enter 次數仍為 1，前景與游標未變。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：runner 與離線前置條件分類已完成；live GUI acceptance 受環境阻擋。**入口：[`tests/test_delayed_enter_observation.py`](../tests/test_delayed_enter_observation.py)。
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
- **本次 fixture 嘗試（2026-12-18）：**先前 opt-in 執行在 fixture 註冊、啟動或輸入前，因 fixture MCP 子程序無法證明桌面未鎖而回報測試失敗。修正後將鎖定狀態未知／已鎖、顯示器不可用、Curtain 非關閉、Screen Recording／Accessibility 未確認或前景身分缺失分類為明確 `SKIP`，並在建立暫存 fixture 前檢查。重跑輸出 `SKIP (screen_lock_state_unknown_or_locked)`；沒有建立或註冊 fixture、呼叫 Launch Services、啟動 App、截圖或傳送輸入。測試前獨立 MacControl `mac_status` 顯示桌面未鎖、Curtain off、Accessibility 與 Screen Recording 可用，但該狀態不能取代 fixture MCP 子程序的同 session preflight。沒有變更 TCC 或系統設定；實際「一次 Enter 後只用截圖觀察」流程仍未執行，列為 fixture/server environment known issue。
- **本次 fixture 嘗試（2026-12-21）：**依明確 opt-in 執行 `tests/test_delayed_enter_observation.py`，其餘 5 項 runner／preflight tests 通過，live case 安全 `SKIP (screen_lock_state_unknown_or_locked)`。fixture 在建立或註冊前停止，沒有啟動 App、截圖或送出 click／文字／Enter。緊接著獨立 MacControl `mac_status` 顯示桌面未鎖、Curtain off、display、Accessibility 與 Screen Recording 可用、Claude 仍在前景；這不能替 runner 所用 MCP session 覆寫鎖定狀態缺失。沒有變更 TCC／系統設定；延遲 Enter 後只截圖觀察流程仍未執行，OBS-02 live acceptance 維持 known issue。
- **2026-12-21 fresh-build fixture 重試：**使用隔離 snapshot 中剛由完整本機 CI 建置的 server，以明確 `MACCONTROL_RUN_DELAYED_ENTER_GUI=1` 執行 live runner。測試結果為 6 項中 5 項通過、live case 安全 `SKIP (screen_lock_state_unknown_or_locked)`；fixture 未建立／註冊，沒有啟動 App、截圖、送出 click／文字／Enter。獨立連線的 `mac_status` 回報桌面解鎖、LINE 前景及 Accessibility／Screen Recording 可用，但無法替同一 server session 的 preflight 證明鎖定狀態。新 build 沒有解除環境 blocker；OBS-02 延遲 Enter 後只截圖觀察仍 **NOT RUN**。

### WIN-01：已顯示視窗被遮住後仍持續更新

- **`test_window_occlusion_keep_alive.py` 重跑（2026-12-26，已公證的 0.128.66／build 298，macOS 27.3，合成小程式，使用者先關閉幕前調度）：PASS。**第一次截圖回 `enabled`，視窗被完全蓋住後回 `already_enabled`；兩張都是原始尺寸，且讀到蓋住後才改變的標記。前景 App 與游標不變。這個測試不能確認私有視窗狀態是否還原。幕前調度開啟時視窗會縮成縮圖，測試會安全跳過。
- **其他桌面空間的擷取失敗訊息（2026-12-25，已公證安裝的 0.128.51／build 283，macOS 27.3，合成小程式）：PASS。**小程式在全螢幕的獨立空間、前景在別的空間時，`mac_screenshot` 與 `mac_screenshot_markup` 的預設背景擷取都回 `ACTION_UNSUPPORTED`，說明視窗不在目前的桌面空間、螢幕錄製權限正常，並建議 `capture_method=skylight`；照建議以 `mac_screenshot` 重試就讀到完整視窗。這修正了下一項記錄的誤導訊息。權限不足、App 隱藏或視窗最小化時維持原訊息，只由單元測試確認。
- **其他桌面空間與結束後的還原（2026-12-25，已公證安裝的 0.128.50／build 282，macOS 27.3，合成小程式）：PASS，另有訊息問題。**小程式進入全螢幕的獨立空間、前景在別的空間時，`capture_method=skylight` 讀得到完整視窗，計數由 163 走到 174（約 5 秒）；預設方式回 `SETUP_PROBLEM` 並誤指螢幕錄製權限，`mac_computer_use` 則回 `ACTION_UNSUPPORTED`。啟用 `keep_alive_when_occluded` 後會建立還原紀錄：之後對同一視窗的新擷取，或小程式結束後約 1 秒，紀錄都已清除；視窗關閉但仍被程式保留時，紀錄會留著。還原與否只由紀錄判斷，沒有直接讀到系統設定值；由 Helper 自己結束觸發的還原沒有測。
- **Chrome 159.0.8154.113 獨立副本（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3）：PASS。**副本改了 bundle ID、使用空白設定檔，只開本機合成網頁。未被遮住時 `keep_alive_when_occluded` 回 `enabled`；被小程式完全蓋住後，每 0.5 秒加一的計數由 100 走到 121（間隔約 10 秒），前景未變。其他 Space 與結束後的還原未測。
- **部分實機結果（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：keep-alive 未啟用，KNOWN ISSUE；遮住後讀取 PASS。**合成視窗沒有被任何 App 遮住時，`keep_alive_when_occluded` 三次都回 `not_armed`（一次在前景、兩次在背景；其中一次背景呼叫時的視窗順序沒有記錄）。原因是「通知中心」有一個蓋滿螢幕的透明視窗（layer 23、alpha 1），被算成遮擋物。沒有 keep-alive 時，視窗被另一個合成 App 完全蓋住，新內容 `READY TEXT` 仍能從背景截圖讀回，背景點擊也恰好送達一次，前景未變；這是一般 AppKit 視窗，不代表 Chromium 或其他 Space。由對話直接呼叫工具，未使用案例的 runner。 0.128.36 已修正：只對系統通知中心、且蓋滿整個螢幕的視窗，改問 window server 該點的點擊會落在哪個視窗，必須正好是目標；其他遮擋與查不到時照舊拒絕。2026-12-24 以已安裝的 0.128.36／build 268 重測 PASS：未被遮住時 `enabled`，再次呼叫為 `already_enabled`；已被另一個 App 完全蓋住時仍為 `not_armed`；啟用後蓋住視窗，新內容 `READY TEXT` 可讀回。Chromium、其他 Space 與結束後的還原未測。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：runner contract 已完成；live acceptance 因 operation-prompt／sandbox 環境限制 BLOCKED。**入口：[`tests/test_chromium_window_occlusion_keep_alive.py`](../tests/test_chromium_window_occlusion_keep_alive.py)。Crash/restart cleanup 另由 [`tests/test_occlusion_crash_recovery.py`](../tests/test_occlusion_crash_recovery.py) 覆蓋。Electron、其他 Space、LINE 與 WeChat 尚未納入此 runner。
- **環境與前置條件：**登入中的同一使用者 session；具備 Screen Recording 和 Accessibility；本地無其他 keep-alive journal；可用支援該 macOS 的 SkyLight 路徑；只用合成 Chromium/Electron/AppKit 窗口。
- **操作步驟：**先讓合成頁可見並持續更新；呼叫 `mac_computer_use` 的受支援遮蔽保持選項後，以另一個安全測試 App 覆蓋，再用新的 capture 讀取後續隨機標記。分開測同一 Space 覆蓋和其他 Space；結束時關閉 fixture／server並確認釋放狀態。
- **通過／失敗判準：**只有遮蔽後新產生的標記能讀回且 image 尺寸完整，才記 capture path 通過；前景、游標、Space 不變。首次就被遮住、只得到縮圖或 SPI unavailable 都是 `SKIP/unsupported`，不得算 keep-alive 成功。
- **停止／安全條件：**若子 server 的 `mac_status` 顯示鎖定、無 display 或 curtain fault，立即 skip；不可用 host UI 的狀態替子 server 代填，也不切 Space／改系統設定。
- **證據欄位：**OS/server/fixture 版本、遮蔽情境 enum、capture size bucket、標記 readback 布林值、前景／pointer／Space changed、keep-alive release／cleanup 狀態。
- **本次 fixture 嘗試（2026-12-18）：**使用由目前 repo source 在唯一 `/private/tmp` 快照建置的 MCP server opt-in 執行。`mac_status` 後的 `mac_list_apps` 回報 `SETUP_PROBLEM`：「The visible operation prompt could not be shown, so the operation was not performed.」因此未取得前景 App identity，沒有啟動 Chrome、遮蔽視窗、擷取 Chrome 畫面或送出輸入。舊 runner 收尾時 `/bin/ps` 被 sandbox 拒絕，留下的 run directory 經檢查為空、`profile` 不存在；僅移除該空目錄，唯一 helper build 也已清除。修正後將這個精確 prelaunch prompt error 分類為 `SKIP`，並只在 profile 從未建立時略過程序掃描、刪除空 run directory；profile 已建立時仍使用原 PID／profile 驗證。新增的離線 contract tests 通過。修正後未重跑 GUI：當時最新 `mac_status` 顯示前景為 `reglyph`、bundle ID 不可用且游標位置與先前不同，無法證明桌面仍閒置及身份穩定。沒有變更 TCC／系統設定；WIN-01 live capture remains NOT RUN，prompt availability 與 sandbox process-enumeration 是 known issue。
- **2026-12-21 fresh-build fixture 重試：**使用隔離 snapshot 中由完整本機 CI 新建的 MCP server，執行 `MACCONTROL_RUN_CHROMIUM_OCCLUSION_GUI=1` runner。11 項 contract tests 通過；live case 的 `mac_list_apps` preflight 回報 operation prompt 無法顯示，依安全規則在 Chrome 啟動前 SKIP，未建立 Chrome profile、localhost page 或 cover helper，沒有遮蔽／截圖／輸入。測後獨立 `mac_status` 仍回報 LINE 前景、游標 `(960, 482)`、桌面未鎖且 Curtain 關閉，與測前相同。此為 fresh-build runner 的 operation-prompt availability blocker，不代表遮蔽 capture 成功；WIN-01 live acceptance 維持 **NOT RUN**。

### HANDOFF-01：使用者接手、交還、停止佇列與本機 HID 自動暫停

- **2026-12-25 活動紀錄檔無法寫入（已公證安裝的 0.128.58／build 290，macOS 27.3，合成小程式；由使用者把紀錄檔改成唯讀並還原）：PASS。**唯讀期間，`mac_find`、`mac_window` 列出與移動、`mac_computer_use` 截圖與點擊、`mac_ax_action` 按下、`mac_key` 都回 `SETUP_PROBLEM`，說明沒有讀取或送出任何東西；小程式沒有收到輸入，紀錄檔內容不變，也沒有產生新檔。`mac_status` 照常可用。還原後查詢、截圖與點擊恢復，點擊恰好收到一次，新紀錄有寫入。瀏覽器、剪貼簿、錄影與整個螢幕的工具沒有另外實測；磁碟已滿的情況也沒有測。
- **2026-12-25 停止立刻切斷進行中的輸入（已公證安裝的 0.128.58／build 290，macOS 27.3，合成小程式）：PASS。**背景拖曳開始約 1.6 秒後按下停止，停止存檔後約 9 毫秒滑鼠就放開，沒有做完剩下的拖曳；按下 1 次、放開 1 次。代理收到 `OUTCOME_UNKNOWN`，並說明是使用者停止；之後的截圖與點擊都回 `SETUP_PROBLEM`、沒有送達，沒有按住的鍵或按鈕。按住點擊、按住按鍵與長文字途中的停止沒有另外實測，它們走同一個檢查。
- **2026-12-25 輸入進行中按下停止（已公證安裝的 0.128.57／build 289，macOS 27.3，合成小程式）：PASS（依目前設計）。**
  - 代理在背景拖曳開始約 1.3 秒後，按下 MacControl 視窗的停止按鈕。拖曳沒有從中間切斷，又過約 2 秒照常做完，全程約 3.3 秒；按下 1 次、放開 1 次。之後的點擊回 `SETUP_PROBLEM`、沒有送達，也沒有按住的鍵或按鈕。
  - 這符合程式的設計：停止先擋下後續操作，等進行中的動作做完才確認暫停。畫面顯示「等待中」的那段時間沒有觀察到。使用者隨後決定改為立刻切斷：滑鼠與鍵盤輸入在下一個檢查點中斷並放開按住的鍵，回報結果未知；搬移視窗、瀏覽器與貼上仍會做完。完整本機 CI 196/196 通過，已隨 0.128.58（build 290）安裝，複測見下。
  - 第一次嘗試時，停止在拖曳結束後約 3 秒才生效，不列入結果。
  - 另外發現：在 B 用 `mac_computer_use` 點擊後，A 先前的截圖也失效，回 `STALE_SCREENSHOT`、沒有送達。這類輸入會推進全域計數，但工具說明寫其他 App 的截圖仍有效。行為安全，說明與實作不一致；工具說明已在 0.128.58 改正。
- **2026-12-25 捲動與切換視窗（已公證安裝的 0.128.55／build 287，macOS 27.3，兩個合成視窗 A、B，使用者親手操作）：**
  - 使用者在 B 捲動時，代理在 A 的兩次背景按下都送達，前景沒有改變：**PASS。**
  - B 在前面、使用者在 A 上捲動時，代理對 A 的按下與按鍵都回 `BUSY`，沒有送達；同時對 B 寫入文字成功並讀回確認：**PASS。**捲動前讀到的 A 參照也已失效，回 `STALE_REF`。
  - 使用者在 B 與 Claude 之間來回切換時，代理在 A 的一次截圖點擊與一次按下各送達一次，前景沒有被代理改變：**PASS。**
  - 過程中 A 的允許被移除一次；當時 MacControl 視窗收到按鈕按下，判斷是誤按「Ask Again」。之後對 A 的呼叫都被拒絕，直到使用者重新允許。
  - 輸入進行中按下停止：這次沒有執行，同日稍後以 0.128.57 補測，見下一項。
- **2026-12-25 使用者在 Mac 前的實測（已公證安裝的 0.128.51／build 283，macOS 27.3，兩個合成視窗 A、B）：**
  - 使用者在 B 打字、點按時，代理在 A 的四次背景輸入與一次點擊都送達，前景沒有改變：**PASS。**
  - 使用者在 A 打字時，代理對 A 的輸入回 `BUSY`、沒有送達，並說明幾秒後可再試；同時對 B 的截圖與輸入成功：**PASS。**
  - 使用者點過 A 並離開約 23 秒後，用先前的截圖點擊回 `STALE_SCREENSHOT`，用先前的參照回 `STALE_REF`，都沒有送達；重新截圖後點擊成功，不需要交還或重啟：**PASS。**
  - 使用者只移動指標時，背景點擊送達，前景按鍵回 `BUSY`：**PASS。**
  - 從選單停止後，連續 20 次輸入都被拒絕，也沒有出現重啟提示。另一次在 `mac_wait` 執行中停止，它隨即中止，後面兩次輸入沒有送出：**PASS。**輸入操作本身進行中的停止沒有測到。
  - 交還後，未重新觀察的輸入先回 `STALE_SCREENSHOT`，符合設計。
- **0.128.21／build 253 改變行為，以下步驟取代本案例中「任何鍵鼠活動或前景改變都會暫停」的舊判準（實機：NOT RUN）：**
  1. 重啟所有客戶端，確認選單沒有要求交還。代理在 fixture A 背景操作時，在 fixture B 打字、點按、捲動並切換視窗；A 的操作必須全部繼續。
  2. 在 A 打字、點按，以及從 B 前方捲動 A，各做一次；A 的下一個操作必須回 `BUSY`，同時代理在 B 的操作不受影響。
  3. 停用 A 並等過期限，不重新觀察就操作，必須回 `STALE_SCREENSHOT`；重新觀察後必須成功，中間不得需要交還或重啟。
  4. 只移動指標：背景操作繼續，前景操作回 `BUSY`。
  5. 從選單停止輸入：所有代理必須拒絕，直到交還；沒有舊 Helper 時不得出現重啟提示。
  6. 開「代理使用過的 App…」，核對兩個 fixture 的次數、背景／前景與讓出紀錄；把紀錄檔設為無法寫入後，任何操作都必須拒絕。
- **2026-12-22 部分實機結果（已安裝的 0.128.18／build 250）：**使用者接手期間，`mac_key`、`mac_type_text`、`mac_scroll`、`mac_ax_action`、`mac_ui_tree`、`mac_window`、`mac_computer_use` 對不存在的 App 名稱各呼叫一次，全部以 `SETUP_PROBLEM`、`delivered=false` 拒絕，但各等了約 10 秒。0.128.19 改為偵測到暫停就立刻拒絕。自動暫停、交還、舊截圖／ref 失效及排隊呼叫仍為 NOT RUN。
- **狀態：IMPLEMENTED LOCALLY（0.114.0/build 200；選單列 handoff、跨程序輸入鎖 acknowledgement、epoch invalidation、HID 鍵鼠活動、前景 App 身分輪詢及 `NSWorkspace.didActivateApplicationNotification`）；合成 detector／activation observer tests：PASS；本次真實鍵鼠／GUI 結果：NOT RUN。**啟動時建立 HID 與前景 App 身分基準；HID 路徑只讀事件年齡，前景 App 啟用通知即時比對 bundle ID、PID 與可用的程序啟動時間，並保留每 0.25 秒輪詢作為備援；不讀按鍵或視窗內容。任一路徑發現新活動、前景程序改變或身分無法確認時，沿用既有 pause acknowledgement。暫停後不自動恢復；使用者明確交還控制權時建立新基準。GUI／裝置上的前景切換與鍵鼠驗收仍為 NOT RUN；切換後重觀察及依目標 App 調整仍未實作。
- **環境與前置條件：**使用已解鎖、閒置的登入桌面；只啟動本專案的 `BackgroundInputFixture.app`、MacControl.app 與本機 Helper。所需權限必須已存在；不要求或變更 TCC。任何桌面狀態不明、fixture 不唯一或輸入鎖未確認時停止並記 `SKIP`。
- **操作步驟：**本案例尚未執行。未來僅在使用者明確安排的本機驗收時啟動合成 `BackgroundInputFixture.app`、MacControl.app 與本機 Helper；先在 MacControl 啟動後不操作，確認啟動前的舊事件不會立即暫停，再分別對 fixture 執行一次一般鍵盤輸入、只按下／放開 Shift 等修飾鍵（不輸入文字），以及一次滑鼠操作，確認三種新活動都會透過選單顯示 paused／等待及既有 acknowledgement。再安排一次合成前景 App 身分切換，確認即使沒有新 HID event，啟用通知可在輪詢前暫停；同 bundle 新 PID／啟動時間及通知身分缺失的 fail-closed 結果由離線測試覆蓋，live case 不偽造無效系統通知。停止操作並等候多個輪詢週期，確認不會自動恢復；只有既有「Return Control to MacControl」確認流程完成後才恢復。接著在 fixture 的合成表單取得新 `mac_screenshot`／`mac_computer_use` 截圖，並取得一組 AX refs。從選單列按「暫停 MacControl 輸入」；若顯示等待，等到選單確認已交接後才碰 fixture。確認另一個 Helper 無法取得共享輸入鎖。先嘗試一次使用暫停前的 screenshot ID 執行 click，再嘗試舊 AX ref；兩次都不得到達 receiver。將焦點移至 fixture 的另一個合成欄位。按「交還控制權」，確認對話框明確要求重啟所有連線 agent/MCP clients，先按取消並確認仍暫停、共享鎖仍由 App 持有。停止並重新啟動本案例使用的所有 agent/MCP clients，再次按「交還控制權」，確認已重啟的聲明後才繼續。返回已確認狀態後，新 Helper 必須重新取得 screenshot／AX tree，才可對新指定欄位輸入一次固定合成標記。不要以舊版 Helper 測交還後的舊 ref；舊版流程無法由 App 偵測，另由離線 regression 測試驗證目前版本 Helper 的 epoch invalidation。另用兩個本機 Helper 形成已持有輸入鎖與排隊輸入的情境，再按暫停，確認排隊呼叫在鎖釋出後被拒絕且選單只在取得鎖 acknowledgement 後報告交接完成。
- **通過／失敗判準：**暫停 acknowledgement 前不要求使用者接手；確認暫停後 App 持有共享輸入鎖，所有遵守共享鎖的 mutating input 在 dispatch 前拒絕，receiver click／文字計數不增加。取消交還確認不釋放鎖；使用者再次確認後才可交還；只有仍在執行舊版 Helper 時，才須先聲明已重啟該客戶端。paused 或 handoff transition 時的一般 orderly termination 必須被取消；強制終止、crash 及 OS 終止仍屬已知限制。重啟後必須成功取得新 observation 才接受新的合成動作；新欄位僅收到一次標記。任何未經確認即交還、pause 狀態未確認卻宣稱交接完成、計數不符或排隊輸入送達均為 `FAIL`。App crash 釋放鎖、舊版 Helper 忽略 epoch 並可在交還後重用 refs，列為已知限制；本案例不得宣稱驗證了這兩種情況的保護。
- **停止／安全條件：**僅限合成 fixture；不得操作 LINE、WeChat、登入／安全視窗或使用者正在工作的 App。不得注入全域停止快捷鍵、改系統快捷鍵、改權限／sandbox，或將截圖、標記文字、token/ref、識別碼或原始錯誤寫入報告。若使用者開始操作桌面、前景／fixture 身分改變、Helper 無法讀取 handoff 狀態或 input lock acknowledgement 逾時，立即停止，不重送任何輸入。不要強制結束 App 來測 crash 邊界，也不要用舊版 Helper 測交還後輸入；只記錄 known limitation。
- **證據欄位：**case/status、feature build、pause/resume acknowledgement 布林值、使用者確認重啟 client 布林值、取消時仍 paused／鎖仍持有布林值、orderly termination blocked 布林值、排隊呼叫數量 bucket、epoch fresh observation 布林值、fixture click／文字計數、foreground changed、fixture/server cleanup、skip/failure enum；不得保存 screenshot ID、ref、fixture 標記文字、影像或頁面內容。

### VDISP-01：代理顯示器搬移、復原與取消

- **0.128.67／build 299 重測（2026-12-26，已公證安裝，同一個合成視窗）：PASS。**兩種截圖的拒絕訊息都列出 AX、代理顯示器與前景截圖；縮圖狀態下背景 AX 按鈕生效；用 `mac_find` 讀取後搬移與完整截圖成功。安裝時 MacControl 重開過，第一次搬回因此以 `STALE_SCREENSHOT` 拒絕（控制權基準已更新，搬回前要先執行 `mac_agent_display action=list`）；重新搬移一次，先列出再搬回成功，位置與大小和原本相同。
- **從幕前調度縮圖開始的實機結果（2026-12-26，已安裝的 0.128.66／build 298，macOS 27.3，一個合成視窗，單一內建螢幕）：PASS。**
  - 640×452 的視窗縮成 91×110 後，背景截圖以 `ACTION_UNSUPPORTED` 拒絕；`mac_window` 清單仍回報原始位置與大小。
  - 只讀清單後搬移，兩次都以 `STALE_SCREENSHOT` 拒絕，沒有移動；改用 `mac_find` 讀取後搬移成功。
  - 在代理顯示器上取得完整 640×452 畫面。前景切回其他 App 後視窗沒有再縮小；背景點擊按鈕一次，標記由 0 變 1，前景未變。
  - 搬回後位置與大小和原本相同，視窗回到側邊縮圖，虛擬顯示器移除，沒有留下紀錄。
  - 第一次搬移後，前景變成測試 App、游標也移動過；記錄顯示同一時段有一次實體滑鼠點擊，原因未確定。加上監看重測一次，期間沒有實體輸入，搬移與搬回時前景和游標都不變。
- **0.128.60／build 292 實機結果（2026-12-26，已公證安裝，macOS 27.3，兩個合成視窗，單一內建螢幕）：PASS。**
  - 搬移後視窗大小不變，搬移前的截圖回 `STALE_SCREENSHOT`，在代理顯示器上重新截圖成功；復原後位置與大小和原本完全相同，虛擬顯示器自動移除。
  - 送出搬移後 0、0.1、0.3、0.5 秒取消：沒有觀察到視窗移動，也沒有留下紀錄。0.7、0.9、1.1 秒取消時搬移已完成，紀錄保留，之後正常復原。
  - 視窗停放時，客戶端斷線約 0.7 秒、Helper 收到結束要求約 1 秒後，視窗自動回到原位。Helper 被強制結束時紀錄保留，由新的 Helper 搬回。
  - 視窗停放時 App 結束：紀錄與虛擬顯示器自動清除。
  - 選單的「復原移至代理顯示器的視窗…」在 0.128.59 由使用者執行：兩個視窗都在一秒內回到原位。
  - 未測：只關閉視窗而 App 仍在執行、使用者自己移動停放中的視窗、原顯示器消失、MacControl 被強制結束，以及多螢幕。
- **先前狀態（0.128.59 以前）：IMPLEMENTED LOCALLY（0.99.0/build 124 提供 opt-in、App-owned restore journal／display lifecycle、Helper IPC 與 `mac_agent_display` move/restore 路徑；0.115.1/build 202 加入僅用合成 Objective-C classes 的預期 selector ABI shape／fail-closed 測試；0.123.0/build 218 加入 `mac_diagnostics` 的唯讀 aggregate method metadata probe；0.123.1/build 219 加入合成 create lifecycle 與 ARC ownership regression，69 項 guard/lifecycle assertions 通過、arm64 ABI parity 16 個簽章相符、完整本機 CI 通過；2026-12-26 以 0.128.58 實機測試：FAIL，建立顯示器後太早檢查而回傳 `agent_display_unavailable`，未移動視窗；0.128.59：搬移、舊截圖失效、復原、兩個視窗同時停放 PASS，搬移後截圖 FAIL、使用者用過 Mac 後的復原 FAIL，兩者已修正待重測；取消、斷線與 Helper 結束 NOT RUN）。**`mac_diagnostics` 現會回報 runtime class presence，以及 classes 齊全時預期 method signature encoding 的 aggregate 相容性；這只讀 metadata，不呼叫 private selector。純 synthetic matcher tests 使用注入的 method metadata，不把合成結果當作目標 macOS runtime ABI evidence。新增 lifecycle fixture 只使用注入的合成類別與固定 bounds；它不解析真實 `CGVirtualDisplay` 類別、不呼叫 production runtime wrapper，也不建立虛擬顯示器。離線 injected state／IPC 測試、合成 ABI／lifecycle fixture 與 Swift/Objective-C 編譯檢查均不會建立虛擬顯示器或移動視窗。即使 live probe 回報 `all_match`，也不代表其他 macOS 版本的 create/move/restore 可用。
- **環境與前置條件：**後續由使用者在解鎖且閒置的登入桌面，使用兩個合成 AppKit fixture 視窗與可記錄原始顯示器／位置／尺寸的測試環境；先確認該 macOS runtime 可建立私有虛擬顯示器，再明確開啟選單列 opt-in。不使用 LINE、WeChat 或真實文件；不得以手動更改顯示器、拖曳視窗或第三方虛擬顯示器工具代替產品測試。
- **操作步驟：**分別測：使用者取消搬移前的請求、搬移成功後正常復原、搬移中取消、MCP 斷線及 Helper 結束後復原；每次由產品入口操作，並以新截圖確認搬移後尺寸。取消情境核對是否未搬移或已安全復原。
- **通過／失敗判準：**只有同一 PID／程序啟動身分／window ID 的視窗成功搬移、產生完整新截圖、舊 token 失效，且復原後原顯示器、位置與尺寸均符合搬移前記錄，才通過；取消、斷線或 Helper 結束不得留下未說明的搬移狀態。身分不明或視窗已被使用者移動時不得自動復原。
- **停止／安全條件：**不得手動搬移視窗來模擬功能。若目標身分改變、使用者接手或原顯示器消失，立即停止自動復原並保留本機取回路徑；不切換使用者 Space、不拔除實體顯示器、不改系統設定。
- **證據欄位：**implementation status/build、synthetic fixture ID（匿名）、初始／結束 display-position-size 比對布林值、搬移／取消／復原狀態 enum、舊 token invalidated、完整截圖尺寸 bucket、MCP／Helper cleanup、使用者接手狀態。

## 逐 App 授權與多工作階段

### AUTH-01：逐 App 觀察／輸入授權撤銷與本機停止

- **0.128.65／build 297 瀏覽器要求途中撤銷重測（2026-12-26，已公證安裝，macOS 27.3，Chrome 159、外掛 1.0.3，隔離 profile 與 `127.0.0.1` 合成網站；切換管理模式、勾選與撤銷由測試代理依使用者要求代按；結果：Chrome PASS；Firefox NOT RUN，使用者決定不測，第 7 項結案）：**
  - 網頁停住約 7 秒時送出快照（`include_content=true`），等待中取消 Observe：約 0.1 秒內結束，回報被授權政策拒絕，不附控制項、網址或網頁文字：**PASS。**
  - 同樣情況下送出 `check`，等待中取消 Background：約 0.1 秒內結束，回 `outcome_unknown=true`、`delivered=null`；網頁恢復後核取方塊沒有被勾選，網站也沒有收到變更：**PASS。**
  - 撤銷後的新快照與新導覽都被拒絕；重新勾選後，外掛已自動重新連線，快照、點擊與導覽恢復正常：**PASS。**
  - 舊外掛搭配新版 App（測試時 Chrome 仍在執行快取的 1.0.2）：讀取同樣被擋下；工具也立即停止等待並回結果不明，但網頁恢復後仍勾選了一次，與已知限制相符。改用 1.0.3 後不再發生。
  - 導覽與下載不必等網頁回應，沒有測到「等待途中」撤銷。測完還原成詢問模式，允許紀錄內容不變，測試 Chrome 與網站已關閉。
- **0.128.64／build 296 瀏覽器要求途中撤銷（2026-12-26，已公證安裝，macOS 27.3，Chrome 159、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站；受管理模式的切換、勾選與撤銷由測試代理依使用者要求代按；結果：PARTIAL）：**
  - 合成網頁刻意停住約 7 秒，讓要求送出後要等網頁恢復才會完成；一般網頁通常很快回覆，能撤銷的空檔短得多。
  - `mac_browser_snapshot`（`include_content=true`）等待回覆時取消 Chrome 的 Observe：撤銷約 5 秒後仍回傳控制項與網頁文字：**FAIL，待修正。**
  - `mac_browser_action action=check` 等待時取消 Chrome 的 Background：撤銷約 4.8 秒後，網頁仍被勾選一次，工具回報已完成：**FAIL，待修正。**
  - 撤銷後的新要求：快照與 `uncheck` 都立即被拒絕，網頁沒有收到動作：**PASS。**
  - 原始碼只在送出要求前核對授權，等待與回傳時沒有再核對；外掛收到要求後也不知道授權已撤銷。導覽與下載用同一條路徑，這次沒有實測。Firefox：**NOT RUN。**
  - 測完還原成詢問模式，允許紀錄內容不變，測試 Chrome 與網站已關閉：**PASS。**
- **0.128.64／build 296 輸入送出後撤銷觀察重測（2026-12-26，已公證安裝，MacControl.app 與 Helper 都是新版，macOS 27.3，一個合成小程式；受管理模式的切換、勾選與撤銷由測試代理依使用者要求代按；結果：下列項目 PASS）：**
  - 背景捲動與背景點擊各一次，`wait_after_ms=5000`，等待期間取消 Observe：撤銷存檔後最多 0.15 秒就結束，沒有等滿 5 秒；回 `OUTCOME_UNKNOWN`，原因是 App 授權規則，沒有附畫面，也沒有新的 `screenshot_id`：**PASS。**兩次輸入在撤銷前已送達一次，沒有重送。之後的新截圖回 `PERMISSION_DENIED`：**PASS。**
  - 測完還原成詢問模式，允許紀錄內容不變：**PASS。**打字、按鍵、拖放與詢問模式的「Ask Again」共用同一個檢查，這次沒有另外實測。
- **輸入途中撤銷（2026-12-26，MacControl.app 0.128.63／build 295，操作的 Helper 是 0.128.62／build 294，macOS 27.3，兩個合成小程式 A、B；受管理模式的切換、勾選與撤銷由測試代理依使用者要求代按；結果：PARTIAL）：**
  - 文字輸入每次送出一段，最多 20 個 UTF-16 單位，每段之前重新核對授權。`mac_computer_use action=type` 背景輸入 1840 字途中取消 A 的 Background：A 收到 760 字，存檔後沒有再收到：**PASS。**`mac_type_text` 背景輸入 1080 字途中取消 B 的 Background：B 收到 340 字，存檔後沒有再收到：**PASS。**
  - 前景 `type` 1520 字途中取消 A 的 Foreground：A 收到 720 字，最後一段在存檔後 0.006 秒收到，之後停止：**PASS。**前景拖放途中取消 A 的 Foreground：存檔後 0.01 秒收到放開滑鼠，拖放停止：**PASS。**以上四項工具都回 `OUTCOME_UNKNOWN`，原因是 App 授權規則。
  - 捲動是單一事件，沒有可以中斷的一半。Background 已取消時的背景捲動，和 Foreground 已取消時的 `mac_scroll`：都回 `PERMISSION_DENIED`，沒有送達：**PASS。**
  - 背景捲動送出後、`wait_after_ms=5000` 等待期間取消 B 的 Observe：撤銷後約 5 秒仍擷取並回傳 B 的畫面，也發出新的 `screenshot_id`：**FAIL。0.128.64 已修正並重測通過，見上。**應該拒絕擷取。當時的原始碼在等待後與擷取前後都沒有重新核對授權；所有輸入動作共用這一段，不只捲動。
  - 測完還原成詢問模式，允許紀錄內容不變：**PASS。**瀏覽器路徑途中撤銷：**NOT RUN。**
- **0.128.62／build 294 等待途中撤銷重測（2026-12-26，已公證安裝，MacControl.app 與 Helper 都是新版，macOS 27.3，兩個合成小程式；受管理模式的切換與勾選由測試代理依使用者要求代按；結果：下列項目 PASS）：**
  - `wait_region` 等待途中取消 A 的 Observe：撤銷存檔後約 0.1 秒回 `PERMISSION_DENIED`，沒有等到 10 秒逾時：**PASS。**`mac_wait` 等待途中取消 B 的 Observe：同樣約 0.1 秒回 `PERMISSION_DENIED`，沒有等到 15 秒逾時：**PASS。**兩次都沒有回傳畫面或內容。
  - B 重新啟動後、還沒被觀察就直接背景輸入：回 `STALE_SCREENSHOT` 並請代理先觀察，沒有送達；觀察一次後輸入成功：**PASS。**
  - 測完還原成詢問模式，允許紀錄內容不變：**PASS。**詢問模式按「Ask Again」時的等待使用同一個檢查，只有離線測試。
- **受管理模式與途中撤銷（2026-12-26，MacControl.app 0.128.61／build 293，操作的 Helper 在 0.128.54 之前啟動，macOS 27.3，兩個合成小程式 A、B；使用者切換模式並勾選 A、B 的 Observe 與 Background，撤銷由測試代理按下；結果：PARTIAL）：**
  - 切換後未勾選的 App 一律回 `PERMISSION_DENIED`，包括先前在詢問模式允許過的 Chrome；勾選的 A、B 可以觀察和背景輸入，不再詢問：**PASS。**
  - 背景拖放途中取消 A 的 Background：設定存檔後約 0.01 秒，A 收到放開滑鼠的事件，拖放停止。A 共收到 1 次按下、110 次拖動（完整一次約 330 次）和 1 次放開；工具回 `OUTCOME_UNKNOWN`，原因是 App 授權規則：**PASS。**之後對 A 打字回 `PERMISSION_DENIED`，沒有送達；A 仍可截圖，B 仍可輸入：**PASS。**
  - `mac_computer_use action=wait_region` 等待途中取消 A 的 Observe：撤銷後仍繼續擷取約 7 秒，直到逾時才結束，應該立即回 `PERMISSION_DENIED`：**FAIL。**`mac_wait` 等待途中取消 B 的 Observe：同樣繼續讀取約 11 秒到逾時：**FAIL。**兩次都沒有回傳畫面或內容，但程式在條件成立時會回傳結果。撤銷後的新呼叫（`mac_find`）會立即被拒絕。當時的原始碼在這兩個等待迴圈裡都只核對程序身分，沒有重新核對授權；0.128.62 已修正並重測通過，見上。
  - 剛啟動、還沒被觀察過的 B 第一次以 `mac_type_text` 背景輸入：回 `SETUP_PROBLEM`，沒有送出；先觀察一次後即可輸入。拒絕是安全的，但訊息會讓人誤以為安裝有問題；0.128.62 已修正並重測通過，見上。
  - 還原：結束 MacControl，把 `app-access-policy.json` 與 `app-access-policy-managed` 一起移到備份位置，再開啟 MacControl。畫面回到詢問模式，詢問模式的允許紀錄內容不變，原本允許的 App 可以繼續使用：**PASS。**
  - 瀏覽器路徑、前景輸入、逐字輸入與捲動途中撤銷：**NOT RUN。**
- **0.128.54／build 286 詢問視窗與第二個代理（2026-12-25，已公證安裝，macOS 27.3，合成小程式，詢問由代理以輔助使用動作按下，另註明者除外；結果：下列項目 PASS）：**
  - 視窗出現後一秒內按鈕沒有作用：兩個連線各有一題在等。按「不允許」回答第一題後，第二題立刻在同一位置出現；0.1 秒內再按同一個按鈕，按鈕停用，沒有記錄回答。約 11 秒後再按，才記錄「不允許」：**PASS。**以輔助使用動作驗證，沒有用實體滑鼠重測。
  - 一個連線的詢問還沒回答時，另一個連線可以讀取並按下已允許的小程式，小程式恰好收到一次：**PASS。**
  - 以名稱指定 MacControl：回 `PERMISSION_DENIED`，沒有讀取或送出：**PASS。**
  - 使用者對其中一個連線按「這次連線允許」：只記錄在該連線：**PASS。**「不允許」後再次呼叫立即被拒絕，不再詢問：**PASS。**
  - 使用者允許整個螢幕後，對先前已拒絕的小程式送出按鍵、打字，以及拖進與拖出：都回 `PERMISSION_DENIED`，小程式沒有收到任何輸入：**PASS。**測完由使用者按「Ask Again」收回，紀錄已移除：**PASS。**
  - 以座標點詢問視窗：這次試了兩次，一次詢問已先被回答，一次因使用者正在使用 Mac 而回 `BUSY`，都沒有送出點擊。**2026-12-25 以 0.128.55／build 287 重測 PASS：**使用者允許整個螢幕後，另一個連線的詢問視窗開著時，以座標點它的「Don't Allow」回 `PERMISSION_DENIED`，沒有送出點擊，詢問仍未被回答。測完後使用者已收回整個螢幕的允許。
- **0.128.53／build 285 訊息修正重測（2026-12-25，已公證安裝，macOS 27.3，合成小程式，使用者在 Mac 前；結果：下列項目 PASS，捲動 NOT RUN）：**
  - 只給座標，以前景 `mac_mouse` 點不在最前面的小程式：回覆的 `app`、`window` 都是被點的小程式，`foreground_app_before` 是原本最前面的程式，小程式恰好收到一次點擊：**PASS。**
  - 使用者用過小程式後，代理重新讀取，再用先前的參照：回 `STALE_REF`，說明使用者在讀取該參照後用過這個 App，沒有送出動作：**PASS。**沒有重新讀取就使用時，仍先回 `STALE_SCREENSHOT` 要求重新觀察。
  - 沒有指定 App 的 `mac_scroll`：第一次因剛切換視窗回 `BUSY`，第二次要求重新觀察，都沒有捲動；沒有再截圖重試：**NOT RUN。**
- **0.128.52／build 284 詢問視窗實機紀錄（2026-12-25，已公證安裝，macOS 27.3，每題用一個全新的合成小程式，使用者在 Mac 前用實體滑鼠回答；結果：PARTIAL）：**
  - 第一次使用沒有選擇過的 App 時跳出詢問視窗，前景仍是原本的程式：**PASS。**
  - 按「不允許」：呼叫回 `PERMISSION_DENIED`，再次呼叫立即被拒絕且不再詢問，小程式沒有收到任何輸入：**PASS。**按「這次連線允許」：呼叫隨即完成，之後不再詢問：**PASS。**
  - 不回答：約 8 秒後呼叫被拒絕並請使用者回答，詢問仍在，之後的回答照樣記錄（測了 4 次）：**PASS。**
  - 整個螢幕：`mac_screenshot` 擷取整個顯示器時詢問；允許後截圖成功。以座標點已拒絕的 App，回 `PERMISSION_DENIED`，沒有收到點擊：**PASS。**點已允許的 App，恰好收到一次點擊：**PASS**（也完成「前景截圖點擊」）。
  - 允許整個螢幕期間，新的 App 不再個別詢問，與視窗說明相符。使用者在「App access」對整個螢幕按「Ask Again」後，新的 App 又會詢問：**PASS。**
  - 視窗出現後一秒內按按鈕沒有作用：**未確認（0.128.54 已確認，見上）。**使用者連點兩輪，一秒內共有 7 次點擊落在詢問視窗內，都沒有被當成回答，但位置都不在按鈕上，不能算通過。
  - 允許整個螢幕後的拖放與按鍵、其他代理同時工作、代理點詢問視窗：**NOT RUN。**
- **0.128.49／build 281 其餘項目實機紀錄（2026-12-25，macOS 27.3，合成小程式，每個動作只送一次）：**
  - 結束 MacControl.app 後使用未允許的 App：約 0.1 秒內回 `PERMISSION_DENIED`，並說明 MacControl.app 沒有開啟；先前已允許的 App 仍可使用；重開後控制狀態不變：**PASS。**
  - 指定視窗的 `sky_key`（`key_method=windowed`）：先以 `sky_click` 點選後，一個按鍵與一段含中文的文字各送達一次，前景未變：**PASS。**沒有先點選時，按鍵沒有送達，工具回 `delivered=unknown`。
  - 浮動視窗上的 `mac_mouse method=sky_click`：沒有送出，但回 `STALE_SCREENSHOT` 並要求重新截圖：**FAIL**（訊息會誤導，沒有誤送輸入）。0.128.50／build 282（已公證安裝）重測：回 `ACTION_UNSUPPORTED`，說明只支援一般視窗並建議替代做法，按鈕沒有收到事件：**PASS。**照建議改用 `method=mouse`，按鈕恰好收到一次點擊；小程式短暫成為前景，工具如實回報 `foreground_changed=true`。
  - 最前面的程式沒有 bundle ID 時，`sky_key` 與 `mac_paste_file` 都不送出，回 `ACTION_UNSUPPORTED` 並說明原因：**PASS。**
  - 前景 `mac_type_text`：文字正確貼上一次，剪貼簿還原：**PASS**（小程式自行處理 Command-V）。
  - `mac_prepare_web_accessibility`（Chrome 獨立副本）：兩個旗標如實回 `unsupported`，仍讀到網頁按鈕：**PASS。**
  - 前景截圖點擊：`mac_screenshot` 需要允許整個螢幕，未代使用者回答：**NOT RUN。**
- **0.128.22／build 254 改變預設行為，以下步驟先於本案例其餘步驟執行（實機：PARTIAL，2026-12-22 以計算機通過第 2～4、7 步，以及第 1、5、6 步的一部分；一秒延遲、真實點按、整個螢幕與第 8 步未測）。0.128.23 起，客戶端支援時改在對話裡詢問，要在 Claude Code 與 Codex 各跑一次「不允許」「這次連線允許」「永遠允許」與關閉詢問（NOT RUN）；以下步驟適用於退回 MacControl 視窗的情況：**
  1. 沒有任何選擇時，代理讀取測試 App A：應出現詢問視窗，鍵盤焦點與前景 App 不變，視窗出現後一秒內不能按。
  2. 選「不允許」：呼叫傳回 `PERMISSION_DENIED`，A 沒有任何變化，再次呼叫不會重問。
  3. 另一個代理連線選「這次連線允許」：只有該連線能用 A；重新連線後要再問。
  4. 先確認預設沒有「永遠允許」；在 App 存取打開該選項後選「永遠允許」（MacControl 視窗的新選項於 2026-12-25 PASS）：其他連線可直接使用 A，仍不能使用 B。
  5. 不回答：約 8 秒後拒絕，詢問仍在；其他代理照常工作，任何代理點詢問視窗或 MacControl 視窗都應被拒絕。
  6. 顯示器截圖與錄影應詢問整個螢幕；允許後，真實點按、拖放和按鍵仍不能送到已拒絕的 App。以名稱指定 MacControl 一律拒絕。
  7. 在 MacControl 視窗按「下次再問」：下一次呼叫重新詢問；等待鎖的呼叫也應被拒絕。
  8. 結束 MacControl.app 後，未允許的 App 立即拒絕，不等待。

  **0.128.23／build 255 實機紀錄（2026-12-22，macOS 27.3，計算機；結果：PARTIAL）：**
  - Claude 桌面版的 Code 分頁：`mac-control` 在桌面版設定裡時，工具走桌面版管理的連線（`local-agent-mode-mac-control`），該連線沒有宣告支援詢問，直接開啟 MacControl 視窗。移除該設定並重開後改走 Claude Code 自己的連線，詢問有送出，但桌面版無法顯示而自動取消。兩種情況都沒有讀取，也沒有記成使用者拒絕；第二種情況接著改用 MacControl 視窗。設定已加回。**在對話裡顯示詢問：FAIL（客戶端尚不支援）；退回 MacControl 視窗：PASS。**
  - **2026-12-25 重測（0.128.56／build 288，Claude Code 的子代理走 Claude Code 自己的連線）：FAIL。**桌面版改為收下詢問但不顯示，也不取消，所以 MacControl 等滿 5 分鐘後拒絕，沒有改開自己的視窗；沒有讀取或送出任何東西。已修正為在 Claude 桌面版裡執行的 Claude Code 直接用 MacControl 視窗詢問，完整本機 CI 通過，**2026-12-25 以 0.128.57／build 289 複測 PASS：**子代理的連線回報名稱為 `claude-code`；詢問約 8 秒後回覆請使用者到 MacControl 視窗回答，沒有送到對話裡。視窗中按下允許後，同一連線的截圖直接成功，沒有再問。
  - 使用者不在電腦前，請 ChatGPT 的 Computer Use 按「不允許」，MacControl 記錄到的卻是這次連線允許。原因未確認，沒有看到點按過程。**「不允許」：未完成。**
  - 「這次連線允許」之後，同一連線的呼叫不再詢問、也沒有被許可擋下。輸入仍在暫停，沒有讀到內容。**允許後讀取：NOT RUN。**
  - 發現 `mac_wait` 在暫停時會先詢問，再於逾時後誤報沒有符合的元素；0.128.24 已修正；2026-12-23 安裝版在暫停中立即回報暫停，沒有誤報。
  - 2026-12-23，0.128.24，ChatGPT 對話（以 `mac_browser_download_status` 與假的下載編號測試，輸入暫停中）：詢問出現在對話裡 **PASS**；使用者親自按「這次連線允許」後記錄正確且呼叫執行 **PASS**（Chrome）；回答「不允許」後記錄正確且呼叫被拒絕 **PASS**（Firefox）；不允許後第二次不再詢問：當時未確認，2026-12-26 確認 **PASS**（見下一項）。
  - 2026-12-26，已公證安裝的 0.128.61／build 293，ChatGPT 對話，兩個合成小程式 A、B，由測試者以 computer use 在對話裡作答：對 A 選「不允許」後，第一次截圖回 `PERMISSION_DENIED`；同一連線再截圖一次、再背景打字一次，都由 MacControl 在 1 秒內回 `PERMISSION_DENIED`，對話裡沒有再詢問，A 沒有收到任何輸入：**PASS。**同一連線改用 B 時仍會另外詢問，選「這次連線允許」後截圖成功，拒絕 A 不影響 B：**PASS。**
  - 0.128.25 在對話裡交還控制權（步驟；結果見下一項）：先在暫停中於「App 存取」打開選項、掃描 QR code 並輸入號碼（0.128.27；確認其他螢幕擷取看不到 QR code），離開鍵鼠超過一分鐘，再請 ChatGPT 呼叫 `mac_request_control_return`。先選「維持暫停」，確認仍暫停且同一次暫停不再問；重新暫停後連續兩次選出正確號碼，確認 `input_paused` 為 false、記錄有這次請求、選單顯示再次暫停的時間，且 30 分鐘後自動再暫停（0.128.26）。另在限時內結束 MacControl.app，確認時間到後操作仍被拒絕。另確認選「都不是」會換一組、選錯一次會關閉選項，且要重新掃描才能再用。另確認選項關閉時、剛用過滑鼠時、簾幕開啟時都不詢問並維持暫停。
  - **0.128.39／build 271 在對話裡交還控制權實機紀錄（2026-12-24 至 25，macOS 27.3，ChatGPT 桌面版的對話，從手機回答；結果：PARTIAL）：**
    - 主視窗的「停止已排入佇列的 MacControl 輸入」按鈕會暫停；暫停後才能打開選項，掃描 QR code 並輸入號碼後選項開啟：**PASS。**
    - 選「維持暫停」後仍暫停，工具回覆不要再問：**PASS。**ChatGPT 因此沒有再呼叫；要求它再呼叫時，被 ChatGPT 自己的審核擋下，沒有送到 MacControl。**同一次暫停不再詢問：實機未測**（離線測試通過）。
    - 一分鐘內用過鍵鼠時不詢問，回報 `BUSY` 並維持暫停；詢問顯示後才用鍵鼠回答，號碼與「都不是」也都不採用，選項不會因此關閉：**PASS。**
    - 沒有暫停時不詢問，直接回報 `input_paused` 為 false：**PASS。**
    - 不碰 Mac，從手機連續兩次選出號碼：控制權交還、`input_paused` 為 false，期限為 30 分鐘：**PASS。**
    - 30 分鐘後自動再暫停：期限 00:32:19，00:32:20 自動暫停，沒有人操作：**PASS。**
    - 「都不是」換一組號碼（實機上選過，但當時剛用過 Mac，因此先被擋下）、選錯一次關閉選項、選單顯示再次暫停的時間、限時內結束 MacControl.app、選項關閉時與簾幕開啟時不詢問、紀錄檢視器中的請求：**NOT RUN。**其他螢幕擷取看不到 QR code：在 0.128.49 以內建截圖確認，見後。
    - 使用上的發現：「都不是」和「維持暫停」排在十個號碼之後，使用者一開始在 ChatGPT 裡找不到；`BUSY` 的回覆請使用者到 MacControl 交還控制權，而測試中暫停也有數次在詢問前就先從 MacControl 解除，這句說明可能造成誤導。0.128.40 已把兩個選項移到最前面並改寫說明；新版結果見下一項。
  - **0.128.40／build 272 在對話裡交還控制權實機紀錄（2026-12-25，同一環境，新的 ChatGPT 對話，從手機回答；結果：下列項目 PASS；上一項其餘的 NOT RUN 仍未測）：**
    - 安裝新版並重開後，暫停與驗證器設定都保留：**PASS。**
    - 一分鐘內用過鍵鼠時不詢問，並顯示新的說明，請使用者放開鍵鼠一分鐘，再從手機或其他裝置回答：**PASS。**
    - 不碰 Mac，從手機選號碼交還控制權，期限 30 分鐘，`input_paused` 為 false：**PASS。**
    - 「維持暫停」和「都不是」排在最前面：**PASS**（使用者在手機上確認）。
    - 選「都不是」換一組號碼：**PASS**（使用者在手機上確認；工具紀錄不含選擇過程）。
    - 在 Mac 上點選號碼的兩次都回報 `BUSY`、維持暫停，改從手機的 ChatGPT App 回答才交還：**PASS。**
    - 選單顯示再次暫停的時間：**PASS**（使用者拍照確認）；選單裡的長說明被截掉，0.128.41 已改成短句。
    - 請求寫進紀錄檔：**PASS**；檢視器把它算進「整個桌面」，0.128.41 已改成單獨一列。
    - 限時內結束 MacControl.app，不會跳出暫停中的結束確認，紀錄仍保留期限：**PASS。**關閉期間時間到後操作仍被拒絕：在 0.128.45 確認，見下。
  - **0.128.41／build 273 實機紀錄（2026-12-25，同一環境；結果：下列項目 PASS，另有未確認項目）：**
    - 限時內安裝新版並重開後，期限與驗證器設定都保留：**PASS。**
    - 紀錄檢視器把交還控制權的請求單獨列成一列，不再算進「整個桌面」：**PASS**（這一列的名稱受欄寬限制，會被截短）。
    - 簾幕開著且暫停時不詢問，回覆簾幕開著時不能從對話交還，並維持暫停：**PASS**（由 Claude 的連線提出；ChatGPT 的連線未測）。
    - 選單裡的新短句：在 0.128.43 確認，見下。
    - 發現：`mac_curtain_enable` 在簾幕已開啟時仍回報失敗；macOS 的權限詢問顯示在簾幕上面；簾幕開著時強制結束 MacControl.app 再重開，會照設計恢復簾幕。
  - **0.128.42／build 274 實機紀錄（2026-12-25，同一環境；結果：PARTIAL）：**
    - 安裝新版並重開後，暫停與驗證器設定都保留：**PASS。**
    - 30 秒內用過 Mac 時，`mac_curtain_enable` 回報 `BUSY`，不開簾幕：**PASS。**
    - 簾幕開著時按住 Esc，黑幕移除，紀錄寫明由 Esc 恢復，代理隨後暫停：**PASS。**黑幕上的提示文字在 0.128.43 確認；開啟「有人使用這台 Mac 時鎖定」時，0.128.46 的簾幕開啟期間有人碰鍵盤或滑鼠，Mac 鎖定，解鎖後桌面恢復，紀錄中沒有由 Esc 恢復：**PASS**（2026-12-25）；使用者確認當時黑幕上沒有 Esc 提示：**PASS。**
    - `mac_curtain_enable` 在簾幕開啟成功後回報成功：**FAIL**，仍誤報沒有蓋住所有顯示器；0.128.43 已修正，結果見下一項。
    - 從手機的 ChatGPT 對話選錯號碼：不交還、維持暫停，選項關閉，設定檔與視窗都顯示已關閉，視窗寫明是因為選錯號碼：**PASS。**
    - 選項關閉時不詢問，直接回報已關閉並維持暫停：**PASS**（由 Claude 的連線提出）。
    - 選錯後重新掃描 QR code 再用：在 0.128.43 確認，見下一項。其他螢幕擷取看不到 QR code：0.128.49（已公證安裝，macOS 27.3，2026-12-25）由使用者以 macOS 內建的全螢幕截圖（Shift-Command-3）與視窗截圖（Shift-Command-4 加空白鍵）各測一次，回報兩張都沒有 QR code：**PASS。**測試用的 QR code 以「取消」作廢，沒有掃描；之後重新配對，選項再次開啟。同日再以 macOS 內建的全螢幕錄影（Shift-Command-5）測一次，錄影期間打開配對視窗並顯示另一組以「取消」作廢的 QR code，使用者回報影片裡沒有 QR code：**PASS。**之後重新配對，選項再次開啟。**螢幕分享與第三方擷取程式（2026-12-26，0.128.66）：**暫停中顯示 QR code，由使用者以 Snagit 2024.4.12 擷取整個螢幕，並從手機以 DeskIn 3.3.5.5 觀看，回報兩邊都看不到 QR code：**PASS。**其他程式未測。
  - **0.128.43／build 275 簾幕與對話交還實機紀錄（2026-12-25，同一環境，已公證安裝；結果：下列項目 PASS）：**
    - 安裝並重開後，暫停保留；已在執行的伺服器第一次查詢簾幕回報 `off`，沒有誤報 `fault`：**PASS。**
    - 剛交還控制權時，`mac_curtain_enable` 回報 `BUSY`，要求等 30 秒：**PASS。**
    - `mac_curtain_enable` 開啟簾幕後回報 `active`（10:13:07）：**PASS。**
    - 黑幕顯示按住 Esc 的提示：**PASS**（使用者確認）；按住後黑幕移除（10:13:12），代理隨後暫停：**PASS。**
    - 選錯號碼而關閉後，在暫停中重新掃描 QR code 並輸入號碼，選項再次開啟：**PASS。**
    - 重新配對後從手機的 ChatGPT 對話選兩次號碼，10:22:08 交還，期限 10:52:08，`input_paused` 為 false：**PASS。**ChatGPT 的審核先依同一對話裡「已關閉」的舊結果擋下一次，沒有送到 MacControl；使用者說明已重新配對並同意再試後才送出。
    - 選單的短句完整顯示，並顯示 10:52 AM 再次暫停與按住 Esc 的說明：**PASS**（使用者拍照確認）。
  - **0.128.44／build 276 與 0.128.45／build 277 選單與期限實機紀錄（2026-12-25，同一環境，已公證安裝）：**
    - 0.128.44 的選單文字改成深色，看得清楚：**PASS**（使用者確認）；說明和可以按的選項分不出來：**FAIL**，由 0.128.45 改善。
    - 0.128.45 的說明放在所屬選項或標題下方，和選項分得清楚：**PASS**（使用者確認）。
    - 限時內結束 MacControl.app 並保持關閉，10:52:08 到期後，10:52:12 `input_paused` 變成 true，送到 Finder 的 F20 按鍵以 `SETUP_PROBLEM` 拒絕、沒有送出：**PASS。**
    - 重開後維持暫停，驗證器設定保留：**PASS。**
  - **2026-12-26 終端機版 Claude Code 的對話詢問（已公證安裝的 0.128.61／build 293，Claude Code 2.1.352，iTerm2，兩個合成小程式 A、B，由使用者作答）：PASS。**
    - 三次詢問都出現在對話裡，沒有開啟 MacControl 視窗。
    - 對 A 按「Decline」：回 `PERMISSION_DENIED`；同一連線再呼叫，0.2 秒內被拒絕，不再詢問。清單裡的「不允許」選項沒有另外選過；兩者在程式裡記成同一個答案。
    - 新連線對 B 選「這次連線允許」並送出：截圖成功，第二次截圖沒有再詢問。
    - 使用者第一次想允許 B，但 Claude Code 送回的是 decline 且沒有帶選項，所以 MacControl 依設計拒絕。沒有誤放行；使用說明已補充要用「Accept」送出。
  - 終端機版 Claude Code 的對話詢問：已測，見上一項。整個螢幕的詢問與真人點按已在後續版本通過，見本案例的其他紀錄。
  - **2026-12-25「永遠允許」（已公證安裝的 0.128.58／build 290，macOS 27.3，兩個合成小程式 A、B，由使用者操作選項與詢問視窗）：PASS。**打開「提供『永遠允許』」後，詢問視窗有「不允許」「這次連線允許」「永遠允許」三個按鈕。對 A 選「永遠允許」後，同一連線與另一個獨立連線（Python 客戶端，不同 Helper）都直接截圖成功、不再詢問；兩個連線使用 B 都回 `PERMISSION_DENIED`。關閉選項後，永遠允許的名單清空，再用 A 會重新詢問，選「不允許」後只記錄該連線拒絕。對話內的「永遠允許」沒有測。放在暫存資料夾的測試程式，詢問視窗只顯示識別碼和虛線圖示，因為系統查不到它的位置；系統查得到一般安裝的 App（計算機、LINE）。

- **本機 managed `mac_window` action-grant 切片（0.128.0/build 232；PR #311 已合併）：**在 AX window read 前驗證目標 PID、process-start 與 bundle ID；`focus` 要求 `foregroundInput`，`move`／`resize`／`minimize`／`restore` 依操作開始時目標是否為前景程序選擇 foreground／background grant，並在每次 AX mutation／activation 前重讀 grant 與身分。Synthetic route、zero-dispatch 與鎖內撤權測試及完整本機 CI 已通過；本機 CI 預設略過 GUI。此切片的 GUI／實機 acceptance：**NOT RUN**。
- **待做 `mac_window` grant matrix 驗收（僅合成 fixture）：**用兩個不同 bundle ID 的暫存 AppKit fixtures，A 保持前景、B 保持背景；兩者皆允許 observation，先核對 scoped `mac_window action=list` 不需要 input grant。A 只有 `foregroundInput` 時，對 A 做一次小幅且可復原的 move、resize，核對座標／尺寸；B 只有 `backgroundInput` 時，對 B 依序做 move、resize、minimize、restore，核對每次結果及整段 `foreground_changed=false`。每次非-list `mac_window` 呼叫後（包含零派送拒絕）都重新取得 window ref，禁止沿用舊 ref。保持 B 只有 `backgroundInput` 時，`focus` 必須在零動作下拒絕；改授予 B `foregroundInput` 後再以新 ref 做一次 focus，確認 B 成為前景。最後以同 bundle、不同 process-start 重啟 B，舊 ref 必須零 mutation 拒絕，新 ref 才可用。測後每一步都重新確認 exact fixture identity 並取新 ref，再還原 A／B 幾何與 minimized state；若操作者接手、前景或身份出乎預期、讀回不明、或 fixture 清理不能確認，立刻停止且不得重試。不得操作真實 App、聊天、檔案或對話。GUI／實機 acceptance：**NOT RUN**。

- **本次 managed screenshot-bound `mac_paste_file`／`mac_paste_clipboard` pre-Command-V grant／identity recheck（0.127.1/build 225）：**兩個共用 paste route 在暫存 payload 後、消耗 screenshot token 及送出 Command-V 前，再檢查目前 managed grant、entry mode、target/window、screenshot token 與 captured foreground identities。撤權、policy unavailable／downgrade 或 target process-start、window、foreground、token 不符時不得送出 Command-V 或重試；若暫存已寫入，只在 change count 仍未變時還原原 clipboard，較新的 change 必須保留。預設 synthetic test 只用合成 store、identity、event count 和 change-count state；沒有讀寫 NSPasteboard、呼叫 CGEvent、MCP handler、GUI 或真實 App。policy read 到 event post 間仍有狹窄 race；real-device／receiver acceptance：NOT RUN。

- **狀態：PARTIAL LOCAL IMPLEMENTATION（0.108.33/build 166；shared policy model/store、named-app screenshot／computer-use policy、六個 native input 工具、`mac_ax_action`／`mac_ax_select_text`、六個 browser route grants、列於本案例的 AX observation/menu routes、local per-app policy UI、queued-input Stop，以及 `mac_computer_use`、背景 AX `mac_type_text`、`mac_ax_action`、`mac_ax_select_text`、`mac_menu_resolve` managed policy downgrade recheck、限定的背景／前景 `mac_key` 與背景 screenshot-bound visual `mac_key`／`mac_type_text`、限定 `mac_mouse` click/right-click/double-click/drag/move、managed screenshot-bound background `mac_mouse method=sky_click` click/double-click、前景 `mac_scroll` 單一事件 dispatch 前 grant／identity recheck、前景 screenshot-bound `mac_mouse` move/click/double-click/right-click/drag event-group dispatch 前 grant／identity recheck、managed 前景 `mac_type_text` 暫存剪貼簿及 Command-V 前 grant／identity recheck、managed `mac_prepare_web_accessibility` 每個 AX flags setter 前 grant／identity recheck、screenshot-bound `mac_paste_file`／`mac_paste_clipboard` 暫存 payload 前與 Command-V 前 grant／identity recheck、managed Chrome／Firefox `mac_browser_action`、`mac_browser_navigate`、`mac_browser_download` 與 `mac_browser_tabs`、`mac_browser_snapshot`、`mac_browser_download_status` fresh grant／identity dispatch gate、非-windowed 與 window-numbered `sky_key` keyboard pair mutation 前 grant recheck；兩個 screenshot-bound paste routes 另在暫存後、Command-V 前重查 grant／identity；不會中斷已開始的 down/up pair）；本次 live GUI 結果：NOT RUN。**對應功能計畫第 6 項。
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
- **0.128.45／build 277 文字編輯實機紀錄（2026-12-25，macOS 27.3，Stage Manager 開啟，合成文件，每個動作只送一次；背景項目由自製小視窗 App 在最前面）：**
  - 前景 `mac_scroll`（`vertical=-10`）：第一個可見行從 001 移到約 007：**PASS。**
  - 背景 `key_method=sky_key`（一般路徑，不是 window-numbered）：`mac_type_text` 的 6 個字元只出現一次；`mac_key` 的向下鍵與 `x` 各生效一次，`x` 落在第 2 行；前景未變：**PASS。**
  - 背景 `mac_mouse action=right_click method=mouse`：右鍵選單開啟：**PASS。**工具回報前景未變，但選單開著時前景 App 是文字編輯，取消選單後恢復。
  - 背景 `mac_mouse action=click method=sky_click`：回報已送出、結果未知；之後輸入的文字仍在文件開頭，表示游標沒有移到點擊處：**未見效果**（只試一次，原因未查）。`double_click` 未測。
  - 最前面的程式沒有 bundle ID 時，`sky_click` 不送出並回 `STALE_SCREENSHOT`。拒絕符合設計，但訊息要求重新截圖，照做也不會成功。
  - Stage Manager 把視窗縮在旁邊時，背景截圖以 `ACTION_UNSUPPORTED` 拒絕：**PASS。**
- **0.128.46／build 278 `sky_click` 實機紀錄（2026-12-25，已公證安裝，macOS 27.3，文字編輯的合成文件，每個動作只送一次；自製小視窗 App 全程在最前面）：**
  - `mac_mouse action=click method=sky_click` 點第 10 行尾端，接著以 `sky_key` 輸入的文字正好落在該處，前景未變：**PASS。**0.128.45 的同樣操作沒有效果。
  - `mac_computer_use action=double_click method=sky_click` 選取第 20 行被點的單字，前景未變：**PASS。**
  - 最前面的程式沒有 bundle ID 時，`mac_mouse method=sky_click` 不送出，回 `ACTION_UNSUPPORTED` 並說明原因：**PASS。**`sky_key` 與背景貼上的同一訊息未在實機測試。
  - 浮動視窗上的 `sky_click`：這一版未重測。
- **本次 window-numbered `sky_key` 實機驗收：NOT RUN。**只完成離線 policy component contract；沒有啟動 GUI、真實 App、MCP handler、CGEvent 或 SkyLight SPI，因此不能推論實際 window receiver 的送達結果。
- **本次背景 visual `mac_mouse` right-click 實機驗收：當時 NOT RUN；0.128.45 在文字編輯通過，見上。**本切片只驗證離線 policy component contract，沒有啟動 GUI、MCP handler、CGEvent 或真實 App，因此沒有實際 receiver delivery evidence。
- **本次 managed 背景 screenshot-bound `mac_mouse method=sky_click` click/double-click receiver acceptance：當時 NOT RUN（0.108.21/build 154）；0.128.45 單擊未見效果，0.128.46 修正後單擊與雙擊通過，見上。**本切片只涵蓋 explicit `method=sky_click`、`background:true` 與 `action=click`／`double_click`；在所有非變動事件準備後、消耗 screenshot token、啟用 temporary target focus 或送出事件前，要求精確 `[.observation, .backgroundInput]`，並核對原 screenshot/window、target/window PID/process-start/bundle identity，以及已知且非 target 的原 foreground。managed 撤權、policy unavailable 或 token/window/process/foreground mismatch 時必須零事件並保留 token；授權時各 action 都只消耗一次 token，click 送出一組、double-click 送出兩組既有 left down/up pairs，維持原 SkyLight focus restoration。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock 與 synthetic event counters；未呼叫 MCP handler、SkyLight SPI、CGEvent、GUI 或任何真實 App，因此沒有 receiver delivery evidence。
- **本次前景 `mac_scroll` receiver acceptance：當時 NOT RUN（0.108.22/build 155）；0.128.45 在文字編輯通過，見上。**只涵蓋一般前景 `mac_scroll` 的單一事件；完成原有 parse、target activation、focus／pointer 驗證及 scroll event 建立後、唯一 `event.post` 前，managed mode 重新載入正式 foreground route，要求精確 `[.foregroundInput]`，重新核對 target PID/process-start/bundle identity 及 Accessibility 確認的 frontmost receiver。撤權、policy unavailable、target identity mismatch 或 foreground 改變／不可確認時零 scroll event；允許時恰好一個既有 payload 的 scroll event。Legacy 保留原行為。離線合成 contract 使用正式 route mapping、policy store/enforcement、SharedLock 與 synthetic identity/event counter；沒有呼叫 MCP handler、CGEvent、GUI 或真實 App，因此沒有 receiver delivery evidence。
- **本次前景 screenshot-bound `mac_mouse` receiver acceptance：NOT RUN（0.108.24/build 157）。**只涵蓋一般 `background:false`、`method=auto` 的 `move`、`click`、`double_click`、`right_click` 與 `drag`；不涵蓋背景 AX／visual／SkyLight 路徑。事件 group 建立後、第一個 event post 前重新載入最新 policy，要求正式 route 精確為 `[.observation, .foregroundInput]`，重新驗證 target PID／process-start／bundle identity 及 Accessibility 確認的 frontmost receiver；managed 撤權、policy unavailable、target／foreground mismatch 或前景不可確認時零事件，legacy 維持既有行為。通過時保留原 group 事件數：move 1、click 2、double_click 4、right_click 2、drag 14；group 中不再檢查或切斷。離線 synthetic contract 使用正式 route mapping、policy store／enforcement、SharedLock 與 synthetic identity/event counter，沒有呼叫 MCP handler、CGEvent、GUI、截圖或真實 App。policy read 到第一個 event post 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed 前景 `mac_type_text` receiver acceptance：NOT RUN（0.108.25/build 158）。**只涵蓋一般 `background:false`、非 visual／SkyLight 的 clipboard paste route。暫存 clipboard 寫入前與暫存後、Command-V 前都重載正式 route `[.foregroundInput]`，並確認 operation-entry target 與 Accessibility 確認的前景 receiver PID、process-start、bundle identity 不變。managed 撤權、policy unavailable 或 target／foreground mismatch 時 Command-V event 數為零；暫存已寫入時僅在 change count 未變時還原原 clipboard，更新過的較新 clipboard 必須保留。授權時派送既有一組 Command-V down/up，pair 開始後不插入 policy check。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock、合成身份與 clipboard change count；沒有呼叫 MCP handler、NSPasteboard、CGEvent、GUI 或真實第三方 App。policy read 到 event post 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed `mac_prepare_web_accessibility` receiver acceptance：NOT RUN（0.108.26/build 159）。**只涵蓋命名 app 的兩個 AX flag setter 與隨後 tree。每個 setter 前重載正式 route `[.observation, .backgroundInput]`，比對 operation-entry 的 app PID、process-start、bundle identity；flag reads／readbacks、AXRole 與 tree 都要求目前 observation grant。撤權、unavailable 或 identity mismatch 阻止尚未執行的 setter；已成功 setter 保留 per-flag acknowledgement，不盲目 rollback。Observation grant 消失時不再送 AX read、不呼叫／回傳 tree，failure details 保留已知 partial acknowledgement；若 AXRole 尚未讀取則標示 not attempted，若後續 recheck 才拒絕則保留已讀 status/value。若 cancellation 發生在收到 setter accepted 後，錯誤會保留已知 acknowledgement 並標記 outcome unknown；accepted 不代表最終旗標效果已讀回確認，也不會 rollback。授權時仍保留既有兩個 setter 與成功結果；legacy 維持原行為。離線 synthetic contract 使用正式 route mapping、`AppAccessPolicyStore`／`AppAccessPolicyEnforcement`、`SharedLock` 與合成 process identities，涵蓋 entry grant 後撤權、第一 setter 後撤權、unavailable、PID／process-start／bundle mismatch、partial acknowledgement 及允許時兩個 setter；未呼叫 AX API、MCP handler、TCC、GUI 或真實 App。policy check 與 AX call 間仍有狹窄 race。本次 real-device／receiver acceptance：NOT RUN。
- **本次 screenshot-bound `mac_paste_file`／`mac_paste_clipboard` receiver acceptance：NOT RUN（0.127.1/build 225）。**只涵蓋共用 `pastePayload` 的一般背景貼上路徑。在暫存 payload 前與 Command-V 前各重新載入正式 route `[.observation, .backgroundInput]`，重驗 operation-entry screenshot ID、window ID/frame、target/window PID／process-start／bundle identity，以及截圖時 captured foreground 身分；managed 撤權、policy unavailable／downgrade、取消或 token/window/identity mismatch 時，Command-V event 為零且不重試。若暫存後遭拒，只有 change count 未變時才還原原 clipboard；較新的 change 保留。授權時維持單次 staging 和既有一組完整 down/up pair。離線 synthetic contract 使用正式 route mapping、policy store/enforcement、SharedLock 及合成身份／token／window/change count，沒有呼叫 NSPasteboard、CGEvent、MCP handler、GUI 或真實 App。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox `mac_browser_action` receiver acceptance：NOT RUN（0.108.28/build 161）。**只涵蓋這兩種 browser 的 managed action。Entry grant／identity check 通過後，bridge 前重新解析正式唯一 live browser identity（bundle ID、PID 與 process-start 秒／微秒），再重載 policy；final gate 要求 identity 與 entry resolution 完全相同、bundle 正確且目前 `[.observation, .backgroundInput]` grant 仍允許。revoke、unavailable、identity changed/missing/ambiguous/inactive/wrong bundle 時零 bridge request；允許時恰好一次。Safari 與其他 browser route 不在範圍。離線 contract 使用共用 pure refresh helper 和 synthetic process/policy states，沒有啟動 browser、extension、site、GUI 或 provider API。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox `mac_browser_download` receiver acceptance：NOT RUN（0.108.30/build 163）。**只涵蓋這兩種 browser 的 managed download。Entry grant 通過後、bridge 前重新解析相同的唯一 live browser identity（bundle ID、PID 與 process-start 秒／微秒），再重載 policy；final gate 只要求正式 route `[.backgroundInput]`。entry 後 revoke、unavailable 或 identity missing／ambiguous／inactive／weak／replaced 時零 bridge request，穩定 grant 時一次。Safari 仍回 unsupported；download status 仍是 observation-only，兩者都不走 fresh download helper。Synthetic contract 不啟動 browser、extension、網站、GUI 或 provider API。本次 real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox 唯讀 browser routes receiver acceptance：NOT RUN（0.108.31/build 164）。**涵蓋 `mac_browser_tabs`、`mac_browser_snapshot` 與 `mac_browser_download_status`。保留 entry observation grant check；Native Messaging bridge 前依序解析唯一 live bundle ID／PID／process-start 秒／微秒 identity，再讀 latest managed policy。只有 fresh identity 與 entry 相同且 observation grant 仍有效時一次 dispatch；revoke、policy unavailable／legacy、missing／ambiguous／weak／terminated／changed identity 時為零 dispatch。Safari 不在此 gate 範圍；browser response schemas 未變。Focused Swift enforcement 與 Python source-contract checks 使用 synthetic fixtures 並通過；本次沒有啟動 browser、extension、網站、GUI 或 provider API。Real-device／receiver acceptance：NOT RUN。
- **本次 managed Chrome／Firefox fresh browser gate policy downgrade receiver acceptance：NOT RUN（0.108.32/build 165）。**涵蓋 action、navigation、download 及唯讀 observation routes。入口 managed grant 與 identity 通過後，fresh helper 先重查唯一 live identity，再載入 latest policy；必須仍為 managed 且 grant 有效才 dispatch。latest policy 變成 legacy／unavailable 時 zero bridge dispatch；入口即為 legacy 的一般路徑維持原 gate。Swift synthetic enforcement 覆蓋 action／navigation／download downgrade，唯讀 routes 原已有 legacy downgrade case；Python source-contract 核對 shared managed-only helper 與 legacy fallback。Safari、browser、extension、website、GUI、provider/API 與 real-device receiver 均未執行；real-device／receiver acceptance：NOT RUN。


### SESSION-01：獨立工作階段、並行控制與可見提示

- **2026-12-26 兩個代理都用截圖輸入，修正後重測（已公證安裝的 0.128.61／build 293，macOS 27.3，兩個合成小程式 A、B）：PASS。**兩個代理都是 ChatGPT 的對話，各有自己的 0.128.61 Helper，全程用 `mac_computer_use` 背景輸入。
  - 每個代理各送 40 次、每次 100 個按鍵，同時進行約 3 分鐘，沒有任何一次回 `STALE_SCREENSHOT`、`BUSY` 或 `FOCUS_LOST`。
  - A 收到 4,000 個按鍵，全部來自代理 1；B 收到 4,000 個，全部來自代理 2。同時進行期間輪流 65 次，每次 100 個按鍵都沒有被另一方插入。A、B 都沒有變成前景 App。
  - 每次結果都標為 `OUTCOME_UNKNOWN`，這是既有設計：事件已送出，但沒有讀回效果。送達與否以接收端紀錄為準。
  - 未實測：前景操作，或輸入後前景 App 改變時，仍讓所有觀察失效。離線測試只涵蓋前景操作的範圍判斷。

- **2026-12-26 兩個有權限的代理同時輸入（已公證安裝的 0.128.60／build 292，macOS 27.3，兩個合成小程式 A、B）：PARTIAL。**代理 1 是 Claude 的連線（Helper 在 0.128.58 之前啟動，仍執行舊版程式），代理 2 是 ChatGPT 的連線（0.128.60）。都用背景輸入。
  - 不同 App：代理 1 連續輸入 A 時，代理 2 對 B 的輸入有兩次插在中間，代理 1 的下一次隨之延後（間隔由約 0.49 秒變為約 0.94 秒）。兩邊沒有同時送出，B 收到的 60 段全部完整，沒有送錯 App：PASS。
  - 同一 App 的同一個文字欄：代理 1 的 22 段與代理 2 的 11 段在同一段時間送入，其中兩次插在代理 1 的連續輸入之間。每一段都完整且順序正確，沒有遺失、重複或混字：PASS。前景 App 全程沒有改變。
  - 用截圖輸入：代理 1 對 A 輸入後，代理 2 在 B 的截圖兩次都回 `STALE_SCREENSHOT`，沒有送出。預定 15 次按鍵，到測試者按停止前只送出 1 次：FAIL。原因是背景的滑鼠與鍵盤輸入會作廢所有 App 的觀察，不只是目標 App。結果安全，但兩個代理會互相卡住。已在 0.128.61 修正並重測通過（見上）：背景輸入只作廢目標 App 的觀察；前景操作、無法確認唯一目標 App，或輸入後前景 App 改變時，仍作廢全部。

- **2026-12-25 兩個代理同時操作（已公證安裝的 0.128.55／build 287，macOS 27.3，兩個合成小程式 A、B）：PARTIAL。**第二個代理是 Claude 啟動的 Python 連線，沒有輔助使用權限，所以只負責截圖與等待；兩個代理都能輸入的情況沒有測。
  - 不同 App 可同時進行：第二個代理擷取 B 的 232 毫秒之中，第一個代理對 A 的按鈕動作在第 154 毫秒送達：PASS。
  - 同一 App 會排隊：兩者都指定 A 時，按鈕動作只送達一次，重疊的那次截圖花了 701 毫秒，平常約 230 毫秒：PASS（順序由時間推定）。
  - 第二個代理用第一個代理的 `screenshot_id` 點擊與放大，都回 `STALE_SCREENSHOT`，沒有送達：PASS。前景 App 全程沒有改變。
  - 第二個代理對 A 執行 `wait_region` 約 10 秒，期間第一個代理對 B 的寫入也要等它結束（約 9.7 秒）：FAIL。原因是等待期間持有整台 Mac 的輸入鎖。現在背景等待只占用它的目標 App；完整本機 CI 通過，**2026-12-25 以 0.128.56／build 288 複測 PASS：**第二個代理對 A 等待 10 秒期間，第一個代理寫入 B 約 0.16 秒完成並讀回確認；同時對 A 的按鈕動作排到等待結束後 0.05 秒才送達，只送達一次，前景 App 沒有改變。`background:false` 的等待與前景操作仍會占用整台 Mac。

- **支援範圍（2026-12-22）：**最低支援 Helper 為 0.108.56。更早的 Helper 操作後不會更新 generation，新 Helper 無法得知舊觀察已失效；這是支援界線，不是已修正的問題。更新 MacControl 後，目前版本的 Helper 會自行換版；驗收前以 `mac_status` 確認版本，只有仍在執行舊版時才重啟該客戶端。

- **狀態：PARTIAL LOCALLY（0.108.57/build 190；保留每 Helper 最多 6 個 computer-use token、60 秒及 384 MiB 上限與 Helper-local `mac_status` 摘要。新 Helper 對可證明的背景 AX／唯讀觀察／指定截圖使用 input shared flock + per-process exclusive flock；不同程序可並行，同程序不同視窗序列化。Helper-local 截圖 token 與 AX refs 綁定 global epoch 和 bundle ID／PID／process-start target generation；target/global mutation 在副作用前遞增 generation，舊戳記派送前拒絕。`mac_wait` 每次 AX poll 才短暫持有 target lease，鎖外等待。舊 Helper 的 exclusive input flock 仍互通，但舊版 mutation 不會遞增 generation，完整 stale-observation 保證需所有 client Helper 升級並重啟。前景、CGEvent／實體指標、剪貼簿、browser bridge、window/display、launch、recording、curtain、menu mutation 與未知路由保持 global exclusive。Focused scheduler／session／ref tests：PASS；雙 `MacControlMCPSession` synthetic stdio fixture 與提示 policy／store tests：PASS；host-permitted 完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh`：PASS（MCP protocol 47 passed／2 environment skips）。選單列橘點的實際可見性與清除時機、真實 App／receiver／real-device acceptance：**NOT RUN**。**對應功能計畫第 7 項。
- **環境與前置條件：**新增的本機 MCP 測試只啟動兩個 `MacControlMCPSession` 子程序與 Swift synthetic handler，使用合成值，不啟動 GUI fixture、真實 App、AX messaging 或 input。最後驗收仍需兩個隔離 MCP client、兩個獨立合成 App fixture、以及同一 App 內兩個共用鍵盤焦點的測試視窗；只用本機合成文字及 receiver 計數。
- **操作步驟：**本次離線測試使用 synthetic processes 與 fixture metadata，包含不同 target generation 並行、同程序跨 window 同鎖、舊 Helper exclusive flock 雙向阻擋但不發布 generation、global epoch 使所有 observation 過期、跨 process stale screenshot-token／AX-stamp 拒絕、cancel／timeout／child exit 釋鎖、PID reuse／bundle mismatch、corrupt／missing／unsafe metadata fail-closed，以及 `mac_wait` lock plan 不持有 call-wide lease。另以兩個 production `MacControlMCPSession` 子程序連線本機 Swift synthetic MCP fixture，通過不同 target 重疊、同程序不同 window 序列化、global exclusive 雙向排序、跨 client screenshot token／AX ref 拒絕、generation invalidation，以及同時存在的 call-scoped operation registration attribution 和正常／錯誤清理。fixture 使用 production scheduler、generation、token/ref registry 與 prompt IPC store，但不呼叫 MacControl MCP handler、AppKit presenter、AX messaging 或 receiver。不啟動 GUI、AX fixture app、TCC、第三方 App 或真實對話。Focused fixture compile/test 與 host-permitted 完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 均通過（MCP protocol 47 passed／2 environment skips）；GUI／real-device acceptance：NOT RUN。可見 receiver 操作、選單列指示器實際交付與輸入序列化仍須在最後階段使用隔離合成 App fixture 驗收。
- **通過／失敗判準：**registry 單元測試只判定本機 bounded token 子切片。完整驗收仍要求獨立視窗操作可並行且 receiver 內容分離；共享鍵盤焦點及全域桌面操作必須有序；跨 client token 不得接受；選單列橘點只表示至少一筆操作登記有效；選單內清理後的 client／target/location 詳情與登記一致，不建立桌面浮層或攔截輸入。單一 MCP 連線的請求仍序列化，不能據此宣稱連線內並行或第 7 項完成。
- **停止／安全條件：**不得以同一 MCP session 的順序測試宣稱工作階段隔離或並行驗收。提示意外取得焦點、跨視窗派送、receiver 計數不一致或前景／游標變更時立即停止；不將任何輸入送到真實 App。
- **證據欄位：**implementation status/build、匿名 client/session enum、fixture/window 隔離結果、dispatch／receiver 順序與計數、跨 client token 拒絕、提示可見／焦點／capture 排除布林值、foreground/pointer changed、cleanup。

**本次跨 Helper 選單列操作概覽（2026-12-16）：**`OperationPromptTests` 的合成暫存目錄測試覆蓋多 Helper 聚合、app-neutral runtime 路徑與 Application Support decoy 排除、最多 6 筆的顯示上限及 overflow count、60 秒 expiry、missing／corrupt registry fail-closed、逾期記錄唯讀保留、presentation 欄位不含 UUID／PID／window ID：PASS。`swiftc -frontend -parse` 檢查 App Swift sources：PASS。完整隔離快照 `scripts/ci.sh` 首次在 Codex sandbox 的 SwiftUI macro expansion 遇到 `sandbox_apply: Operation not permitted`；相同 toolchain 與專案路徑在 host-permitted context 重跑後，完整本機 CI：PASS，protocol tests 47 passed／2 environment skips。選單 GUI、真實 Helper／App、TCC 與 real-device acceptance：NOT RUN。

- **後續一般登入桌面的選單驗收：**以兩個隔離 synthetic Helper 在合成 fixture 執行操作，打開 MacControl.app 選單及按「Refresh Active Operations」；確認總數對應有效登記、最多顯示 6 筆且額外數量正確，每列僅顯示清理後 client 名稱、target app 名稱和背景／桌面位置。確認缺少／忙碌／損壞 registry 時是「無法讀取」，不顯示 0；UUID、PID、slot、window ID、路徑、refs、screenshot IDs 及 request content 不得出現。確認 MacControl.app 執行期間每 0.75 秒更新一次，選單開啟與手動刷新均能讀取當前登記。
- **測試資料邊界：**missing／corrupt registry 與 Application Support decoy 只以離線 synthetic temp-directory tests 驗證；不得破壞或修改登入使用者的 runtime registry 或任何 App 的 Application Support。

### PROMPT-01：操作狀態選單列指示

- **2026-12-25 多筆並行與中途結束（macOS 27.3，合成小程式；先以 0.128.55／build 287 測試，修正後以 0.128.56／build 288 複測）：PASS。**
  - 兩個代理同時操作時有 2 筆登記，一個結束後剩 1 筆，全部結束後立刻為 0；使用者看到橘點全程持續亮著：PASS。這次使用者沒有回報最後是否熄滅。
  - 代理正常離開時登記立刻清除：PASS。
  - 等待途中強制結束第二個代理的 Helper，登記至少再留 9 秒，最長會到 60 秒：FAIL。現在選單列讀取時會略過程序已不存在的登記，橘點會在下一次讀取（0.75 秒）時更新；完整本機 CI 通過，**2026-12-25 以 0.128.56／build 288 複測 PASS：**等待途中強制結束第二個代理的 Helper，登記檔 9 秒後仍在，但使用者看到橘點亮起後很快熄滅。
  - 選單列圖示太多時，圖示可能被 macOS 收到「«」後面，要先展開才看得到。

- **2026-12-25 重測（已公證安裝的 0.128.52／build 284，macOS 27.3，合成小程式）：PASS。**`mac_wait` 執行 12 秒期間，使用者在選單列看到橘點亮起，結束後熄滅。沒有計時，也沒有測多筆並行與中途結束。
- **2026-12-25 實機結果（0.128.51／build 283）：FAIL。**`mac_wait` 執行 8 秒期間，使用者在選單列看不到橘點。`MenuBarExtra` 的標籤以 `ZStack` 疊上圓點，但 macOS 只採用其中的單色圖示，圓點會被丟掉。0.128.52 改為把圖示與圓點畫成同一張影像，並以真的選單列按鈕加入自動測試。
- **狀態：0.128.16／build 248 已移除 Helper 浮層；nil-window 登記與退休合成測試、完整本機 CI：PASS。** Helper 只保留 owner-only active-operation 登記與 heartbeat。MacControl.app 既有選單列橘點讀取有效登記；仍有任一操作時維持亮起，最後一筆登記退休後熄滅。沒有 Helper-owned AppKit panel，因此此路徑不建立或遮住桌面視窗。
- **0.128.18／build 250 調整（本機 CI 通過，實機未驗收）：**每筆登記至少保留 1 秒，讓每 0.75 秒讀取一次的選單列能看到很短的操作；下一筆操作會取代上一筆，Helper 結束時立即移除。登記檔短暫忙碌時維持原本的橘點，連續 3 次讀不到才顯示「無法讀取」。因此最後一筆操作結束後，橘點應在約 2 秒內熄滅。
- **尚待的最後驗收：**在安全閒置、一般解鎖桌面上，用兩個隔離 synthetic MCP client／Helper 和合成 fixture app。確認第一筆長操作開始後，選單列橘點在有界時間內亮起；多筆登記並行時，只要仍有任一筆就維持亮起；正常完成、取消、錯誤回傳與 Helper 結束後，最後一筆退休時橘點熄滅。確認整段沒有浮層、前景 App／游標不變，且沒有 real app 或真實對話操作。
- **環境限制：**MacControl.app 必須在執行中才能顯示選單列橘點；Helper 仍會登記操作，但 app 未執行時沒有視覺圖示。實機桌面驗收須在 handoff resumed 後、由使用者確認閒置時執行。2026-12-22 檢查時 `mac_window list` 因 handoff paused 被拒絕，故沒有執行即時 GUI 驗收。
- **停止條件：**任何浮層重新出現、最後一筆操作結束超過 2 秒後橘點仍亮著、或前景／游標改變時停止；不操作 LINE／WeChat、真實訊息、檔案或使用者剪貼簿。

### CURTAIN-01：螢幕簾幕與控制交接

- **2026-12-26 錄影中要求簾幕（MacControl.app 0.128.61；Helper 在 0.128.54 之前啟動，macOS 27.3，單一顯示器）：PASS。**使用者允許整個螢幕後開始錄影，在錄影期間呼叫 `mac_curtain_enable`：回 `BUSY`、`delivered=false`，說明錄影進行中並建議等待或用 `mac_record_stop` 停止。簾幕狀態全程為 `off`（計時保護每 50 ms 讀一次，從未觸發）。錄影沒有中斷，提前停止後回傳可播放的檔案。拒絕來自 Helper 送出要求前的檢查；MacControl.app 自己的第二道檢查，以及由另一個客戶端錄影時的情形，未在實機觸發。
- **2026-12-25 步驟 1 與 2（已公證安裝的 0.128.52／build 284，macOS 27.3，鎖定選項關閉，使用者在 Mac 前）：PASS。**沒有準備 SSH，改用計時保護（簾幕開著滿 60 秒就結束 MacControl.app），沒有觸發。
  - 使用者剛按過按鍵時呼叫 `mac_curtain_enable`，回 `BUSY`，沒有變黑；約 33 秒沒有本機操作後才成功。
  - 步驟 1：回報 `active`，控制權仍在代理；約 5 秒後按 Control-Command-B，約 0.2 秒恢復為 `off`，控制權轉給使用者。
  - 步驟 2：開啟約 4 秒後，本機操作使代理暫停、簾幕維持開啟；再過約 17 秒按快捷鍵，恢復為 `off`，控制權仍在使用者。請使用者做的是移動滑鼠；紀錄不分輸入種類。
- **狀態：0.128.18／build 250 本機 CI 通過（2026-12-22）；簾幕與交接的協調沒有自動測試。實機驗收 PASS：步驟 0（0.128.49）、1 與 2（0.128.52）、3、4。**對應功能計畫第 5、7 項。
- **2026-12-25 新快捷鍵與步驟 4（已公證安裝的 0.128.47／build 279）：**使用者在 Mac 前操作；除步驟 0 外，代理已暫停。沒有準備 SSH，改用計時保護（未鎖定時，簾幕開著滿 2 分鐘就結束 MacControl.app）。結果取自 App 紀錄與簾幕狀態。
  - Control-Command-B 開啟簾幕，再按一次恢復畫面：**PASS。**使用者回報好按。
  - 步驟 4：鎖定選項開啟時，簾幕期間有本機輸入，Mac 鎖定；使用者解鎖後狀態為 `off`，控制權仍在使用者：**PASS。**紀錄不分鍵盤或滑鼠。
  - 關閉鎖定選項後，以快捷鍵開啟簾幕，再按住 Esc 恢復：**PASS。**
  - 第一次開啟後兩分鐘內沒有第二次快捷鍵的紀錄，計時保護結束 MacControl.app。重開後 App 恢復為簾幕開啟的狀態，按快捷鍵後變為 `off`：**PASS。**
  - 步驟 0，開啟：代理控制期間按快捷鍵開啟簾幕，控制權仍在代理，並以背景 AX 改寫一份合成文字編輯文件，回報 `delivered` 與 `verified`，前景未變：**PASS。**
  - 步驟 0，恢復：約 25 秒後再按快捷鍵，畫面恢復，但控制權仍在代理，沒有轉給使用者：**FAIL。**App 每 0.25 秒檢查一次本機輸入，快速按放時簾幕已先關閉，該次輸入不再暫停全部代理。0.128.48 改為恢復畫面時直接暫停。
  - 步驟 0 重測（已公證安裝的 0.128.48／build 280，2026-12-25，兩次）：簾幕開啟後 0.9 秒與 0.4 秒代理就暫停，恢復畫面時早已暫停：**FAIL。**第二次另記了輸入種類與時間（不記按鍵），期間只有快捷鍵本身，沒有觸控板或滑鼠。原因是 macOS 以 0.5 秒為單位回報輸入時間，放開快捷鍵的紀錄較晚出現，被當成新的輸入。因此 0.128.48 的「恢復畫面時暫停」還沒有測到。0.128.49 已修正，見下。
  - 步驟 0 重測（已公證安裝的 0.128.49／build 281，2026-12-25，兩輪，一輪正常按、一輪快速按放）：簾幕開啟後代理分別維持控制 14 秒與 11 秒，沒有提早暫停；以快捷鍵恢復畫面時代理隨即暫停，狀態為 `off`：**PASS。**這次沒有重做合成 AX 操作，該項在 0.128.47 通過。
- **2026-12-22 步驟 3（已安裝的 0.128.18／build 250）：**控制權在使用者時呼叫一次 `mac_curtain_enable`，10.1 秒後以 `SETUP_PROBLEM`、`delivered=false` 拒絕；其間每 0.5 秒讀取的簾幕狀態共 60 次，都是 `off`。操作者不在場且沒有 SSH，經使用者同意改用計時保護（45 秒後簾幕不是 `off` 就結束 MacControl.app）；它沒有觸發，因此未驗證能否恢復黑屏。
- **修正的問題：**`mac_curtain_enable` 原本在整次呼叫期間持有輸入鎖，MacControl.app 因此無法取得同一個鎖來覆蓋螢幕，請求必定逾時。使用者接手控制時，App 會一直持有輸入鎖，所以簾幕也無法移除；開著「有人使用時鎖定 Mac」時，解鎖後同樣無法恢復畫面。
- **環境與前置條件：**ACC-PRE-01 通過；App 與 Helper 皆為 0.128.18 以上，所有 MCP 客戶端已重啟；沒有錄影進行中。操作者在 Mac 前，並已準備另一台裝置可用 SSH 登入，以便畫面無法恢復時結束 MacControl.app。
- **操作步驟：**
  0. 控制權在代理時按 Control-Command-B 開啟簾幕，放開按鍵且不碰滑鼠，等待 5 秒。確認控制權仍在代理，且能送出一次合成 AX 操作；再按一次恢復畫面，確認此時控制權轉給使用者。交還控制權後再繼續。
  1. 控制權在代理時呼叫一次 `mac_curtain_enable`，確認回報 `active`，再按 Control-Command-B 恢復。
  2. 再次開啟簾幕，先移動實體滑鼠觸發自動暫停，等待 16 秒，再按快捷鍵恢復。
  3. 控制權仍在使用者時呼叫 `mac_curtain_enable`，確認被拒絕且畫面沒有被覆蓋。
  4. 開啟「有人使用時鎖定 Mac」並開啟簾幕，移動滑鼠使 Mac 鎖定，由使用者解鎖。
- **通過／失敗判準：**步驟 0 開啟簾幕後沒有暫停代理，恢復時才暫停；步驟 1、2、4 的畫面都恢復且狀態為 `off`；步驟 2、4 恢復後控制權仍在使用者。任何一步進入 `fault` 或畫面保持全黑即為 `FAIL`。
- **停止條件：**畫面未在 10 秒內恢復時不再送出任何工具呼叫，由操作者從另一台裝置結束 MacControl.app。
- **證據欄位：**各步驟的 curtain state、是否 `fault`、恢復耗時、交接狀態、App／Helper 版本。

### VIS-01：標記截圖、人工選點與一次性 token

- **拖曳穿過徽章（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：PASS。**拖曳路徑碰到編號徽章時回 `ACTION_UNSUPPORTED`，接收端沒有任何事件；不碰徽章的對照拖曳收到按下 1 次、拖曳 12 次、放開 1 次。由對話直接呼叫工具，未使用案例的 runner。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS（未測拖曳穿過徽章）。**五個候選的編號、徽章與文字範圍對應正確；點徽章在送出前被拒絕，且同一張截圖隨即失效；重用舊截圖被拒絕，接收端次數不變。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：synthetic receiver runner 與 metadata contract 完成；GUI acceptance NOT RUN。**入口：[`tests/test_visual_candidate_gui.py`](../tests/test_visual_candidate_gui.py)。執行需明確聲明閒置桌面：`MACCONTROL_RUN_VISUAL_CANDIDATE_GUI=1 MACCONTROL_VISUAL_CANDIDATE_USER_IDLE=1 MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" python3 -B tests/test_visual_candidate_gui.py`。預設 local CI 不啟動 GUI。
- **環境與前置條件：**使用背景 AppKit fixture 的唯一色塊／button，取得完整新背景截圖；不在 LINE／WeChat 做此案。
- **操作步驟：**runner 用 `mac_screenshot_markup` 設定 `include_ocr_candidates:true` 和 `number_ocr_candidates:true` 取得含本機 OCR candidate 徽章的完整標記圖，核對同一 `screenshot_id` 下唯一的 `CLICK TARGET` candidate、index、OCR bounds 和 `marker_bounds`。嘗試在徽章像素 click 並拖曳穿過徽章，確認都在 dispatch 前拒絕且 receiver 計數不變；再只用同一張 image 的 OCR bounds 中心與 screenshot ID 點選合成目標，取新圖並核對 receiver marker。最後重用舊 screenshot ID，確認拒絕且不增加計數。局部放大與人工選點仍可在後續 GUI acceptance 補驗。
- **通過／失敗判準：**徽章與 candidate 編號／邊界正確對應；徽章輸入及遮蔽區 input 都在 dispatch 前拒絕；命中唯一 synthetic target、receiver click 計數恰為 1，後續使用舊 ID 被拒絕。OCR candidate 本身不被當作輸入授權。縮圖、遮蔽區、徽章、候選歧義及不一致座標均不得 dispatch；任一徽章無法安全放置時呼叫 fail closed 且不發出新可用 token。
- **停止／安全條件：**選點前後視窗、前景、尺寸或幾何變更即停止並重新觀察；不可拿 display 座標當 window 座標。
- **證據欄位：**capture method／尺寸／coordinate-space、candidate count bucket、人工選定布林值、index／marker_bounds 對應布林值、badge click／drag refusal、receiver click count、stale-token rejection、foreground/pointer changed。

### VIS-02：以 OCR 候選索引執行背景單擊

- **其餘無效參數（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**索引 0 與 101 被客戶端的參數檢查擋下，沒有到達 MacControl；索引與 x／y 並用、搭配 `double_click` 都回 `INVALID_ARGS`。小程式沒有收到任何事件。被拒絕的呼叫也會讓該截圖失效，需要重新截圖。小數與布林索引未測。
- **負向參數（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：部分 PASS。**`number_ocr_candidates` 搭配 `ocr:false`，以及超出影像的遮罩，都回 `INVALID_ARGS`，沒有產生截圖。索引 0、101 或與 x／y 並用等參數未在實機測試。由對話直接呼叫工具，未使用案例的 runner。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS（未測全部負向參數）。**只傳 `ocr_candidate_index` 的 `method=mouse` 點擊恰好送達一次，標籤變為 `CLICK RECEIVED`；重新截圖後以 `method=auto` 再點一次，實際走滑鼠路徑，也恰好一次；前景與游標未變。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：synthetic receiver runner 與 route contract 完成；GUI acceptance NOT RUN。**入口：[`tests/test_visual_candidate_gui.py`](../tests/test_visual_candidate_gui.py)，與 VIS-01 共用明確 opt-in 命令：`MACCONTROL_RUN_VISUAL_CANDIDATE_GUI=1 MACCONTROL_VISUAL_CANDIDATE_USER_IDLE=1 MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" python3 -B tests/test_visual_candidate_gui.py`。預設 local CI 不啟動 GUI。
- **環境與前置條件：**使用專案的背景 AppKit fixture，其可點擊合成目標內含 `CLICK TARGET` 與狀態文字；接收端只記錄 click 次數和固定 marker，不記文字或座標。解鎖桌面，確認 Accessibility、Screen Recording 及必要 event-post 權限已由操作者預先授予；測試不修改權限，也不使用 LINE／WeChat 或真實對話。
- **操作步驟：**先確認另一個已知 App 在前景，以 `background:true` 呼叫 `mac_screenshot_markup`，設定 `include_ocr_candidates:true`、`number_ocr_candidates:true` 和 `ocr:true`。核對畫面徽章與候選 index，選定落在合成目標原始 OCR bounds 中心的候選。runner 先用一張新截圖和 `method=mouse` 只傳 `ocr_candidate_index`、不傳 x/y，確認 receiver 收到一次 click；目標標籤隨後由 `CLICK TARGET` 變為 `CLICK RECEIVED`。runner 必須再取一張新截圖並從新候選中重新解析 `CLICK RECEIVED`，以 `method=auto` 點擊一次並記錄實際 AXPress／滑鼠路由。另以已被替換的舊 screenshot ID 呼叫一次，確認在事件派送前拒絕、receiver 計數不變。未編號索引、0／小數／布林索引、座標欄位衝突、非 click action、`background:false`、`sky_click` 和可合成的受保護中心點由離線 resolver／schema contracts 覆蓋；production GUI 的完整負向案例仍待最後驗收。
- **通過／失敗判準：**`method=mouse` 的事件位置必須對應 OCR 原 bounds 中心而非徽章；`method=auto` 只要求成功點擊合成按鈕，並依實際路由記錄 AXPress 或滑鼠結果，不要求 AXPress 回報滑鼠座標。兩種 method 的 receiver click 計數各恰為 1，輸入後舊 ID 必須拒絕。負向案例均在 AX／滑鼠事件送達前拒絕，receiver 計數維持 0。記錄前景與實體游標是否改變；MacControl 不得主動啟用目標 App 或移動實體游標。若 fixture 自行切到前景，停止後續輸入並將該次標為 App 行為，不視為背景未切換證據。不得盲目重試 outcome unknown。
- **停止／安全條件：**視窗程序／window ID／幾何、前景基線或截圖尺寸改變時立即停止並重新觀察；任何拒絕案例若 receiver 計數增加、游標移動或輸入結果不明，停止整組測試，不再嘗試相同動作。全程不使用顯示器座標、真實 App 或真實使用者內容。
- **證據欄位：**OS／fixture／server 版本、capture method／尺寸、候選數量 bucket、index-to-bounds-center 布林值、`mouse`／`auto` 固定結果 enum、receiver click counts、拒絕案例 enum、舊 ID 拒絕布林值、foreground／pointer changed、cleanup 結果。不得保存截圖、OCR 文字、實際 index、bounds、screenshot ID、PID 或 window ID。

### REGION-01：合成區域文字／像素差異與有界等待

- **重跑（2026-12-26，專案自己的 0.128.66 建置，未公證，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**動畫不停時，在 1.6 秒期限有界停止，沒有發出新的截圖 ID。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**動畫持續時不回報穩定，3 秒後出現 `READY TEXT` 才成功；動畫不停時在 2 秒期限回 `TIMEOUT`，沒有發出新截圖 ID；區域外的動畫不影響結果。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：BLOCKED（GUI fixture 曾在進入 wait 前因遮擋／尺寸無法證明而安全 SKIP）；本次結果：SAFE SKIP（2026-12-18；MCP 子程序無法確認桌面解鎖）。**入口：[`tests/test_region_wait_gui.py`](../tests/test_region_wait_gui.py)。
- **環境與前置條件：**解鎖、閒置桌面及已授權的同登入 session server；合成 RegionWait fixture 完全位於指定 anchor window 之下且 WindowServer 能確認 z-order。
- **操作步驟：**依 runner 說明設定 `MACCONTROL_RUN_REGION_WAIT_GUI=1`、`MACCONTROL_REGION_WAIT_USER_IDLE=1` 和 `MAC_CONTROL_SERVER`。執行固定動畫停止、延遲出現測試文字與 timeout 情境；只觀察，不送鍵鼠事件。
- **本次 fixture 嘗試（2026-12-18）：**執行上述兩個 opt-in 和 repo 既有 `.build/mac-control-mcp`。runner 編譯並建立唯一暫存 fixture bundle 後，該 MCP session 的 `mac_status` 未回報 `screen_locked=false`，因此在 fixture 註冊／啟動及任何 observation 前安全 `SKIP`；暫存 bundle 已由 runner 清理。沒有截圖、輸入、TCC／權限變更或使用者視窗操作。這是本機 MCP 子程序無法證明桌面狀態的環境 blocker；REGION-01 live acceptance 仍 BLOCKED。
- **通過／失敗判準：**文字／pixel evidence 只在指定 ROI 穩定後出現，期限及觀察上限有效；逾時回固定原因且不發新 screenshot ID。像素外區域動畫不影響 ROI 結果。
- **停止／安全條件：**anchor、尺寸、遮擋關係、前景 PID 或游標任一不穩，開始等待前即 skip。不得移動使用者視窗來滿足 fixture 幾何。
- **證據欄位：**OS/server/fixture、preflight geometry/z-order 布林值、capture size、observation count bucket、stop reason、是否發新 token、foreground/pointer changed。

### REGION-02：`wait_region` 分離變更區域清單

- **重跑（2026-12-26，專案自己的 0.128.66 建置，未公證，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**恰好兩個區域，像素數 441＋473，總數 915；差的 1 個像素是截圖縮放在邊緣留下的，測試現在容許這種碎片。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**恰好回報兩個區域，順序由上到下；像素數 1066＋1662＝2728，與總數相符，聯集範圍一致，`regions_truncated=false`。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：READY FOR FUTURE OPT-IN；本次結果：NOT RUN（本次未開啟 GUI）。**入口：[`tests/test_region_wait_gui.py`](../tests/test_region_wait_gui.py) 的 opt-in acceptance。此項延伸 REGION-01，不代表該案例的其他驗收已通過。
- **環境與前置條件：**解鎖且有人看顧的閒置桌面、已具備權限的同登入 session server，以及可完整遮在當前 anchor 視窗下的合成 RegionWait fixture。桌面、前景 PID、游標、anchor／fixture 幾何與 z-order 都必須由既有 preflight 證明；不可為測試移動使用者視窗、變更權限或開啟權限提示。
- **操作步驟：**使用 REGION-01 所列的三個 opt-in 環境旗標及本機 `.build/mac-control-mcp`。runner 對 fixture 的 patch-free `regions-baseline` 狀態取一張截圖，再以該新 ID 只呼叫一次 `wait_region`，設定 `include_pixel_diff: true`、`require_change: true` 與 `TARGET_REGION`；fixture 透過私有控制檔延遲切換為兩個分離色塊，同時持續繪製 ROI 外動畫。只讀取觀察結果，不送鍵盤、滑鼠或 HID 輸入。
- **通過／失敗判準：**成功結果必須包含恰好兩個 8 連通變更區域，順序由上到下、再由左到右；每個半開 bounds 都為正尺寸、位於請求 ROI 內、彼此不重疊；兩個正的 changed-pixel count 相加等於 aggregate count，aggregate bounds 等於兩區域 bounds 的 union，且 `regions_truncated` 為 `false`。成功 token 應是新 ID；若等待失敗，error 與 content 不得帶新 screenshot token 或 image，runner 不重試且不聲稱已有新 token。
- **停止／安全條件：**preflight 無法證明桌面閒置、anchor、遮擋、尺寸、z-order、前景或游標維持不變時，在呼叫 wait 前安全 skip；執行中出現變更、權限提示、非預期輸入或 fixture cleanup 失敗即停止並記錄固定原因。第一次 changed-region wait 發生錯誤後不得再呼叫一次來取得較佳結果。
- **允許證據：**OS／server／fixture 版本、`include_pixel_diff` 布林值、合成資料的區域數與順序、半開 bounds、像素數和 aggregate 對應布林值、`regions_truncated`、fixture tick delta、耗時、token 新舊布林值、錯誤碼與 retry count。不得保存或附上 screenshot ID、原始截圖、OCR／使用者文字、PID／window ID、前景 App 名稱或其他使用者資料。

### DIAG-01：能力與狀態診斷不觸發權限提示

- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：外掛回應 PASS（Chrome 159、Firefox 162）。**連線前回報 `no_connected_peer`，連線後以 `probe_browser_extensions:true` 探測都回報 `responding`。
- **最近實機結果（2026-12-24，macOS 27.3，已安裝的 0.128.38／build 270）：唯讀診斷 PASS；權限提示未以畫面確認。**由對話直接呼叫 `mac_status` 與 `mac_diagnostics`。狀態只使用固定值，未知項目維持 unknown；三個瀏覽器都回報未探測 extension，沒有送出探測。已安裝的 Helper 版本與執行中版本一致。工具結果沒有回報權限提示，但操作者沒有另外查看畫面。
- **狀態：READY；瀏覽器 extension 回應：已實機通過。**
- **環境與前置條件：**一般本機登入桌面；可以使用 `mac_status`／`mac_diagnostics` 唯讀路徑。只觀察當前既有設定，不刻意製造缺權限情境。
- **操作步驟：**呼叫 `mac_status` 和 `mac_diagnostics`，檢查目前 TCC、擷取元件及 extension 登記狀態；不要呼叫擷取、輸入、Safari extension 或請求權限的工具。若該機原本就缺少權限，只確認診斷如實回報，不嘗試實際操作。
- **通過／失敗判準：**回報只使用 schema 的固定狀態／原因 enum；狀態未知時保持 unknown；不打開權限提示、不建立 extension 連線。Safari 登記狀態不得解讀成可達或已連線。
- **停止／安全條件：**任何權限 prompt 出現即取消並記 `FAIL: unexpected_prompt`；不得選取「允許」或變更設定。
- **證據欄位：**OS/server 版本、diagnostic fields 的固定 enum／布林值、prompt_count、extension_request_count、敏感欄位輸出檢查。
- **2026-12-21 sandboxed DIAG-01 synthetic bridge runner：**外層 MacControl `mac_status` 回報桌面解鎖、Curtain off、display／Accessibility／Screen Recording 可用，WeChat 在前景。執行 `python3 -B tests/test_browser_diagnostics_bridge_integration.py .build/mac-control-mcp` 時，repo-built child server 的唯讀 `mac_curtain_status` 回報 `state=fault`、`native_screen_locked=true`、`display_count=0`；runner 因此安全 `SKIP`，exit 0，未進入 `tools/list`／`mac_diagnostics`，未連接合成 Chrome／Firefox peer。沒有操作 WeChat、啟動瀏覽器或變更設定。child server 與外層 desktop preflight 不一致仍為 environment known issue；DIAG-01 request／response acceptance 維持 **NOT RUN**。

## AX 文字、選單與檔案對話框

### AX-TEXT-01：合成文字編輯器精確選取範圍／游標位置

- **重跑（2026-12-26，專案自己的 0.128.66 建置，未公證，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**
- **組合字（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：PASS。**欄位含兩個 `x`＋U+0302；以前文指定第二個，選取為 UTF-16 (8, 2)，與接收端一致，內容不變。只選 `x` 會切開組合字，回 `INVALID_ARGS`；沒有前後文時因重複而拒絕。由對話直接呼叫工具，未使用案例的 runner。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS（組合字未測）。**含 emoji 的文字中，第二個「目標句」選取為 UTF-16 (16, 3)，游標放在其前方為 (16, 0)，與接收端一致；沒有前後文時因重複而拒絕。原本含組合字的欄位因操作端只能送出單一字元形式，精確比對後拒絕，沒有改變選取。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：NOT RUN（live receiver acceptance 尚未執行）。**runner 有 guarded exact-path fallback：只有 `mac_launch_app` 明確回 `APP_NOT_FOUND` 且 `delivered:false`，並確認桌面、前景、游標與唯一 UUID fixture path 均未變時，才用 `/usr/bin/open -g -n` 啟動一次。使用 fallback 時不代表 `mac_launch_app` cold launch／reuse 已驗收。入口：[`tests/test_ax_text_selection_gui.py`](../tests/test_ax_text_selection_gui.py)。
- **環境與前置條件：**閒置、解鎖桌面；已授權 Accessibility；server 與 fixture 必須處於同一登入 session；合成編輯器含兩處相同短句、繁中、組合字與 emoji；焦點由 fixture 自行設定並確認。
- **操作步驟：**依檔頭 opt-in flags 執行 `MACCONTROL_RUN_AX_TEXT_SELECTION_GUI=1 MACCONTROL_AX_TEXT_SELECTION_USER_IDLE=1 MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" python3 -B tests/test_ax_text_selection_gui.py`。僅操作合成欄位，選取第二個完全相同的目標範圍，再把游標放在指定 UTF-16 邊界。
- **通過／失敗判準：**receiver 確認選取 range 及前後原文，範圍不以 UTF-8 byte 或 Unicode scalar 誤算；沒有輸入或欄位值變化。無法證明目前 focused ref／tree 完整時 `SKIP`。
- **停止／安全條件：**不嘗試把背景欄位聚焦；只有精確 `APP_NOT_FOUND` + `delivered:false` 才可走一次 validated exact-path fallback。unknown delivery、已有 fixture process、身分／前景／游標改變或 fallback 結果不明時停止，不再啟動、重註冊或 reset Launch Services database。
- **證據欄位：**OS/server/fixture 版本、UTF-16 expected/actual range match 布林值、focused ref matched、field changed、cleanup／foreground／pointer state、skip reason。
- **2026-12-21 sandboxed AX-TEXT-01 opt-in：**執行 `MACCONTROL_RUN_AX_TEXT_SELECTION_GUI=1 MACCONTROL_AX_TEXT_SELECTION_USER_IDLE=1 MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" python3 -B tests/test_ax_text_selection_gui.py`。24 項測試中 23 項通過；live case 因 runner 所連 MCP session 的 `mac_status` 未能確認桌面已解鎖而安全 skip。停止點在 UUID fixture app 建置、Launch Services 註冊、啟動與 `mac_ax_select_text` 呼叫之前；沒有對編輯器輸入。合成 receiver acceptance 仍為 **NOT RUN**，本機 server 的 desktop preflight 與外層 MacControl 狀態不一致列為 environment known issue。

### MENU-01：唯讀 `File → Export` 完整 menu path

- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**背景讀取 `File → Export` 與 `File → More → Recent` 都得到唯一完整路徑，沒有送出 AXPress，前景未變。先前讀不到閉合選單是舊 fixture 的問題。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：direct-AX fixture 執行完成，但未證明 positive menu path；production MCP／mutation acceptance 仍是 fixture known issue。**`.regular` 背景 fixture 可讀到 `AXMenuBar`，但閉合 `File` 子選單不在 AX tree，production resolver 依設計 fail closed；`mac_menu_resolve` MCP assertion 因此前置條件不足而安全 skipped。明確 opt-in 的 mutation fixture 未能確認成為前景，在任何 menu AXPress 前中止。production AX/MCP acceptance：NOT RUN。入口：[`tests/test_menu_path_ax_integration.py`](../tests/test_menu_path_ax_integration.py)、[`tests/MenuPathAXIntegration.swift`](../tests/MenuPathAXIntegration.swift)。
- **2026-12-21 opt-in 一般 `.regular` fixture 重試：**fresh MacControl `mac_status` 前後均回報桌面解鎖、Curtain off、display／Accessibility／Screen Recording 可用，iTerm2 維持前景。使用既有 repo build outputs `.build/menu-path-ax-integration` 與 sibling `.build/mac-control-mcp`，沒有覆寫 build artifacts；執行 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1` 的 read-only runner 後，runner 以 `SKIP: the desktop state is not safe for the local fixture; no child was started or settings changed.` 結束。它在 fixture child 建立／啟動、AX read 或 `mac_menu_resolve` 前停止，沒有改 TCC／設定或送出任何 menu action。外層與 runner preflight 不一致仍是 environment known issue；production AX/MCP acceptance 維持 **NOT RUN**。同日 `tests/test_menu_path_ax_integration_runner.py` 14/14 通過，既有 `MenuPathAppKitIntegration` 通過；兩者不代表 live production resolver acceptance。
- **一般 NSMenu production result-mapping fixture（0.116.2/build 205；2026-12-17）：**預設 `scripts/ci.sh` 執行的 `MenuPathAppKitIntegration` 使用本機 in-memory `NSMenu` 與 test-side AX reader adapter，呼叫 production `MenuPathResolver` 及 production `MenuPathToolResultMapping`。它核對精確 `File → Export` component／role／ref 和 summary、唯讀預設、逐層展開 attempts／acknowledgements、leaf attempt／acknowledgement 但不宣稱 effect 已驗證，以及 duplicate `Export` 時 ambiguity 與零 target/action effect。這不啟動 `.app`、GUI、Accessibility API、TCC 或 MCP server；不證明 production AX reader 或 `mac_menu_resolve` live handler。只有離線 fixture 驗證，不改變 MENU-01 live AX/MCP 狀態。
- **本機 background visual fallback handoff contract（2026-12-17）：**固定 `fallback: computer_use_visual` 與 `fallback_guidance` 只在 structural `ACTION_UNSUPPORTED` resolution failure 且 submenu／target AXPress attempts 均為零時出現在 error JSON。初始 AXMenuBar attribute 的 conclusive no-value／unsupported 結果屬於 structural absence；解析開始後同一 attribute 消失則為 stale，不提供 fallback。合成測試涵蓋 no-match、children incomplete、ambiguous path、submenu-not-openable、AXMenuBar absence classification，以及非 unsupported code、stale／duplicate identity、cancel／timeout、已嘗試 submenu press 或 target press 的拒絕。固定 handoff 要求 caller 對同一 app 以 `mac_computer_use`、`background:true` 取得新 screenshot 並先檢視；若 menu/target 未明確可見則停止、不送 input。任何下一步須 caller 明確授權並保持 `open_submenus`／`press_target` 範圍；每個新 `screenshot_id` 只做一個 action，檢視結果後才可考慮下一步；任何先前 AXPress attempted／outcome unknown 一律只檢視、不重試。`MenuPathTests`、`MenuPathAppKitIntegration`、`FailureTests`、production server compile 與本機 `tools/list` schema/wording smoke：PASS；完整 local `scripts/ci.sh` 最終 host-permitted rerun 通過，`test_13_menu_resolve_defaults_read_only_and_opt_in_opens_only_submenus` PASS。另一次 targeted protocol 呼叫因 fixture MCP preflight 回報 locked/display unavailable/Curtain fault 而在測試 body 前安全 SKIP，沒有呼叫 `mac_menu_resolve`。這是 local synthetic policy/error-serialization/protocol contract only；production AX/MCP 和 live UI acceptance：NOT RUN。
- **本機 read-only `.regular` GUI fixture retry（2026-12-17）：**外層 host `mac_status` 顯示螢幕解鎖、Curtain off、display 可用；但 runner 連接的 fixture MCP server preflight 回報 locked／display unavailable／Curtain fault，因此安全 SKIP，未送出 menu action、未變更權限設定。這是 fixture/server environment known issue；完整 production AX/MCP 與 live UI acceptance 仍為 NOT RUN。
- **本機登入 session preflight follow-up（2026-12-18）：**使用者確認閒置後重試 opt-in read-only runner；當時外層 MacControl service 顯示 Accessibility／Screen Recording 可用、桌面解鎖、Curtain off，但 repo-built MCP child 的唯讀 `mac_status` 明確回報 `No macOS login session is available to this process. Run the MCP host in a logged-in desktop session.`、display unavailable 與兩項 permission false。runner 在啟動 AppKit fixture child 或執行 menu action 前安全 SKIP，沒有 TCC prompt 或設定變更。這確認 blocker 是該 MCP child 的 login-session context，不是 resolver assertion；需要在可取得登入桌面 session 的本機 host 再驗收。
- **本機 direct-AX preflight retry（2026-12-18）：**重新以目前 `main` 的 `MenuPath.swift` 和 fixture source 編譯，將 binary 放在沒有 sibling MCP server 的唯一 `.build` 子目錄，並以已確認閒置的 opt-in 執行唯讀 runner。runner 走 direct-AX 路徑後回安全 `SKIP`：fixture process 自己沒有 Accessibility trust，故在啟動 AppKit child、讀取 AXMenuBar 或呼叫 resolver 前停止；沒有觸發權限提示、修改 TCC／sandbox 或改動前景 App。這與 repo MCP child 缺登入 session 是不同的環境 blocker；本次沒有 production resolver assertion。
- **本機 direct-AX fixture 重試（2026-12-18）：**以目前 `main` source 在唯一 `/private/tmp` 目錄重新編譯，opt-in runner 因 fixture process 缺少 Accessibility trust，在啟動 child 前安全 `SKIP`；MacControl service 的 `mac_status` 仍回報 Accessibility／Screen Recording 可用、桌面解鎖及 Curtain off。未要求或變更 TCC。額外的啟動探測只嘗試啟動合成 `.regular` fixture child，child 在 readiness 前以 SIGABRT 結束，沒有讀取 AX 或呼叫 menu resolver；唯一暫存 app bundle 已移除。測後 `mac_status` 顯示前景狀態與測前不同，無法判斷是使用者操作或 fixture 啟動所致，因此立即停止且沒有嘗試切換或恢復前景。這些結果不構成 production resolver 的 pass/fail；MENU-01 維持 known issue。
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

- **2026-12-18 一般 `.regular` read-only GUI fixture 嘗試：**在新建 `/private/tmp` checkout 執行完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh`；sandbox 執行在 SwiftUI macro server malformed response 失敗，遵守專案規則以同一 Xcode toolchain／checkout 做一次 host-permitted 重跑，exit 0。之後只在 sandbox 執行 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1 python3 -B tests/test_menu_path_ax_integration.py .build/menu-path-ax-integration`，未啟用 mutation。runner 在啟動 fixture child 前安全 SKIP。直接查詢隔離 checkout 的本機 `mac-control-mcp` 可確認原因：它回報 `screen_locked=true`、`curtain_state=fault`、`display_available=false`、`accessibility=false`、`screen_recording=false`，理由是 `No macOS login session is available to this process.`；同時外層 MacControl `mac_status` 回報桌面已解鎖、Curtain off、display／Accessibility／Screen Recording 可用。沒有啟動 AppKit child、取得 AXMenuBar、呼叫 `mac_menu_resolve`、讀取 AX menu 或送出 AXPress；runner 確認 server 收尾並清除暫存 `.app`，沒有改權限／TCC／sandbox，前景仍為 Claude。本次沒有以 host execution 繞過 GUI runner 的 sandbox，因此 MENU-01 production AX/MCP acceptance 維持 NOT RUN；隔離 subprocess 無登入桌面 session 列為 environment known issue。
- **2026-12-18 使用者解鎖後重試：**使用者解鎖後，外層 MacControl `mac_status` 再次確認桌面解鎖、Accessibility／Screen Recording 可用、Curtain off 且 display 可用；但以新建隔離 checkout 重跑同一個 opt-in read-only runner，仍在啟動 fixture child 前安全 `SKIP`。唯讀查詢該 checkout 的 repo-built MCP server 回報 `No macOS login session is available to this process.`，並將 `screen_locked` 回報為 true、Accessibility／Screen Recording 為 false、Curtain 為 fault、display unavailable。`mac_list_apps` 未見 fixture process。沒有啟動合成 child、取得 AXMenuBar、呼叫 `mac_menu_resolve`、讀取選單或送出 AXPress；也沒有改 TCC、權限或 sandbox。外層已解鎖不會使這個獨立子程序取得登入桌面 session，因此本次仍是環境 known issue，不能判定 production resolver 通過或失敗。

- **2026-12-18 host-permitted 合成 GUI fixture 重試：**使用者確認閒置後，以本 repo 的 idle-gated runner 在登入桌面執行。read-only `.regular` fixture 完成直接 AX resolver checks，前景沒有被 fixture 改變；閉合 `File` submenu 仍不在 AX tree，MCP `mac_menu_resolve` assertion 安全 skipped，沒有送出 AXPress。之後以 mutation opt-in 啟動專用合成 receiver，macOS 未讓 fixture 成為可確認的前景，測試在任何 menu action 前中止。runner 清理 server、fixture child 與暫存 `.app`；結束後 `mac_list_apps` 查無 fixture process，`mac_status` 回報 Firefox 前景、桌面解鎖及 Curtain off。未操作真實 App、修改 TCC／權限／sandbox 或送出選單動作。此結果補上先前 sandbox subprocess 無登入 session 時未能取得的 host-permitted fixture 結果；production MCP closed-submenu／mutation path 仍是測試環境 known issue，不能宣稱通過或失效。

- **2026-12-20 direct-AX runner preflight：**本機 fixture binary build／package 完成；opt-in runner 回報 `SKIP: the fixture's process-level Accessibility preflight is unavailable; no permission prompt or setting change was requested.`，在 child 啟動、AX tree 讀取及 resolver assertion 前停止。沒有提示或變更 TCC，也沒有送出 menu action；MacControl service 的唯讀狀態顯示桌面解鎖、Curtain off、Accessibility／Screen Recording 可用，但不代表 fixture process 已有 AX trust。測後 `mac_list_apps` 未列出 fixture process，並已移除本次唯一 `.build/menu-path-live-20261220.f5wuFu` 暫存目錄。這不構成 production resolver pass/fail；MENU-01 AX/MCP acceptance 仍是 environment known issue。
- **2026-12-20 使用者提供的 AppKit startup crash report：**`MenuPathAXIntegration` 在 `runFixtureChild` 呼叫 `NSApplication.shared` 時以 `SIGABRT` 結束，堆疊停在 HIServices `_RegisterApplication`；尚未進入 AX menu read 或 MCP resolver assertion。公開的 Codex macOS 27.3 AppKit 啟動案例有相同 `_RegisterApplication` crash signature，並記錄 LaunchServices／WindowServer mach lookup 被拒絕，但這份 report 沒有相應 unified log，不能確認是同一原因或歸因於 fixture／production resolver。將啟動 context 保留為 environment known issue；不改 TCC、sandbox 或權限，也不在未重新確認安全桌面前重跑。MENU-01 production AX/MCP acceptance 仍是 NOT RUN。[相關 Codex sandbox crash report](https://github.com/openai/codex/issues/64112)。
- **2026-12-20 解鎖後的 read-only runner 重試：**sandbox 內 runner 先安全 `SKIP`，沒有啟動 child。使用者解鎖後，依授權以同一 runner／目前 `main` build 做一次 host-permitted 重試；server preflight 通過，standard、duplicate、hidden 三個背景 fixture 均啟動並清理。背景 AX 能讀到 `AXMenuBar`，但看不到閉合 `File` submenu，因此 `File → Export` 的 production MCP assertion 安全略過；duplicate submenu 也未暴露，沒有主張 ambiguity 已驗證。接著 foreground read-only fixture 未通過 exact frontmost PID 檢查，runner 在 `mac_menu_resolve` 呼叫及任何 menu action 前結束；測後 MacControl `mac_status` 確認原本的 ChatGPT 仍為前景。沒有 AXPress、TCC／權限／sandbox 變更或第三方 App 操作。`MenuPathTests`、`MenuPathAppKitIntegration` 與 `tests/test_menu_path_ax_integration_runner.py`（13/13）通過；production AX/MCP acceptance 仍是 environment known issue，不能宣稱通過或判定 resolver 失效。
- **2026-12-20 host-permitted MENU-01 opt-in 本機 CI 重試：**使用全新隔離 checkout 與目前 `main` source 執行 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1 sh scripts/ci.sh`。read-only 背景 fixture 都有啟動並清理；AX 可讀 `AXMenuBar`，但閉合 `File` submenu 不可見，production resolver assertion 因而安全略過。前景 fixture 的 app promotion 回報 `sandbox_extension_issue_file_to_process ... Operation not permitted`，未通過 exact frontmost PID 檢查，runner 在任何 `mac_menu_resolve` 與 menu action 前以 exit 1 結束。測後 `mac_status` 確認 ChatGPT 仍在前景，`mac_list_apps` 無 fixture process；runner 移除暫存 `.app`。沒有 AXPress、TCC／權限設定變更或第三方 App 操作。此結果記為目前 macOS／sandbox GUI fixture launch known issue，不代表 production resolver 通過或失效。
- **2026-12-21 host-permitted MENU-01 fixture follow-up：**兩次 host-permitted 嘗試各使用新的 fixture／server 路徑。一般 `.regular` 背景 production `mac_menu_resolve` 無法匹配閉合 `File → Export`，read-only assertion 安全略過；前景 fixture 未通過有界 frontmost-PID 確認，沒有送出任何 menu AXPress／action。之後明確確認閒置後，`mac_status` 回報鎖定且前景為 `loginwindow`，因此沒有再啟動 fixture。runner 預設 contract suite 14/14、host-permitted 完整 `scripts/ci.sh`：PASS；production live AX/MCP acceptance 仍為 **NOT RUN**。
- **2026-12-21 即時 preflight 後的 read-only MENU-01 重試：**`mac_status` 確認桌面解鎖、Curtain off、Claude 前景，Screen Recording／Accessibility 可用；新截圖未見系統驗證提示。經使用者先前授權的 read-only runner 啟動合成 fixture。背景 `.regular` App 暴露 `AXMenuBar`，但閉合 `File` submenu 不可見，production `mac_menu_resolve` assertion 安全略過；前景 fixture 未在 2 秒 bounded wait 內通過 exact frontmost PID 確認，因此 runner 在任何 menu AXPress 或其他 menu action 前以 exit 1 結束。測後 `mac_status` 仍顯示 Claude 前景且桌面解鎖，`mac_list_apps` 查無 fixture。沒有觸發系統驗證提示、操作真實 App／對話或修改權限。Claude 畫面其後顯示另一項工作正在執行，因此未再重試。production live AX/MCP acceptance 仍為 **NOT RUN**。
- **2026-12-21 repo-built MENU-01 runner preflight mismatch：**依明確 read-only／idle opt-in 執行 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1 python3 -B tests/test_menu_path_ax_integration.py .build/menu-path-ax-integration`；runner 回報 `SKIP: the desktop state is not safe for the local fixture; no child was started or settings changed.`，exit 0。緊接著的外層 MacControl `mac_status` 在測前、測後都顯示桌面解鎖、Curtain off、display／Accessibility／Screen Recording 可用；這不能覆寫 runner 所用 server session 的 preflight。沒有建立或啟動 fixture child、讀 AX menu、呼叫 `mac_menu_resolve`、送出 menu action 或變更設定；唯一 package 暫存目錄已清理。這是 child server preflight 與外層 host 狀態不一致的 environment known issue，不代表 resolver pass/fail；MENU-01 production AX/MCP acceptance 仍為 **NOT RUN**。
- **2026-12-21 sandboxed read-only MENU-01 retry：**外層 MacControl `mac_status` 回報桌面解鎖、Curtain off、display／Accessibility／Screen Recording 可用，Chrome 在前景；以同一 repo fixture binary 和 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 MACCONTROL_MENU_PATH_AX_USER_IDLE=1` 執行 runner。runner 再次回報桌面前置狀態不安全並 exit 0；沒有啟動 fixture child、讀 AX、呼叫 `mac_menu_resolve`、送出 menu action 或變更設定。外層狀態與 runner 自己的 preflight 仍不一致，記為 environment known issue；production AX/MCP acceptance 維持 **NOT RUN**。

- **2026-12-21 fresh-build MENU-01／02 合成 GUI 重試：**使用隔離 snapshot 內剛 build 的 fixture/server，並設明確 read-only、mutation 與 idle opt-in。背景 fixture child 啟動後能讀到 `AXMenuBar`，但閉合 `File` submenu 未出現在 AX tree，因此 production resolver fail closed、MCP path assertion safe-skip，duplicate submenu ambiguity 也未能驗證。前景 read-only fixture 未通過 bounded exact-frontmost PID 確認；macOS 同時回報 `sandbox_extension_issue_file_to_process ... Operation not permitted`，runner exit 1，沒有送出 AXPress、submenu／leaf action 或 receiver mutation。測後 `mac_status` 仍為 LINE 前景、解鎖、Curtain off；`mac_list_apps` 查無 MenuPath fixture。這是 fixture activation／closed-submenu exposure known issue，不代表 production resolver pass/fail；未操作 LINE／WeChat 對話或改權限。

### MENU-02：合成 submenu 展開與 leaf receiver 計數

- **只在打開時才填入的子選單（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：不需要展開。**小程式只在 `menuWillOpen` 時加入項目，但讀取選單就會觸發它，所以不論 `open_submenus` 是否開啟都讀得到完整路徑，也沒有送出 AXPress。以原生選單無法測到展開動作。
- **延後產生的 submenu（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：PASS。**submenu 內容在開啟前是空的，讀取時由 App 自行填入；`File → Lazy → Deep` 按一次，接收端恰好收到一次。工具不需要送出展開的 AXPress，所以展開動作本身仍未測到。由對話直接呼叫工具，未使用案例的 runner。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：FAIL，已在 0.128.35 修正。同日以已安裝的 0.128.35／build 267 重測 PASS：`File → More → Recent` 的 `press_target` 送出一次，接收端恰好收到一次。展開 submenu 仍未測到。**以下為 0.128.34 的結果：`open_submenus` 因子選單已可讀取而不需送出 AXPress，展開動作本身未測到。`press_target` 對兩個不同項目都回 `PERMISSION_DENIED`，沒有送出按下：在預設的詢問模式下，按下前的複查會尋找此工具沒有的 `ref`，因此一律拒絕。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：LOCAL SYNTHETIC COVERAGE ADDED（0.108.23/build 156；離線 AppKit fixture 加入 deterministic path/action cases，opt-in AX/MCP fixture 加入 receiver-backed submenu／leaf cases）；2026-12-18 host-permitted mutation opt-in 未能確認 fixture 前景、未進入 AXPress；real-device 與 production AX/MCP acceptance：NOT RUN，KNOWN ISSUE。**menu runner 13/13、離線 `MenuPathTests` 與 `MenuPathAppKitIntegration` 通過；完整本機 `scripts/ci.sh` 的 host-permitted 重試 exit 0，GUI opt-in 預設跳過，詳見 MENU-01 的 local CI 重跑紀錄。
- **離線重跑：**`scripts/ci.sh` 會執行 `MenuPathAppKitIntegration`：核對 `File → Export` 與 `File → More → Recent` 完整解析、唯讀預設零 target/action、只 dispatch 精確選中的 `File`／`More` intermediate、只 dispatch `Export` leaf，並驗證一個 synthetic action effect 雖有 attempt/ack，product-side receiver confirmation 仍未知且不重送。此測試只用 in-memory `NSMenu`／`NSApplication.sendAction`，不呼叫 AX、MCP 或 GUI。
- **Opt-in AX/MCP fixture 前置條件：**runner 除既有 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1` 外，還要求 `MACCONTROL_RUN_MENU_PATH_AX_MUTATION_INTEGRATION=1` 及操作者明確確認桌面閒置 `MACCONTROL_MENU_PATH_AX_MUTATION_USER_IDLE=1`；同目錄必須有本機 `mac-control-mcp`，且 server `mac_status` 證明 Accessibility、解鎖及 Screen Curtain off。合成 receiver 會成為前景並顯示自己的唯一測試視窗，收尾時嘗試還原啟動前仍存活的前景程序。缺少 idle attestation 時 runner 在 binary/package/child launch 前安全 SKIP；preflight 不安全時不啟動 child、不提示或變更權限。
- **Opt-in 操作步驟：**先對 `File → More → Recent` 設 `open_submenus=true`，核對完整 path、兩個中間項目 `File`／`More` 各一次 attempt/ack，且 leaf 尚未送出；再以新 MCP call 設 `press_target=true` 對相同合成 leaf 送一次 AXPress。`Recent` receiver 只寫一筆本地合成 receipt 並關閉自己的測試視窗，使 post-press focused-window recheck 失敗；預期 error 為 `OUTCOME_UNKNOWN`，保留 `target_press_attempted`／`target_press_acknowledged`，receipt 恰一筆。
- **本次 host-permitted opt-in 嘗試：**前置 idle／mutation attestation 與 server 桌面 preflight 通過；background fixture 的閉合 submenu 不可解析，mutation child 又受 `sandbox_extension_issue_file_to_process` 拒絕而未成為 frontmost。沒有派送任何 submenu／leaf AXPress 或產生 receiver receipt。child、server 與臨時 `.app` 清理通過，原前景未變；列為環境 known issue，未宣稱 acceptance 通過。
- **通過／失敗判準：**離線 AppKit path/action fixture 通過不代表 production AX/MCP 已驗收。未來 opt-in AX/MCP 需按上述 attempts、acknowledgements、單次 receiver receipt、unknown outcome 與 cleanup 全數核對；AXPress acknowledgement 不能單獨作為 receiver effect verified。任何已開始的 press 若結果未知，不得重送。這次 opt-in 僅到啟動前阻擋，real-device acceptance 尚未執行。
- **停止／安全條件：**只有合成 fixture 可成為前景或接收 action；不得啟動第三方 App、操作使用者對話／文件、呼叫真實 Open／Save 或使用 Safari。若桌面安全條件或 Accessibility 不足，只保留安全 SKIP；不得提示、改設定、TCC 或權限。
- **證據欄位：**focused test／CI 結果、path components／roles、submenu attempt/ack 清單、leaf attempt/ack、合成 receipt count、unknown outcome、preflight／skip reason、foreground restore 與 process/server cleanup。不要保存 PID、refs、畫面或真實 app 資料。

- **2026-12-21 fresh-build receiver acceptance：NOT RUN。**同日 MENU-01 runner 因 fixture 無法成為可確認的前景而在任何 menu action 前退出；receiver-backed submenu／leaf mutation case 沒有送出，不將離線 AppKit integration 計為 production AX/MCP acceptance。

### DOCK-01：合成一般 App 的 Dock item 唯讀發現

- **同名 App（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：PASS。**唯一時回 `found`，bundle ID 與 PID 相符；兩個不同 bundle ID、同名的 App 同時執行時，指定其中一個仍回 `unknown`、`complete=false`、`item=null`。App 檔名與 App 名稱不同時，Dock 顯示檔名，工具回 `none`，不猜測。由對話直接呼叫工具，未使用案例的 runner。
- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**由已授權的 Helper 找到唯一的執行中項目，bundle ID 與 PID 相符。同名 App 的情況未測。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：RUNNER READY；本次實機 Dock 結果：SAFE SKIP（2026-12-18）／KNOWN ISSUE。**合成 `mac_dock_app_item` discovery／schema contract 已有本機測試；[`tests/test_dock_app_item_acceptance.py`](../tests/test_dock_app_item_acceptance.py) 會以唯一 `.build` 暫存目錄編譯 [`tests/DockAppItemAcceptanceFixture.swift`](../tests/DockAppItemAcceptanceFixture.swift)，再建立唯一暫存的 regular App。CI 只跑 runner self-test 和 default-skip，不啟動 MCP server 或 GUI。此狀態不代表 Dock 的實際 AXList／屬性已驗收。
- **環境與前置條件：**使用者確認本機桌面閒置後，設定 `MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE=1` 及 `MACCONTROL_DOCK_APP_ITEM_USER_IDLE=1` 兩個精確環境值。runner 先啟動一個本機 MCP stdio session，並在同一 session 呼叫 `mac_status`；只有 `accessibility=true`、`screen_locked=false`、`display_available=true`、`curtain_state="off"`，且前景 App 身分與游標位置可讀時，才建立 build/package 並啟動 fixture。安全 preflight 未通過時不編譯、不 package、不啟動 fixture child、不呼叫 `mac_dock_app_item`。唯一 build 目錄不覆寫既有 `.build` 產物；只啟動合成 `.regular` App，不開啟 LINE、WeChat 或任何第三方 UI。
- **操作步驟：**執行 `MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE=1 MACCONTROL_DOCK_APP_ITEM_USER_IDLE=1 python3 -B tests/test_dock_app_item_acceptance.py --server "$PWD/.build/mac-control-mcp"`。runner 在同一 session preflight 後啟動一個 localized title 唯一的合成一般 App，以其完整 bundle ID 呼叫一次 `mac_dock_app_item`，期待找到恰好一筆 Dock item。停止第一個 fixture 後，以兩個 bundle ID 不同、localized title 相同的合成一般 App 執行第二個案例；只以其中一個 bundle ID 呼叫一次工具，期待 fail closed。每次呼叫前後都以同一 session 的 `mac_status` 核對前景與游標。
- **本次 fixture 嘗試（2026-12-18）：**執行上述明確 opt-in runner；repo-built MCP 子程序回報 `server Accessibility permission is unavailable`，因此在 build／package／fixture child 前安全 `SKIP`，沒有呼叫 `mac_dock_app_item`。獨立 MacControl `mac_status` 當時回報 Accessibility 可用，但不能代替 runner 所用 MCP session 的 preflight。這是本機子程序的 Accessibility preflight blocker；Dock 真實 AXList／屬性仍未驗收。
- **本次合成 GUI 嘗試（2026-12-20）：**sandbox preflight 以 `PREFLIGHT-01` 安全停止，沒有啟動 fixture；一次 host-permitted 重試通過 preflight，但唯一 bundle 查找未通過當時的總括 `DOCK-01` assertion。runner 隨後將此 assertion 細分成 `DOCK-05`–`DOCK-09`，只輸出固定代碼。另一回 host-permitted 嘗試以 `PREFLIGHT-07` 停止，表示前景、游標或桌面狀態在檢查間改變；不把它算成 Dock pass，亦無法由代碼判定是哪個訊號改變。測後唯讀檢查確認沒有合成 Dock fixture 留存；沒有再重試，Dock 唯讀發現仍是 known issue。
- **2026-12-21 fresh-build fixture 重試：**使用 isolated snapshot 內新編譯的 server 與唯一 regular fixture，按既有 opt-in 啟動後 `mac_list_apps` 確認 bundle/PID，再只呼叫一次 `mac_dock_app_item`；當時的 runner 以 `reason_code=DOCK-05` 安全停止，含義是結果不是 `found`。該版本只輸出 reason code，沒有 structured `status`／`message`，因此無法區分完整 Dock 清單無符合項目 (`none`)、AX evidence unavailable 或 incomplete (`unavailable`)，以及關聯不明 (`unknown`)。fixture 在 query 前沒有等待 Dock tree 更新，可能是原因但未證實；不宣稱產品缺陷或通過。測後 `mac_status` 仍為 LINE 前景、游標不變，`mac_list_apps` 查無 fixture；沒有點擊 Dock、操作第三方 App 或改設定。此 case 維持 **KNOWN ISSUE / NOT ACCEPTED**。
- **2026-12-21 safe status rerun：**將更新後的 enum-only runner 放入既有 fresh-build snapshot 後再次 opt-in。此回同一 MCP server session 的 preflight 回 `PREFLIGHT-01`（Accessibility 不可用），所以在建立／啟動 fixture 前安全停止，沒有呼叫 `mac_dock_app_item`；新 diagnostic enum 沒有機會被用於 live response。外層 `mac_status` 仍回報 Accessibility 可用，但不能代替子 session preflight；沒有變更 TCC／權限或操作 Dock。先前 DOCK-05 的 query 仍無根因，live acceptance 維持 **KNOWN ISSUE / NOT ACCEPTED**。
- **通過／失敗判準：**唯一標題案例必須回 `status="found"`、`complete=true`、唯一 item 非 null，並由回應的 bundle ID／PID 對上該合成 fixture。重複 localized title 案例即使以 bundle ID 指定，也必須回 `status="unknown"`、`complete=false`、`item=null`。兩例都要確認 foreground 與 pointer 未變、fixture process 已清理。`none`、`unavailable`、重複 item、身份不符或桌面狀態變化均不得算通過；不得重試 Dock call。
- **停止／安全條件：**opt-in 值不精確、preflight 欄位缺失／不安全、前景或游標變動、fixture 無法確認為背景中的 `.regular` App、程序身分不符、server／tool 回覆不完整或清理未確認時立即停止。preflight 不通過時只能記 `SKIP`，不得編譯／package／啟動任何 fixture child 或呼叫 Dock tool。只有在確認該 child process 已退出後才刪除本次建立的唯一 fixture bundle；否則保留 bundle 並回報 `cleanup_unverified`。整個案例不點擊、啟用或展開 Dock item，不送鍵盤／滑鼠／HID 輸入，不改 Dock、Launch Services、TCC 或系統設定；不得以其他方式猜測 Dock 結果。
- **證據欄位：**`case`、`result`、`reason_code`、UTC 時間、macOS／server／fixture 版本、兩個 opt-in 布林值、四項 preflight 布林值、唯一標題案例的 `status`／`complete`／bundle 與 PID match／one-item 布林值、重複標題案例的 `status`／`complete`／`item_null`／bundle-targeted 布林值、`foreground_changed`、`pointer_moved`、`cleanup_verified`。報告只保存狀態與比對布林值，不保存合成 bundle ID、localized title、PID、游標座標、AX refs、Dock label 或原始 MCP 回應。

### DIALOG-01：開啟／儲存 panel 綁定與檔名驗證

- **Python 直接連線（2026-12-25 至 26，已公證安裝的 0.128.58／build 290，macOS 27.3，合成小程式的真實系統 panel，使用者在有權限的終端機面板執行）：PASS。**
  - **Open 與 Save：**都是 `receiver_verified`。Open 收到正確檔案且內容相符；Save 只按一次，寫入 14 bytes 的合成檔案。前景全程為 Claude。
  - **取消：先 FAIL（安全停止），修正後 PASS。**原流程要求 sheet 提供 `cancel` 動作，但真實的 Save panel sheet 只有 `raise`，所以回 `visual_handoff`，沒有按任何鍵；離線測試原本假設有這個動作。現在可用 `cancel_button_label` 指定取消按鈕的完整文字，流程兩次確認同一個 panel 內只有一個相符的按鈕後按一次。Open 與 Save panel 各取消一次都是 `verified`，小程式收到取消，沒有開啟或寫入檔案。沒有指定文字時，行為與原來相同。流程無法判斷呼叫端給錯按鈕文字（例如 Save）。
- **展開的 Save panel 實機結果（2026-12-23，已安裝的 0.128.33／build 265 加上修正後的 Python 流程，macOS 27.3，合成小程式，直欄檢視）：PASS。**完整視窗讀取以 `read_error` 中斷時，流程改讀視窗以下三層（`max_depth: 3`）；這一層完整，且檔名欄與 Save 按鈕必須是同一個、完整列出的父元素的子項。結果為 `receiver_verified`：檔名已核對，只按一次 Save，寫入 14 bytes 的合成檔案，前景未改變。呼叫由操作者以相同參數轉送。
  - **前一次嘗試：**檔名已寫入並核對，但按 Save 前視窗參照失效，流程以 `visual_handoff` 停止，沒有按 Save。當時前景 App 剛改變；推測是使用者操作觸發參照失效保護，未證實。
- **直欄檢視的 Python 流程實機結果（2026-12-23，0.128.34／build 266，macOS 27.3，合成小程式）：安全停止 PASS。**`selected_filenames_status` 為 `unknown`，流程回報 `visual_handoff`，沒有按 Open，App 沒有收到開啟事件，前景未改變。
- **圖庫檢視：不適用。**同一環境的 Open panel 檢視選單只有 Icons、List、Columns，沒有圖庫檢視。
- **一次選多個檔案的實機結果（2026-12-23，0.128.34／build 266，macOS 27.3，合成小程式，列表檢視）：安全停止 PASS。**經使用者同意，把小程式切到前景，以 Command-點擊加選第二個檔案。`mac_dialog_inspect` 依畫面順序讀到兩個正確檔名；預期只有一個檔案的 Python 流程回報 `needs_review`，沒有按 Open，App 沒有收到開啟事件。呼叫由操作者以相同參數轉送。
- **圖像檢視的 Open panel 實機結果（2026-12-23，已簽署、公證並安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**`mac_dialog_inspect` 由已選取圖示的標題讀到正確檔名，沒有讀取側邊欄或其他檔案的名稱。Python 流程結果為 `receiver_verified`：只按一次 Open，receiver 收到正確檔案且內容相符，前景未改變。呼叫由操作者以相同參數轉送。
- **修正後 Python 流程實機結果（2026-12-23，已簽署、公證並安裝的 0.128.33／build 265，macOS 27.3，合成小程式的真實系統 panel，列表檢視）：Open PASS，Save PASS。**每個工具呼叫都由操作者以相同參數經既有的 mac-control 連線轉送，不是 Python 直接連線。
  - **Open：**第一次讀到正確檔名，但完整視窗讀取以 `read_error` 中斷（檔案列表內有元素固定讀取失敗），流程以 `visual_handoff` 停止，沒有按 Open。Python 流程改為在 `read_error` 時也使用淺層讀取與面板內按鈕搜尋（兩者仍須完整）後，結果為 `receiver_verified`：只按一次 Open，receiver 收到正確檔案且內容相符，前景未改變。
  - **Open 的另一次嘗試：**檔案正確開啟，但小程式跳到前景，新的視窗參照隨後失效，流程回報 `outcome_unknown`，沒有重按。推測是期間有鍵鼠操作而觸發「使用者碰過的 App 參照失效」保護，未證實；閒置時重跑沒有再發生。
  - **Save：**`receiver_verified`，只按一次 Save，寫入 14 bytes 的合成檔案，前景未改變。過程中縮放按鈕的內容確實由 23 變為 24 個元素，沒有再誤停。
  - **其他檢視與情況（同日，修正前，同一版本與小程式，App 沒有收到任何開啟或儲存事件，前景未改變）：**
    - **圖像檢視：安全停止 PASS，讀取檔名不支援。**`selected_filenames_status` 為 `unknown`，Python 流程回報 `visual_handoff`，沒有按 Open。檔案是 `AXList` 內各群組的 `AXImage`，名稱在標題。
    - **直欄檢視：讀取檔名不支援。**`mac_dialog_inspect` 回報 `unknown`；Python 流程沒有在這個檢視執行。結構是每層資料夾各一個 `AXList`。
    - **選到其他檔案：PASS。**改選 `synthetic.rtf` 後讀到該名稱，Python 流程回報 `needs_review`，沒有按 Open。
    - **展開的 Save panel：安全停止 PASS，不支援完成儲存。**完整視窗讀取以 `read_error` 中斷，流程回報 `visual_handoff`，沒有改檔名，也沒有按 Save。
  - Python 直接連線的結果見本案例最前面的紀錄。
- **修正前 Python 流程實機結果（2026-12-23，0.128.32／build 264，macOS 27.3，合成小程式的真實系統 panel，列表檢視）：Save PARTIAL，Open FAIL（安全停止）。**Python 流程的每個工具呼叫，都由操作者以相同參數經既有的 mac-control 連線轉送，不是 Python 直接連線。
  - **Save：**一次在按 Save 前以 `visual_handoff` 停止：視窗縮放按鈕內的空白 `AXGroup` 第二次讀取才出現（23 與 24 個元素），流程比對整個視窗而誤判面板改變。先多讀一次後重跑，得到 `receiver_verified`：檔名已核對、只按一次 Save、14 bytes 的合成檔案寫入，前景未改變。
  - **Open：**`selected_filenames_status` 為 `unknown`，流程以 `visual_handoff` 停止，沒有按 Open。原因是選取標示在列上，而程式只讀 `AXSelectedChildren`；側邊欄約 160 個元素，也超過 128 個節點與 6 層的上限。另外 `mac_ui_tree` 一次最多 200 個元素，流程要求的完整視窗內容不可能取得。
  - **修正：**0.128.33（build 265）改為讀取已選取的列、只比對面板本身，並在面板放不進一次讀取時，改用淺層視窗內容加上面板內的精確按鈕搜尋。修正後的實機結果見上一項。
  - **限制：**圖像、直欄與圖庫檢視未測量；展開側邊欄的 Save panel 仍會因內容過多而交接；隱藏副檔名時，名稱不符會停止。
- **先前實機結果（2026-12-23，0.128.30／build 262，macOS 27.3，合成小程式的真實系統 panel）：PARTIAL。**`mac_dialog_inspect` 正確分類 Open／Save panel。以 AX 直接操作：Save panel 改檔名並按 Save、Open panel 確認預選檔案，receiver 收到的檔名都正確，前景未改變，PASS；未實際寫檔。Open panel 的選取檔名回報 `unknown`。真實 Save panel 的檔名欄位沒有標籤，名稱是前方獨立的文字；Python 流程因此找不到欄位，0.128.31 已修正。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：KNOWN ISSUE（完整綁定 file-dialog／receiver workflow 尚未交付；本機 receiver、cancel、Open／Save confirm、Open／Save receiver receipt composition、Save basename → confirm → receipt orchestration、Save basename set/readback synthetic contracts：PASS；fresh-build opt-in GUI runner 在 fixture 啟動前 SAFE SKIP；native panel／receiver acceptance：NOT RUN）。**`mac_dialog_inspect` 有唯讀 panel 分類及 Open selected-row basename 合成契約；Save target filename 讀取仍 unsupported。另有 sync／async caller-owned Save basename helper，僅在精確 owner-bound Save sheet、完整穩定 tree 及唯一 caller-label 相符的可寫欄位下設定並讀回 basename；它不按 Save、不建立檔案，且不證明 panel 寫檔或 receiver 效果。native panel 是否穩定暴露可供 caller-label 定位的欄位仍未驗證。AX 證據不足時交回 caller 視覺 handoff 指引；派送結果不確定時不重送。sync／async cancel helper 只接受精確 owner-bound Open／Save sheet 和唯一帶 cancel action 的 AXSheet，最多派送一次，再以新 observation 驗證關閉；不選取、開啟或儲存檔案。Open confirm helper 只 press 經雙重 AX／basename 證據核對的按鈕並觀察 panel 是否關閉，不選列、不證明檔案已開啟或 receiver 已收到；Open／Save receiver effect 與完整綁定 workflow 仍未驗收。下列原生 panel 流程仍未實作，只能記 `N/A: not_implemented`，不可把 contract harness 或驗收程序準備完成寫成原生 dialog 通過。
- **2026-12-18 本機 read-only filename contract：**一般 `scripts/ci.sh` 執行的 pure synthetic AX evidence tests 證明 `include_filenames` omission/false 零檔名 AX read、只有 exact boolean true opt-in、Open panel selected row `AXFilename` 只輸出 basename（完整路徑 sentinel 不出現在序列化結果）、raw filename 冒號與反斜線保留、一般非選取節點不支援的 `AXChildren`／`AXSelectedChildren` 會略過但納入 raw 讀取狀態比對；全樹沒有可讀 selection evidence 時回 `unavailable`。兩輪 traversal 的 tree／selection 身分／順序／原始檔名一致才回成功，不一致回 `unknown`，第二輪讀取失敗回 `unavailable`，歧義／read failure／child/depth cap fail closed；不執行檔案操作或 AX action。先前一次完整本機 CI 在 host-permitted 隔離 snapshot 通過。明確 opt-in GUI fixture 因隔離 server 沒有既有 process-level Accessibility 授權，在啟動 fixture child 前安全 `SKIP`，未提示或修改權限。這沒有讀取真實 AX、操作 receiver 或證明 native panel 暴露 `AXSelectedChildren`／`AXFilename`；Save target 不讀一般文字欄位，保持 unsupported。**本機合成 contract tests：PASS；GUI fixture：SAFE SKIP；native Open/Save GUI／實機：NOT RUN。**
- **2026-12-18 native-panel fixture update：**opt-in runner 現在也包含一般 sheet、`NSOpenPanel` 與 `NSSavePanel`，並檢查 owner-bound sheet、Open／Save 分類、固定回覆欄位、Save filename sentinel 遮蔽及取消／暫存目錄清理；不選取、開啟或儲存檔案。Swift fixture compile/self-test、Python gate 5/5 與 production MCP stdio smoke 均通過。實際 opt-in 呼叫在啟動 fixture child 前安全 `SKIP`：隔離 server 回報 Accessibility 不可用；外層 `mac_status` 顯示 `loginwindow`、螢幕鎖定且沒有可用 display，因此沒有呈現面板。完整本機 `scripts/ci.sh` 本次未通過：sandbox 內 SwiftUI macro service 回報 malformed response；沒有執行 GitHub workflow。這仍是 test fixture 實作與 local contract 證據，不代表原生 panel／實機通過。
- **2026-12-21 sync／async cancel helper 本機 contract：**`run_native_dialog_cancel_workflow` 與 async 對應函式使用 caller 已有的 MCP transport，先核對 owner／panel type，再重查 dialog 與 owner-rooted tree；只有同 snapshot、同一唯一 sheet ref 且 tree 未變才派送 cancel 一次，之後只做一次 read-only dialog inspection。41 個 focused synthetic tests 通過；沒有呼叫真實 Open／Save panel、GUI、檔案或 receiver，原生操作與實機驗收仍 **NOT RUN**。
- **2026-12-21 Open-panel confirm helper 本機 contract：**`run_native_open_panel_confirm_workflow` 與 async 對應函式只使用 caller 現有 transport，要求兩次 `include_filenames:true` 的 owner-bound `open_panel` inspection 都回 exactly one expected basename，並要求兩次完整 owner-rooted tree 的 app／bundle／snapshot／tree 穩定；只按一次 exact localized label 對應的 AXButton `press`，之後做一次 `include_filenames:false` readback。只回報 panel 是否關閉，不回傳／記錄 filename 或 path，也不代表檔案開啟或 receiver receipt。focused synthetic suite 53 tests 通過；本次沒有 GUI、原生 panel、實際檔案或 receiver acceptance，皆 **NOT RUN**。
- **2026-12-21 Open-panel receiver receipt 本機 composition contract：**sync／async `run_native_open_panel_receiver_receipt_workflow` 沿用既有 panel confirm helper；只有 owner-bound Open panel closure 已經讀回驗證後，才呼叫 caller 提供的 read-only receiver observer 一次。observer 必須回傳 exact boolean；`True`／`False` 分別表示 receiver receipt 已驗證／尚未確認，例外、非 boolean 或未知 panel/action 結果不重試並回固定 `outcome_unknown`。取消發生在 observer 前時不呼叫；observer 已開始後保留其 strict boolean 回覆。focused workflow suite 65 項通過，完整本機 `scripts/ci.sh` 亦在 host-permitted context 通過。Synthetic state test 不建立或操作真實 receiver／檔案／原生 panel，也不證明任何特定 App 的 receiver callback；原生 Open／Save workflow 與實機驗收仍 **NOT RUN**。
- **2026-12-21 Save basename set/readback 本機合成契約：**sync／async helper 只接受精確 owner-bound `save_panel`、兩次同 snapshot／bundle 的完整 owner-rooted tree，以及唯一 caller-label 相符且支援 `set_value` 的 `AXTextField`；最多派送一次背景 `set_value`，再以一次完整 tree readback 驗證。只有同一 panel／field 且只有目標欄位 value 變更時才回 `verified`；結果只含固定狀態與布林值。AX 證據不足或 exact unsupported/no-action-sent 可交回安全 visual handoff，要求先檢視同一 App 新截圖、每個動作換新 screenshot ID 並逐步再檢視，永不按 Save；owner mismatch、取消或派送結果不確定時停止。74/74 focused synthetic tests 通過；未操作 native panel／檔案。Save field mapping、Save effect、receiver effect 及實機驗收仍 **NOT RUN**。
- **2026-12-21 Save confirm helper 本機合成契約：**sync／async helper 要求 `confirm_save is True` 才執行任何 transport call；必須先取得精確 owner-bound `save_panel`，兩輪完整且穩定的 owner-rooted tree，以及唯一 exact-label filename `AXTextField`（目前值吻合 caller basename）和唯一 exact-label、支援 `press` 的 Save `AXButton`。只背景 press 一次，再做一次不含 filename 欄位的 dialog readback。`verified` 只表示 owner panel 關閉；不表示檔案已寫入或 receiver 收件，也不處理第二個 overwrite confirmation。AX 證據不足或精確 `ACTION_UNSUPPORTED`／`delivered:false`／no-action-sent 且讀回原 panel 時，才提供 fresh screenshot visual handoff；owner／value mismatch、tree drift、取消、timeout 或可能已派送的結果不重試。完整本機 `scripts/ci.sh` host-permitted retry exit 0；之後只新增六個 invalid-label zero-dispatch 測試，final focused sync／async suite 85/85 與 `git diff --check` 通過。fresh-build opt-in GUI fixture 因隔離 server Accessibility permission unavailable，在建立 fixture child／呈現 panel 前 SAFE_SKIP，沒有權限提示或變更；測前後 MacControl status 都是解鎖、Curtain off，LINE 前景與游標未變，未操作 LINE／WeChat 對話或檔案。此為 server 權限環境 known issue，不算 live Save confirm 通過；native Save AX／visual helper acceptance 仍 **NOT RUN**。
- **2026-12-21 native-panel GUI runner：**使用者明確確認閒置後，以兩個 opt-in 環境變數執行 `tests/test_dialog_inspect_gui.py`，目標是 repo `.build` 內的合成 fixture 與 MCP server。Runner 回報 `SAFE_SKIP: the existing server Accessibility permission is unavailable`，在建立 fixture child、啟動 AppKit window 或呈現 panel 前停止；沒有彈出或修改 TCC 權限，也沒有讀 AX 或操作檔案。Exit 0 是安全略過，不算 native panel pass；原生 panel／receiver acceptance 仍 **NOT RUN**，此 server 權限可用性列為環境 known issue。
- **2026-12-21 fresh-build native-panel fixture 重試：**host-permitted 本機 `scripts/ci.sh` 完成後，以該隔離 snapshot 的新建 `.build/dialog-inspect-integration` 與 `.build/mac-control-mcp` 執行 opt-in runner。Runner 在呈現 panel 前回 `SAFE_SKIP: the existing server Accessibility permission is unavailable`，沒有要求或修改權限。前後已連線 `mac_status` 均為桌面解鎖、Curtain off、Accessibility／Screen Recording 可用、LINE 前景且游標未變；`mac_list_apps` 未見 DialogInspect fixture。未操作 LINE／WeChat 對話或使用者檔案；此 safe skip 不計為 native-panel pass，Save helper 的 live AX／visual 路徑仍 **NOT RUN**。
- **已知阻擋：**新的 CI receiver harness 只驗證已注入的 exact fixture URL、取消零寫入及對既有 sentinel 的 exclusive-create refusal；它不建立原生 panel，也不能證明 panel owner、Open／Save 類型、OS file selection、派送或 receiver effect。原生證據缺口補齊前仍維持 unsupported。
- **2026-12-21 Save target public API boundary：**Apple 文件將 [`NSSavePanel.nameFieldStringValue`](https://developer.apple.com/documentation/appkit/nssavepanel/namefieldstringvalue) 定義為 panel 顯示的可編輯 filename property，但未指定可供外部 Accessibility client 穩定定位該欄位的 AX identifier；[`NSOpenPanel`](https://developer.apple.com/documentation/appkit/nsopenpanel) 文件另說明 macOS 10.15 起 Open panel 由獨立系統程序繪製。Panel-host API property 不等於外部 MCP 可用的 AX target。`mac_dialog_inspect` 不讀 Save target；另有 caller-owned helper 僅以 caller 提供的精確欄位 label 和即時 owner-rooted AX tree 嘗試 set/readback，不猜欄位、不讀取無關 `AXValue`，且目前只有 synthetic contract evidence。原生 Save panel 是否暴露唯一、穩定且可寫的 exact-labelled AXTextField 尚無 live owner-bound evidence；原生 set／confirm 與檔案效果仍未驗證。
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

- **2026-12-21 fresh-build native-panel GUI 重試：**在隔離 snapshot 執行 opt-in runner，`DialogInspectIntegration` 啟動後，`mac_find` 未回傳唯一且完整的合成 `AXWindow`；runner 隨即停止，未嘗試 activation／fallback，沒有呼叫 `mac_dialog_inspect` 或呈現 Open／Save panel。測後 `mac_status` 為 LINE 前景、解鎖、Curtain off，`mac_list_apps` 查無 DialogInspect fixture；沒有操作使用者檔案或對話，也沒有改權限。owner-window discovery 是當前 fixture known issue，不構成原生 panel acceptance pass/fail。

- **2026-12-22 Save-panel receiver receipt composition 本機合成契約：**新增 sync／async `run_native_save_panel_receiver_receipt_workflow`，沿用 Save confirm helper；只有 owner-bound Save panel 關閉已讀回驗證後，才呼叫 caller-owned、無參數、唯讀 observer 一次。observer 只接受 exact boolean；例外、非 boolean 與未知 panel/action 結果都回固定 `outcome_unknown`，observer 開始前取消則不呼叫。結果不序列化 basename、路徑、receiver payload 或 exception；不宣稱檔案已建立。`python3 -B tests/test_maccontrol_native_app_workflow.py`：95/95，`git diff --check` 通過；完整 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 在 host-permitted 隔離 snapshot 通過。這只驗證 synthetic receipt observer contract，沒有真實 receiver、panel 或檔案操作。
- **2026-12-22 build 後 fresh-build fixture 重試：**在隔離 snapshot 完成完整 host-permitted 本機 CI 後，以新建 `.build/dialog-inspect-integration` 與 `.build/mac-control-mcp` 執行兩個精確 opt-in。runner 在建立 AppKit child 前回 `SAFE_SKIP: the existing server Accessibility permission is unavailable; no prompt or permission change was requested`；沒有啟動 fixture、讀 AX、呈現 panel 或送出輸入。前後 MacControl `mac_status` 都顯示桌面解鎖、Curtain off、外層 Accessibility／Screen Recording 可用、LINE 前景、游標相同。這是環境 safe skip，不算 Save receipt 或 native panel acceptance 通過；未操作 LINE／WeChat 對話或使用者檔案。

- **2026-12-22 Save basename → confirm → receipt caller-owned orchestration 合成契約：**新增 sync／async `run_native_save_panel_caller_owned_workflow`，先執行既有 basename set/readback，只有 `status == "verified"` 且 `verified is True` 才繼續至既有 Save confirm＋receipt helper；否則 press count 為零且不呼叫 observer。輸出分開記錄 basename `set_value` 與 Save press attempts，只暴露固定狀態、布林值與 allowlisted visual guidance，不回傳欄位值、basename、路徑、AX refs 或 observer payload，也不宣稱檔案已建立。focused suite 103/103 通過；完整 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 在 host-permitted 隔離 snapshot 通過。沒有啟動 GUI、原生 panel、receiver 或真實檔案操作；live native Save acceptance 仍 **KNOWN ISSUE / NOT RUN**。

### DIALOG-02：合成 owner window 的唯讀 AXSheet 偵測

- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**沒有 sheet 時回 `none`；附掛空白 sheet 後回 `found`／`sheet`／`generic`，`owner_match=true`。由對話直接呼叫工具，未使用案例的 runner。
- **較早的結果（已由上方實機結果取代）：本機整合 harness 已加入；host-permitted synthetic GUI attempt 在 owner-window discovery 時受阻；live sheet summary 與實機驗收 NOT RUN。**本切片只驗同程序的空白直接 `AXSheet` 和無 sheet 狀態。無 `AXIdentifier` 的合成 sheet 預期 `panel_kind=generic`，無 sheet 預期 `panel_kind=none`。DIALOG-01 完整開啟／儲存操作流程仍未實作。
- **2026-12-21 shared fixture opt-in：**執行 `tests/test_dialog_inspect_gui.py` 的明確 idle-gated synthetic path；preflight 回報 `SAFE_SKIP: the existing server Accessibility permission is unavailable`，在 `runCase` 前停止。沒有建立 AppKit fixture child、視窗或 panel，也沒有呼叫 `mac_dialog_inspect`、讀取 AX tree、傳送輸入或變更 TCC。None／generic sheet、Open／Save sheet cases 都未執行；exit 0 表示 safe skip，不是通過。DIALOG-02 live AXSheet acceptance 維持 NOT RUN，記錄為 server Accessibility 可用性環境 known issue。
- **2026-12-17 host-permitted synthetic GUI attempt：**sandbox 內的 runner 在 `DesktopSnapshot.capture` 前置條件停止，沒有啟動 fixture；相同 Xcode/toolchain 的 host-permitted 重試確認桌面未鎖、display 可用、Screen Curtain off，啟動了背景合成 child。MCP status 和 `mac_list_apps` 通過後，`mac_find` 未回傳唯一完整的合成 `AXWindow`，故沒有呼叫 `mac_dialog_inspect`、截圖、AX action 或視覺 fallback。child/server 清理成功，原前景與游標未變；這是 owner AXWindow 可見性 known issue，不代表 sheet-inspector 通過或失效。
- **2026-12-17 sandboxed opt-in follow-up：**取得使用者閒置許可並確認 macOS 未鎖、Accessibility／Screen Recording 已有權限、Screen Curtain 關閉後，執行既有 opt-in runner。runner 在 `DesktopSnapshot.capture` 因 `CGEvent` 未提供游標位置而停止，位於 MCP client/server 啟動之前；沒有啟動 AppKit fixture、MCP server 或輸入事件，也沒有修改 TCC。依使用者要求維持 sandbox，未在 sandbox 外重試；本機 GUI harness 仍未驗收。
- **Sandbox preflight runner update：**fixture runner 現在先啟動本機 MCP client，從第一個 `mac_status` 讀取游標與前景名稱／bundle，並與 `NSWorkspace` 前景核對；每個 fixture child 啟動前及清理後都重新讀取 status 比對游標與前景。直接 `CGEvent` 游標讀取已移除。這是 test-harness 調整，尚未重跑 live GUI；因此不改變 DIALOG-02 的 NOT RUN 狀態，也不解決先前 host-permitted runner 找不到唯一 AXWindow 的限制。
- **2026-12-17 host-permitted opt-in rerun：**使用者確認桌面閒置後，runner 的 MCP preflight 通過，`mac_list_apps` 確認唯一合成 child 為 inactive；但 `mac_find` 沒有回傳唯一完整的 synthetic `AXWindow`，所以沒有呼叫 `mac_dialog_inspect`、截圖、AX action 或視覺 fallback。fixture 與 server 清理路徑未回報錯誤。結束後另讀 `mac_status` 時，前景為 VirtualBox VM，而測試起跑前景為 ChatGPT；該版 runner 在 body 失敗時會略過清理後桌面檢查，無法判定這項變化來自 fixture、執行環境或外部桌面活動。未修改 TCC／系統設定。runner 現在於 fixture 清理成功後，不論測試 body 成敗都分別執行本機 `NSWorkspace` 與 MCP status 的前景／游標檢查，並合併錯誤；此修正尚未再跑 live GUI，因此保留 owner `AXWindow` discovery 與桌面狀態 known issue。
- **2026-12-17 isolated-server opt-in retry：**外層 host `mac_status` 顯示 Accessibility 可用、螢幕解鎖、display 可用、Curtain off；本次新編譯的專案 MCP server 自己回報 Accessibility 不可用，runner 在建立 fixture child 前安全 `SKIP`。沒有呼叫 `mac_find`、`mac_dialog_inspect`、截圖或輸入，也沒有 TCC 提示或設定變更。此結果顯示 host tool 與隔離 server 的 permission preflight 不一致；原因未確認，不取代先前 host-permitted `mac_find` failure，也不代表 dialog inspector 通過或失效。
- **2026-12-18 sandboxed opt-in retry：**在隔離 `/private/tmp` checkout 編譯 server 與 fixture 後，明確 idle-gated runner 回報隔離 build 的 MCP server process 沒有 Accessibility permission，於啟動 fixture child 前安全 `SKIP`。未呼叫 `mac_find`、`mac_dialog_inspect`、截圖或輸入，也未提示或變更 TCC。DIALOG-02 live AXSheet acceptance 仍為 NOT RUN；此結果只確認隔離 server 的權限前置條件不滿足。
- **2026-12-20 isolated-server opt-in retry：**在全新隔離 checkout 完成 host-permitted `scripts/ci.sh`（exit 0）後，以 exact idle opt-in 執行 `tests/test_dialog_inspect_gui.py`。隔離 server 回報既有 Accessibility permission unavailable，runner 在 fixture child 啟動前安全 `SKIP`；沒有呼叫 `mac_find`／`mac_dialog_inspect`、截圖或 AX action，也沒有提示或修改 TCC。之後另一次唯讀桌面狀態讀取看到前景 App 與起始值不同，變動時間與來源無法判定；沒有嘗試恢復前景或再次啟動 GUI。DIALOG-02／03 live AX acceptance 仍為 NOT RUN；此結果只記錄隔離 server preflight blocker。
- **本機 CI 環境處理：**`scripts/ci.sh` 會編譯 `DialogInspectIntegration.swift`、跑 Python gate contract，然後呼叫 runner 的預設路徑；未設定 live GUI opt-in 時 runner 在檢查任何執行檔前退出，不會啟動 MCP server、AppKit fixture 或變更 Launch Services／TCC。既有 stdio smoke 檢查 schema、read-only 標記及額外參數在派送前遭拒；這些檢查都不代表即時 AX 驗收通過。
- **失敗路徑回歸與完整本機 CI（2026-12-17）：**新增 `--self-test`，在沒有 TCC、GUI 或 MCP server 的情況下，注入 body、前景檢查與 MCP status 錯誤，驗證清理後兩項檢查都執行並保留三種錯誤；`scripts/ci.sh` 編譯 fixture 後即執行此測試，結果 PASS。完整 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 先在 sandbox 因 `sandbox_apply`／SwiftUI macro server malformed response 失敗，再於相同 Xcode toolchain 的 host-permitted 隔離 `/private/tmp` checkout exit 0。GUI opt-in 未設定，這次 CI 沒有啟動任何 GUI fixture；不代表 DIALOG-02 live acceptance 通過。
- **Live GUI opt-in：**僅在本機使用已編譯的 `.build/dialog-inspect-integration` 與 `.build/mac-control-mcp`，同時設定 `MACCONTROL_RUN_DIALOG_INSPECT_GUI=1` 及 `MACCONTROL_DIALOG_INSPECT_USER_IDLE=I_AM_IDLE` 才會進入 live path：`MACCONTROL_RUN_DIALOG_INSPECT_GUI=1 MACCONTROL_DIALOG_INSPECT_USER_IDLE=I_AM_IDLE python3 -B tests/test_dialog_inspect_gui.py .build/dialog-inspect-integration --server .build/mac-control-mcp`。Accessibility 必須已授予；runner 只讀取現有權限，不要求提示或修改 TCC。server 的 `mac_status` 需確認桌面解鎖、display 可用且 Curtain 為 off；不符合時在建立 fixture 前安全 skip。
- **Fixture 與操作步驟：**fixture 以直接 `Process` 啟動單一合成 AppKit 程序；只建立有唯一合成標題的空白 owner window，再分別測無 sheet 與直接附掛空白同程序 `AXSheet`。確認 app 名稱只對應該 fixture PID，取得新 owner ref，以精確 app/ref 呼叫唯讀 `mac_dialog_inspect`。不建立跨程序 sheet，不按控制項、不選檔、不啟動或操作任何其他 app。前後比對 frontmost PID 與 cursor；只以啟動的 PID/process-start identity 清理子程序，身份不符就不送 signal。
- **已知平台限制：**本機 live path 尚未執行，尚未證明未啟用的 AppKit 程序能穩定把 `beginSheet` 暴露為直接 AXSheet。若 AX 結構缺失，或建立／附掛 sheet 改變 foreground 或 cursor，該次必須 FAIL 並記為環境限制；不可用 app activation、mouse/key event 或 Launch Services fallback 讓案例通過。
- **後續實機驗收步驟：**在已具 Accessibility trust 且使用者明確確認閒置的隔離 macOS 驗收身分，再測同程序 sheet、無 sheet。跨程序直屬 sheet、跨程序非 sheet、錯誤／缺少 `AXParent`、process-start 不穩定、多個 sheet 和 AX 讀取失敗仍屬後續獨立驗收案例；只接受明確合成程序，並核對 fail-closed 結果，不嘗試修復或操作 panel。
- **通過／失敗判準：**唯一、穩定、同程序的直接 `AXSheet` 回 `status=found`、`surface_kind=sheet`、`panel_kind=generic`、`owner_match=true`。跨程序 direct sheet 只有在前後兩次 `AXParent` `CFEqual` 都指向該精確 owner，child PID 的 process-start 身分在兩次 parent 讀取及 identifier 重讀前後都可讀且相同，且 owner/ref 程序、候選 role/PID 與 direct-child list 維持穩定時才可回 `found`；未分類的穩定識別碼預期 `panel_kind=generic`。完整穩定且沒有直接 sheet 回 `none`／`none`／`none`／`false`。parent 不符、process-start 身分改變、多個候選或跨程序非 sheet 子項回 `unknown`，此時 `panel_kind=unknown`；parent／process-start／identifier 無法讀取、AX 讀取逾時／失敗或 direct-child list／候選 role/PID/identifier 變動回 `unavailable`，此時 `panel_kind=unknown`；兩種失敗時 `owner_match` 都為 null。成功回應含 `status`、`surface_kind`、`panel_kind`、`owner_match` 固定欄位；只有 found 且 owner 已驗證的 sheet 或同程序 dialog 才附固定 fallback/guidance。只回傳固定種類 enum，不回傳原始 identifier、title、description、value、檔名、路徑、PID、window ID 或 AX 子樹。Screen Curtain preparing/releasing/fault 階段仍應封鎖此工具。
- **停止／安全條件：**若出現任何非合成視窗、真實 Open/Save panel、權限提示、跨程序歧義或需要按鈕／檔案操作，立即停止。不得選檔、按下、接受、取消或讀取檔案系統；不請求或修改 Accessibility/TCC 權限。
- **允許證據：**fixture build/version、合成案例 enum、固定摘要欄位及符合條件時的固定 fallback/guidance、ref 新鮮度布林值及工具是否被 Curtain policy 封鎖。不得留存畫面、AX 原始屬性、程序或視窗識別資訊、檔名與路徑。

### DIALOG-03：直接 AXDialog subrole 的一般分類

- **實機結果（2026-12-23，已安裝的 0.128.34／build 266，macOS 27.3，合成小程式）：PASS。**同程序的空白 AXDialog 回 `found`／`dialog`／`generic`，`owner_match=true`。由對話直接呼叫工具，未使用案例的 runner。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：LOCAL SYNTHETIC CLASSIFIER／GUIDANCE CONTRACT TESTED；真實 AppKit AX、原生 Open／Save 識別與背景視覺交接實機驗收：NOT RUN。**此案例不操作 `NSOpenPanel`／`NSSavePanel`；無 exact 識別碼的 generic dialog 回 `panel_kind=generic`，不讀面板內容或執行檔案操作。Open／Save enum 僅依穩定候選 surface 上精確的 `AXIdentifier` 值分類；Apple 未保證這些字串穩定。
- **本機離線案例：**合成 evidence 驗證 direct same-process `AXWindow` + `AXDialog` 回 `status=found`、`surface_kind=dialog`、`panel_kind=generic`、`owner_match=true`，並回傳固定 background screenshot handoff；其他 summary 測試覆蓋精確識別碼對應、缺少／不認得時 generic、衝突／不穩定時 unknown。合約要求同 app、`background:true` 截圖並檢視、以新 `screenshot_id` 一次執行一個背景視覺動作，每次檢視新圖；panel／目標未出現在圖中就停止、不送 input，且不重用 AX ref／ID。一般 `AXStandardWindow` 仍是 no-surface；foreign-process `AXDialog`、重複 dialog 或多個 surface fail closed；unstable read 回 `unavailable` 且 `panel_kind=unknown`。這只驗證 synthetic contract，不證明真實 AppKit AX 結構或原生 Open／Save 面板確實提供這些識別碼。
- **真實 GUI 後續驗收：**只在閒置、已授權的專用 macOS fixture 檢查合成 direct AXWindow 的 role/subrole 初讀與重讀一致性；不啟用視窗、不點擊、不輸入、不跟隨 guidance 截圖或操作面板，也不開啟檔案面板。AX 結構或 subrole 不可讀、變動或跨程序時不得回報已驗證 dialog；背景 visual handoff acceptance 仍 pending。
- **證據欄位：**固定 `status`／`surface_kind`／`panel_kind`／`owner_match`、唯一性與穩定性布林值、輸入計數為零；不記錄標題、檔名、路徑、raw `AXIdentifier`、AX 原始屬性或畫面。

## 瀏覽器、workflow 與 timeline

**Safari 範圍：**依使用者指示，Safari 專屬功能及其實機驗收不列為交付條件；保留既有實作，不新增 Safari-specific code。以下瀏覽器案例以 Chrome／Firefox 驗收。

### BROWSER-01：本機網站控制項快照與單次 DOM action

- **2026-12-26 0.128.28／0.128.29 的瀏覽器修正（Chrome 159、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：PASS。**前三項由對話的連線操作，它的 Helper 在 0.128.54 之前啟動；第四項的兩個連線都是 0.128.61。
  - 勾選方塊：`check` 一次，網頁恰好收到 click、input、change 各一次，並讀回已勾選。`uncheck` 因使用者正在使用 Mac 而回 `BUSY`，沒有送出，未測。
  - 動作送出後失去回覆：網頁收到點擊後結束測試用的 browser host，工具回 `outcome_unknown=true`、`delivered=null` 並要求先取新快照。網站只收到 1 次點擊，外掛隨後自動重連。
  - 同一個 Chrome 的第二個設定檔：約 3 秒後被拒絕，約 30 秒後重試仍被拒絕。第一個設定檔的連線程序沒有變，之後仍能勾選。第二個設定檔的外掛是否顯示說明文字：未確認。
  - 另一個伺服器接手：使用獨立的 socket，以 Python 啟動 X、Y 兩個連線（使用者同意）。X 持有連線，Y 經由 X 探測成功；X 結束後，Y 的下一次探測接手並等到外掛重連。只以 `mac_diagnostics` 的探測驗證，沒有在接手後操作網頁。
  - 有兩個 Chrome 程序時，工具拒絕並說明要先結束其他的，沒有送出任何東西。
- **先前實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：PASS（Chrome 159、Firefox 162）。**快照沒有帶出隱藏文字、密碼欄或欄位值；fresh ref 點擊一次，receiver 計數恰為 1；前一份快照的 ref 被拒絕。Chrome 另確認目標改名後，舊 ref 被拒絕，且重開瀏覽器後外掛自動重新連線。文字欄名稱為空，見「實測找到、尚未修正的問題」第 4 項。
- **狀態：READY（Chrome／Firefox）；Safari：OUT OF SCOPE；實機已通過。**參考：[Browser Control](BROWSER_CONTROL.zh-TW.md)。
- **環境與前置條件：**全新隔離測試 profile；載入本專案 extension；只有 `http://127.0.0.1`／本機測試 origin；fixture 提供唯一按鈕和 receiver counter，不載入帳號資料。
- **操作步驟：**確認 extension 只授權本機 origin；呼叫 `mac_browser_tabs`、`mac_browser_snapshot`；對唯一 synthetic button 用 fresh ref 執行一次 click，再以新 snapshot 和 fixture receiver 狀態核對。Chrome、Firefox 分開記錄版本。
- **通過／失敗判準：**snapshot 只含可見控制項；ref 每次刷新；receiver count 恰為 1。未授權 origin、歧義、stale ref 或 tab identity mismatch 必須拒絕，不另開 tab、不重試。
- **停止／安全條件：**extension/site permission 未事先存在即 `SKIP`，不在測試中核准。不得導向公網、登入真實 profile 或對使用者分頁操作。
- **證據欄位：**browser/extension 版本、local-origin authorized 布林值、snapshot truncation、unique target count、receiver click count、stale-ref rejection、tab count delta。

### BROWSER-02：可見正文、同 origin 導覽與未授權 redirect

- **Firefox 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Firefox 162 PASS。**長頁面分兩次讀完，段落沒有缺漏或重複，重用 cursor 被拒絕；同網站導覽後仍可讀取，回覆不含 query 與 fragment；同一主機的另一個連接埠在送出前被拒絕；經轉址到達時不回傳網址、標題或內容。
- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：Chrome 159 PASS；Firefox 162 部分完成。**Chrome：只讀到可見正文；視窗內的 52 項分兩次讀完，重用 cursor 被拒絕；同網站導覽成功，回覆不含 query 與 fragment；直接前往未授權網站在送出前被拒絕；經轉址到達時不回傳網址、標題或內容，之後的導覽也被拒絕。Firefox：正文讀取與直接前往未授權網站的拒絕通過；換頁後因連接埠問題回報未授權，其餘未測。
- **狀態：READY（Chrome／Firefox）；Safari：OUT OF SCOPE；實機部分通過。**
- **環境與前置條件：**本機 web server 提供兩個同 origin 頁面和一個不在 extension 授權清單的本機 origin；頁面只含隨機合成段落、表格與 hidden sentinel。
- **操作步驟：**以 `include_content=true` 分頁讀取可見內容；同一既有 tab 導覽到第二頁並用 fresh snapshot/readback 核對；最後以 fixture redirect 嘗試跨至未授權 origin。
- **通過／失敗判準：**只有可見內容回傳；hidden/form values 不出現；cursor 單次使用、文檔變更或過期時拒絕續讀；同 origin 頁面只更新指定 tab；跨 origin 未授權後不讀取新 DOM。
- **停止／安全條件：**不連外、不放真實 cookie 或 credentials；來源、目的地權限任何未知即停止，不自動降級到畫面操作。
- **證據欄位：**browser/extension 版本、頁數／項目數 bucket、cursor error enum、tab count before/after、navigation delivered/verified 布林值、hidden-sentinel absent。

### BROWSER-03：Chrome／Firefox 本機合成下載

- **Firefox 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Firefox 162 PASS。**下載回報 `started` 後讀到 `complete`，大小與 SHA-256 相符，receiver 收到一次；未授權的目的地被拒絕，沒有收到請求。
- **Chrome 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：PASS。**下載回報 `started` 後讀到 `complete`，大小與 SHA-256 相符，receiver 收到一次；未授權的目的地被拒絕，沒有收到請求。使用者剛用過 Chrome 時，工具先要求重新觀察，沒有送出。
- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：無法測試。**兩個瀏覽器的下載授權按鈕都無法使用，工具回報 `unsupported`、`delivered:false`，receiver 沒有收到請求。
- **狀態：部分完成（Chrome／Firefox 離線下載與 managed dispatch-time grant／identity contract PASS；Swift enforcement contract PASS、`tests/test_browser_extension.py` 25/25；實際瀏覽器／receiver hash 尚未驗收；Safari：OUT OF SCOPE）；live 結果：NOT RUN。**
- **環境與前置條件：**隔離 browser profile；local server 提供固定小檔和完整接收端雜湊；Chrome／Firefox 的 `downloads` 權限已由使用者事先授予。
- **操作步驟：**在已授權 local origin 呼叫一次 download，使用唯讀 status 輪詢到 completed，再由本機 fixture 核對內容 hash。
- **通過／失敗判準：**Chrome／Firefox 完成狀態與 receiver hash 相符、byte count 正確、同名既有 synthetic file 保留。
- **停止／安全條件：**未預授權 downloads 時 `SKIP`，不顯示權限提示。未知開始或回覆遺失時先看隔離 profile 的 Downloads 狀態，不重送。
- **證據欄位：**browser/extension 版本、permission state、download status enum、byte count、hash matched、dispatch count。

### BROWSER-04：網頁檔案上傳

- **Firefox 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Firefox 162 PASS。**以 `background:false` 操作選檔面板。取消後 `file_selected` 為 false，receiver 沒有收到上傳；選取合成檔案後變為 true，上傳一次，receiver 收到一筆且雜湊相符。打開或關閉面板的動作，工具都回報結果未知，並要求先觀察。
- **Chrome 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：取消選檔 PASS。**按取消後面板關閉，`file_selected` 為 false，receiver 沒有收到上傳。背景截圖的座標正確；背景點擊沒有讓面板反應，工具回報結果未知，改用 `background:false` 一次完成。
- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：Chrome 159 選檔上傳 PASS；取消選檔與 Firefox NOT RUN。**檔案欄的 `click` 在送出前被拒絕並回報 `computer_use_visual`；未選檔時按上傳，receiver 沒有收到檔案。以前景模式的 `mac_computer_use` 選取合成檔案後，`file_selected` 由 false 變 true，快照不含檔名；上傳一次，receiver 收到一筆且雜湊相符。背景模式的面板截圖座標錯誤，沒有用來點擊。
- **狀態：本機合成 workflow composition 與完整 local CI PASS；native-panel GUI／真實瀏覽器與實機驗收仍 NOT RUN。**`tests/test_browser_extension.py` 26/26、`tests/test_synthetic_upload_receiver.py` 9/9、更新後 `tests/test_browser_upload_contract_integration.py` 10/10、`tests/test_maccontrol_native_app_workflow.py` 66/66 通過。完整本機 `scripts/ci.sh` 在隔離 checkout 以 Python 3.15.3、Xcode 27.3 host-permitted 執行 exit 0；GitHub Actions workflow 未觸發。native-panel opt-in GUI fixture 因 local server Accessibility permission unavailable 安全 SKIP，沒有要求或修改權限；browser GUI／實際選檔／receiver hash 仍未驗收。**
- **視覺交接離線合約：**合成 DOM fixture 核對 `input[type=file]` 的 `click` 在 DOM click 前回 `delivered:false`、`outcome_unknown:false`、`verified:false`、`fallback:"computer_use_visual"`，且不讀取或回傳本機路徑、檔名或 bytes sentinel；Swift contract fixture 只接受 `action=click`、固定 fallback enum，且三個狀態值都是精確 JSON boolean false。MCP schema 僅列出固定 fallback enum。這不是選檔或上傳通過紀錄。
- **選檔狀態離線合約：**新版 snapshot 可在 `input[type=file]` 回傳選填的 exact boolean `file_selected`，只表示 file list 是否非空。`browser_content_fixture.js`、`test_browser_extension.py`、browser workflow 與 snapshot-diff fixtures 驗證 true／false 轉換、舊版欄位省略、錯型／非 file input fail closed，且不讀取 File 物件或回傳檔名、路徑、MIME、大小、數量、bytes／內容。選取狀態不代表已送出或 receiver 收件。
- **production workflow gate 離線合約：**`WorkflowStep.act(..., require_file_selected=Locator(...))` 是明確 opt-in；action target 與 file input 必須從同一份最新、未截斷 snapshot 解析。錯誤 browser/tab、false／缺少／錯型布林值、不完整 snapshot、非 file input 或多重 locator match 都不派送 mutation；通過的結果及 timeline 不帶 file count 或檔案資料。同步與 async runner 的 synthetic tests 覆蓋相同 gate 行為。`file_selected:true` 只代表檔案清單非空，不代表上傳完成。
- **本機 MCP probe：**`MCPProtocolTests.test_01_initialize_and_tools` 因 sandbox server 回報 `screen_locked=true`、`display_available=false`、Curtain fault 而安全 SKIP；沒有切換桌面或啟動 GUI。
- **合成 receiver 與 composed workflow fixture：**receiver 只綁定 `127.0.0.1` ephemeral port，使用每次新建的隨機 endpoint token；整個 multipart body 上限 64 KiB，只接受一個 `file` part，只在記憶體中計數與算 SHA-256，不寫檔。`test_browser_upload_contract_integration.py` 以同一 synthetic transport 路由 native panel 與 browser MCP：先驗證 owner-bound Open panel／exact basename 並關閉一次，再觀察同 browser/tab 的 `file_selected:true`，submit 前透過新鮮完整 snapshot 重查 gate，最後只向 local receiver 送出一次 multipart request。observer callback 僅回 strict bool，dispatch／outcome unknown 後只呼叫一次；測試涵蓋取消、basename mismatch、選取失敗與 race、遺失回覆、callback 例外／隱私及 async parity。這是 production workflow 與 synthetic MCP／receiver 的本機組合測試，沒有啟動瀏覽器、OS 原生 panel、前景視覺輸入或使用者檔案。
- **環境與前置條件：**完整 browser/native chooser acceptance 尚待隔離 profile、本機合成網站與合成檔案 fixture 的真實瀏覽器驗收；不得用一般網站或使用者檔案試探 input 欄位。2026-12-21 使用者確認閒置後，`tests/test_dialog_inspect_gui.py` 因它連接的 local server 回報 `the existing server Accessibility permission is unavailable` 安全略過；沒有提示或修改權限，也沒有呈現原生 panel。`mac_status` 當時顯示桌面解鎖、Screen Curtain off，且外層 MCP Accessibility true；該狀態不能替代測試 server 自身的 Accessibility 授權。
- **操作步驟：**此案例目前不啟動瀏覽器、不選檔、不注入 file input、不操作原生 file chooser。未來以隔離 profile 和本機 receiver 執行時，先用最新截圖確認瀏覽器目標；`click` 回報固定視覺交接後，使用相同瀏覽器 `app`、`background:false` 的 `mac_computer_use` 新截圖和前景視覺輸入開啟原生選檔器。AX 無法確認位置時，依該張新圖以 mouse／keyboard 操作；每個動作後檢查回傳畫面，下一動作只使用最新 `screenshot_id`。先取消一次並重新 snapshot，核對新版擴充功能回報 `file_selected:false`；再重新開啟選檔器，只選使用者指定的合成 fixture，關閉面板後再 snapshot，核對唯一 file input 的 `file_selected:true`。最後只向本機 receiver 送出一次表單，獨立核對收到的內容 hash。
- **通過／失敗判準：**取消時 `file_selected:false` 且 receiver request／bytes 為零；選擇 fixture 後只觀察到 `file_selected:true`，仍須由 receiver 的單次請求與預期 hash 證明上傳成功。測試輸出不包含檔名、路徑、MIME、大小、檔案數或內容；選取布林值不能當成上傳成功證據。
- **停止／安全條件：**禁止讀取或上傳使用者路徑、cookie、真實文件；不可把 `mac_paste_file` 說成 browser upload。
- **證據欄位：**implementation／extension build、`file_selected` 布林值或缺欄狀態、local receiver count/hash、cancelled-before-send、browser profile enum；不記檔名或路徑。

### WORKFLOW-01：在真實 MCP session 上跑本機合成表單流程

- **Firefox 重測（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Firefox 162 逐一呼叫工具與 Python 流程都 PASS。**填寫、勾選與選單都有讀回確認，送出一次，receiver 收到一筆且內容相符；送出後再用舊的 ref 被拒絕，沒有重送。Python 直接連線的表單流程完成，receiver 恰好收到一筆；找不到、兩個同名與中途取消都在動作前停止。未知結果只有離線測試。
- **Python 流程（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Chrome 159 PASS（Firefox 見上）。**由 Python 直接連線。導覽、填寫、勾選、選單、送出與讀回都完成，receiver 恰好收到一筆且內容相符。找不到、兩個同名與中途取消時，都在動作前停止，receiver 沒有變化。stale ref 與未知結果只有離線測試。
- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：Chrome 159 逐一呼叫工具 PASS；Python 流程與 Firefox NOT RUN。**填寫、勾選與選單都有讀回確認，送出一次，receiver 收到一筆且內容相符。
- **狀態：本機 host relay synthetic E2E PASS；live known issue（真實 browser-to-MCP fixture 尚未執行）；本次 browser 結果：NOT RUN，未啟動瀏覽器。**除 38 項 Swift wire assertions 外，預設 `scripts/ci.sh` 會啟動編譯出的 production `mac-control-browser-host`，確認 test-scoped socket 繼承、Chrome hello／ready handshake，以及一筆 synthetic request/response 只轉送一次。使用說明：[Browser workflows](COMPUTER_WORKFLOWS.zh-TW.md)。
- **所需隔離 seam：**專用 MCP server 與測試瀏覽器必須使用相同的 `MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH`，另需專用 native-host manifest 和隔離 profile；socket 父目錄需預先建立為目前使用者擁有的 `0700` 目錄，listener 與 client connection 都會 fail closed 驗證。合成 E2E 只直接啟動 production host process，不證明瀏覽器啟動 host 時的環境繼承、manifest/profile 或 extension permission；它不建立 manifest、不修改瀏覽器設定。隔離 profile 的 `nativeMessaging` 與 localhost site permission 必須預先存在；runner 不要求、不自動授予權限。
- **環境與前置條件：**BROWSER-01 的隔離 profile/local origin；需有能把 `BrowserWorkflowRunner` 綁到該專案 MCP session 的本機 client。只用合成表單，送出後 receiver 只增加本機計數。
- **操作步驟：**依序執行 `locate → fill_text → wait_for_text → readback_text`；另跑取消、stale ref、zero/multiple match、action timeout 與回覆 unknown 情境。
- **通過／失敗判準：**正常流程 receiver 值和 submit counter 符合 fixture；每個 mutation 前都用 fresh snapshot；cancel/unknown 不重送，result 指出最後確定完成的 step。timeline 只保留固定 transport enum。
- **停止／安全條件：**本項維持 KNOWN ISSUE，fake tests 不代表 live browser 通過；不使用日常 browser profile、不觸發權限提示、不授予權限；未知 dispatch 後先 observe。
- **證據欄位：**browser/extension 版本、step state enum、last-confirmed step、receiver counter、action dispatch count、stale/unknown reason、timeline redaction audit。

### WORKFLOW-02：等待變更穩定與 snapshot diff opt-in

- **Python 流程（2026-12-25，已公證安裝的 0.128.54／build 286、外掛 1.0.2，隔離 profile 與 `127.0.0.1` 合成網站）：Chrome 159 與 Firefox 162 PASS。**兩次變更都等到穩定，差異只列出增加與移除的控制項，不含 ref、網址或分頁編號；頁面沒有變化時逾時且沒有差異。循環、截斷與傳輸錯誤只有離線測試。
- **最近實機結果（2026-12-25，已安裝的 0.128.53／build 285、外掛 1.0.0，隔離 profile 與 `127.0.0.1` 合成網站）：Python 流程 NOT RUN。**Chrome 159 的連續快照依序讀到變更前、變更中與變更後的控制項；沒有測試穩定判斷與差異輸出。
- **狀態：KNOWN ISSUE（sync／async fake-transport 整合、穩定性、opt-in diff、隱私與失敗路徑測試已完成並合併；WORKFLOW-01 的 socket seam 與 production Native Messaging host→synthetic broker E2E 已完成，但 browser-launched host、browser profile／manifest、extension 與 MCP fixture 尚未做端到端驗收）；本次結果：NOT RUN，未啟動瀏覽器。**參考：[PR #77](https://github.com/rudinyu/mac-control-mcp/pull/77)。
- **環境與前置條件：**僅在 WORKFLOW-01 的隔離 bridge seam 與 live fixture ready，且相關實作已完成 review/validation 後執行；baseline 和 changed controls 全是合成資料。
- **操作步驟：**讓 fixture 依序呈現 baseline、一次 changed、連續兩次相同 changed；另測 refs 更新但內容不變、A→B→A cycle、截斷、URL/tab mismatch、transport error、timeout/cancel。
- **通過／失敗判準：**只有穩定且相容的完整快照才輸出安全 `added`／`removed` controls；輸出不得含 refs、URL、title、browser/tab IDs、hash、unchanged items。cycle／錯誤結果不得有 diff；timeline 永不含 diff。
- **停止／安全條件：**本項依 WORKFLOW-01 保持 KNOWN ISSUE；不得測真實網站或包含真實頁面文字，也不得使用未驗證分支作為 live mutation 前置條件。
- **證據欄位：**fixture scenario enum、observation count、added/removed safe-item counts、excluded-field scan、timeline diff absent、stop reason。

### TL-01：本機 transport timeline 與離線 replay 不派送

- **以真實回應產生時間軸（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**由對話呼叫已安裝的伺服器，再把實際的 PNG 交給時間軸程式，不是 Python 直接連線。結果見 TIMELINE-01；`replay()` 回傳 1 筆事件，沒有再呼叫工具。
- **狀態：PASS（85 項離線 timeline contract tests + 4 項 synthetic MCP stdio E2E）；production MacControl server、live screenshot source 與實機結果仍 NOT RUN。**既有 `python3 -B tests/test_maccontrol_operation_timeline.py` 85 項全數通過，覆蓋 versioned JSON、v1/v2/v3 相容、v4 RGBA／bounded RGB/RGBA PNG／caller-selected MCP image block 遮罩、default-off sync／async markup capture、event association、五種 row filters、tEXt／sRGB／eXIf metadata stripping、orientation absent/1 規則、typed object／exact mapping、strict bounded base64、invalid block failure atomicity、frame JSON/HTML 匯入匯出、clear、allowlisted metadata、sanitized replay 與 replay 零派送；沒有呼叫 provider/API、真實 browser 或 GUI。這只證明 caller-supplied pixel contract，不驗證實際 screenshot 或遮罩座標。
- **2026-12-20 synthetic MCP stdio E2E：**`python3 -B tests/test_maccontrol_timeline_stdio_e2e.py` 4/4 通過。透過 production sync／async caller-owned `MacControlMCPSession` 連到專用本機 fixture，確認每種路徑只送一筆 `tools/call`、回傳同一 response object、child 以 exit 0 結束。default-off 不呼叫 redaction/image capture helper 且沒有 frame；opt-in 把 8×4 PNG 遮罩後附到 exact event sequence 2。`replay()`、JSON 和 HTML 不含 request／response／PNG metadata sentinel。這不連 production server，也不驗證 live screenshot provenance、GUI 或真實 App。
- **環境與前置條件：**只用本機合成 MCP response、RGBA bytes 與受限格式 PNG bytes；不接 live screenshot source、不使用 provider SDK/API。
- **操作步驟：**啟用 `OperationTimeline`；以合成 transport 建立固定 action event；明確傳入 RGBA bytes、受限 RGB/RGBA PNG，或 caller 選定的單一 MCP-style ImageContent（attribute object 或 exact three-key mapping），並提供像素 mask rectangle，確認先遮罩再輸出 canonical PNG。另以 sync／async fake `mac_screenshot_markup` transport 分別驗證預設關閉（不讀 redactions 或 image payload）及明確 opt-in（非空 normalized redactions、相符尺寸、唯一 PNG）；檢查 JSON 匯入／匯出、HTML frame、clear 和 `replay()`。以合成 block metadata／PNG metadata／pixel sentinel 核對輸出不保留來源資料；以 invalid MIME/type/base64、extra mapping field 和 over-limit data 確認 timeline 狀態不變。
- **通過／失敗判準：**輸出 masked PNG 只關聯既有 event，且不含 source ancillary metadata；`sRGB` 僅接受 intent 0–3，eXIf Orientation 僅接受 absent/1，其餘方向值或 malformed TIFF fail closed；ImageContent 只接受 `image`／`image/png` 和有界 canonical padded base64，caller 明確選擇 block、提供 masks；default-off transport 不讀 redactions 或 image payload；opt-in transport 只考慮成功的 `mac_screenshot_markup`、明確遮蔽參數和唯一 PNG，不掃描其他工具結果或自動擷取 screenshot；任何無效 block 或尺寸失敗都不改變 timeline；mask 像素在匯出／匯入後仍是固定不透明黑色，大小與數量上限 fail closed；v1/v2/v3 未修改 round-trip 保持相容；重播只回傳 sanitized events，transport call count 不增加。
- **停止／安全條件：**本項只用 synthetic pixels；不得擷取或保存 real screenshot、OCR、頁面內容、app/window/tab IDs、ref、source PNG metadata 或原始 exception。Live source、native UI 和 real-device acceptance 保留後續另行授權驗收。
- **證據欄位：**schema version、event/frame count、mask/pixel/PNG/JSON limits、enum allowlist check、replay dispatch count delta。

### TL-02：含遮蔽畫面的完整視覺 timeline UI

- **實機結果（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成匯出檔）：PASS，另有版面問題。**視窗正確顯示事件欄位與已遮蔽的畫面；「清除時間軸」後內容消失；格式錯誤與 7 MB 的檔案都只顯示通用訊息，沒有路徑或解析細節。沒有內容時，標題列會掉到視窗中間。0.128.50／build 282（已公證安裝）重測沒有內容的視窗，標題列固定在上方：**PASS**；開檔失敗的畫面只以離線繪製確認。
- **狀態：PARTIAL（native 離線匯入檢視 UI 已實作；本機 parser/model 與 bounded file-reader contract tests PASS；GUI acceptance、live screenshot 擷取及真機驗收：NOT RUN）。**`OperationTimeline.to_html()` 仍輸出有界、自包含、無 JavaScript HTML；native MacControl.app 另有選單列入口，可讓使用者明確選取操作時間軸 JSON 匯出檔，在視窗內檢視經驗證的 allowlisted metadata 和 v4 已遮蔽 PNG frame。UI 不顯示來源路徑或解析細節；「清除時間軸」只釋放記憶體中的檢視內容。匯入檢查支援 exporter schema v1–v4，並套用 JSON、event、frame、pixel、mask、PNG 和 aggregate byte limits；檔案讀取僅接受 bounded regular file，使用 `O_NOFOLLOW`／`O_NONBLOCK` 並驗證最大 6 MiB。此切片不新增 live screenshot capture、MCP transport、dispatch/replay、網路或來源檔案寫入／刪除。
- **環境與前置條件：**本機 model tests 使用合成 v1–v4 JSON、固定已遮蔽 PNG、錯誤／未知 schema、重複 key 和大小上限；不會打開 App 視窗、檔案面板、Accessibility、TCC、第三方 App 或真實對話。本次沒有取得閒置桌面 attestation，因此 native GUI acceptance 維持 NOT RUN。
- **2026-12-20 UI preflight：**桌面未鎖定、display 可用且 MacControl 回報 Accessibility／Screen Recording 已授權；但當前畫面有 macOS `MenuPathAXIntegration quit unexpectedly` crash alert。未重開、關閉或回報該 alert，也未啟動 TL-02 視窗／檔案選擇器測試；GUI acceptance 安全略過，仍為 **NOT RUN**。
- **2026-12-21 current-build preflight（歷史記錄）：**repo source `App/Info.plist` is 0.128.10/build 242, while the existing repo `.build/app/MacControl.app` is 0.14.6/build 37 and installed `/Applications/MacControl.app` is 0.18.0/build 43. 當時兩個候選都不符合 viewer source，因此沒有啟動 viewer 或 file panel，既有 build artifacts 與 installed app 保持未改動。當時 `mac_status` 回報桌面解鎖、display 可用、Accessibility／Screen Recording 可用及 Curtain off。後續已另建 isolated current-source fixture；結果記於下一筆，並未因此把 native GUI acceptance 標成通過。
- **2026-12-21 current-source fixture 啟動嘗試：**在使用者明確確認桌面閒置後，以 repo 的 `App/Sources/OperationTimelineViewer.swift` 建置獨立 `TL02OpenPanelFixture.app`。fixture 只呈現 production viewer view；有效與 malformed timeline JSON 都在 app bundle 外，須由 production Open panel 明確挑選。Plist lint、ad-hoc code-signature verification 與建置皆通過；新鮮 `mac_status` 回報桌面解鎖、Curtain off、display／Accessibility／Screen Recording 可用，且 iTerm2 在前景。`mac_launch_app` 對唯一 fixture bundle ID 回 `APP_NOT_FOUND`；兩種 `open` 啟動方式回 `kLSNoExecutableErr`，直接執行已驗證存在且有執行權限的 bundle executable 則以 SIGABRT（exit 134）結束。沒有開出 UI／NSOpenPanel、選取任何 JSON、讀取使用者檔案或送出鍵鼠操作；沒有觸發 permission prompt。受限 unified log 檢查沒有 fixture process 的應用程式錯誤紀錄，指定時間範圍也找不到 fixture crash report，因此根因未確認。這是 **fixture／Launch Services 啟動 known issue**，不能據此判定 production viewer 有缺陷；TL-02 GUI acceptance 仍為 **NOT RUN**。
- **2026-12-20 bounded file-reader contract：**`OperationTimelineViewerFileReader` 只以 `O_NOFOLLOW | O_NONBLOCK` 開啟，`fstat` 必須證明是一般檔案且初始大小不超過 6 MiB，讀取期間也以 6 MiB + 1 byte 上限 fail closed。合成 model test 確認有效 regular file bytes 完整保留，symlink、目錄、FIFO、超限 regular file 都回固定匯入錯誤；暫存 fixture 建於唯一 0700 目錄並清除。focused Swift command 通過；沒有開 UI、讀取使用者檔案或擷取真實畫面。
- **操作步驟：**後續在一般 macOS 登入桌面驗收時，從 MacControl 選單列開啟「操作時間軸」，明確選取一份合成 JSON 匯出檔，核對事件欄位與各自關聯的已遮蔽 frame，再按「清除時間軸」確認內容消失。另選 malformed／超限檔確認只顯示通用錯誤，不顯示 parser 詳情或路徑。不可把此案例改成即時截圖、操作或重播流程。
- **通過／失敗判準：**本機 parser/model 必須只接受 Python exporter 支援的 v1–v4 exact shapes，保留固定 allowlist metadata，對 v4 僅載入通過尺寸／PNG／遮罩 pixels 驗證的 frame，並在 clear 後不保留檢視 document；任何未知欄位、enum、錯誤 frame、重複 key 或超限 payload 都 fail closed。GUI 可見呈現、檔案選取體驗及畫面閱讀性仍未驗收；native GUI acceptance 記 `NOT RUN`，不得以 parser tests 宣稱完整 TL-02 通過。
- **停止／安全條件：**不得把 synthetic fixture 視為 live screenshot 遮罩驗收；未完成政策與 native UI 前，不保存 real screenshot、OCR 或聊天內容。
- **證據欄位：**implementation status、UI/build version、synthetic/live source type、redaction/export/delete/replay policy verdict。

### TIMELINE-01：來源畫面遮罩位置與時間軸隱私

- **實機結果（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**工具由對話呼叫，再把實際回應交給時間軸程式。預設沒有畫面；開啟後恰好一張，並關聯到該事件。兩塊遮罩內全是不透明黑色，遮罩外的標記仍可辨識。匯出的 PNG 只有 `IHDR`、`IDAT`、`IEND`，JSON 與 HTML 沒有 App 名稱、畫面文字或截圖編號，HTML 沒有 script 或外部資源；清除後畫面為 0 張。
- **狀態：READY FOR synthetic-app acceptance；NOT RUN。**離線 RGBA／PNG 與 fake transport tests 驗證遮罩 parser 和 storage contract；本案例驗證同一登入桌面上的 `mac_screenshot_markup` source、caller 指定的 normalized masks，以及 `NativeMCPTimelineTransport` 的 in-memory frame association。只使用專用合成 AppKit 視窗，不擷取聊天、帳戶、文件或其他真實私密畫面；不代表 TL-02 native UI 已實作。
- **環境與前置條件：**操作者明確確認桌面閒置；repo-built MCP server 必須能在同一登入 GUI session 回報 Accessibility／Screen Recording 可用、`display_available=true`、`screen_locked=false`、`curtain_state=off`。若回報無登入 session、任何值 unknown，或需要變更 TCC／設定才能繼續，安全 `SKIP`，不啟動合成視窗、不嘗試修權限。合成 App 僅顯示兩個固定位置的合成敏感標記與一個 public canary，並提供其 pixel bounds；不含網路、真實資料或檔案操作。
- **操作步驟：**(1) 先以預設 `capture_redacted_markup_images=false` 建立新的 in-memory timeline，對合成 App 明確呼叫一次 `mac_screenshot_markup`，提供僅覆蓋合成敏感標記的 normalized `redactions`；確認 transport 原樣回傳結果，但 timeline 沒有 image frame。(2) 丟棄該 response 後，建立新的 timeline／transport，設 `capture_redacted_markup_images=true`，以相同 fixture 和遮罩再呼叫一次；確認只新增一個和該次工具事件關聯的 masked PNG frame。 (3) 僅在記憶體中產生 timeline JSON 與靜態 HTML，解析其 PNG，確認兩個遮罩完整覆蓋 synthetic marker、區內為不透明黑色、未遮部分仍可辨識 public canary，且 PNG 不保留來源 metadata；確認 HTML 沒有 script 或外部資源。 (4) 清除 timeline，確認 frame 不再出現在 JSON／HTML，釋放 response／PNG bytes 並停止 fixture；全程不保存截圖、HTML 或 JSON 到磁碟。
- **通過／失敗判準：**default-off run 的 frame count 必須是 0；opt-in run 恰有 1 個 frame 且 event sequence 相符；mask pixel bounds 覆蓋全部合成標記，區內 alpha=255／RGB=0，public canary 仍在遮罩外；JSON／HTML 僅含已驗證的 masked PNG 與 allowlisted metadata，clear 後 frame count 為 0。任何遮罩漏出合成標記、把 canary 遮掉、事件錯配、raw metadata 外洩或 frame 超限都算 FAIL，清除 in-memory timeline 後停止。
- **停止／安全條件：**若前景 App／視窗不是合成 fixture、前景或游標意外變動、出現權限提示、畫面含任何非合成資料，立即停止並清除 in-memory frame；不得允許權限、變更設定、操作第三方 App、執行滑鼠／鍵盤輸入或保存影像。登入 session preflight 不通過時不重試繞過。
- **證據欄位：**OS／server／fixture version、preflight 固定 enum、default-off／opt-in、tool event／frame 數、event association 布林值、影像尺寸、mask 覆蓋與純黑布林值、public canary 可見布林值、metadata／HTML allowlist 結果、foreground／pointer unchanged、clear 成功。不得保存截圖、PNG／HTML／JSON、OCR／文字、screenshot ID、AX ref、PID、window ID 或原始 response。

## 手勢、剪貼簿與 provider adapters

### GESTURE-01：修飾鍵點擊、拖曳路徑與限時按住

- **由客戶端取消（2026-12-25，已公證安裝的 0.128.57／build 289，macOS 27.3，合成小程式）：PASS。**代理在背景拖曳時，使用者在 Claude 桌面版的對話按停止：拖曳在按下後約 1.2 秒中斷，完整拖曳約 2.9 秒；最後一個拖曳事件之後 1 毫秒內就放開，只有按下 1 次、放開 1 次，沒有重送。活動紀錄為 `OUTCOME_UNKNOWN`；之後系統沒有按住的鍵或按鈕，再點一次也正常送達一次。沒有量從按下停止到放開的時間。按住點擊與按鍵的客戶端取消沒有另外測，它們的中止放開已在 0.128.50 通過。
- **先前以子代理嘗試（2026-12-25，已公證安裝的 0.128.56／build 288，macOS 27.3，合成小程式）：BLOCKED，沒有送出任何輸入。**做法是讓 Claude Code 的子代理拖曳，按下後立刻停掉它。子代理使用自己的 Helper 連線，因此第一次截圖就要先詢問是否允許；詢問送到對話裡，但 Claude 桌面版沒有顯示（見 AUTH-01）。0.128.57 修正詢問後重試：子代理的連線有螢幕錄製、沒有輔助使用權限，拖曳回 `PERMISSION_DENIED`，沒有送出，所以仍無法用子代理測。對照用的完整拖曳（32 個中間點）正常：按下 1 次、拖曳 388 次、放開 1 次，共約 3.3 秒，足以在途中取消。
- **按住途中中止時的放開（2026-12-25，已公證安裝的 0.128.50／build 282，macOS 27.3，合成小程式）：PASS。**`hold_ms=1000`，按下約 0.3 秒後視窗自己移動 40 點：滑鼠在移動後約 20 毫秒放開，Shift+H 的兩個鍵也在約 25 毫秒內依序放開，都回 `OUTCOME_UNKNOWN` 且沒有重送；之後系統沒有殘留按住的鍵或按鈕。由客戶端取消走同一段中止程式，但沒有直接測。
- **點在通知橫幅上（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**合成通知橫幅顯示時，前景點擊該位置回「covered by another visible window」，沒有送出；橫幅消失後點同一位置有送出，之後工具發現該點又被別的視窗蓋住，如實回 `OUTCOME_UNKNOWN`。取消時的放開時機仍未測。
- **前景（`background:false`）點擊（2026-12-23，已安裝的 0.128.35／build 267，macOS 27.3，合成小程式）：FAIL，KNOWN ISSUE。**目標在最前面、該點沒有東西遮住時，`mac_computer_use` 點擊仍回 `STALE_SCREENSHOT`「covered by another visible window」，沒有送出事件。原因與 WIN-01 相同：通知中心的全螢幕透明視窗被當成遮擋物。只測了點擊；拖曳走同一個檢查。由對話直接呼叫工具，未使用案例的 runner。 0.128.36 已修正，見 WIN-01。2026-12-24 以已安裝的 0.128.36／build 268 重測 PASS：通知中心視窗仍在最上層時，點擊恰好送達一次；拖曳收到按下 1 次、拖曳 6 次、放開 1 次；被另一個 App 蓋住後，用蓋住前的截圖點擊仍回 `STALE_SCREENSHOT`，沒有送達。點在真正的通知橫幅上未測。
- **狀態：合成 GUI receiver acceptance PASS（24 個 runner contract tests：PASS）；cancel-time release race NOT RUN。**入口：[背景輸入 fixture](../tests/test_background_input_fixture.py)。此為本機合成 AppKit acceptance，真實 App 驗收仍留在最後階段。
- **環境與前置條件：**runner 建立唯一暫存 UUID fixture；`mac_launch_app` 正常啟動時照常驗證 cold launch／reuse，僅在確認未送達的 `APP_NOT_FOUND` 才使用 exact-path fallback。合成清單／畫布有固定選取及筆畫計數；server 與 fixture 位於同一登入 desktop。
- **操作步驟：**先測 modifier click down/up mask，再測經過三個 synthetic waypoints 的 drag；分別以 hold_ms 測 click/key，取消前確認有 receiver reset。每次都使用 fresh screenshot ID；取消後執行一個乾淨 baseline click 檢查是否殘留按鍵或滑鼠按下。
- **通過／失敗判準：**接收端 modifier mask、選取範圍、路點／單條筆畫、按下／放開次數和 hold duration 均與 case 一致；取消後所有代理持有輸入都釋放；失敗回報 unknown outcome 且不重送。
- **停止／安全條件：**若 `APP_NOT_FOUND` 的 delivery 不是明確 `false`，或 foreground／cursor／bundle identity／process count 無法確認，停止並安全清理；不重複登記、不重置 Launch Services database，也不改在真實 App 驗收。fallback 成功時只繼續驗收手勢 receiver，不把 `mac_launch_app` cold launch／reuse 記為通過。
- **證據欄位：**OS/server/fixture 版本、gesture enum、receiver event counts、modifier mask match、release verified、cancel reason、foreground/pointer changed、cleanup。
- **2026-12-21 runner 增量與 live acceptance：**fixture receipt 現記錄 receiver 有序 down/drag/up 點位，並以接收端 monotonic uptime 計算 mouse/key hold duration；autorepeat 不會重設首次 key-down 時點。完整本機 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer sh scripts/ci.sh` 在隔離 snapshot 的 host-permitted 執行 exit 0；首次 sandbox 執行因 SwiftUI macro/plugin response 失敗。24 個 runner contract tests、focus visual contract、`git diff --check` 均 PASS，沒有觸發 GitHub workflow。fresh-build repo-local server 的 AX-opaque live fixture PASS：冷啟動／reuse、錯 token/app/bounds/mode fail-closed、背景 scroll/click/Unicode/Enter、modifier click／double-click、三個 drag waypoints、200 ms held click 與 held space key，均由 AppKit receiver 收到精確收據；AX/window tool calls 為 0，foreground 與 cursor 全程不變，fixture 已清理。未操作 LINE／WeChat 對話。cancel-time release race 未在 runner 覆蓋，列為 **KNOWN ISSUE / NOT RUN**；真實 App acceptance 仍留在最後階段。

### CLIP-01：合成 PNG／RTF 貼上與接收端驗證

- **PNG、樣式與剪貼簿變更（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式）：PASS。**一般的背景文字欄沒有貼入 PNG，回 `verified=false`，剪貼簿還原。小程式自行處理 Command-V 時：PNG 恰好貼上一次，尺寸 12×8，顏色讀回值因色彩轉換略有差異；RTF 文字正確，只有 `BOLDMARK` 是粗體；兩者都回 `verified=true`。貼上途中由小程式改寫剪貼簿時，較新的內容保留，回 `clipboard_restored=false`、`clipboard_change_preserved=true`。測試前後剪貼簿都是空的。
- **最近實機結果（2026-12-23，macOS 27.3，合成 AppKit 小程式，原生文字欄，RTF）：貼上 FAIL，如實回報 PASS。**0.128.30（build 262）與 0.128.31（build 263）的 `mac_paste_file` 都送達 Command-V，但背景視窗不是 key window，App 沒有執行貼上。0.128.31 回報 `OUTCOME_UNKNOWN`、`verified=false` 並說明原因；剪貼簿還原、前景未改變。原生文字欄的 PNG、樣式核對、貼上途中的剪貼簿變更：NOT RUN。
- **瀏覽器類 App 實機結果（2026-12-23，macOS 27.3，0.128.31／build 263）：Firefox PASS（格式除外），Chrome 與 Electron FAIL。**使用 Chrome 159.0.8154.113、Electron 43.8.13（Chromium 150）與 Firefox 162.0.1 的獨立副本；副本改了 bundle ID、重新 ad-hoc 簽署、使用空白設定檔，只開本機合成網頁。由網頁記錄收到的事件。
  - **Firefox：**欄位先在前景取得焦點，再退到背景。RTF（檔案與剪貼簿來源）只貼入純文字，粗體遺失；PNG 收到 105 bytes 的 `image/png`，圖片顯示正確。背景點擊（`mouse` 與 `sky_click`）都沒有送達網頁，因此無法只靠背景操作對焦。
  - **Chrome 與 Electron：**RTF 與 PNG 都沒有貼入，網頁沒有收到 Command-V 的 `keydown` 或 `paste` 事件；同一欄位在背景收得到一般字母鍵。欄位先在前景取得焦點後，以剪貼簿 RTF 重測，結果相同。兩者都收到 `mouse` 背景點擊；`sky_click` 後，Electron 只記錄到欄位取得焦點，沒有 `mousedown`，Chrome 沒有任何事件。
  - **回報：**12 次貼上中，11 次回傳 `verified=false`，包括 Firefox 貼上成功的 3 次；Chrome 欄位可由 AX 讀取時的 1 次回報 `OUTCOME_UNKNOWN`。沒有誤報成功。Chrome 與 Electron 也忽略 Command-V，但 0.128.31 的工具說明只提到原生 App；0.128.32 已補上。
  - **剪貼簿：**每次都回報還原，前景未改變。原本只有 `public.rtf` 的合成項目，在 Firefox 貼上並還原後，多出 UTF-16 與 UTF-8 純文字類型。原因已查明，不是還原錯誤：macOS 會替寫入的 RTF 自動提供純文字版本；以獨立的具名剪貼簿重現，不使用 MacControl 程式碼、單純寫入 RTF 也會出現。測試用的寫入工具寫完立即結束，所以原先只看到 RTF。擷取與寫回的內容都只有 RTF。
  - **前景 Command-V 對照（2026-12-23，0.128.32／build 264，同樣做法的 Chrome 159.0.8154.113 與 Electron 副本、同一測試頁）：PASS。**以 `mac_type_text` 前景模式各貼上一次合成純文字，兩頁都收到 Command-V 與一次 `paste` 事件，欄位出現完整文字，剪貼簿還原。因此測試頁本身能貼上，先前收不到是背景送出造成的。送出前曾被 `BUSY`（兩次）與 `STALE_SCREENSHOT`（一次）拒絕，網頁確實沒有收到事件。
  - **不適用：**前景貼上 RTF 與 PNG。貼上工具只支援背景，沒有可測的前景功能。
- **貼上成功的回報（2026-12-23，0.128.32／build 264，合成 AppKit 小程式）：PASS。**`mac_paste_file` 在背景貼上 RTF，回傳 `verified=true`；欄位只多一次正確內容，剪貼簿還原，前景未改變。這個小程式自行處理 Command-V，因此不代表一般 App 會接受背景貼上。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：READY FOR OPT-IN（named-pasteboard synthetic receiver contract PASS；實際 GUI receiver acceptance 尚未執行）；本次 GUI 結果：NOT RUN。**`tests/ClipboardFileTransferTests.swift` 的 named-pasteboard integration 預設跳過；在具備 AppKit pasteboard service 的 host-permitted local process 中，以 `MACCONTROL_RUN_PRIVATE_PASTEBOARD_RECEIVER_TESTS=1` 執行，驗證 PNG／RTF bytes、privacy markers、原 synthetic item 還原與更新保護。此測試不碰 `NSPasteboard.general`、不開 GUI、不送 Cmd-V，也不代表實際 receiver pixel/style handling。
- **環境與前置條件：**合成 AppKit receiver 可正常啟動；唯一合成 PNG／RTF 位於本次 `.build` 暫存目錄；接收欄位已確認焦點且不是密碼欄位；操作者準備了可安全還原的測試剪貼簿。
- **操作步驟：**用最新 screenshot token 對 fixture 貼一次 PNG，再貼一次有固定 bold marker 的 RTF；receiver 檢查解碼 pixel hash 和 attributed text style。另在測試中途由另一個受控 fixture 改變剪貼簿，檢查不覆蓋較新資料。
- **通過／失敗判準：**receiver 收到正確 image/style；結果不回傳 payload/path；clipboard 只在 changeCount 未變時還原；焦點改變、拒絕讀取或格式超限時送出次數為零。
- **停止／安全條件：**不得使用使用者文件或一般 clipboard 內容；若無法確認 clipboard 原值／測試值，或 guarded fallback 無法確認 exact fixture launch，立即 skip。macOS 無 compare-and-swap，並行剪貼簿變更時不宣稱可完全避免極窄競態。
- **證據欄位：**格式 enum、byte/pixel count bucket、receiver hash/style match、delivered/verified bool、clipboard changeCount changed、restore result、focus changed、cleanup。

### CLIP-02：`mac_paste_clipboard` 單一合成來源與變更保護

- **剪貼簿來源的 PNG（2026-12-25，已公證安裝的 0.128.49／build 281，macOS 27.3，合成小程式，小程式自行處理 Command-V）：PASS。**恰好貼上一次，`verified=true`，合成來源還原。未使用 GUI runner。
- **最近實機結果（2026-12-23，macOS 27.3，與 CLIP-01 同一小程式，RTF）：貼上 FAIL，如實回報 PASS。**0.128.31 的行為與 CLIP-01 相同，合成來源貼上後還原。測試前剪貼簿為空，測後只清除合成內容。這次是手動操作，沒有使用下述 GUI runner；剪貼簿來源的 PNG：NOT RUN。瀏覽器類 App 的結果見 CLIP-01。
- **GUI runner 實機紀錄（2026-12-26，已公證的 0.128.66／build 298，macOS 27.3，使用者在平常的帳戶執行，並事先同意覆蓋剪貼簿）：PNG、RTF 各一輪皆 PASS。**
  - 兩輪都回報 `OUTCOME_UNKNOWN`、`event_posted=true`、`delivered=unknown`、`verified=false`；receiver 收到 0 次 Command-V；`clipboard_restored=true`；前景與游標不變；fixture 已清除。
  - 不代表貼上成功，也不測受控的剪貼簿更新競態。
  - 前兩次執行因測試程式的問題失敗，產品行為正確：fixture 的 bundle ID 以 `tw.com.eaman.MacControl.` 開頭，被當成 MacControl 本身而直接拒絕；fixture 沒有 Dock 圖示，`mac_screenshot` 找不到。六個 GUI 測試檔與一個 fixture 原始檔的 bundle ID 都改為 `tw.com.eaman.MacControlTest.`，其他 GUI runner 改名後，2026-12-26 已實機重跑並通過；`test_window_occlusion_keep_alive.py` 在使用者關閉幕前調度後跑過。
- **GUI runner 通過標準已修正（2026-12-23；當時未實機執行）：**合成 receiver 不會插入任何內容，不論是否收到 Command-V，文字與游標都不變，所以 runner 現在只接受「沒有貼進去」的如實回報：`OUTCOME_UNKNOWN`、`event_posted=true`、`delivered=unknown`、`verified=false`，且剪貼簿已還原或回報保留了較新的內容。工具回報成功即為 FAIL。receiver 收到零次或一次 Command-V 都可接受，兩次以上為 FAIL。離線 contracts 11 項 PASS。
- **較早的狀態（目前結果以本案例的實機紀錄與文件開頭的清單為準）：PARTIAL LOCAL PASS（named-board source integration focused run：PASS；GUI payload consumption／receiver readback：NOT RUN）。**`MACCONTROL_RUN_NAMED_PASTEBOARD_SOURCE_TESTS=1` 明確 opt-in 執行 production `ClipboardFilePayload.readClipboard(formatName:from:)`；它只使用 UUID-unique synthetic named pasteboard，驗證 PNG／RTF bytes、`sourceChangeCount` 與 read-only operation 前後 board state。本機 host-permitted focused command：`MACCONTROL_RUN_NAMED_PASTEBOARD_SOURCE_TESTS=1 /Users/rudin_yu/codexworkspace/mac-control-mcp/.build/clipboard-source-baseline-default.lsPRpp/clipboard-file-transfer-tests`，輸出 `Named-pasteboard source integration passed.`；default-off focused compile/test 也 PASS。這項測試不啟動 MCP server、GUI 或 receiver，不讀寫 `NSPasteboard.general`、不送 Cmd-V、不碰第三方 App。changeCount race 仍由 deterministic injected-count unit tests 覆蓋，不以時序競爭測試模擬。`tests/test_clipboard_source_fixture_runner.py` 的 9 項 offline contracts 與完整本機 `scripts/ci.sh` 的既有通過紀錄不變；實際 payload consumption 與 receiver readback 仍未執行／屬 known issue。
- **環境與前置條件：**named-board integration 使用固定合成 PNG／RTF 與唯一 UUID 命名的 pasteboard，需明確設置 `MACCONTROL_RUN_NAMED_PASTEBOARD_SOURCE_TESTS=1` 並在可用的 AppKit pasteboard service 中執行。上述 host-permitted focused command 已 PASS，不需專用登入帳戶或 MCP／GUI。若要另跑 GUI receiver runner，須在專用、可丟棄的測試帳戶，或帳戶使用者已同意失去目前剪貼簿內容的帳戶執行，並先由操作者明確設置 `MACCONTROL_RUN_CLIPBOARD_SOURCE_FIXTURE=1`、`MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_USER_IDLE=1`，以及 `MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_DEDICATED_ACCOUNT=1` 或 `MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_REPLACE_MY_CLIPBOARD=1`，以及此 checkout `.build/` 內的本機 MCP server 和 `MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_FORMAT=png` 或 `rtf`。runner 不驗證聲明；聲明必須屬實。任何一項缺少時，在啟動 server、fixture、輸入或存取 general pasteboard 前安全 skip。
- **操作步驟：**named-board test 寫入合成 PNG、RTF 與 marker bytes 後，捕捉 AppKit 寫入後實際的 baseline type set 和每種 type bytes；PNG／RTF／marker types 必須在 baseline 中且 bytes 完全吻合。接著先後呼叫 production reader 選取 png、rtf，確認兩個 payload bytes 及 `sourceChangeCount`；每次 read 後都要求 type set、baseline data 與 changeCount 保持不變。此 test 不改變既有 receiver runner opt-in。要執行 GUI runner 時，只有三項聲明全通過後才啟動本機 MCP server；同一 session 的 `mac_status` 必須確認桌面解鎖、Curtain 關閉、既有 Accessibility／Screen Recording／display 可用、前景身份明確且游標穩定。runner 建立 UUID-scoped 合成 receiver，僅寫入一筆固定 PNG 或 RTF，記錄 changeCount metadata；確認 seed 未變後以新背景 screenshot token 點擊 receiver 一次，再取新 token 呼叫一次 `mac_paste_clipboard`。receiver 只記錄收到幾次 Command-V，不呼叫 `super.paste`、不讀或消費 clipboard payload。不得在真實 LINE／WeChat 或其他第三方對話測試。
- **通過／失敗判準：**named-board source integration 的 PASS 代表 production reader 讀回 exact PNG／RTF bytes 並綁定相同 `sourceChangeCount`；每次 read 後 board type set 必須與實際寫入後捕捉的 baseline 完全相同，baseline data 與 changeCount 都不變。失敗訊息只帶 stage/check enum，不輸出 payload 或 clipboard bytes。這不代表 GUI receiver 已接收或消費 payload，也不測 source-read 與 Command-V 間的 timing race。GUI runner 的 PASS 只代表工具對沒有變化的欄位回傳上述 `OUTCOME_UNKNOWN`，且呼叫後約一秒內 receiver 最多收到一次 Command-V；不代表貼上成功，也不測 `verified=true` 的成功回報。圖片像素／RTF style payload consumption、receiver readback、restore 後內容驗證以及受控 clipboard 更新競態仍是 known issue，這些部分沒有實機測過。
- **停止／安全條件：**沒有專用帳戶或覆蓋剪貼簿的同意、任何前置狀態不明、前景／游標改變、seed changeCount 已變、目標 PID／bundle 不符或 fixture 清理未驗證時立即停止；不重試貼上。runner 不備份／匯出 seed 前的任何 clipboard payload；fixture 寫入 synthetic item 後不清空、不還原、不重寫。測試後 synthetic item 或更新後的 clipboard 可能仍留在該帳戶，操作者須自行管理。macOS 沒有 clipboard compare-and-swap，changeCount 檢查與派送之間仍有競態窗口。
- **證據欄位：**格式 enum、synthetic byte count、receiver Command-V event count、`delivered`／`verified`、`clipboard_restored`／`clipboard_change_preserved` 的 tool metadata、cleanup 固定值 `not_attempted`、synthetic item may remain、是否使用 guarded launch fallback；不記 payload、檔名、clipboard 文字或使用者原值。

### ADAPTER-01：OpenAI／Claude 格式的本機合成 request mapping

- **重跑（2026-12-26，已公證的 0.128.66／build 298，macOS 27.3，合成小程式，改用 `tw.com.eaman.MacControlTest.` 識別碼後由使用者執行並允許）：PASS。**OpenAI 格式的 Shift 點擊與 Anthropic 格式的點擊都各送達一次，前景 App 與游標不變。
- **2026-12-26 Python 直接連線的點擊與拖放（已公證安裝的 0.128.58／build 290，macOS 27.3，記錄滑鼠事件的合成小程式，使用者在有輔助使用權限的終端機面板執行）：先 FAIL，修正後 PASS（5/5）。**
  - **先 FAIL（兩次都是 0/5）：**點擊與拖放都正確送達小程式，但 adapter 回報結果不明並停下。MacControl 對每次已送出的輸入都附上 `OUTCOME_UNKNOWN`（已送出、效果未驗證），adapter 卻把任何 `code` 當成失敗；離線假伺服器沒有這個欄位，所以沒有發現。
  - **修正：**adapter 接受這個代碼，其他代碼仍停下；離線假伺服器改為和真實回應一致。
  - **修正後 PASS：**OpenAI 格式的 Shift-click 與 4 點拖放，Claude 格式的點擊、按下／移動三次／放開，以及 `left_click_drag`。每個手勢只有一次按下與放開，拖放依序經過每個指定點（誤差 2.5 個截圖像素內），Shift 狀態正確，並回傳不同的新截圖。放開之前小程式沒有收到事件，也沒有送出呼叫。前景全程為 Claude，游標位置未變，`cursor_position` 維持停用。
  - **沒有測：**async adapter、其他動作（捲動、輸入文字、按鍵等）、舊的 GUI runner，以及真實的 provider API。
  - **浮動小視窗：adapter 不支援（2026-12-26 實機確認）。**adapter 固定使用背景模式，MacControl 在背景模式不接受浮動層的視窗：對只有浮動視窗的合成小程式截圖時回 `ACTION_UNSUPPORTED`，沒有送出輸入。先前由程式碼推測「點擊浮動視窗會誤報結果不明」是錯的，這個情況不會發生；為此做的 adapter 改動已還原。
- **2026-12-25 Python 直接連線（已公證安裝的 0.128.55／build 287，macOS 27.3，合成小程式）：PARTIAL。**連線由 Claude 啟動的 Python 建立，`mac_status` 回報有螢幕錄製、沒有輔助使用權限。
  - OpenAI 與 Claude 格式的截圖都成功，前景未改變：**PASS。**
  - 兩種格式的點擊，以及 `mac_ui_tree`、`mac_find`、`mac_window`，都因沒有輔助使用權限回 `PERMISSION_DENIED`，`delivered=false`；小程式沒有收到點擊：**安全拒絕 PASS。**
  - 點擊與拖放成功的路徑當時因沒有權限而 BLOCKED；2026-12-26 已由使用者在有權限的終端機面板執行，結果見上。CHAT-OPEN-01 與 DIALOG-01 也以同樣方式通過。
  - **已修正：**伺服器已回 `delivered=false` 時，adapter 原本仍說「可能已送出」，也沒有原因。現在兩種格式都說明沒有送出，並附上 `PERMISSION_DENIED` 的固定原因；同日以真實連線重測，小程式沒有收到點擊：**PASS。**
- **狀態：sync adapter 的點擊與拖放實機 PASS；sync／async adapters → production MCP stdio E2E：5/5 PASS；下述舊 GUI runner：BLOCKED before fixture launch。**入口：[本機 adapter runner](../tests/test_computer_client_gui.py)。
- **環境與前置條件：**使用隔離的 UUID-scoped `BackgroundInputFixture` 和本機 MCP session，以手寫 provider-shaped JSON 驗證；不安裝 SDK、不設定 API key、不連 provider 網路。執行需設定 `MACCONTROL_RUN_ADAPTER_GUI=1`、`MACCONTROL_ADAPTER_GUI_USER_IDLE=1` 和 `MAC_CONTROL_SERVER`，並由該 server 確認桌面解鎖、display、既有 Screen Recording／Accessibility、Screen Curtain off、已知前景與穩定游標；缺少或無法確認任何條件時，fixture 不會登記或啟動。
- **操作步驟：**OpenAI adapter 取得合成視窗 screenshot，以新 token 做一次 Shift-click 並檢查它回傳的新 screenshot。Anthropic adapter 先以成功的 `mouse_move` 設定虛擬游標，在 matching `left_mouse_up` 前依序送 `left_mouse_down` 和零至多個 `mouse_move`；receiver 在 up 前不得收到 click／drag 事件。另以至少三個 `mouse_move` 點（前兩點為中間 waypoint，最後一點為終點）做一次 segmented drag；matching up 後檢查只 dispatch 一個完整 drag、路徑順序正確且回傳新 screenshot。確認 toolset 仍停用 `cursor_position`。獨立 pixel inspector 與 receiver receipt 核對操作。Malformed input、orphan／duplicate gesture、stale token、waypoint limit、取消、timeout 與 no-retry 由離線 adapter tests 覆蓋。
- **通過／失敗判準：**OpenAI 收到一次 Shift-click；Anthropic 的未完成 down／move 階段為零 receiver 輸入，完成後只出現預期的一次 click 或 drag，mouse down/up 計數與 waypoint 順序完全符合該完整手勢，且 matching up 消耗當前 screenshot token 並回傳不同的新圖。`cursor_position` 必須保持 disabled。全程前景與實體游標不變；MacControl 對輸入仍回報 posted/unverified，不將 transport return 當成 UI 已驗證。
- **停止／安全條件：**沒有 idle 確認、MCP preflight 不安全或 Launch Services 無法解析唯一暫存 bundle 時立即 skip，並清理已登記／啟動的唯一 fixture；不請求或變更 TCC。若 MCP 在 fixture 啟動後失聯，只在 macOS 回報的 executable path 與 UUID 暫存 fixture 完全相符時才送終止訊號；無法確認時不送訊號並回報清理未驗證。macOS 的 PID path check 與 POSIX signal 之間仍有極短 TOCTOU 競態，沒有可用的原子 PID signal handle。禁止真實 provider API、帳戶、憑證、遠端 endpoint 或第三方 App。
- **證據欄位：**guard／preflight 結果、是否啟動 fixture、adapter action enum、MacControl dispatch 數、up 前 receiver event count、click／drag／waypoint 數量與順序 match、modifier mask match、新圖尺寸、`cursor_position` disabled、前景／游標變更與 cleanup；不記 screenshot、token、provider call/tool IDs、座標或 payload。離線 `tests/test_computer_client.py` 本次 135 tests 通過；live adapter-to-AppKit acceptance 仍 NOT RUN。
- **2026-12-21 production MCP session E2E：**在既有 `tests/test_maccontrol_mcp_transport_e2e.py` 擴充合成 stdio peer，涵蓋 sync OpenAI、sync Anthropic、async OpenAI、async Anthropic 四種 adapter/session 配對；完整比對 screenshot、click 的一次性 token sequence 與 tool arguments。Anthropic sync down、三個 move waypoints 在 matching up 前維持零 MCP dispatch；up 後只 dispatch 一次 exact ordered drag，且後續 click 使用新的 token。focused suite 5/5 PASS；測試只用手寫 provider-shaped input 和 local stdio fake，不載入 SDK、不連 provider、不開 GUI。Live adapter-to-AppKit acceptance 未執行：先前同一 opt-in GUI runner 的 child-server preflight 與外層 MacControl status 不一致，於 fixture launch 前停止；沒有操作 LINE／WeChat 或真實對話。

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
- **Launch Services 暫存 App：**production `mac_launch_app` 仍可能在 `LSRegisterURL` 成功後回 `APP_NOT_FOUND`。只有 `tests/test_background_input_fixture.py` 加入 runner-only guarded fallback：錯誤必須明確 `delivered=false`，且只對驗證過的唯一 UUID fixture bundle 使用 `/usr/bin/open -g -n`，前後都核對 process、foreground 與 cursor。這不改 production launch path，也不驗收其 cold launch／reuse；其他 runner 仍可能被該問題阻擋。任何不明結果都停止並安全清理，不反覆登記、不 reset/重建 Launch Services database，也不更動系統設定。
- **Safari scope：**依使用者指示，Safari download tracking、browser upload 與其他 Safari-specific browser work 均不列入後續交付或實機驗收；既有程式碼維持不變。
- **純視覺焦點：**目前 LINE／WeChat 的可視焦點證據不足；畫面上 caret 樣像素變化不能證明欄位已聚焦。純視覺正式路徑停止後，不打字、不選取、不清理、不按 Enter。AX 驗證路徑與 pure visual 路徑分別記錄。
- **遮蔽／區域等待：**SkyLight private SPI、Stage Manager thumbnail、WindowServer 幾何與遮擋證明依 macOS/桌面狀態改變。任何不可證明情況屬 `SKIP/unsupported`，不能要求操作者移動視窗或切換 Space 以湊通過。
- **剪貼簿競態：**macOS 不提供 pasteboard compare-and-swap；只在受控測試剪貼簿中使用 synthetic payload。若 changeCount 改變，不還原舊 payload，也不重送貼上。
- **測試結果保存：**`PASS` 只限該 OS/App/browser/fixture 組合與當次條件。報告不含 image/text payload，失敗時記固定 reason code、計數和清理狀態；未測項目保持 `NOT RUN`，不可由離線 unit tests 推論為實機通過。
