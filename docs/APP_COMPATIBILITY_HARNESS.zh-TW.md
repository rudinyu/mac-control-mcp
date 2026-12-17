# LINE／WeChat 相容性驗收工具

這組工具把真實 App 檢查和合成聊天室分開。真實 App 只會在搜尋欄暫時寫入並還原測試標記；合成聊天室才會測送出事件。輸出 JSON 只包含 App/macOS 版本、視窗情境、像素尺寸、路徑、計數和狀態。搜尋字串、OCR 文字、聊天內容和截圖不會寫進結果檔。

## 合成聊天室

先跑接收端測試。它只使用 Python 標準函式庫，不需要瀏覽器、網路服務或額外套件：

```sh
python3 tests/test_synthetic_chat_fixture.py
```

需要用瀏覽器手動檢查時，啟動只綁定 loopback 的本機頁面：

```sh
python3 tests/fixtures/synthetic_chat_fixture.py --port 8765
```

開啟程式列出的 `http://127.0.0.1:8765/`。頁面提供兩筆同名的 `Alex Fixture`、可調整的搜尋延遲、搜尋欄、選取結果、草稿欄及合成訊息。按「Reset fixture」會清空查詢、選取、草稿、訊息和所有計數，再套用頁面上的延遲值。伺服器只保留記憶體狀態，結束後即消失。

可用 `/api/state` 讀取接收端實際狀態；`/api/reset`、`/api/config`、`/api/search`、`/api/select`、`/api/draft` 和 `/api/send` 是頁面及自動化測試共用的本機 API。計數分開回報 search、click、type、send 與 total。測試會從接收端核對選到的 thread ID、草稿、實際訊息與送出次數。

要離線驗證 production `BrowserWorkflowRunner` 的選取、草稿與單次送出路徑，可執行：

```sh
python3 -B tests/test_synthetic_chat_workflow_integration.py
```

此 component integration 使用確定性的 browser-tool transport，經 loopback API 更新同一個合成 receiver，並核對唯一選到 `alex-02`、草稿文字及恰好一次的接收事件。不啟動瀏覽器、GUI、擴充功能或真實聊天 App；它也不代表真實 DOM／extension、AX 或視覺路徑已通過驗收。

## 真實 LINE／WeChat 搜尋欄

只在已登入、已解鎖且已授權背景截圖與輸入的桌面工作階段執行。先讓 LINE 或 WeChat 留在背景，前景切到另一個 App；工具不會啟動或切到目標 App，也不會改變 Space、視窗位置或 Stage Manager 設定。

AX 路徑先從完整的 `mac_window list` 結果確認唯一、未最小化的主視窗。截圖使用 `mac_screenshot_markup` 並傳入同一個視窗 ref；AX 搜尋也限定在該視窗。搜尋須回傳完整且唯一的精確文字欄位結果，並以欄位 ref 再讀一次角色、標籤和值。若只找到部分結果，即使精確欄位可讀，也只回報 `partial`，不輸入，因為尚未能證明沒有另一個相同欄位。未完成搜尋且沒有結果時也不會宣稱欄位不存在。

AX 路徑範例：

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py line \
  --route ax --window-state visible \
  --output /private/tmp/line-compat-result.json
```

WeChat 將 `line` 改為 `wechat`。若 Spotlight 找不到唯一安裝版本，從 App 的「關於」視窗讀出版本並加上 `--app-version 4.2.1`。結果必須同時記錄 macOS 版本和 App 版本；缺少任一版本時測試不會輸入。

可重跑的 `--window-state` 值為 `visible`、`covered-same-space`、`stage-manager-thumbnail` 和 `other-space`。這是操作者宣告的測試情境；工具不會自行切換 Space 或遮住視窗。若測 Stage Manager 縮圖，先在視窗完整可見時記下全尺寸像素，再執行：

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual --window-state stage-manager-thumbnail \
  --baseline-pixels 2582x1280
```

`--route visual` 用 `mac_computer_use` 取得完整背景視窗圖像；每個滑鼠或鍵盤動作都使用前一張圖像的一次性 `screenshot_id`，並固定相同的 `window_id`，再讀取動作後的新圖像。若 App 有多個可用視窗，第一次執行會回報候選 `window_id` 與邊界，不會輸入。只選擇你要驗收的視窗 ID，並用 `--window-id` 重跑；工具會再取得候選清單、確認 ID 仍在清單內，接著以該 ID 擷取新圖像並綁定後續動作。候選視窗標題不會輸出。ID 不在目前候選清單或截圖尺寸不符時會停止，不會輸入。此路徑不呼叫 `mac_find`、`mac_ui_tree`、`mac_ax_action`、`mac_window`、`mac_screenshot_markup` 或 `mac_mouse`，不依賴 AX 欄位值、焦點讀取或清理。

預設點擊沿用 `mac_computer_use` 原有路徑。需要驗證純視覺 SkyLight 點擊時，可加 `--click-method sky_click`；欄位定位與清理兩次點擊都會把 `method=sky_click` 和當下 `mac_computer_use` 截圖的同一個一次性 ID 傳給 `mac_computer_use`。這是該工具自己的 SkyLight 路徑，不呼叫 `mac_mouse`、不混用兩種工具的截圖 ID，也不會在 SkyLight 失敗時改走預設點擊。此方法不使用 AX 點位查找，也不移動實體游標；它與下方 `--route visual-ax` 使用的 `mac_mouse method=sky_click` 是不同路徑。2026-12-12 的實機紀錄使用預設點擊，並不代表這個選用方法已通過 LINE／WeChat 實機驗收。

若使用的伺服器版本支援 `wait_after_ms`，可在純視覺路徑加 `--wait-after-ms 0` 至 `--wait-after-ms 5000`，讓 `mac_computer_use` 在每次點擊後、回傳該次點擊的新截圖前等待指定毫秒數。此參數只會附在搜尋欄定位及清理用的 `action=click`，不會改動截圖、打字或按鍵呼叫，也不會額外或重試點擊。等待不會降低空白提示、游標、標記和選取的視覺確認條件；證據不足仍會停止。

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual --click-method sky_click --wait-after-ms 650 \
  --window-state visible --baseline-pixels 2582x1280
```

若需要觀察點擊後可能閃爍的插入游標，可加 `--diagnose-focus`。此模式仍要求點擊前正向辨識到空白欄位提示，只執行一次欄位定位點擊，接著最多取得 6 張普通背景截圖，固定間隔 250 ms，整個觀察窗上限 2500 ms。每次擷取都重新驗證前景、解鎖及 curtain-off 狀態、實體游標、原 PID、視窗 ID、影像尺寸與視窗幾何；任一條件失效或超出觀察窗便立即停止後續擷取。結果只含固定分類的逐影格像素候選狀態與交替／持續／未觀察到的摘要，不輸出圖片、OCR 文字或絕對／像素座標。普通 `action=screenshot` 會取代點擊的一次性 ID，回傳 `keyboard_ready=false`；診斷不會重用該 ID 或任何新 ID 執行輸入，且以 `overall=diagnostic_only` 結束，不打字、不送 key、不重試點擊或清理。截圖或像素裁切逾時／回覆不完整時會停止，`host_state_status=unverified`；後續狀態查詢不會追認該影格。像素候選與交替圖樣都不能證明欄位已取得焦點，也不算相容性通過。

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py line \
  --route visual --click-method sky_click --wait-after-ms 500 --diagnose-focus \
  --window-state visible --baseline-pixels 2130x1532
```

LINE 與 WeChat 的選用命令如下。只有在已確認搜尋欄為空、目標 App 留在背景且桌面已解鎖時才執行：

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py line \
  --route visual --click-method sky_click --window-state visible \
  --baseline-pixels 2130x1532
```

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual --click-method sky_click --window-state visible \
  --baseline-pixels 2582x1280
```

若只需檢查 WeChat 的截圖與 OCR，可加 `--diagnose-wechat-ocr`。它在同一張完整背景截圖上執行全圖辨識及正式備援使用的兩個重疊英文 ROI，並以正式路徑相同的正規化規則只計算精確 `Search`，不把包含 `Search` 的較長文字算成候選。輸出只用固定分類表示全圖及各 ROI 的候選為零、一個或多個，唯一候選是否達到 `0.82`，兩個 ROI 的幾何是否一致，以及同一個正向空欄提示檢查是否通過；若不通過，`failure_detail.stage` 和 `failure_detail.cause` 會指出第一個拒絕條件。另有亮度／對比／裁切品質桶。結果不含 OCR 原文、聊天內容、圖片、像素座標或信心數值。`route_status` 表示畫面條件是否符合正式欄位判定路徑，並不表示視窗唯一、焦點已確認或可輸入。此模式不點擊、不輸入、不送按鍵，也不讀取或改寫草稿；它只用 `mac_status` 的前景、鎖定狀態與游標穩定性，以及 `mac_computer_use` 的截圖，不呼叫 AX 搜尋或讀值。多視窗時仍須用回報的視窗 ID 重跑；結果會標示 `pinned_id_full_frame`，表示已取得該 ID 的全尺寸截圖，但沒有證明它是唯一正確的主視窗。

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual --diagnose-wechat-ocr --window-state visible \
  --baseline-pixels 2582x1280 \
  --output /private/tmp/wechat-ocr-diagnostic.json
```

若要驗收已知 AX 可讀的搜尋欄，可用 `--route visual-ax`。它從完整背景截圖以 OCR 找到唯一搜尋標籤，再用完整、限定主視窗的 AX 搜尋和欄位讀回確認目標唯一且原值為空；截圖只負責定位，不用 OCR 區域推斷欄位值。它以該截圖的座標和 ID 呼叫 `mac_mouse method=sky_click`，擷取新圖後確認同一視窗，再用新 ID 呼叫 `mac_type_text`。輸入前需由 AX 確認同一主視窗內焦點是該角色與標籤的欄位；輸入後以目標欄位 AX 讀回唯一標記，清理也只在欄位目前仍完全等於本次標記時進行，並獨立讀回確認。這是「截圖定位、AX 驗證」的混合路徑，不代表純畫面路徑通過。

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual-ax --window-state visible --baseline-pixels 2582x1280
```

背景身分檢查使用 `mac_status` 的 `frontmost_bundle_id`；截圖工具的 `foreground_app_before`／`foreground_app_after` 則是 App 顯示名稱，必須與基準 `frontmost_app` 相同。兩種身分各自核對，不互相比較；若缺少基準顯示名稱或前後名稱不符，視覺路徑會在輸入前停止。

WeChat 多視窗範例：第一次不加 `--window-id` 執行；若結果列出 `window_candidates`，選擇要測的視窗 ID 後重跑：

```sh
MACCONTROL_RUN_APP_COMPATIBILITY=1 \
MAC_CONTROL_SERVER=/path/to/mac-control-mcp \
python3 tests/test_app_compatibility.py wechat \
  --route visual --window-state visible --baseline-pixels 2582x1280 \
  --window-id 12345
```

視覺路徑會在暫存目錄編譯本機 Apple Vision OCR helper。一般全畫面 OCR 每次最長等待 90 秒。WeChat 初始完整截圖若沒有 `Search` 候選，或只找到一個低於 0.82 信心值的候選，會對同一張記憶體內截圖執行一次候選標題備援；後續畫面只有全畫面恰好找到一個低信心候選時才會備援。全圖已有多個精確候選時不備援，沿用歧義拒絕。兩個重疊 ROI 覆蓋原標題候選範圍，使用英文辨識且關閉語言修正，整次備援最長等待 30 秒。兩個 ROI 都必須各自辨識到唯一、信心至少 0.82 的精確 `Search`，並且位置一致；若全圖有低信心候選，兩個 ROI 的位置還須與全圖候選一致。所有候選都會再次套用原標題幾何限制，且仍須通過空欄位檢查；任何歧義、信心不足、位置不符、空欄證據不足或逾時都停止後續輸入。其他 App 不啟用此備援。逾時、Vision 未實作或其他 helper 錯誤只回報安全錯誤類別，不輸出系統錯誤文字。OCR 文字、信心值與灰階裁切都只留在本機記憶體。輸入前必須在搜尋區域看見明確的空欄位提示；沒有辨識結果不能當成空白。若 Vision 同時輸出提示字和重疊在該提示字框內的文字片段，只有片段都屬於同一提示字且信心足夠時才視為同一個提示；任何框外文字、其他文字或不確定情況都會停止。這是由畫面標籤推導的啟發式區域，並非系統提供的原生控制項邊界。這項備援只加了離線合約覆蓋，尚未以 WeChat 實機截圖驗收。

WeChat 視覺路徑保留原有 `failure_reason` 值；能安全歸類時會另附 `failure_detail`，其 `stage` 與 `cause` 只取固定 allowlist，例如 `wechat_roi_first`、`candidate_count_zero`、`geometry_disagrees`、`field_empty_unproven`。此細節不含 OCR 原文、信心數值、座標、視窗識別資訊、截圖或輸入字串；無對應類別的錯誤不輸出此欄位。

輸入前會先確認搜尋區域只顯示空欄位提示，再以 `mac_computer_use` 點擊提示文字後方並檢查動作回傳的新圖。目前本專案尚無不依賴 AX 而可靠證明控制項焦點的方法；單張點擊前後的垂直像素變化可能來自未聚焦欄位的游標閃爍，因此不能當成焦點證明。正式純視覺路徑會在點擊後 fail-closed，不打字、不執行 Cmd+A 或 Backspace，也不會把此點擊列為已驗證。這避免搜尋欄實際未取得焦點時把測試字串打進其他位置，或誤動到舊草稿。AX 可讀時請使用 `--route visual-ax`；純視覺焦點證據目前列為已知問題。

要重新開放純視覺輸入，需先找到 WeChat／LINE 畫面上可獨立於游標閃爍辨認、且能區分聚焦與未聚焦搜尋欄的狀態訊號，並以合成視窗覆蓋聚焦閃爍、未聚焦閃爍、靜態、滑鼠懸停及無焦點等反例，再於目標 App 版本驗收。只有該訊號能正向識別目標搜尋欄後，才可作為打字、選取和清理的前置條件。像素候選或點擊事件已送出都不足以通過此門檻。

輸入路徑尚未解除上述焦點閘門前，不會進入標記讀回或清理流程。未來若取得可靠焦點證據，輸入後仍須在同一搜尋區域辨識到唯一的本次標記；清理前仍須再次確認焦點、標記仍是唯一文字，並以標記範圍的像素變化正向證明選取後才按 Backspace。任何 OCR、焦點或選取證據不足時都停止。工具永遠不按 Enter、不點聊天送出按鈕。

離線合約測試分別驗證焦點候選分類、焦點診斷的停止條件，以及正式純視覺路徑即使看到單張 caret 樣像素變化也不輸入。這些測試不代表 LINE 或 WeChat 已通過實機視覺驗收。

低階純畫面滑鼠與鍵盤操作另由 `tests/test_background_input_fixture.py` 在隔離的 AppKit 測試程式驗收。該 fixture 可使用 AX opaque 模式，並從接收端記錄確認輸入結果；它驗證 MacControl 的背景輸入機制，不代表 LINE 或 WeChat 搜尋欄已通過純畫面相容性。

AX 路徑會在記憶體保存原搜尋欄值，暫時附加本次唯一的測試標記，透過新的 Accessibility tree 獨立讀回，再只在目前值仍是「原值加上本次標記或其遭截斷的前綴」時還原原值並讀回確認。若值已改變成其他內容，工具不清除它，並回報清理狀態。`send`、`Enter` 計數固定為 0。

每次清理前都會再次確認原本的前景 App。若使用者切換 App 或前景身分無法確認，工具不再改動搜尋欄，將清理標為跳過，操作者可在本機手動移除本次測試標記。

輸出內各有 screenshot、click、type、send、readback、cleanup 狀態。背景前景 App 是否改變和實體游標是否移動只輸出布林值。工具不保存截圖或聊天內容；MCP 回傳的圖像與 OCR 只在本機程序記憶體短暫檢查。`--output` 使用新檔案建立模式及僅使用者可讀權限，拒絕覆寫既有檔案。

未設定 `MACCONTROL_RUN_APP_COMPATIBILITY=1` 時，程式只印出 SKIP 並結束。一般本機驗證請用語法檢查和合成聊天室測試；不要為了測真實 App 而啟動或切換 LINE／WeChat。

## 2026-12-11 手動補充實機紀錄

當日 Stage Manager 關閉時取得 LINE `2130x1532` 與 WeChat `2582x1280` 的完整背景視窗影像。LINE 的 `mac_computer_use` 截圖定位、點擊與輸入後以 AX 讀回標記，接著清理確認成功。WeChat 的 `mac_mouse method=sky_click` 以新截圖 ID 點擊，`mac_type_text` 使用點擊後新截圖 ID（回報 `key_method=windowed`）；AX 確認 Search 欄取得焦點、讀回標記並確認清理成功。

這些是手動補充證據，與自動化合約測試分開。2026-12-11 的舊版純 `--route visual` 自動路徑曾在 LINE 因 `visual_search_field_not_proven_empty` 停止，WeChat 的 `mac_computer_use` 點擊也曾回報 `visual_click_or_empty_state_not_confirmed`。`--route visual-ax` 使用的 `mac_mouse method=sky_click` 是另一條截圖加 AX 驗證路徑，不代表純視覺 SkyLight 點擊已支援。紀錄不包含聊天文字或截圖。

## 2026-12-12 純畫面實機紀錄

在 macOS 27.2.1 暫時關閉 Stage Manager 後，使用 `--route visual` 測試 LINE 26.6.0 與 WeChat 4.2.1。兩者分別取得 `2130x1532`、`2582x1280` 完整背景截圖，並正向辨識到空白搜尋欄提示。每個 App 的 `mac_computer_use` 點擊後，測試都因無法從畫面確認插入游標而停止；這可能是焦點未取得，也可能是游標閃爍等視覺判讀限制，不能單憑這項結果判定原因。兩次均未輸入文字、按 Enter 或送出訊息；前景 App 與實體游標未變。Stage Manager 隨後恢復為原先的開啟狀態。完整的純畫面輸入與清理驗收尚未通過。

同日另以 `--click-method sky_click` 驗證選用的 `mac_computer_use` SkyLight 點擊路徑。LINE 的 `2130x1532` 完整背景截圖正向辨識到空白提示，單次點擊已回報發送，但點擊後仍未觀察到插入游標（`visual_focus_caret_not_observed_in_search_region`）。WeChat 使用視窗 ID `225` 取得 `2582x1280` 完整背景截圖並辨識到空白提示；單次點擊後無法確認點擊已發送或空白提示仍存在（`visual_click_or_empty_state_not_confirmed`）。兩次都沒有輸入標記、按 Enter 或送出訊息，前景 App 與實體游標未變；沒有重試點擊。

一般純視覺輸入驗收不會在點擊後輪詢游標，因普通 `action=screenshot` 會取代點擊回傳的 token 並回傳 `keyboard_ready=false`，不能再安全打字。另行的 `--diagnose-focus` 現在只以這種普通截圖做唯讀、多影格觀察；它永不繼續輸入，並明確以診斷結果結尾。就算畫面出現交替的游標樣像素，也不能判定焦點成立；未通過視覺或 AX 焦點驗證的正式輸入路徑仍會停止。

另一次使用 `--wait-after-ms 500` 的驗收中，LINE 點擊一次且回報已發送，但仍未觀察到插入游標；WeChat 的搜尋標籤 OCR 信心不足，因此未點擊。兩者都沒有輸入文字或按 Enter，前景 App 與實體游標未變。

最新一次 `--diagnose-focus --wait-after-ms 500` 驗收中，LINE 使用 `sky_click` 點擊一次，點擊後仍辨識到原空白提示；點擊點、提示框左緣與右緣三個候選位置，在像素差異門檻 48 下的最長垂直變化列數及變化列數皆為 0。這只表示該張點擊後截圖在三個窄取樣位置沒有達到門檻的差異，不能證明點擊未生效或欄位未取得焦點。WeChat 的搜尋標籤 OCR 信心不足，點擊前即停止，沒有點擊。沒有輸入文字、按 Enter 或清理；Stage Manager 已恢復。

後續有界掃描版診斷在 LINE 點擊後掃描 337 個水平中心、51 列，沒有任何中心出現達到門檻的變化列，原空白提示仍被辨識。之後的唯讀 AX 檢查顯示搜尋 `AXTextField` 為焦點；由於此前已多次點擊，這不能證明最後一次點擊造成焦點。這項觀察支持「背景搜尋欄取得焦點時，仍可能沒有可觀察的游標像素變化」，所以純畫面驗收仍不能把點擊已發送或 AX 後續焦點狀態當成該次點擊成功的證明。WeChat 因點擊前 OCR 信心不足而未點擊。沒有輸入文字或按 Enter；Stage Manager 已恢復開啟。

Stage Manager 開啟時另做縮圖路徑安全驗收：LINE 26.6.0 使用基準尺寸 `2130x1532`，WeChat 4.2.1 使用基準尺寸 `2582x1280`。兩者都回報 `ACTION_UNSUPPORTED`，沒有可用的完整影像；WeChat 視窗 ID `225` 僅回報 `131x97` 點縮圖。兩次的 click、type、Enter、send 計數全為 0，前景 App 與實體游標均未變。這確認縮圖情況會安全停止，不代表完整純畫面輸入通過。

Stage Manager 關閉後，以當時僅支援「單一低信心候選」的 ROI 備援版本測試 WeChat `2582x1280` 完整背景視窗。全畫面 OCR 沒有找到 `Search` 候選（`visual_search_label_not_visible`），所以當時沒有啟動 ROI 備援，也沒有點擊或輸入。之後的唯讀 AX 檢查找到一個空值的 `Search` `AXTextArea`；前景 App 與實體游標未變，Stage Manager 已恢復。這項 AX 觀察不能算作純視覺通過。

之後測試新增的零候選備援：macOS 27.2.1、WeChat 4.2.1、指定視窗 `225`、完整基準尺寸 `2582x1280`。回報 `failure_reason=visual_search_label_fallback_unverified`；`target_window_status=ambiguous`，候選視窗為 `225` 與 `10193`。click、type、send 計數皆為 0，`foreground_changed=false`、`pointer_moved=false`；Stage Manager 已恢復開啟。這次是安全停止，尚未通過純視覺輸入驗收。僅記錄回報結果，不推斷是哪個 ROI 條件未滿足。

合成視窗的 Helper 中斷測試曾在啟用遮擋保持後，以另一個程序的 SkyLight 連線讀到不同狀態；該讀值不能作為 MCP 連線狀態或復原成功的證據，因此測試在終止 MCP 前停止。使用實際程序中斷、正式復原管理器及檔案模擬控制器的離線測試，可驗證紀錄與鎖的跨程序復原；原生 SkyLight 復原效果仍待以相同狀態來源或目標 App 的可觀察行為獨立驗證。

另以合成視窗驗收 `wait_region`：兩次 GUI 執行都在進入等待操作前安全跳過。第二次的啟動診斷確認原前景視窗仍可辨識，但測試 App 在排序後未能證明其視窗與原前景的遮擋關係，隨後自行退出；原因未確認。測試沒有送出鍵鼠輸入，幕前調度與原前景已恢復。離線幾何測試通過，但不能算作 `wait_region` 的 GUI 驗收通過。

加入固定代碼的失敗診斷後再次測試 WeChat，第一個 ROI 回報 `candidate_count_zero`，因而在點擊前停止；點擊、輸入及送出次數均為零，前景與游標未變。這只確認該次辨識結果缺少候選，不能推斷使用者介面實際不存在搜尋欄。合成視窗改用非阻塞的啟動驗證後，再次測得其視窗尺寸與預期不同，遮擋驗證未完成即自行退出；此時仍未進入 `wait_region` GUI 驗收。幕前調度及原前景均已恢復。

後續合成視窗重測時，WindowServer 先後回報過 `355×236`、`361×240` 和 `363×240`，測試的目標尺寸為 `360×240`；遮擋與尺寸條件尚未同時通過，因此依安全條件停止，沒有取得可用的 GUI 驗收結果。這些是測試視窗的量測值，不代表 LINE 或 WeChat 的視窗尺寸。

修正合成測試 App 的啟用類型及視窗座標後，GUI 測試已取得初始截圖，且 `wait_region` 回傳的穩定畫面顯示目標區由紅色變為綠色；但區域外動畫的前後取樣差異未達測試門檻，整體測試失敗，舊 ID 和持續變動逾時等後續斷言尚未執行。不能由此推論是動畫停止還是取樣時恰好顏色接近。測試未送鍵鼠輸入，幕前調度及原前景已恢復。

後續改用有界多次取樣，並同時檢查合成 App 的動畫計數與實際像素變化，完整 GUI 驗收已通過：指定區由紅轉綠並穩定、區域外像素持續變化、成功回傳新截圖 ID 且舊 ID 遭拒；指定區持續變動時在設定的 1600 ms 限期後回報 `TIMEOUT`，實測呼叫約 1608 ms，沒有回傳新圖。驗收過程沒有送出鍵鼠，前景及實體游標保持不變，幕前調度已恢復。這證明合成視窗的像素等待路徑，不代表 LINE 或 WeChat 的純畫面輸入已通過。

2026-12-12 另執行 `require_change` 測試，共 9 項通過：1 項合成視窗 GUI 測試確認舊畫面逾時、新畫面延遲出現後穩定、區域外動畫與持續變動時的有界逾時，其餘 8 項是離線幾何合約測試。A→B→A 循環另由 Swift 單元測試覆蓋。GUI 測試期間未切換前景或移動實體游標；這不代表 LINE 或 WeChat 的純畫面輸入已通過實機驗收。

同日唯讀檢查 WeChat 4.2.1：指定視窗 `225` 回傳完整 `2582x1280` 影像，另觀察到視窗 `10193`；指定 ID 只表示該視窗已被固定，沒有證明它是唯一或正確的主視窗。兩個英文 ROI 各有 1 個 high-confidence `contains` 搜尋候選（門檻 `>=0.80`），繁體中文與簡體中文 ROI 候選均為 0。這不符合正式搜尋欄驗收條件：正式條件要求精確 `Search`、信心至少 `0.82`、兩個 ROI 幾何一致，並有空欄證據。本次未點擊、未輸入或送出；前景 App 與實體游標未變。結果只供唯讀診斷，不能當作欄位唯一、空白或取得焦點的證明。

同日以合成視窗截圖驗證焦點像素分類 fixture：`focused_blinking`、`unfocused_static`、`unfocused_blinking` 三種接收端情境皆 PASS；receipt 確認 responder、key-window 與零輸入計數，兩種閃爍情境都能從背景畫面觀察到。前景與實體游標未變，Stage Manager 已還原。這只驗證 fixture 畫面和接收端結果，不代表多影格 `--diagnose-focus` 本身已完成 GUI 驗收，也不是 LINE 或 WeChat 的操作驗收。

另以合成 AX-opaque fixture 驗收截圖 token 與輸入授權：普通截圖後使用 `keyboard_ready=false` 的狀態送出 type，回報 `FOCUS_LOST`；點擊後 Unicode 文字由接收端精確讀回一次；重放同一點擊 token 回報 `STALE_SCREENSHOT`。前景與實體游標保持不變，Stage Manager 已還原。這些結果限於合成 App，不能視為 LINE 或 WeChat 真實搜尋欄輸入驗收。

另有 LINE 26.6.0 單次背景點擊後的觀察紀錄：全尺寸 `2130x1532` 背景截圖正向辨識到空白提示；以 `sky_click` 點擊一次後取得 6 張普通截圖，6 張逐影格皆為 `not_observed`，摘要為 `no_candidate_pixels_observed`，`host_state_status=verified`，且每張截圖回報 `keyboard_ready=false`。click 計數為 1，type、key、Enter、send 均為 0；前景 App 與實體游標未變，Stage Manager 已還原。這不是唯讀診斷，也不構成輸入驗收；沒有候選像素不能證明欄位未取得焦點。

## 2026-12-16 背景 AX／截圖驗收前置檢查（未進入輸入測試）

唯讀 `mac_status` 回報 Accessibility 與 Screen Recording 可用、Screen Curtain 關閉、桌面未鎖定、單一顯示器，當時前景為 WeChat。LINE 的 `mac_window list` 找到主 AXWindow 與一個 1×1 離屏 AXWindow。針對 `Search` AXTextField 的 `mac_find` 回報 `read_error`／`complete=false`；後續 `mac_ui_tree` 達 200 元素上限，讀取一頁額外直接子項也未找到搜尋欄，故不能據此判定控制項不存在。指定 LINE 主視窗的背景 `mac_screenshot` 回報 `ACTION_UNSUPPORTED`：ScreenCaptureKit 的視窗 owner 或完整 frame 與 AXWindow 不匹配；工具回報 LINE 留在背景，沒有提供影像。沒有送出滑鼠或鍵盤事件。

WeChat 當時已是前景 App，唯讀 `mac_find` 對 `Search` AXTextField／AXSearchField 均無命中，完整 58 元素 AX tree 也沒有 search role。為避免操作前景工作階段，沒有對 WeChat 輸入、點擊或擷取畫面。此次沒有取得 macOS 或兩款 App 的版本，因此 LINE／WeChat 背景搜尋欄 acceptance 均為 **NOT RUN**；這次檢查只記錄現場 AX／截圖限制，不代表搜尋欄不存在或操作失敗。
