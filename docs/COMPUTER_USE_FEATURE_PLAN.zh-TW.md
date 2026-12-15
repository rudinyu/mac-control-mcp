# macOS 背景操作功能計畫

基準為 2026-12-11 發佈的 [MacControl 0.18.0，build 43](https://github.com/rudinyu/mac-control-mcp/releases/tag/v0.18.0)。本計畫的首要目標是讓使用者繼續使用自己的 Mac 時，代理仍能看清另一個 App 的視窗、操作指定欄位，並讀回結果。下列里程碑均為提案，表中的依賴代表實作順序。

## 從哪裡開始

現版已有背景 AX、ScreenCaptureKit 與 SkyLight 視窗擷取，以及每次輸入後回傳新圖的 `mac_computer_use`。沒有可用 AX 視窗的 AppKit 測試程式，已實際收到背景捲動、點擊、Unicode 文字和一次 Enter。瀏覽器另有 Chrome、Firefox、Safari 的 DOM 擴充功能路徑。[操作說明](USAGE.zh-TW.md#mac_computer_use) · [AppKit 驗收程式](../tests/test_background_input_fixture.py) · [瀏覽器控制](BROWSER_CONTROL.zh-TW.md)

**LINE、WeChat 最先需要改善的是背景畫面。** LINE 26.6.0 和 WeChat 4.2.1 的搜尋欄均已通過背景 AX 寫入、讀回與清空。WeChat 同一扇視窗曾回傳完整的 2582 × 1280 像素，切換幕前調度配置後只剩 268 × 212。LINE 也曾只回傳 214 × 222。現版會比對原始視窗尺寸，只提供完整影像的座標。這兩款 App 在縮圖情境下的純畫面輸入仍待驗證。[App 相容性紀錄](USAGE.zh-TW.md#app-相容性) · [視窗擷取實作](../Sources/MacControl/ComputerUseScreen.swift)

## 交付順序

| 項目 | 交付給使用者的能力 | 先決條件 |
| --- | --- | --- |
| 1．App 相容性驗收 | 查到特定 App、版本、視窗狀態及動作的實測結果 | 可立即開始 |
| 2．一次觀察與動作結果 | 同次取得可用的 AX 與畫面，知道該改走哪條路、何時要先查結果 | 可與 1 並行，以 1 驗收 |
| 3．視窗被遮住後持續更新 | 使用者切換工作時，代理仍有機會取得原視窗的即時完整畫面 | 1、2 |
| 4．選用虛擬顯示器 | 第一次看到的視窗已經只剩縮圖時，暫時將可移動的視窗放到代理顯示器 | 1、2，並由 3 的實測選定目標 App |
| 5．使用者優先的背景操作 | 使用者切換 App 或開始操作目標視窗時，代理能讓出控制並重新觀察 | 2 |
| 6．逐 App 操作權限 | 由本機使用者決定指定 App 可供觀察、背景輸入或前景操作 | 可與 3、5 並行 |
| 7．多工作階段與操作提示 | 不同工作階段可各自持有觀察結果、操作獨立 App，使用者看得到誰在操作 | 2、5、6 |

**第一個可交付版本是 1＋2。** 即使某版 macOS 只能提供縮圖，代理也能說明是哪一款 App、哪個步驟受限，以及當下還能使用的操作方式。3 與 4 各自驗收，分別針對「視窗原本可見，後來被蓋住」和「開始時已經看不到完整視窗」。另有 [12 項可借用的上游功能](#可借用的上游功能)，其中截圖選點、等待畫面穩定和本機診斷最直接影響 LINE、WeChat 的使用體驗。

### 1．建立可重跑的 App 相容性驗收

把 LINE、WeChat 搜尋欄的測試納入版本控制，與既有 AppKit 測試並列。每筆結果記錄 macOS 與 App 版本、視窗狀態、擷取方式、原圖尺寸、輸入路徑，以及實際讀回的結果。以動作為單位標示「已驗證」「當次條件下不可用」「未測」。能截圖、能點擊、能輸入和能確認送出是四個不同的結果。[現有相容性說明](USAGE.zh-TW.md#app-相容性)

| 實機情境 | 通過條件 |
| --- | --- |
| LINE、WeChat 的 AX 搜尋 | 從正確主視窗找出原本為空的搜尋欄，寫入短字串、獨立讀回並清空。WeChat 要核對 `Search` 標籤，因為聊天輸入框也可能是 `AXTextArea`。 |
| LINE、WeChat 的純畫面搜尋 | 僅從新截圖定位搜尋欄，分別測同一桌面被蓋住、幕前調度縮圖及其他 Space。逐圖確認選取、短字串出現與清空，記錄前景和游標。只有縮圖時記為不可用，輸入次數應為零。 |
| AppKit 一般視窗與非啟用式面板 | 一般視窗用畫面和接收端計數確認一次點擊、文字及一次 Enter。面板另列實際文字結果，分辨程序收到鍵盤事件和編輯區真的改變。 |
| Chrome／Electron 視窗 | 對同一個受控測試頁比較首次可見後遮住、首次即被遮住兩種情境。改變頁內已知標記，確認仍在更新，再測背景輸入。 |

真實聊天 App 的測試只操作搜尋欄，保留使用者原有查詢，只有當次測試字串可以清除。Enter 與送出效果在合成視窗測。公開結果只留版本、尺寸、計數、前景是否改變和通過狀態。聊天內容及桌面截圖留在測試端。

仿照 OpenAI CUA sample 每次從乾淨範本開始的做法，加入可重設的本機情境。第一個是有同名結果、搜尋延遲和送出計數的模擬聊天室，之後的表單、畫布各由需要它的功能加入。測試從接收端核對實際選取項目、文字或筆畫。同一情境可重跑並比較 DOM、AX 和純畫面路徑，全程使用測試資料。[OpenAI CUA sample 測試情境](https://github.com/openai/openai-cua-sample-app/blob/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c/labs/docs/README.md)

### 2．合併觀察、效果判讀與下一步提示

在 `mac_computer_use` 的截圖請求上設計選用的 AX 觀察。預設沿用純截圖路徑。兩份資料能對應同一程序、視窗及位置時才配對。AX 逾時仍可回傳完整像素，只有 AX 可讀時則回傳元素與擷取原因。只有通過視窗身分及尺寸檢查的影像才產生一次性 `screenshot_id`。[現有 MCP 工具及回應](../Sources/MacControl/MacControl.swift) · [Cua Driver 的視窗觀察與結果分類](https://cua.ai/docs/cua-driver/concepts/how-cua-driver-works)

為既有 `code`、`delivered`、`verified`、`retry` 增加選用的結構化原因、證據來源和下一步。AX 找不到控制項或確定未送出動作時，客戶端依提示擷取同一視窗，從新圖選點，看到目標欄位取得焦點後才打字。若 AX 動作可能已生效，先從圖上確認結果。擷取與輸入各自檢查 macOS 權限，使用前景模式要另外明確選擇。[既有錯誤語意](../Sources/MacControl/Failure.swift)

客戶端應能區分「只有縮圖」「AX 不完整但像素可用」「已送出部分事件」和「已從目標欄位讀回」。對延遲更新的自繪介面，可在有上限的時間內重新觀察指定區域。畫面變化只代表該區域更新，確認文字寫入或訊息送出仍須找到預期文字或狀態。

**驗收**涵蓋 AX 超時但截圖可用、縮圖但 AX 可用、視窗在兩次讀取間移動，以及事件送出後畫面延遲。一旦結果為未知，下一步只能先觀察。用會延遲顯示 Enter 計數的合成視窗，確認整個流程只送出一次 Enter。舊客戶端照原有欄位和錯誤碼處理。

### 3．讓被遮住的視窗持續產生完整畫面

先在可控制的 Chrome／Electron 測試頁驗證上游做法。視窗仍可見且正在更新時，登記程序啟動身分、視窗 ID 與原有的遮蔽通知設定，在指定工作階段內維持更新。切換到其他 Space 後，須重新確認同一視窗仍可分享、影像符合原始尺寸，才發出新的截圖 ID。其他 Space 與同一桌面被遮住分開驗收。SkyLight 私有介面按執行中的 macOS 偵測可用性。[現有 SkyLight 擷取](../Sources/MacControl/SkyLightWindowCapture.swift) · [上游視窗狀態管理](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/packages/OpenComputerUseKit/Sources/OpenComputerUseKit/WindowOcclusionKeepAlive.swift) · [上游 Chrome 測試](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/packages/OpenComputerUseKit/Tests/OpenComputerUseKitTests/OcclusionKeepAliveLiveTests.swift)

**驗收**要求遮住視窗後，截圖仍能讀到之後才產生的測試標記，前景、實體游標及使用者所在的 Space 均維持原位。連線中斷、Helper 重啟、視窗關閉時要釋放本工作階段取得的狀態。第一次觀察便已遮住、介面缺失或只剩縮圖時，回傳實際原因，再由客戶端選擇已有的 AX 路徑或其他模式。LINE、WeChat 各自達到第 1 項條件後才列入支援。

參考 Peekaboo 的 Space 清單，為指定視窗補上可讀到的顯示器、Space 歸屬和目前可見性。用兩個顯示器、兩個 Space 驗證只查位置時桌面不切換。macOS 無法提供歸屬時回報未知，另由實際擷取結果判定能否操作。[Peekaboo 的 Space 操作](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/space.md)

**本機 live acceptance runner（2026-12-14）：**[`tests/test_chromium_window_occlusion_keep_alive.py`](../tests/test_chromium_window_occlusion_keep_alive.py) 已提供明確 opt-in 的同 Space Chrome 案例。它使用隔離 profile 與 localhost 標記頁，先擷取可見視窗，再以通過 WindowServer 幾何驗證的合成不透明視窗覆蓋，確認頁面更新後的新標記仍出現在新截圖；測試也核對前景程序、硬體游標、視窗身分及清理。此 runner 不測其他 Space、Electron、LINE 或 WeChat；本次沒有執行 GUI acceptance。若本機 server 子程序無法證明登入桌面安全，runner 會在輸入前停止或 skip。

### 4．實驗性虛擬顯示器與視窗復原

增加本機可選的「移到代理顯示器／復原」操作，預設關閉。使用者啟用後，可把指定視窗移到獨立顯示器，重新取得完整截圖，結束時移回。介面要讓使用者知道該視窗會暫時離開原桌面。上游做法需要可讀寫的頂層 AX 視窗位置。內部控制項缺少 AX 時仍值得測，連頂層 AX 視窗也取不到時則回報不可用。[上游選用條件](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L244-L263) · [上游搬移與復原實作](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/packages/OpenComputerUseKit/Sources/OpenComputerUseKit/AgentDisplay.swift#L124-L142)

**驗收時**從原本只有縮圖的配置開始，確認搬移後的完整畫面能反映輸入，再核對原顯示器、視窗位置和尺寸。由 MacControl.app 持有虛擬顯示器和復原紀錄，Helper 透過本機 IPC 協調搬移。搬移前先存妥程序啟動身分、視窗 ID 與原配置，復位確認後才移除顯示器。測試取消、MCP 斷線、Helper 異常退出及外接顯示器拔除。只有能辨認為同一扇、仍由代理放置的視窗才自動復原。使用者已手動搬動或原螢幕消失時，提供本機取回入口。任何搬移及復原都使舊截圖失效。

**唯讀能力診斷 first slice（0.97.0/build 122；2026-12-14）：**`mac_diagnostics` 只查四個虛擬顯示器 Objective-C runtime 類別是否存在，回報聚合的 `all_present`／`one_or_more_missing`；缺類時只給固定 error code，不列類別名稱或路徑。這只證明 class presence：不建構物件、不呼叫私有方法、不建立或移除顯示器、不移動視窗，也不變更 Space。`implementation_status` 維持 `not_implemented`、`test_status` 維持 `not_tested`；完整建立、移動與安全復原仍未實作或實測。類別全數存在也不代表可建立或復原虛擬顯示器。

**安全狀態模型：**純資料 `AgentDisplayPlacementState` 把 opt-in 預設關閉、PID／程序啟動時間／window ID、原始位置尺寸、搬移目標驗證、取消與復原狀態，以及有界的復原紀錄序列化規則集中處理。注入 identity／geometry 的離線測試覆蓋身分重用、使用者已移窗、原螢幕消失、取消與復原驗證；此模型已接入下方的 App-owned journal 與 Helper 協調流程。

**本次實作（0.99.0/build 124；2026-12-14）：**新增預設關閉的選單列 opt-in、由 MacControl.app 持有的私有復原 journal 與虛擬顯示器 handle，以及只連結至 MacControl.app 的 ARC Objective-C runtime shim。Helper 新增 `mac_agent_display` 的 list/move/restore 路徑，透過現有私人 IPC publication 發現每次 App 啟動的 coordinator ID；搬移前先由 App 持久化原始 PID／程序啟動時間／window ID、原顯示器 UUID、bounds 和 window geometry，Helper 只操作同一程序中以 native window ID 對應的可寫頂層 AX 視窗，並在送出後讀回位置再確認。復原 commit 會重新檢查原顯示器在線、UUID 與 saved bounds；本機明確復原允許 bounds 改變，但原視窗仍須完整位於該 UUID 對應的螢幕。取消／timeout 會原子撤回尚未 claim 的 request；已 claim 時以 cancellation marker 最佳努力通知 App、回報 outcome unknown，且不重送同一要求。App 正常終止會擋下仍有復原紀錄的退出；Helper 結束時會嘗試恢復自己追蹤的視窗。離線測試與 typecheck 不會建立虛擬顯示器或移動任何視窗；私有 runtime 方法簽章／實際建立、截圖完整度、GUI 與真實裝置 acceptance 均未驗證，VDISP-01 的實機狀態仍是 not run。

### 5．使用者操作時讓出控制

現版會在視覺輸入前後核對原本的前景程序。新增的行為，是當使用者從無關的 App A 切到 B 時，代理能在背景重新取得目標視窗、回傳新圖，從新座標繼續。使用者切入目標 App 或正在操作目標視窗時，代理暫停輸入。僅使用判斷忙碌所需的狀態，不收集鍵入內容。明確選擇前景操作的任務可提供完成後返回原 App 的選項，使用者中途另選視窗時尊重最新選擇。[現有前景核對](../Sources/MacControl/ComputerUseScreen.swift) · [Claude 對使用者輸入的處理](https://support.claude.com/en/articles/14128542-let-claude-use-your-computer-in-cowork)

**驗收時**同時開啟兩個使用者 App 和一個目標測試 App，分別在截圖後、送出前及送出後切換前景。舊圖不得驅動新輸入，使用者打字的欄位只收到使用者的文字。送出後才發生切換時只讀回效果，避免重複點擊或 Enter。

另提供本機「接手／交還」控制，適用於登入或需要人手選擇的系統視窗。接手期間停止排隊中的輸入，使用者交還後才從新畫面繼續。驗收時在畫面定位後接手、換到另一個欄位再交還，核對舊點擊被作廢、輸入次數為零。另測可自訂的全域停止快捷鍵與選單列停止能取消同一個工作階段。[Codex 的手動接手](https://learn.chatgpt.com/docs/computer-use) · [Claude Code CLI 的全域停止](https://code.claude.com/docs/en/computer-use)

**本次本機交接實作（0.100.0/build 125；2026-12-14）：**MacControl 選單列新增「暫停 MacControl 輸入／交還控制權」。App 先以原子檔案發布暫停意圖；目前版本 Helper 在取得既有跨程序輸入鎖後、呼叫輸入工具前讀取同一狀態，因此排隊中的操作會在派送前拒絕。選單列取得該鎖並確認狀態仍是本次要求後，會持有輸入鎖直到交還狀態與新 epoch 原子寫入完成，才釋放給 Helper。若目前操作仍未結束，狀態會顯示等待或要求再次確認，不宣稱已完成交接。Helper 偵測 epoch 改變後清除舊截圖與 AX refs，並要求該輸入路徑的新 observation；瀏覽器舊 ref 只有成功的 fresh DOM snapshot 能作廢，截圖、分頁列表或失敗的 snapshot 都不會解鎖。Helper 無法讀取或驗證狀態時會拒絕輸入；損毀狀態可由本機交還控制權重新寫入。交還前會要求使用者確認已停止並重新啟動所有連線的 agent/MCP clients；這只是使用者聲明，App 無法盤點舊 Helper 或檢查其他程序是否仍保留舊 refs。**已知限制：**目前版本 Helper 會依新 epoch 作廢舊觀察；尚未重啟的舊版 Helper 不讀 epoch，交還後仍可能使用舊 screenshot/AX/browser refs。App 在 paused 或 handoff 變更期間會拒絕一般 orderly termination；強制結束、崩潰或 OS 終止仍會由 OS 釋放暫停鎖。新版 Helper 會讀取持久 paused 狀態並拒絕輸入，但舊版 Helper 可能在 App 結束後取得鎖並派送。因此保證僅涵蓋 MacControl.app 持續執行期間的暫停鎖，以及已重啟且遵守 epoch 的目前版本 Helper。離線測試覆蓋原子狀態讀寫、錯誤狀態拒絕、鎖持有期間封鎖另一 Helper、epoch 失效及舊 AX ref 作廢。此切片只完成選單列手動控制；自動偵測前景切換、鍵盤／滑鼠活動及自動讓出／返回尚未實作。未操作真實第三方 App，也未執行桌面 GUI 驗收。

**本機真實裝置驗收案例（尚未執行）：**只使用專案的 `BackgroundInputFixture.app`。取得 fixture 的新截圖後，從 MacControl 選單列接手，等到狀態確認交接，再用舊截圖 ID 與 AX ref 嘗試一次 fixture 點擊；Helper 在 App 持有鎖期間不得派送。打開交還確認後先取消，確認狀態及鎖仍 paused；再停止並重新啟動所有測試用 agent/MCP clients，確認已重啟後才交還。新 Helper 取得新的 screenshot/AX tree 後才可進行一次明確測試點擊。舊 Helper 忽略 epoch 與 App crash 釋鎖不在此 case 宣稱的保護範圍；目前版 Helper 的舊 observation 作廢由離線 regression 測試覆蓋。另在輸入鎖正忙時接手，確認選單先顯示等待，鎖釋出後才確認暫停。此案例只在本機明確執行；本次未啟動 GUI fixture。

### 6．逐 App 授權、撤銷及本機停止

由 MacControl.app 提供選用的 App 存取設定，可分別允許觀察、背景輸入或前景操作，並從選單列停止目前的控制。Helper 在觀察及送出動作時執行相同政策，涵蓋既有 AX、截圖和鍵鼠入口。全桌面截圖及錄影在無法排除受限 App 時拒絕擷取。瀏覽器分頁仍遵守擴充功能與網站權限。macOS TCC、MCP 客戶端審核和 MacControl 的本機授權各自生效。[App 設定入口](../App/Sources/SetupView.swift) · [Codex 的逐 App 授權](https://learn.chatgpt.com/docs/computer-use)

**驗收時**使用兩個測試 App，分別設為僅觀察和允許背景輸入。從新舊工具嘗試切換模式、在排隊時撤銷、重啟 Helper。按下停止後取消後續動作並作廢舊圖。已送出的動作回報已知進度。持久授權要能區分同名稱的不同 App，授權紀錄與程序間通訊沿用 App、Helper 各自的資料存取邊界。

**本機模型與儲存切片（0.101.0/build 126；2026-12-14）：**新增共用的逐 App managed policy model，以 bundle ID 作為唯一 App 身分，分別記錄 observation、background input 與 foreground input grants；比對和持久化 key 統一轉為小寫，大小寫不同但正規化後相同的記錄會拒絕。只有政策和 managed marker 都不存在時才回傳 legacy 狀態，保留升級前的行為。第一次儲存 managed policy 會先原子寫入持久 marker；marker 存在但 policy 遺失／損毀時會成為 unavailable，政策判斷一律拒絕。損毀或含重複 key 的 JSON、未知版本／欄位、超大或權限不安全的政策也會 fail closed。policy 與 marker 使用既有的 private per-user IPC directory 和原子 0600 檔案 helper，沒有寫入 Application Support。此切片只完成共用資料模型與儲存；部分 Helper enforcement 見下方後續切片。

**本機 named visual enforcement 切片（0.102.0/build 127；2026-12-14）：**named-app `mac_screenshot`／`mac_screenshot_markup` 的 background window capture，以及 `mac_computer_use` 的 screenshot、zoom、wait_region 都要求 observation grant；其輸入動作在第一個 event 前同時要求 observation grant 與由 `background` 選擇的 backgroundInput／foregroundInput grant。政策以解析後的 bundle ID 判斷。managed／unavailable 下缺少目標身分、政策狀態無法讀取或 grant 不足都會在 capture／event 前以不含視窗內容與本機路徑的錯誤拒絕。managed／unavailable 下無法排除其他 App 的 display-wide screenshot 也會 fail closed；legacy 保留原有行為。**目前只接上上述視覺工具路徑；AX 與其他輸入工具、設定 UI、撤銷佇列及 Stop 尚未接入，完整實機驗收未執行。**

**本機 native input policy 切片（0.103.0/build 128；2026-12-14）：**managed／unavailable 模式將 `mac_mouse`、`mac_scroll`、`mac_type_text`、`mac_key`、`mac_paste_file`、`mac_paste_clipboard` 接入逐 App gate。使用顯示截圖座標的前景 `mac_mouse` 要求 observation + foregroundInput，並在 activation 前核對 capture 的 focused PID／啟動身分；`mac_scroll` 與前景 `mac_type_text`／`mac_key` 只要求 foregroundInput。背景 `mac_type_text`／`mac_key` 的 AX 欄位與 process shortcut 路徑只要求 backgroundInput；使用截圖基線的背景 `mac_mouse` AX／method=mouse／method=sky_click、`mac_type_text`／`mac_key` 視覺或 `key_method=sky_key`，以及兩種 paste 工具都要求 observation + backgroundInput。paste 工具只接受帶最新背景視窗 `screenshot_id` 的路徑，policy gate 在讀取 payload、改動剪貼簿或送出按鍵前執行。managed／unavailable 下以實際 `NSRunningApplication` 的 bundle ID 評估授權；缺少或無法唯一解析的目標身分、grant 不足、或截圖程序 PID／啟動身分與目標不一致，都以固定且不含目標、視窗或剪貼簿內容的拒絕結果阻止 activation、clipboard mutation 及 event dispatch。Legacy 保持既有解析及行為。離線純 mapping／fake gate 測試已新增；`mac_ax_action`、AX 選單、瀏覽器輸入、App policy 設定 UI、撤銷佇列與 Stop 不在本切片範圍，真實 App／桌面驗收未執行。

**本機 native AX policy 切片（0.104.0/build 129；2026-12-15）：**managed／unavailable 模式也將 `mac_ax_action` 與 `mac_ax_select_text` 納入逐 App gate。授權從 ref 的實際擁有程序解析，要求 live PID、ref 保存的 process-start 身分與有效 bundle ID 一致；`app` 顯示名稱只用來核對該 ref owner，grant 永遠以 bundle ID 決定。`focus`／`raise` 要 foregroundInput，其他 AX action 依背景／前景路徑要 backgroundInput／foregroundInput；文字選取依目標程序是否位於前景選擇相應 grant。無法識別或授權不足時，在 AX action／`AXSelectedTextRange` setter 前以不含 App、ref 或 policy 資訊的固定錯誤拒絕。Legacy 保持原解析及行為，且沒有隱含 App activation。離線純 mapping／fake gate 涵蓋 denied、unidentifiable、unavailable 與 legacy 路徑；未執行 GUI 或真實 App 驗收。Mutating AX menu、browser input、policy UI、撤銷佇列與 Stop 仍未接入。

**本機 browser policy 切片（0.105.0/build 130；2026-12-15）：**六個 browser MCP route 在 `BrowserBridge` 前套用逐 App policy。browser kind 只依固定映射 `chrome` → `com.google.Chrome`、`firefox` → `org.mozilla.firefox`、`safari` → `com.apple.Safari`；managed 模式必須找到唯一、仍在執行且 bundle ID 完全相符的瀏覽器程序，再以該 bundle ID 查 grant。未知／泛稱標籤、程序缺少、不可用或歧義、bundle 不符、policy unavailable 及 grant 不足都以通用拒絕結果在 bridge request 前 fail closed。`mac_browser_tabs`、`mac_browser_snapshot`、`mac_browser_download_status` 要 observation；使用 snapshot ref 的 `mac_browser_action` 要 observation + backgroundInput；`mac_browser_navigate` 和 `mac_browser_download` 要 backgroundInput。瀏覽器擴充功能的 origin/site 授權維持獨立檢查；Safari download 與 download status 仍回 unsupported，但 managed mode 會先套用相應 grant。Legacy 不查詢瀏覽器程序，維持原行為。離線 pure mapping／fake pre-bridge gate 涵蓋 bundle 精確性、缺少／不可用 grant、身分拒絕前零 bridge dispatch、准許 route 及 legacy；沒有啟動或啟用瀏覽器、讀取網站或執行 live GUI acceptance，實際擴充功能與網站授權交互仍待驗收。

**本機 AX observation／menu policy 切片（0.106.0/build 131；2026-12-15）：**managed／unavailable 模式在 AX 讀取前 gate `mac_ui_tree`、`mac_find`、`mac_wait`、`mac_dialog_inspect`、指定 app 的 `mac_window action=list`、`mac_menu_resolve` 與 `mac_prepare_web_accessibility`。tree/search root 和 dialog owner ref 只依該 ref 的 live PID、記錄的 process-start 身分及 bundle ID 完全相符的程序授權；`app` 名稱只能交叉核對該 owner，grant 仍只依 bundle ID。無 ref 時使用唯一解析的指定 app；預設讀取使用目前 frontmost app，先核對程序身分，再依 bundle ID 查 grant。managed／unavailable 下未指定 app 的 window list-all 在列舉前拒絕。唯讀 AX/menu 查詢要求 observation；`mac_menu_resolve` 的 `open_submenus`／`press_target` 額外要求 foregroundInput，且沿用目標已在前景的檢查、不啟動 App；`mac_prepare_web_accessibility` 在修改 per-app AX flags 及回傳樹之前要求 observation + backgroundInput。政策拒絕使用固定通用錯誤；legacy 保留既有解析與行為。離線 pure route mapping／fake pre-AX gate 測試涵蓋 denied／unidentifiable 時零 AX read／action、exact-bundle grant、ref 身分不符、window list scope、menu mutation grant 與 legacy；本次沒有執行 GUI、TCC 或真實 App 驗收。

**本機逐 App policy 設定 UI 切片（0.107.0/build 132；2026-12-15）：**MacControl setup window 可檢視 legacy、managed、unavailable 狀態，並手動刷新目前執行中的 regular apps；授權以精確 bundle ID 為 key，已設定但目前未執行的 bundle ID 仍會保留並顯示。managed 模式可分別編輯 observation、backgroundInput、foregroundInput，透過既有 policy store 原子儲存，錯誤會顯示在 UI。由 legacy 切換為 managed 前須明確確認：未列入／未勾選的 App 會 fail closed，且切換後所有 grant 初始全拒絕，直到操作者選取 grant。確認視窗和 managed 狀態都明確說明 managed 會持續生效、仍可編輯 grants，但此視窗沒有切回 legacy 的開關；沒有隱含重設或 reset。離線測試驗證 app-list 合併、同名不同 bundle ID、grant 編輯與確認轉換；本次沒有啟動 GUI 或真實 App，live GUI acceptance 仍為 NOT RUN。

**本機 Stop queued input 切片（0.108.0/build 133；2026-12-15）：**選單列可明確執行「Stop Queued MacControl Input」，沿用既有 `UserHandoffCoordinator`、共享 input lock 與 epoch，不新增或改變鎖定安全語意。Stop 不會取消已開始的操作；目前持有鎖的操作必須先完成，暫停 acknowledgement 最多等待既有的 15 秒。逾時時 paused state 仍 fail closed，但選單不會宣稱 handoff 已確認。確認後，排隊及後續 mutations 在取得鎖後讀到 paused state 即拒絕，舊 screenshot／Accessibility refs 由 epoch 作廢；交還仍需原有重啟 client 確認及輸入路徑所需的新 observation，browser action 要新的同分頁 DOM snapshot。已核對 `MacControl.call` 先取得共享 input lock 並檢查 handoff，再呼叫工具 handler；逐 App `AppAccessPolicyStore.load()` 位於各工具 handler 內。因此排隊中的呼叫是在取得鎖後讀取 per-app grant，但這個來源順序不等於本地已驗證「排隊後撤銷 grant」情境。離線 regression 驗證 queued helper 在 pause 後取得鎖、讀到 paused state 並拒絕 dispatch，以及舊 screenshot／AX observations 經 epoch invalidation 後失效；未執行 GUI、TCC 或真實 App acceptance。

**本機排隊後撤銷 grant component integration test（0.108.1/build 134；2026-12-15）：**新增離線合成 runner，使用正式 `SharedLock`、`AppAccessPolicyStore` 和 `AppAccessPolicyEnforcement`：在持鎖期間讓請求確認自己被排隊，原子撤銷目標 bundle 的 backgroundInput grant，釋放後由排隊請求取得鎖，再載入更新後 policy；拒絕結果的 dispatch count 為 0，未撤銷的控制 App grant 則准許一次 dispatch。已核對 `MacControl.callTool` 先取得共享 input lock 並檢查 handoff，再進入工具 handler；per-app policy 由 handler 讀取。此測試是鎖/store/enforcement 的 component integration contract，並未連接或呼叫真實 MCP tool handler，也未驗證 GUI/live revoke-after-queue；實際 handler 與裝置驗收仍待執行。

**本機 `mac_computer_use` in-flight grant checkpoint（0.108.5/build 138；2026-12-15）：**`computerUseValidate` 在一般 native event group 前重新載入目前 grant；SkyLight click 在每一組不可拆開的 down/up pair 前使用同一 gate。若檢查發現撤銷，停止下一群；held input wait 中的拒絕沿用既有 best-effort release。已送出任何事件後仍由原有 unknown-outcome 路徑失效 token 並拒絕重試；群組前拒絕則保持零 dispatch。離線 grouped test 使用正式 shared lock、policy store/enforcement，在第一群後撤銷目標 grant，驗證下一群前拒絕、控制 App 的三群仍可通過。該測試是 component contract，沒有執行 MCP handler 或 CGEvent；policy read 到 OS post 的時間窗、其他 AUTH-01 tool route 和 live GUI/receiver acceptance 仍未驗證。

**本機背景 AX `mac_type_text` pair-boundary grant checkpoint（0.108.6/build 139；2026-12-15）：**限定 `background:true`、無 `screenshot_id`、`key_method=auto`。`typeText` 以 `requiredNativeInputOperations(tool: "mac_type_text", background: true, consumesScreenshotBaseline: false)` 對每個 Unicode down/up pair 使用精確 `backgroundInput` grant；在既有 focus/unlocked 檢查後、pair down 前重讀 policy。每個已開始 pair 都完成 key-up；撤銷在 pair 間被觀察到時不再送下一 pair，既有 `partialBackgroundFailure` 保持首 pair 前 known no-delivery、先前事件送出後 outcome unknown 的語意，不加重試。離線 component test 使用正式 route mapping、policy store/enforcement 與 `SharedLock`，涵蓋第一 pair 前及第一 pair 後撤銷；不呼叫實際 MCP handler 或 CGEvent。policy read 到 event post 間仍有窄 race；visual／SkyLight、foreground、paste 和其他 routes 不在本切片範圍，live GUI／receiver acceptance 仍未執行。

**本機 `mac_ax_action` mutation-time grant recheck（0.108.7/build 140；2026-12-15）：**每個實際 AX setter／perform-action 前重新讀取 `AppAccessPolicyStore`，重新解析目前 ref owner，核對 PID、process-start 與 bundle ID 必須和傳入的 exact `AXRef` 相符，再用目前 action/background 重新計算 `mac_ax_action` grant。`focus`／`raise` 要 foregroundInput；其他 action 依目前背景／前景路徑要 backgroundInput／foregroundInput；managed grant 缺少、owner 不一致或 policy unavailable 均在 AX mutation 前拒絕。Legacy 維持原行為。已在目標狀態的 state action 於 mutation gate 前返回，不額外重查授權；這個 gate 不呼叫 activation/focus API。離線 component contract 使用正式 route mapping、policy store/enforcement 及 shared lock，驗證 entry grant 通過後再撤銷時零模擬 AX dispatch，以及 reused-PID/process-start mismatch 拒絕；不執行 MCP handler 或 AX API。policy read 到 AX call 間仍有窄 race，live GUI／第三方 App acceptance 未執行。

**本機 `mac_ax_select_text` mutation-time grant recheck（0.108.8/build 141；2026-12-15）：**既有 `requireCurrentTextSelectionField` 通過後、`AXSelectedTextRange` setter 前重新載入目前 policy，重新解析 ref owner 並核對 exact ref 的 PID、process-start、bundle ID，再依 gate 當下 target/frontmost PID 選擇 backgroundInput 或 foregroundInput grant。managed 身分不符、grant 撤銷、foreground 無法確認或 policy unavailable 都在 setter 前以零 delivery 拒絕；legacy 保留原行為。此 gate 不 activation、不改焦點、不改欄位文字，也不額外讀取或變更選取範圍。離線 component contract 使用正式 route mapping、store/enforcement 與 shared lock，涵蓋 entry grant 通過後撤銷、reused-PID/process-start mismatch；測試不呼叫 MCP handler 或 AX API。policy read 到 AX setter 間仍有狹窄 race；live GUI／第三方 App acceptance 未執行。

**本機 `mac_menu_resolve` mutation-time grant recheck（0.108.9/build 142；2026-12-15）：**managed mode 每次 `open_submenus` 或 `press_target` 真正 AXPress 前，使用 reader 專用 authorization closure，在最後的 pressability、owner、cancellation/deadline checks 後，緊接 `willSend` 和 AXPress 前重讀 policy，重新取得正式 menu route，核對最初 app PID、process-start、bundle ID、當前 frontmost 身分及 observation + foregroundInput grant。撤銷後拒絕下一次 AXPress；若前面已有 AXPress，沿用既有 outcome-unknown 並禁止重試；不做 App activation。Legacy 保留既有行為。離線 component contract 使用 route mapping、store/enforcement、exact process identity 與 shared lock，驗證 submenu 按一次後撤銷會阻止下一次 dispatch、`press_target` 撤銷時零 dispatch、PID/start 或 bundle identity 不符時零 dispatch。測試不呼叫 MCP handler 或 AX API；policy read 到 AXPress 間仍有狹窄 race，live GUI／第三方 App acceptance 未執行。

**本機背景 process-targeted `mac_key` in-flight grant recheck（0.108.10/build 143；2026-12-15）：**限定 `background:true`、`key_method=auto`、無 screenshot baseline，包括 focused AX field 與 cmd/ctrl shortcut。完成原有 cancellation/focus 檢查後、第一個 key-down 前重新讀取 policy，確認正式 route 精確要求 `[.backgroundInput]`，目前 named target 的 PID、process-start、bundle ID 與操作初始捕捉的身分一致。managed grant 撤銷、identity 不符或 policy unavailable 時在 down 前拒絕且零事件；legacy 保留既有行為。每個已開始的 down/up pair 不在中間重查或切斷；不新增重試。離線 component contract 使用正式 route mapping、store/enforcement 和 shared lock，驗證 entry grant 後撤銷、PID reuse/bundle mismatch 為零模擬事件，且准許時只模擬完整 pair；不呼叫 MCP handler 或 CGEvent。policy read 到 key-down 間仍有狹窄 race；visual screenshot、SkyLight `sky_key` 和 live GUI／第三方 App acceptance 不在本切片範圍，仍未執行。

**本機前景 `mac_key` in-flight grant recheck（0.108.11/build 144；2026-12-15）：**限定 `background:false`、`key_method=auto`、非 visual 路徑。沿用既有 target activation 與 `confirmFocus`；在第一個 global key-down 前重新讀取 policy，確認正式 route 精確要求 `[.foregroundInput]`，named target 與當下 frontmost process 的 PID、process-start、bundle ID 都與操作開始時捕捉的身分一致。managed grant 撤銷、target/frontmost identity 不符或 policy unavailable 時在任何 key event 前拒絕；legacy 保留既有行為。已開始的 down/up pair 不在中間重查或切斷，也不新增重試。離線 component contract 使用正式 route mapping、store/enforcement 與 shared lock，涵蓋 entry grant 後撤銷、process-start/PID identity mismatch、另一程序成為 frontmost、unavailable 零模擬事件及允許時完整 pair 計數；不呼叫 MCP handler 或 CGEvent。policy read 到 key-down 間仍有狹窄 race；live GUI／第三方 App acceptance 未執行。

**本機背景 screenshot-bound visual `mac_key` in-flight grant recheck（0.108.12/build 145；2026-12-15）：**限定 `background:true`、新鮮 `screenshot_id`、`key_method=auto` 的一般 visual 路徑。完成 cancellation、unlock、window/responder checks 後且唯一 key-down 前，重新讀取 policy；正式 route 必須精確要求 `[.observation, .backgroundInput]`，named target 及目前 screenshot token/window 的 PID、process-start、window ID、target bundle identity 必須與操作開始捕捉的身分一致。managed 撤權、token/window/process identity mismatch 或 policy unavailable 時零 event；成功 recheck 後先消耗 one-use token，再連續送出 down/up pair，pair 開始後不再切斷、不新增重試。managed 預派送拒絕不消耗仍有效的 token；legacy 保留既有派送與 token 消耗順序。離線 component contract 使用正式 route mapping、store/enforcement、shared lock 與 synthetic screenshot/process identity，覆蓋 revoke、PID/process-start/bundle mismatch、token replacement、unavailable 零模擬事件及允許時一次 token consumption 與完整 pair 計數；不呼叫 MCP handler 或 CGEvent。SkyLight `sky_key`（包含 windowed SkyLight route）、foreground 與無 screenshot AX/process route 不在本切片；policy read 到 key-down 間仍有狹窄 race，live GUI／第三方 App acceptance 未執行。

### 7．多工作階段與可見操作提示

先讓同一 MCP 連線能分別保留不同視窗的觀察，再讓不同連線在確定互不影響的目標程序上並行背景操作。現有跨程序輸入鎖仍用於全域鍵鼠、前景切換、顯示器配置與簾幕。共享同一個 App 鍵盤焦點的視窗以程序為單位排隊。新舊 Helper 同時執行時，使用雙方都能遵守的鎖定方式。[既有跨程序鎖](../Sources/MacControl/SharedLock.swift) · [Codex 背景並行操作](https://openai.com/index/codex-for-almost-everything/)

**本機 token registry 切片（0.108.4/build 137）：**`mac_computer_use` 以有界記憶體 registry 保留最多 6 個背景視窗觀察；每個 token 最長 60 秒，保留的截圖像素估算總量不超過 384 MiB。觀察另一個視窗會保留仍未過期的獨立 token；重新觀察同一 PID／啟動身分／window ID 會替換該視窗舊 token。token 仍只可使用一次；背景輸入會清除相同 PID／process-start 的 token（同程序共用焦點），並保留其他程序的 token；前景輸入、其他 native input、交接、簾幕轉換、display move／restore 沿用全域失效。離線 registry 測試涵蓋註冊、查找、消耗、容量／位元組淘汰、到期、視窗隔離及背景輸入的程序身分失效範圍。這沒有讓同一 MCP 連線內的請求並行，也沒有完成不同連線、共享焦點排程或可見提示；第 7 項整體仍未完成。

**驗收時**讓兩個客戶端分別輸入不同文字，同時驗證目標、次數和實體游標，再讓兩者競爭同一 App，確認輸入依序送達。一個客戶端改變視窗後，另一個客戶端必須重新觀察該視窗。跨連線借用截圖 ID、程序重啟及鎖定中的全域操作都要有明確結果。可選的目標視窗提示只顯示操作者與位置，不取得焦點、不攔截點擊，亦不出現在用來判位的截圖中。

## 可借用的上游功能

下表按使用者會先遇到的問題排列。第 8～19 項可以分開交付。每項都列出 MacControl 已有的部分、要補的能力、上游出處及完成條件。

| 優先順序 | 項目 | 開始條件 |
| --- | --- | --- |
| 優先改善聊天 App | 8 截圖選點、9 畫面差異與等待、10 本機能力診斷 | 8、9 共用第 2 項的觀察結果，用第 1 項驗收。10 可立即開始。 |
| 接著改善日常操作 | 11 精確選取文字、12 選單與檔案對話框、13 瀏覽器正文與導覽 | 各自沿用現有 AX 或瀏覽器擴充功能，可獨立開始。 |
| 減少反覆操作、方便查錯 | 15 有條件的操作流程、16 可回看的操作紀錄 | 15 使用第 2、9 項判定何時停止。16 可先用第 1 項的測試程式驗收。 |
| 依使用情境擴充 | 14 瀏覽器檔案傳輸、17 複合手勢、18 圖片與格式化文字貼上 | 14 需要 12、13。17 需要 2、5。18 沿用既有剪貼簿還原機制及第 5 項的前景協調。 |
| 供其他程式接用 | 19 供 OpenAI、Claude 客戶端使用的 macOS 操作介面 | 沿用 15 的連線管理及 2、8 的觀察與座標規則。 |

**按上游查找**可從下表直接對應到計畫項目。每項採用的 macOS 介面與驗收方式見對應編號。

| 上游 | 公開可查的能力 | 對應項目 |
| --- | --- | --- |
| iFurySt/open-computer-use | 遮蔽視窗持續更新、虛擬顯示器、等待穩定、能力查詢、文字選取與持續連線 CLI。[使用指南](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md) | 3、4、9、10、11、15 |
| OpenAI CUA sample app | 可重設的測試情境、截圖時間軸、Replay JSON、可替換的 SDK 操作後端。[範例專案](https://github.com/openai/openai-cua-sample-app/tree/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c) | 1、16、19 |
| Codex 桌面版 | macOS 背景操作、逐 App 授權、使用者接手及平行處理。[Computer Use](https://learn.chatgpt.com/docs/computer-use) · [背景並行操作](https://openai.com/index/codex-for-almost-everything/) | 5、6、7 |
| Claude Code CLI、Cowork | CLI 優先選擇結構化工具並提供全域停止。Cowork 在 macOS 背景操作時會等使用者輸入告一段落。[CLI](https://code.claude.com/docs/en/computer-use) · [Cowork](https://support.claude.com/en/articles/14128542-let-claude-use-your-computer-in-cowork) | 5、6、13 |
| Claude API | 工具協定定義局部放大、附修飾鍵的指標操作及限時按住。[API 動作表](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) | 8、17、19 |
| Cua Driver | 視覺候選區域、快照差異、瀏覽器正文與檔案操作、批次檢查、操作紀錄與 SDK。[工具與 SDK 索引](https://cua.ai/docs/cua-driver) | 2、8、9、13～17、19 |
| Peekaboo | 編號截圖、Space 與系統選單查詢、檔案對話框、多格式剪貼簿。[版本與命令文件](https://github.com/openclaw/Peekaboo/blob/v4.9.11/README.md) | 3、8、12、18 |

### 8．從截圖圈出文字和控制項，局部放大後選點

現有 `mac_screenshot_markup` 能遮蔽影像、畫框並回傳本機 OCR 文字。可借用 Cua Driver 的視覺區域、Peekaboo 的編號標示及 Claude API 的局部放大，讓每個候選項目帶有文字、像素範圍、辨識來源和原截圖 ID。先支援繁體中文與英文文字，再用有標準答案的圖示測定位能力。裁切與放大都從同一張已遮蔽的圖產生，提供到原圖的座標換算，共用一次輸入額度。[現有 OCR](../Sources/MacControl/ScreenshotMarkup.swift) · [Cua 視覺區域](https://cua.ai/docs/cua-driver/guides/visual-regions) · [Peekaboo 標示](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/see.md) · [Claude API 局部放大](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool)

**本次 numbered OCR candidate 增量（0.93.0／build 118）：**`mac_screenshot_markup` 新增預設 false 的 exact-bool `number_ocr_candidates`，且需 `include_ocr_candidates:true` 與 `ocr:true`。沿用只對已遮蔽底圖執行的 OCR；候選依完整影像像素的上到下、左到右順序編號，在 OCR 範圍旁繪製可見徽章，並於對應 candidate 加入 `index` 與 `marker_bounds`。徽章及候選文字範圍不重疊，徽章避開遮蔽區和彼此；任何徽章無法安全放置時整次呼叫 fail closed，不發出可用的 screenshot ID。相同 token 的滑鼠 click 或 drag 若碰到徽章會在事件派送前拒絕；遮蔽區仍維持原本完全不透明及輸入阻擋。預設未編號輸出不加徽章或新 metadata。合成影像／fake recognizer 測試涵蓋排序、繪製、遮蔽避讓、輸入保護、前置條件、放置失敗及預設輸出；protocol 測試涵蓋 schema 與 exact-bool／先決條件。未操作 GUI 或真實 App，本增量不代表第 8 項完成驗收。

**驗收**用模擬聊天室放入兩個同名搜尋結果。先放大讀取可區分兩者的副標。若清單在觀察後重新排序，送出前要重查目標區域，換位時回傳新圖供重新選點。更高解析度需要重新擷取時同樣換發新圖。覆蓋 Retina、不同縮放和視窗移動，核對接收端實際選到的項目。候選仍有歧義、只取得縮圖或點落在遮蔽區時，輸入次數應為零。

### 9．只回傳變化，等畫面穩定並停止無進展的重試

`mac_wait` 已能等 AX 元素出現或消失。新增同一視窗的快照差異，以及指定區域像素或文字的等待條件。客戶端可等搜尋結果停止變動後再選取，只收到新增、變更或移除的項目。比較範圍改變、前次觀察不完整或快照過期時，回傳完整的新觀察與原因。若畫面持續不動，或操作反覆回到同一組狀態，回報卡在哪一步並停止。[現有 AX 等待](USAGE.zh-TW.md#mac_wait) · [Cua 快照差異](https://cua.ai/docs/cua-driver/reference/mcp-tools/apps-windows-and-screen) · [open-computer-use 的等待及迴圈偵測](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L100-L108)

**驗收**讓搜尋結果先出舊列再換成新列，並在無關區域持續播放動畫。等待應在指定區域出現預期文字並穩定後完成。另測永久載入、A／B 兩畫面循環、清單捲到底與已關閉的視窗。全部有時間或次數上限，逾時後保留已知的動作結果。

目前 `mac_computer_use` 的 `wait_region` 可等待區域像素穩定；`require_change: true` 仍要求像素異於被消耗的截圖，A→B→A 不會成功。此增量新增可選 `expected_text`：只對指定截圖像素 ROI 執行本機 Vision OCR，文字採 Unicode 相容正規化、空白合併、忽略大小寫與變音符號的子字串比對；需文字出現且像素穩定才成功，`require_change` 同時存在時仍必須像素改變。輸出最多含 `expected_text_observed` 布林值，不含辨識全文；空白或超過 256 個 Unicode scalar 的輸入拒絕，OCR 錯誤 fail closed，不發新截圖 token。省略文字條件時維持原本 pixel-only 行為。既有合成視窗實機曾驗證目標區變更並穩定、區域外持續動畫、新舊截圖 ID 及持續變動時的有界停止；背景 GUI opt-in 也曾測過舊列保持不變逾時與延遲換新後穩定，未移動滑鼠或切換前景。本增量只執行離線合成測試，沒有做新的 GUI 或真實 App 驗收；OCR ROI、繁中／英文匹配與穩定條件由單元測試覆蓋。browser workflow 已提供同步／非同步穩定 DOM snapshot diff opt-in（PR #77），但第 9 項仍未完成視覺像素差異／項目清單、更多循環情境與真實 App 驗收。[實測紀錄](APP_COMPATIBILITY_HARNESS.zh-TW.md)

本增量（0.40.0/build 65）為 `wait_region` 停止錯誤加入 `error.region_wait`：包含引擎的精確 `stop_reason`、限制在 0–1024 的 `observation_count`／`stable_observation_count`，以及 `needs_fresh_observation`。因此呼叫端可分辨 hard timeout、no progress、state cycle 與 observation limit；資料不含 OCR 文字、像素或 fingerprint。既有 `TIMEOUT`、`STALE_SCREENSHOT`、`ACTION_UNSUPPORTED` 分類與 retry 語意不變，等待失敗不發新截圖 token。此增量只做離線 stop-reason mapping 測試，未做新的 GUI 或真實 App 驗收。

### 10．匯出這台 Mac 實際可用的操作能力

`mac_status` 已有 TCC、顯示器和前景狀態，MacControl.app 也能檢查 Helper 的權限。增加可在另一台 Mac 本機產生的診斷摘要，列出正在回應的 Helper 版本、已連線的瀏覽器橋接、可載入的擷取方式，以及指定 App 最近驗證過的操作。每項分別記錄「元件存在」「在此環境通過」「被拒絕」「未測」與原因。客戶端未提供的審核資訊記為未知。使用者可選擇匯出只含版本、狀態、錯誤碼的報告。[現有設定檢查](../App/Sources/SetupModel.swift) · [open-computer-use 能力查詢](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L103-L108)

**驗收**分別使用缺少螢幕錄製權限、擴充功能未連線、執行中 Helper 與安裝版本不同，以及指定視窗僅有縮圖的配置。報告應能區分四種原因，唯讀檢查不會跳出權限提示。匯出檔只使用預定欄位，測試用的帳號名稱、聊天標頭、完整路徑和截圖都不會寫入。

目前 MCP 診斷回報執行中伺服器版本、TCC preflight、擷取元件載入狀態，以及虛擬顯示器私有 runtime class presence。class lookup 不測試建立、移動或安全復原；這些功能仍為 `not_implemented`／`not_tested`。為避免讀取 Helper 的 App Data 觸發權限提示，安裝版 Helper 版本也保留未知。Chrome／Firefox 另提供主 bridge owner 程序的記憶體 peer 登記快照；已登記不代表仍在線，沒有登記也不代表瀏覽器無法連線。次要代理程序、鎖忙碌與設定失敗都維持未知；Safari 因輪詢狀態沒有安全的非阻塞快照，也維持未知。診斷不測試實際擷取、不主動連線瀏覽器擴充功能，也沒有客戶端核准或逐 App 驗證的持久紀錄，尚未完成本項完整驗收。

**本機離線匯出增量：**`scripts/export-diagnostics.py` 將既有 `mac_diagnostics.structuredContent` 重建為固定 allowlist 的 schema-v1 JSON；可讀本機輸入檔或 stdin，輸入／輸出分別限制 256 KiB／16 KiB，拒絕重複欄位、未知 schema／enum、不安全 symlink 路徑與覆寫既有輸出，成功檔案使用 `0600` 權限。匯出不啟動 MCP、瀏覽器或 GUI，也不補出工具沒有取得的 Helper 版本、extension liveness、客戶端核准或 App 操作驗證。失敗注入與檔案邊界由離線測試覆蓋；使用方式見[離線診斷匯出說明](DIAGNOSTICS_EXPORT.zh-TW.md)。本切片完成安全的本機匯出，不代表第 10 項完整驗收。

### 11．在原生 App 依文字選取範圍或放置游標

現版的背景文字輸入會讀取選取範圍，公開工具能設定整個欄位。可在可編輯的 AX 文字欄位新增「選取這段文字」「將游標放在前／後」，讓客戶端只改草稿裡的一句。重複字串可用前後文辨識。送出前以該欄位的原文重新核對，並依 macOS 的 UTF-16 範圍讀回選取位置。密碼欄位沿用既有排除規則。[現有背景文字操作](../Sources/MacControl/MacControl.swift) · [open-computer-use 的文字選取](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L271-L285)

**驗收**在 TextEdit 測同一句重複兩次、繁中、組合字和多人 emoji，只替換指定的第二處，核對前後原文完整保留。欄位在定位後已修改、目標仍有歧義或 App 拒絕設定範圍時，停止後續輸入。聊天 App 的草稿案例在模擬聊天室驗收。

### 12．依完整選單路徑執行，辨認開啟與儲存對話框

現版可搜尋選單列，也會回報 AX 動作開啟的 sheet。新增依「檔案 → 輸出 → PDF」逐層列出、比對及執行項目的操作，以及綁定發起視窗的開啟／儲存面板操作。可先查看面板類型、選取項目與目標檔名，再執行指定按鈕。若面板由獨立系統程序承載，須先證明其與原視窗的關係。需要可見桌面的面板操作回報所需模式，交由使用者接手或明確選用前景。[現有選單搜尋](USAGE.zh-TW.md#mac_find) · [Peekaboo 選單路徑](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/menu.md) · [Peekaboo 檔案面板](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/dialog.md)

**本次 DIALOG-02 first slice（0.96.0／build 121）：**新增唯讀 `mac_dialog_inspect`，要求精確 `app` 與目前 `AXWindow` 的 `owner_window_ref`。只讀該視窗的直接 `AXChildren`；同程序的直接 `AXSheet` 依既有 owner/ref 驗證回報。跨程序 sheet 只有在讀到的 `AXParent` 以 `CFEqual` 指向這個精確 owner、child PID 的 process-start 身分在 parent 讀取前後一致，且 owner/ref 程序、AXWindow role 與 direct-child list 都重新確認穩定時才接受。任何缺失或不一致回 `unknown`／`unavailable`。不讀標題、描述、值、識別碼或 sheet 內容，不區分 Open／Save，也不操作面板；間接或無法證明關係的 panel 仍不回報。DIALOG-01 完整檔案面板流程仍未實作。沿用中央 Screen Curtain policy，轉換中或 fault 時維持封鎖。`scripts/ci.sh` 僅在 `mac_status.screen_locked=true`、`display_available=false`，且 `mac_curtain_status.state=fault`、`native_screen_locked=true`、`display_count=0` 這組完整觀察值同時成立時，才略過桌面相依的 MCP protocol class；其餘 Curtain fault 仍是失敗。獨立 bare-stdio smoke 仍檢查工具 schema 與額外參數拒絕，但不驗證即時 AX。跨程序合成面板驗收仍為 NOT RUN；本切片沒有操作 GUI 或變更權限。

**DIALOG-01 known issue（2026-12-14）：**完整 Open／Save workflow 尚未交付。現有 inspector 僅辨認 owner 直屬的 AXSheet，不區分面板類型，也不讀取面板文字或選取項目；目前沒有合成 receiver 能證明原生 panel 綁定到指定 owner、精確測試檔目標、取消時零寫入及同名檔不覆寫。缺少這些證據前維持 unsupported，不碰使用者檔案、不猜跨程序 owner、不按下 Open／Save。

**本次 PR 增量（0.39.0／build 64）：**`mac_menu_resolve` 預設仍是唯讀。呼叫端可選 `open_submenus:true`，但只能在指定 App 已是前景時，逐層 AXPress 唯一解析的中間項目；該項目必須公開唯一 `AXMenu` 子容器、完整空子項清單和可用 AXPress 動作。每次按下後重新讀取 AXMenuBar 並解析下一段，確認程序、前景與焦點視窗身分不變。最後的目標項目不會被按下。若 App 未公開足以證明 submenu 的結構，工具拒絕展開並要求改用新截圖視覺路徑。此增量不支援背景展開，也尚未實作檔案對話框流程。沒有執行 GUI 驗收；已知 `MenuPathAXIntegration` fixture 曾成功編譯並啟動，但在啟動子 App 前因測試程序獨立 `AXIsProcessTrusted=false` 而停止，即使 MacControl Accessibility 狀態為 true。未修改 TCC 或權限；真實 AX submenu 開啟仍待有授權的 macOS 測試身分／裝置驗收。

**本次 PR 增量（0.43.0／build 68）：**新增選填 `press_target:true`；省略或 `false` 時維持唯讀（除非另選 `open_submenus:true`）。僅當指定 App 已在前景、程序/PID 啟動身分及焦點視窗相同，且解鎖、TCC、Screen Curtain 安全檢查通過時，才可按下完整解析路徑的最後一項。送出前會從新的 AXMenuBar 重解析並逐項核對 component、role、AX identity、snapshot 與 `target_ref`；最後項必須恰為 `AXMenuItem`、完整子項讀取中沒有 `AXMenu`，且可用 AXPress。中間 submenu press 後會重解析；leaf press 後只重驗安全狀態和程序/前景/焦點身分，不要求選單仍開啟。輸出分開記錄中間項與最後目標的 attempt/AX acknowledgement；後者只代表 AXPress API 回傳成功，`final_leaf_activated` 一律維持 `false`，因 App 效果未驗證。送出前拒絕回 `delivered:false`；任何已開始的 AXPress 若出錯或後續安全檢查失敗，回 `OUTCOME_UNKNOWN` 並保留已知 attempt/ack 證據，不自動重送。可與 `open_submenus:true` 合用，兩類 evidence 不混合。只新增離線 policy/schema/protocol 覆蓋，未做 GUI acceptance；沿用已知 `MenuPathAXIntegration` 在啟動子 App 前被獨立 `AXIsProcessTrusted=false` 阻擋的限制，未改 TCC/權限。

**本次 fixture runner 增量（0.50.0／build 75）：**`scripts/ci.sh` 編譯 `MenuPathAXIntegration` 後會呼叫 `tests/test_menu_path_ax_integration.py`；未明確設定 `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1` 時只輸出 SKIP，不啟動桌面 fixture。opt-in runner 限時 60 秒並以獨立 process group 執行，逾時會送 TERM；若群組仍存在才送 KILL，並確認清理狀態。只有 fixture binary 自己通過既有 `AXIsProcessTrusted()` 檢查才會啟動無視窗合成 child；不會請求或修改 TCC。使用方式見 [mac_menu_resolve 指南](USAGE.zh-TW.md#mac_menu_resolve)。本機以 Xcode toolchain 編譯成功；一次 opt-in 執行回報既有精確 preflight 訊息 `Accessibility permission is not available; no permission prompt or setting change was requested.`，runner 將它標為 SKIP，沒有啟動 child。實際 AX 選單解析仍待已有 process-level Accessibility trust 的測試環境驗收。

**已知 runner 限制：**目前 host 在 fixture leader 已退出、只剩 orphaned 子程序時，會拒絕查詢或傳送訊號到該 process group。runner 會 fail closed 並回報 `cleanup unverified`，不會宣稱子程序已清理；對應測試改用約 0.3 秒後自行退出並寫入結束標記的合成子程序。leader 仍存活時的逾時清理路徑已通過本機測試。

**本次 local fixture 增量：**opt-in runner 可在同目錄找到 `mac-control-mcp` 時，啟動該 server 並對無視窗合成 AppKit 選單呼叫一次唯讀 `mac_menu_resolve`，核對 fixture PID、`File → Export` 的完整 component/role 路徑、refs 與不執行 AXPress 的回應欄位。server 的 Accessibility、解鎖和 Screen Curtain preflight 必須通過，否則在啟動 fixture child 前 SKIP；fixture runner 另需自己的 process-level Accessibility trust 才會執行直接 AX resolver checks，但 server trust 足以單獨執行 MCP E2E。子程序、server 都有清理驗證，default CI 仍不啟動桌面。本機曾以 Xcode toolchain 編譯 fixture，並用既有 `.build/mac-control-mcp` 明確 opt-in；server `mac_status` 回報桌面狀態不適合執行 fixture，因此在啟動 child 前 SKIP，沒有提示或修改設定。2026-12-14 再以目前 source 編譯獨立 server 和 fixture 後重試，結果相同；直接查新編譯 server 的 `mac_status`／`mac_curtain_status` 發現此 sandbox 啟動的 server 看不到 macOS login session（`screen_locked=true`、`display_available=false`、`curtain_state=fault`），而 host MCP 工具所見的已登入桌面不會傳給這個 subprocess。fixture child 與選單動作均未啟動，沒有變更 TCC 或權限；runner hermetic tests 8 項全數通過。這是本機執行環境的 known issue，實際 MCP menu resolve 仍待 server 可見登入桌面的 macOS 測試環境驗收。

**2026-12-14 fake-MCP follow-up:**另一個 opt-in fake server 順利完成 MCP initialize 與 `mac_status`，但 windowless AppKit child 在 readiness 前以 `Could not register the background AppKit fixture.` 結束。錯誤發生於 `NSApplication.setActivationPolicy(.regular)`；沒有呼叫 `mac_menu_resolve`、AX API 或選單動作，也沒有要求或變更 TCC。此結果不取代真實 server／登入桌面／process-level AX trust 驗收；詳細測試步驟與證據見[MENU-01 本機驗收紀錄](REAL_DEVICE_ACCEPTANCE_CASES.zh-TW.md)。

**2026-12-14 fixture bootstrap retry:** opt-in runner 現為 executable 建立唯一的 `LSUIElement` app bundle，synthetic child 使用 `.accessory` policy；fixture 可編譯，runner hermetic tests 9 項通過。以本機 server 再試時，MCP initialize 與 `mac_status` 成功，但桌面 preflight 在 child 啟動前回安全 `SKIP`（鎖屏或 Screen Curtain 非 off），沒有 child readiness，也沒有呼叫 `mac_menu_resolve`。因此尚未驗證這次 bundle/policy 調整能否越過先前的 AppKit 註冊錯誤；MENU-01 仍待安全桌面 preflight 通過後驗收，沒有觸發權限提示或改變設定。

若某次 AXPress 已開始但後續解析或身分檢查失敗，回報 `OUTCOME_UNKNOWN`，不可直接重送。先觀察目前 UI；若 AX 路徑不可讀或狀態已改變，使用新截圖及 `mac_computer_use` 的視覺滑鼠／鍵盤路徑重新定位，不沿用舊 ref 或座標，也不把 AXPress attempt 當成成功。視覺路徑仍需依其自身的新截圖與安全條件執行。

**驗收**用兩層同名選單、兩個同時開啟的面板及已存在的同名檔案測試。核對選到的完整路徑、正確面板和實際產生的測試檔。取消、出現覆寫提示或新檔沒有寫入時，分別回報其結果。

選單列右側的狀態項目和 Dock 另有用途，例如 LINE 仍在執行、主視窗已關閉時找回入口。可先依可辨識的 App 身分唯讀列舉可見項目。開啟這些選單會改動共用桌面，要標成前景操作。以兩個外觀相同、擁有者不同的測試圖示驗收，移位後須重新辨認。[Peekaboo 狀態項目](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/menubar.md) · [Peekaboo Dock](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/dock.md)

### 13．讀取網頁正文，控制已授權分頁的導覽

現版三款瀏覽器都已有分頁列舉、可見控制項快照和固定的 DOM 動作。可在擴充功能新增可見標題、段落、清單及表格的分段讀取，讓代理能閱讀沒有按鈕的結果頁。再加入指定分頁導覽和重新觀察，延續每個網站的授權。以分頁、文件和查詢範圍綁定續讀位置。換頁、重新連線或跨來源轉址後，必須重新確認文件與授權，新頁面使用新 ref。依照 Claude Code 選用結構化工具的方式，已授權網頁優先用 DOM，原生介面沿用背景 AX 與截圖。[現有 DOM 能力](BROWSER_CONTROL.zh-TW.md) · [Cua 瀏覽器正文和導覽](https://cua.ai/docs/cua-driver/guides/browsers) · [Claude Code 的工具選擇](https://code.claude.com/docs/en/computer-use)

**驗收**在本機測試網站讀取超過單頁上限的表格，再操作兩個同標題分頁，核對取得的列與目的分頁。跨到未授權網站時停止讀取，表單值、可編輯區草稿及隱藏內容不出現在輸出，也不自動改走畫面路徑。另提供選用的獨立 Chromium 測試設定檔，以假網站驗證測試登入狀態、分頁和下載資料均與日常設定檔分開。Chrome、Firefox、Safari 的實際擴充功能各自驗收。[Cua 的獨立瀏覽器設定檔](https://cua.ai/docs/cua-driver/guides/browsers#use-an-isolated-browser)

**本次增量（0.45.0／build 70）：** `mac_browser_snapshot` 在明確設定 `include_content:true` 時，可用一次性 `next_content_cursor` 續讀由 40 筆、6,000 字或 500 候選節點分頁上限留下的可見正文。續讀仍只看當前可見 DOM，不會自動捲動；游標綁定同一隔離文件、完整 URL、固定查詢版本及 MutationObserver epoch，每頁重新核對目前網站授權，30 秒過期；重用、偽造、DOM 變更、導覽、目前網站權限已撤銷或頁面 URL 改變都要求重新快照。游標僅保存索引、文字 offset、epoch、文件 token、頁面 URL 和期限，不保存頁面文字；單項 400 字硬上限的尾段不能續讀。若 MutationObserver／安全亂數不可用或其他掃描安全上限造成截斷，回傳截斷狀態但不提供游標。以 fake DOM/background 離線覆蓋分頁順序、尾頁、單次使用、期限、DOM/document/tab/URL/授權邊界；未使用真實瀏覽器或外部網站驗收，Chrome、Firefox、Safari 的即時擴充功能驗收仍待完成。

**本次增量（0.46.0／build 71）：** 新增 `mac_browser_navigate`，只更新呼叫端指定的既有 tab，不建立分頁、不讀取頁面 DOM，也不自動要求網站權限。來源頁面與目的地 origin 都必須已授權；只接受無 credentials 的絕對 HTTP(S) URL（最多 4,096 Unicode 字元），回傳網址會移除 query／fragment。`delivered:true` 僅代表 `tabs.update` 已回覆，不代表頁面載入完成；`verified` 固定為 false。若送出後回覆遺失，回報 `delivered:null`／`outcome_unknown:true`，要求先查看目前分頁或新快照再判斷是否重試；若 MCP 呼叫在送出後遭取消，依 MCP 語意 client 不會收到工具結果，因此也須先檢查分頁。後續快照仍重新核對目前 URL 的授權，未授權 redirect 不讀 DOM。fake background 離線測試涵蓋同 tab 更新、權限拒絕及競態、URL 邊界、無新 tab／無 DOM 讀取、dispatch unknown 與未授權 redirect fail-closed；沒有操作真實瀏覽器或外部網站，Chrome、Firefox、Safari 實際導覽驗收仍待完成。

### 14．在指定網頁上傳檔案並確認下載完成

以已授權的來源、分頁和檔案欄位綁定一次選檔操作。先用原生選檔面板處理使用者指定的檔案，再依各瀏覽器實測決定能否提供直接選檔。下載可回報完成、取消或失敗，以及目的地與實際大小。擴充功能有權讀 DOM 並不足以設定原生 file input，所需的檔案存取或下載權限須在該瀏覽器另行判定。[現有擴充功能](../BrowserExtension/shared/dom-agent.js) · [Cua 上傳與下載](https://cua.ai/docs/cua-driver/guides/browsers)

**驗收**只對本機站點傳送指定的測試檔，以接收端核對內容雜湊。測取消選檔、轉址、同名下載、下載中斷及工作階段斷線。取消選檔時服務端收到的檔案數為零，下載成功必須能核對完成後的檔案，同名既有檔案需保留。

**本次增量（0.47.0／build 72）：** 新增 Chrome／Firefox `mac_browser_download` 直接下載與唯讀 `mac_browser_download_status`。下載前確認指定分頁目前來源及目的地 origin 都已授權，且使用者已從 popup 的獨立按鈕授予選擇性 `downloads` 權限；MCP 呼叫不要求權限。只傳 URL 給瀏覽器下載 API，沿用該 profile 的 cookies、預設下載目的地、檔名衝突和存檔對話框行為；不接收檔名／路徑／headers／body，不讀檔案 bytes，也不回傳 URL、檔名、本機路徑或內容。狀態參照以隨機 token 綁定瀏覽器下載 ID、tab、來源／目的地 origin 與建立時間，限制每個工作階段最多 32 筆、30 分鐘到期；每次查詢重新檢查目前、原始來源與目的地網站權限及下載權限。未知開始或參照保存結果須先查看瀏覽器下載管理員再考慮重試；MCP 在 dispatch 後取消時 client 收不到結果，也須先檢查管理員。Safari 下載追蹤列為 known issue：Safari Web Extensions 目前不支援 `downloads.download()` 或 `downloads.onChanged`，因此現有 Chrome／Firefox API 路徑無法用於 Safari；目前沒有找到受支援的 Safari 擴充功能 API 可取代下載事件追蹤。[Apple 相容性指南](https://developer.apple.com/documentation/safariservices/assessing-your-safari-web-extension-s-browser-compatibility) · [MDN `downloads.download()` 相容性](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/downloads/download#browser_compatibility) · [MDN `downloads.onChanged` 相容性](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/downloads/onChanged#browser_compatibility)。透過 Safari 原生選檔器上傳仍是 known issue。只做 fake API／background 離線測試，沒有用真實瀏覽器、下載網站或使用者資料做 acceptance。

**本次 BROWSER-04 部分切片（0.97.0／build 122）：**`mac_browser_action action=click` 遇到目前 snapshot 的 `input[type=file]` 時，擴充功能在派送前回 `delivered:false`、`outcome_unknown:false`、`verified:false` 與固定 `fallback:"computer_use_visual"`。呼叫端需取得新的 `mac_computer_use` 瀏覽器截圖，再以該圖錨定視覺 UI 開啟原生選檔器，只選使用者指定的檔案。擴充功能不讀取或傳回 file input 的 value／files，不接收檔案路徑、檔名、bytes 或內容，也不會自行選檔或上傳。這只建立安全視覺交接；沒有完成 receiver upload 或 hash 驗證，完整 BROWSER-04 仍待後續驗收。合成 DOM 測試核對 zero click dispatch 與路徑／檔名／bytes sentinel 不外洩，MCP schema 只允許該固定 fallback enum；沒有使用真實瀏覽器、網站、使用者檔案或原生對話框。

### 15．用同一連線執行有條件的多步流程

參考 Cua Driver 的批次步驟與 open-computer-use 的持續連線 CLI，增加可重用的具名流程。每步可帶等待條件、預期結果及逾時。由 Codex 或 Claude 執行時，每步沿用該宿主的工具呼叫與審核。獨立 CLI 會標明從本機終端機執行，權限取決於該連線的 Helper 及本機設定。兩種入口都要核對目標，純畫面步驟取得新圖後才選點。首批流程可提供 LINE 與 WeChat 搜尋，各自標明測過的 App 版本、語言與欄位名稱。[現有 MCP 入口](../Sources/Shared/MCPServer.swift) · [Cua 批次步驟](https://cua.ai/docs/cua-driver/reference/mcp-tools/batch-recording-and-settings) · [Cua 的 App 操作範例](https://cua.ai/docs/cua-driver/guides/recipes) · [open-computer-use 持續連線 CLI](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L84-L106)

**驗收**在合成表單執行「定位 → 填入 → 等待 → 讀回」，並在中途取消、換窗或讓最後一次動作失去回覆。逐步結果須指出最後確定完成的一步。重新連線後要先觀察，表單的送出計數最多一次。

**本次 bounded first slice（0.48.0／build 73）：**新增本機標準函式庫 `clients/maccontrol_browser_workflow.py`，供 caller 在同一個已初始化 MCP session 注入既有工具 transport，註冊並重跑具名流程（[使用方式與限制](COMPUTER_WORKFLOWS.zh-TW.md)）。流程分別呼叫 `mac_browser_snapshot` 與單一 `mac_browser_action`，不增加 MCP batch tool、不接 provider SDK／模型 loop，也不呼叫外部 API。定位只比對最新 snapshot 的 `role` 和 `text`（定義中的 label）完整相等；控制項清單截斷、項目格式不完整、browser/tab 身分不符、零筆或多筆都不派送。每次 mutation 前重新 snapshot，且只使用唯一命中的新 ref。等待以有界唯讀 snapshot polling 搜尋 caller 指定的可見正文；讀回只回傳布林觀察，不取欄位值。取消、timeout、bridge／owner 失效、stale ref、無命中／歧義或 mutation dispatch unknown 都停止流程，絕不重送；結果保留逐步最後狀態與精簡派送／觀察證據，不回傳欄位值、頁面全文或網址。fake MCP 合成表單已離線測試「定位→填入→等待→讀回」、新 ref、歧義不派送、timeout／cancel／unknown 不重試。尚未完成真實瀏覽器 GUI receiver acceptance、provider/model loop、持久化工作流程或其他 App recipes；本 runner 的具名定義僅由 caller 在本機記憶體持有。

### 16．本機操作紀錄、時間軸與離線回放

現有錄影會輸出 MOV。可新增選用的工作階段紀錄，把每次採用的路徑、耗時、動作前後狀態、錯誤和驗證結果排在同一條時間軸。啟用後預設只記必要的結構化資訊，另行選擇才能保留指定視窗的已遮蔽畫面。回放是離線檢視，重跑流程則是第 15 項的一次新執行。紀錄可由使用者在本機匯出與清除。[現有錄影](../Sources/MacControl/RecordingScript.swift) · [OpenAI CUA sample 的 Replay JSON 與時間軸](https://github.com/openai/openai-cua-sample-app/blob/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c/README.md#L90-L99) · [Cua 每步操作紀錄](https://cua.ai/docs/cua-driver/reference/mcp-tools/batch-recording-and-settings)

**驗收**故意讓一個 AX 操作未送出、一次畫面點擊生效、一次 Enter 失去回覆。回放要看得到三種不同結果，觀看時送出的輸入為零。以含假密碼與聊天文字的情境檢查預設匯出檔，確認沒有截圖、原始按鍵內容、欄位值或 OCR 原文。

**本次 bounded first slice（0.49.0／build 74）：**替第 15 項的本機 browser workflow runner 加入 opt-in、只在記憶體保存的結構化 transport timeline。每筆只保留固定 `browser_dom` 路徑、snapshot/action 類型、step/action enum、耗時及 transport 回傳／拋出狀態；不記流程名稱、step ID、locator、文字、頁面、URL、分頁身分、ref、畫面或原始錯誤，也不把本機事件推論成 delivered／verified。versioned deterministic JSON 匯出與嚴格限量匯入只處理消毒後 schema；`replay()` 僅逐筆檢視，不接受 transport 或執行輸入。無自動檔案寫入；整合測試以不同 sentinel 覆蓋 caller 欄位及假回應資料。這只完成 browser workflow 的本機記錄與離線檢視切片；尚未完成原生 AX／視覺路徑、遮蔽畫面、錯誤來源分類或第 16 項完整 GUI 驗收。

**本次 bounded first slice（0.51.0／build 76）：**把現有 `OperationTimeline` 擴充為嚴格允許 `browser_dom` 和 `computer_use_visual` 兩條 operation path；維持 schema v1，舊 browser-only v1 JSON 可匯入並 round-trip。OpenAI／Anthropic `mac_computer_use` adapter 可選擇注入記憶體 `OperationTimeline`，每次實際 transport 呼叫只記固定 action enum、耗時和 `transport_returned`／`transport_raised`。不記 App／視窗、provider call/tool ID、座標、修飾鍵、鍵名、文字、URL、截圖 ID、JPEG／OCR、回應本文或原始例外；事件不聲稱 delivered／verified。timeline 滿載或記錄失敗不改變 dispatch、token、錯誤、重試或圖片回傳；`replay()` 不派送。使用及限制見[Computer Use adapter 說明](COMPUTER_CLIENT.zh-TW.md#選用的本機操作時間軸)。這仍是第 16 項的本機視覺 transport 記錄切片，沒有完成遮蔽畫面、錯誤來源分類或完整 GUI acceptance。

**本次 bounded first slice（0.52.0／build 77）：**新增 `NativeMCPTimelineTransport`，供 caller 選擇包裝既有同步 MCP tools/call transport。它原樣轉送工具名稱、arguments 物件和 timeout，並原樣回傳結果或重新拋出原例外；固定 allowlist 中 `mac_find`／`mac_menu_resolve` 記為 `snapshot` + `locate`，`mac_ui_tree`／`mac_screenshot`／`mac_screenshot_markup` 記為 `snapshot` + `readback`，其餘輸入工具記為 `action` + `action`。分類只依工具名，不檢查 arguments 或判斷效果。Timeline 加入 `native_mcp` 路徑和工具／kind 配對驗證，沿用 schema v1 並保留 browser／computer-use 路徑。事件只包含工具 enum、固定 kind、耗時和 transport 回傳／拋出狀態；不檢查或儲存 arguments、response、exception、截圖或文字。未知工具只透傳，記錄器滿載／失敗不影響呼叫；timeline 仍只在記憶體保存，`replay()` 不派送。這只新增 direct native MCP transport 記錄切片，未完成第 16 項的完整 GUI 時間軸、畫面遮蔽或其他驗收。

**本次 bounded first slice（0.53.0／build 78）：**把 `OperationTimeline` 升為 schema v2，保留嚴格接受 v1／v2 的匯入；未修改的 browser-only v1 文件匯出仍 byte-stable，追加新事件時才升級到 v2。browser workflow、OpenAI／Anthropic visual adapter 與 allowlisted native MCP wrapper 的 transport 拋錯事件，可選擇記固定 `failure_kind`：`TimeoutError` → `timeout`、一般 `Exception` → `transport_error`、其他 `BaseException` → `interrupted`。正常回傳的事件（即使 MCP 結果帶 `isError`）不含此欄。絕不記錄例外類別名稱、訊息或物件；timeout／一般錯誤／中斷的處理、回傳或重新拋出、重試和 best-effort 記錄器行為維持原樣。仍只在記憶體記錄且離線 replay 不派送；本增量沒有完成畫面遮蔽或第 16 項完整驗收。

**本次 bounded first slice（0.54.0／build 79）：**新增 `AsyncNativeMCPTimelineTransport`，供 caller 選擇包裝既有 caller-owned async MCP tools/call transport。它以一次 `await` 原樣轉交工具名稱、arguments 物件與 timeout，並原樣回傳 result；與同步 wrapper 共用固定 native MCP allowlist，未知工具照常 await 透傳但不記錄。raised transport 的 `TimeoutError`、一般 `Exception`、`asyncio.CancelledError`／其他 `BaseException` 沿用 schema v2 的 `timeout`、`transport_error`、`interrupted` 分類，只記 enum 與耗時，然後原樣重拋原例外／取消；不檢查 arguments 或 response、不 shield cancellation、不重試。滿載或失敗的記錄器不影響 await、回傳或重拋。離線測試以 async fake transport 驗證精確轉送、結果身份、未知工具、三類錯誤、task cancellation 與 recorder failure；不呼叫真實 API、不操作 GUI。仍未完成第 16 項完整 GUI 時間軸、畫面遮蔽或其他驗收。

**本次 bounded first slice（0.55.0／build 80）：**新增 `AsyncOpenAIComputerAdapter` 和 `AsyncAnthropicComputerAdapter`，接受與同步 adapter 相同的 provider call/message 結構並回傳相同 `DispatchResult`，使用 caller-owned async MCP tools/call transport。每個 provider action 僅 await 一次 `mac_computer_use`；重用現有 action mapping、回應驗證、target pinning、provider output 格式和 schema-v2 `computer_use_visual` 記錄。transport timeout／一般錯誤記 `timeout`／`transport_error` 並維持既有 provider 錯誤語意；取消或其他 `BaseException` 記 `interrupted` 後原樣傳出。輸入 dispatch 前消耗 screenshot token，失敗後不重試也不沿用舊 token。離線 fake transport 測試涵蓋兩 provider 的 screenshot／click、timeout、一般錯誤、task cancellation、資料隱私及滿載／失敗記錄器；未使用 SDK、真實 provider API 或 GUI。此增量不完成第 16 項完整 GUI 時間軸、畫面遮蔽或其他驗收。

**本次 bounded first slice（0.56.0／build 81）：**新增 `AsyncBrowserWorkflowRunner`，使用 caller-owned async MCP tools/call transport 執行既有 `BrowserWorkflow` 定義；同步 `BrowserWorkflowRunner` 的行為不變。沿用相同的註冊驗證、最新 snapshot 精確定位、每次 mutation 前刷新 ref、bounded condition polling/readback，以及單步／整體 deadline。每個派送的 `mac_browser_snapshot`／`mac_browser_action` 只 await 一次；wait step 會按輪詢間隔發出獨立唯讀 snapshot。歧義、無效 snapshot、timeout 或不確定 mutation 結果會 fail closed 並停止，不重試。async task cancellation 會讓 in-flight transport 記 `interrupted`、原樣重新拋出 `CancelledError`，且不會派送後續步驟；schema-v2 timeline 的失敗分類只記固定 enum，正常 MCP `isError` 回應仍記 `transport_returned`。fake-only asyncio 測試涵蓋 locate→action→wait/readback、歧義拒絕、unknown／timeout、task／callback cancellation、期限／輪詢、隱私 sentinel 與記錄器滿載／失敗；沒有啟動瀏覽器、GUI 或外部 API。此增量不完成第 16 項完整 GUI 時間軸、畫面遮蔽或其他驗收。

**本次 bounded first slice（0.57.0／build 82）：**為 `BrowserWorkflow` 增加確定排序的 schema v1 JSON 匯出與嚴格匯入，供 caller 自行決定是否保存 workflow 定義。`to_json()` 預設拒絕寫出 locator label、action text、expected text；只有明確給 exact bool `include_sensitive_text=True` 才會序列化這些 bounded 值。JSON 刻意不保存 session-scoped `tab_id`；`from_json(raw, tab_id=...)` 要求 caller 以目前已核對的非負 tab ID 重新綁定。匯入與匯出均限 64 KiB UTF-8 JSON；`from_json()` 只建立並驗證定義，不建立 runner、不呼叫 transport、不做檔案 I/O；會拒絕重複／未知／缺少欄位、非有限常數、錯型、無效定義，錯誤訊息不回顯輸入。fake-only 測試覆蓋明確敏感文字 round trip、預設拒絕、tab ID 重新綁定、canonical JSON、惡意／錯型匯入、byte 上限與無 runner／檔案操作。runner 執行語意不變，也不增加自動儲存功能。

**本次 bounded first slice（0.58.0／build 83）：**同步與 async browser workflow runner 的 `wait_for_text`／`readback_text` 可沿 `mac_browser_snapshot` 回傳的 `next_content_cursor`，以 `include_content:true` 和 `content_cursor` 在同一 browser/tab 繼續唯讀掃描。cursor 僅接受 `bcp-[0-9a-f]{48}`，逐頁檢查 `content_truncated`（若有），每次掃描最多 16 頁；重複／格式錯誤 cursor、`content_truncated` 錯型或明確為 false 但仍回傳 cursor、截斷但沒有 cursor，都 fail closed。第 16 頁若仍未找到預期文字且有下一 cursor，也會停止；若已在該頁找到預期文字則完成該步。cursor 不會作為 action/ref，頁面文字與 cursor 也不進入結果或本機 timeline；不自動捲動、不重試 mutation。fake-only 同步／async 測試涵蓋分頁讀回與等待、同分頁傳遞、格式／截斷／重複／頁數邊界、無 mutation dispatch 及隱私；未啟動真實瀏覽器或操作外部網站。此增量僅補齊第 15 項可見正文的有界 cursor 續讀，不代表第 15 項或第 16 項已完整驗收。

**本次 bounded first slice（0.59.0／build 84）：**新增明確 caller-invoked 的 `BrowserVisibleContentReader` 與 `AsyncBrowserVisibleContentReader`；使用 caller-owned transport 和指定 browser/tab，只呼叫 `mac_browser_snapshot(include_content:true)`。成功時回傳不可變的 `{type, text}` 可見文字 blocks；reader 不呼叫 action、不導覽／捲動、不記 timeline、不寫檔，也不回傳 URL／ref／tab 身分／cursor。只接受固定四種 content block type；每頁最多 40 blocks／6,000 字元、block 最多 400 UTF-16 code units、總文字預設及硬上限 96,000 字元；cursor 續讀最多 16 頁（含第一頁）。身份不符、MCP error、逾時／取消、內容 schema 不符、cursor 無效／重複、頁數或文字超限皆以固定原因錯誤 fail closed，丟棄已讀部分，不回傳部分內容。離線 fake-only 測試涵蓋同步／async 成功、同 tab cursor、隱私、error／timeout／cancel、內容格式與所有上限；沒有啟動真實瀏覽器或外部頁面。本項只新增 caller 明確呼叫的有界可見正文讀取 helper，沒有完成第 15 項或第 16 項的完整驗收。

**本次 bounded first slice（0.60.0／build 85）：**為既有同步與 async `BrowserWorkflowRunner` 增加 `WorkflowStep.navigate_to(step_id, url)`，每步只呼叫一次既有 `mac_browser_navigate`，使用 caller-owned MCP session 和 workflow 指定的同一 browser/tab，不建立分頁、不要求或繞過 server／extension 授權，也不自動重送。URL 在本機先驗證為最多 4,096 Unicode 字元、絕對 HTTP(S)、有 host、無 credentials／空白／控制字元且 port 有效；錯誤不回顯 URL。`delivered:false`／`user_action_required:true` 停止流程；`delivered:null`、unknown、transport timeout、錯誤或不匹配回應 fail closed 為 `outcome_unknown`。`delivered:true` 只標示 `dispatched_unverified` 且 `verified:false`，呼叫端須用後續 snapshot/readback 確認頁面狀態；async cancellation 原樣傳遞且不派送後續步驟。URL 算敏感文字，workflow JSON 預設拒絕含 URL 的定義，只有明確 `include_sensitive_text=True` 才匯出；讀取定義仍由 caller 重新綁定目前 tab。選用 timeline 僅記固定 navigate enum 和 transport 狀態，不含 URL、tab、回應或頁面內容。fake-only 測試涵蓋 sync／async 單次派送、授權拒絕、unknown／timeout／取消不重試、回應 schema／身分／目的地錯誤、URL 驗證、JSON 隱私 round trip 與 timeline privacy；未啟動真實瀏覽器、provider API、外部網站或 GUI。此切片不代表第 15 項／第 16 項完整驗收。

**本次 bounded first slice（0.61.0／build 86）：**為同步與 async runner 增加 `WorkflowStep.wait_for_locator`：在同一 browser/tab 以唯讀 snapshot 輪詢 exact role/text，零命中續等、一個命中以 `observed`／`match_count=1` 完成、多命中立即 `ambiguous`；截斷、格式錯誤或身份不符 snapshot fail closed。逾時與取消停止，沒有 action／mutation dispatch；caller 後續 action 仍會重新 snapshot 並取最新 ref。poll interval 維持 25–1000 毫秒，既有單步與總逾時上限不變。schema v1 JSON 嚴格保存 wait_for_locator 的 locator 與輪詢參數；label 預設拒絕匯出，只有 opt-in 才保存，`tab_id` 仍不入 JSON、載入需 caller rebind。timeline 只加入固定 `wait_for_locator` step enum 並記錄 snapshot transport outcome，不留 label 或結果文字。sync／async fake-only 測試涵蓋延遲出現、timeout、歧義、無效 snapshot、取消、JSON／timeline 隱私及後續 action fresh ref；未啟動真實瀏覽器或外部服務。此切片不代表第 15 項／第 16 項完整驗收。

**本次 bounded first slice（0.62.0／build 87）：**擴充同步與 async `WorkflowStep.wait_for_locator`，可明確指定 `present=False` 等待唯一 exact role/text 從 snapshot 消失；0 個命中完成為 `observed`／`match_count=0`，1 個命中繼續輪詢，多個命中仍立即 `ambiguous`。預設 `present=True` 保持原有等待出現語意。schema v1 JSON 舊定義缺少 `present` 時仍視為 true；輸出省略 true、只在 false 時寫入，而且欄位只允許 exact bool 與 wait_for_locator。同步／async fake-only 測試覆蓋等待出現／消失、timeout、歧義、無效 snapshot、取消，以及 label 不進結果／timeline 的隱私界線；等待全程唯讀，不派送 mutation。此增量只補足第 15 項 locator 消失等待，不代表第 15 項／第 16 項完整驗收。

**本次 bounded first slice（0.63.0／build 88）：**為同步與 async `WorkflowStep.act` 增加選用 `skip_if_missing`。預設 false 維持零命中時 `not_found` 停止；明確設為 true 後，完整有效的 fresh snapshot 若有零個 exact role/text 命中，step 以 `skipped`／`match_count=0` 完成且不派送 action，再繼續下一步。一個命中沿用原有單次 action 與新鮮 ref；多個命中仍 `ambiguous`，snapshot 不完整／身份錯誤、timeout、cancel、MCP 或 transport error 都停止，不會被當作可略過，也不重試。schema v1 舊 action 定義缺少欄位時按 false 載入；只在 true 時輸出，且 exact bool 欄位只適用 action。sync／async fake-only 測試涵蓋略過與續行、唯一命中、歧義、錯誤／取消、JSON 相容和 label／timeline 隱私；未啟動真實瀏覽器或 GUI。本增量僅補足第 15 項條件式 action，不代表完整驗收。

**本次 bounded first slice（0.64.0／build 89）：**擴充同步與 async `WorkflowStep.wait_for_text`，支援 `present=False` 等待預期可見文字消失；預設 `present=True` 維持原有找到文字即成功。文字出現時繼續 bounded polling；只有完整有效、browser/tab 身分相符且 cursor 頁面全數掃完的結果確認文字不存在，才以 `state=observed` 成功。`StepEvidence.observed` 保留最近一次有效 presence observation：找到文字為 true，只有完整 cursor 掃描後確認無文字才為 false；失敗／不完整掃描不會被當成 false。截斷／超頁、錯誤／重複／過期 cursor、MCP／transport error、cancel、timeout 都 fail closed，不代表文字不存在。schema v1 缺少 `present` 的舊 wait 定義仍按 true 載入；只有 false 才輸出，欄位僅適用 `wait_for_text`／`wait_for_locator` 且必須是 exact bool。fake-only sync／async 測試涵蓋分頁延遲消失、預設出現等待、timeout、失敗和隱私；沒有 GUI 或真實瀏覽器操作。本增量只擴充第 15 項文字等待條件，不代表完整驗收。

**本次 bounded lifecycle 增量（0.65.0／build 90）：**同步與 async `BrowserWorkflowRunner` 共用 `unregister(name)`，只從該 runner 的記憶體 registry 移除一個定義參照；移除成功回傳 true，已不存在或未知名稱回傳 false，非字串名稱丟出 `TypeError`。移除、查無名稱及重新註冊都不呼叫 transport、不寫檔、不更動 caller-owned timeline。呼叫端其他 workflow 副本不受影響；這不是安全記憶體抹除。sync／async fake transport tests 驗證成功／重複／未知移除、移除後的通用 KeyError、重新註冊及零 dispatch。本切片僅提供 runner registry 的記憶體生命週期管理，不代表完整驗收。

**本次 bounded browser editing 增量（0.66.0／build 91）：**DOM 擴充功能只列出明確標記為 `contenteditable="true"` 或 `contenteditable="plaintext-only"` 的頂層編輯 host，且只在有外部 `aria-label`／`title` 時當作 textbox；不把繼承或巢狀內容重複列為控制項。`fill_text` 以純文字取代編輯區內容並觸發 `input`／`change`；只回傳 delivered／verified 布林值和固定訊息。快照、ref fingerprint、action response、timeline 與錯誤不含編輯區草稿；停用、aria-disabled、aria-readonly、不支援值或 stale ref 都拒絕。合成 DOM fixture 涵蓋 true／plaintext-only、名稱及草稿隱私、輸入事件、拒絕條件、繼承／巢狀 host 和 `contenteditable=false` 的舊控制項行為。此切片不保留 rich-text markup，不支援未命名／巢狀編輯 host，也沒有真實瀏覽器或網站驗收；不代表第 15 項或第 16 項完整驗收。

**本次 bounded first slice（0.98.0／build 123）：**新增 `OperationTimeline.to_html()`，把已驗證的事件 allowlist 輸出成有界、自包含、無 JavaScript 的靜態 HTML 時間軸。每列只顯示序號、operation path、call／step kind、可選 action、耗時、transport 狀態與可選 failure kind；動態文字會 HTML escape。輸出不包含外部資源、圖片或未列入 schema 的資料，也不改 JSON schema、round-trip、`replay()` 或檔案行為。此切片只提供 metadata 檢視；截圖 frame 擷取與遮蔽、真實 UI acceptance 仍未完成，因此不代表第 16 項完整驗收。

### 17．帶修飾鍵的點擊、拖曳路徑與限時按住

目前支援快捷鍵、起終點拖曳、帶修飾鍵的截圖綁定左鍵／右鍵點擊與拖曳及捲動、經過多個中間路點的拖曳，以及左鍵 click 和鍵盤「修飾鍵＋單鍵或 2–4 普通鍵」的限時按住。`type` 是逐字 Unicode 輸入，使用成對文字事件，不代表可持續按住的實體單鍵；文字按住列為 known issue，需先定義接收端行為，目前維持逐字輸入。按住操作須在取消、失焦或工作階段結束時釋放代理已按下的鍵或按鈕。[現有視窗與路徑核對](../Sources/MacControl/ComputerUseScreen.swift) · [Claude API 的按住與修飾鍵](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) · [Cua 拖曳事件](https://cua.ai/docs/cua-driver/reference/mcp-tools/pointer-cursor-and-browser)

**Known issue — Anthropic 分開的 mouse-down/up 與游標位置：**`left_mouse_down`、`left_mouse_up` 和 `cursor_position` 目前明確停用。分開呼叫 down/up 時，模型停止、client 取消或連線中斷可能發生在 down 之後，無法保證後續 up 一定送達；跨呼叫保留按住狀態也沒有可靠的結束與清理界線。`cursor_position` 則可能描述實體游標，而背景視窗操作的座標屬於另一個截圖座標空間，兩者不能安全互換。現有單次 `left_click_drag` 和有界 `hold_ms` 不受影響；若要支援分開的 down/up，需先有可取消且保證 best-effort release 的單次操作生命週期。

**驗收**在合成清單核對 Shift 多選的範圍，在畫布核對經過三個標記點的一條連續筆畫。途中取消後，下一次正常點擊不得延續拖曳或 Shift。背景測試另核對實體游標及前景 App。

**先前的 click-modifier 增量記錄**：完成 `mac_computer_use` 的截圖綁定左鍵 `click`／`double_click` 修飾鍵；`cmd`、`shift`、`alt`、`ctrl` 會同時套用於每一組 down/up 事件，`method=sky_click` 遇到非空修飾鍵會在送出前拒絕。合成 AppKit fixture 已加入接收端 click 計數和 down/up modifier mask 核對。當時 host preflight 通過，但 GUI acceptance 在送出輸入前中止：fixture 的 `--register`（`LSRegisterURL`）成功返回後，`mac_launch_app` 仍回 `APP_NOT_FOUND`，因 `NSWorkspace.urlsForApplications(withBundleIdentifier:)` 沒有查到該暫存 bundle。因此 click 計數和實際接收 modifier mask 尚未完成 GUI 驗收；fixture 維持 opt-in，沒有改登錄策略、TCC 或桌面設定。

**先前的多點拖曳增量記錄**：`mac_computer_use action=drag` 加入可選中間路點 `path`，最多 32 個且只接受非空 x/y 像素座標物件；事件建立前會確認每點位於截圖範圍。省略時保留舊起終點直線拖曳；有路點時一次 mouse-down，逐段插值並精確經過路點及終點，最後 mouse-up。按下後若取消或安全檢查失敗，沿用 best-effort release 和 unknown-outcome 契約。此增量只做離線 helper/schema 測試，未做 GUI 接收端驗收。

**先前的左鍵 click 限時按住增量記錄**：截圖綁定的 `mac_computer_use action=click` 可選 `hold_ms` 1–1000 毫秒；省略時保留原本立即 down/up；`method=sky_click` 及其他 action 會拒絕此參數。按住時以單調時鐘期限分段等待，每段至多 25 毫秒並重驗取消、視窗身分、前景、螢幕簾幕及輸入安全條件。down 已送出後若取消或檢查失敗，會 best-effort mouse-up、回報 unknown outcome 並消耗 screenshot ID。只做離線 helper/runtime argument tests，未做 GUI 接收端驗收；先前 modifier-click fixture 的 Launch Services `APP_NOT_FOUND` known issue 仍未解決。

**先前的單一 key 限時按住增量記錄（當時僅支援單鍵）**：`mac_computer_use action=key` 可使用 `hold_ms` 讓單一 key down 持續 1–1000 毫秒後再送 key-up；省略時沿用原本合併的立即 down/up。當時不接受非空 `modifiers`、多鍵 chord 或按住修飾鍵；`type` 與其他 action 拒絕此參數。按住期間每段最多 25 毫秒重驗取消、TCC/unlocked、curtain、event-post access、Secure Event Input、視窗身分和前景。keydown 已送出後若檢查失敗，會 best-effort key-up、回報 unknown outcome 並消耗 screenshot ID。此增量只做離線 event-plan/helper 與 protocol tests，未做 GUI receiver acceptance。

**先前的 drag modifier 增量記錄**：為截圖綁定的 `mac_computer_use action=drag` 加入選填 `modifiers`，只接受不重複的 `cmd`、`shift`、`alt`、`ctrl`。省略時沿用原有空旗標事件；提供時，同一 `CGEventFlags` 會套用到 mouse-down、每個路點／終點插值 drag、mouse-up 和取消時的 best-effort mouse-up，背景與可見桌面路徑相同。沒有擴充其他 action 的修飾鍵語意或增加 hold/chord。離線 drag path/flag helper 與 protocol schema tests 已涵蓋。未做 GUI receiver acceptance；沿用已知 Launch Services 阻礙：fixture `--register` 的 `LSRegisterURL` 成功返回，但 `mac_launch_app` 仍因 `NSWorkspace.urlsForApplications(withBundleIdentifier:)` 找不到暫存 bundle 回 `APP_NOT_FOUND`。

**先前的 right-click modifier 增量記錄**：為截圖綁定的 `mac_computer_use action=right_click` 加入選填唯一 `modifiers` 清單，允許 `cmd`、`shift`、`alt`、`ctrl`；同一 `CGEventFlags` 套用於 `rightMouseDown` 與 `rightMouseUp`，省略時維持空旗標。未改其他 action 的 allowlist；`method=sky_click` 仍只支援左鍵 `click`／`double_click`，不支援右鍵。離線 event-plan、protocol schema 和雙語文件檢查已涵蓋；未做 GUI receiver acceptance，沿用已知 Launch Services 原因：fixture 的 `LSRegisterURL` 成功返回，但 `mac_launch_app` 因 `NSWorkspace.urlsForApplications(withBundleIdentifier:)` 找不到暫存 bundle 回 `APP_NOT_FOUND`。當時第 17 項仍未完成其他 modifier 手勢、按住相關擴充及 GUI receiver acceptance。

**本次 scroll modifier 增量**：`mac_computer_use action=scroll` 可選不重複的 `cmd`、`shift`、`alt`、`ctrl`；相同 `CGEventFlags` 套用到背景視窗編號路徑與可見桌面的單一 scroll event，省略時仍為空旗標。未知、重複或錯型參數在 screenshot token 檢查及事件建立前拒絕，其他 action allowlist 不變。已加入離線路由／旗標 helper tests 和 protocol schema／argument checks；未做 GUI receiver acceptance，沿用已知 Launch Services fixture `APP_NOT_FOUND` 阻礙。

**先前的 modifier＋單一 key 按住增量記錄**：`hold_ms` 可搭配唯一 `modifiers` 清單與一個普通按鍵；modifier 依序按下、普通鍵按下，之後反向放開，取消或安全檢查失敗時 best-effort 釋放已按下輸入。這是多普通鍵增量前的範圍記錄；當時仍不支援多鍵 chord。

**本次增量**擴充截圖綁定的 `mac_computer_use action=key` 限時按住：`hold_ms` 1–1000 毫秒可搭配 `keys` 中 2–4 個唯一普通按鍵，且可選用既有唯一 `modifiers` 清單（`cmd`／`shift`／`alt`／`ctrl`）。舊 `key` 單鍵欄位與省略 `hold_ms` 的立即 down/up 行為不變；`key` 與 `keys` 互斥，`keys` 必須附 `hold_ms`。事件依序按下 canonical modifier、依陣列順序按下普通鍵、按住期間每隔不超過 25 毫秒重驗安全條件，再反向放開普通鍵及修飾鍵。空／未知名稱、重複名稱或 keycode alias、修飾鍵名稱、錯誤數量及不支援輸入在送出前拒絕。取消或安全檢查失敗時，會為每個已按下 key／modifier best-effort key-up，回報 unknown outcome 並耗用 screenshot ID；不重試。其他 action 仍拒絕 `keys`；`hold_ms` 仍只適用 `click`／`key`。只跑離線 helper／protocol tests，未做 GUI receiver acceptance；沿用已知 Launch Services `APP_NOT_FOUND` fixture 阻礙。

### 18．跨 App 傳遞圖片和格式化文字

本項目標是將使用者指定的 PNG 或富文字一次傳到指定 App 的欄位；完整流程可從本機檔案或使用者選取的剪貼簿項目開始，並在能力結果中標示需要前景的 App。[現有貼上方式](USAGE.zh-TW.md#mac_type_text) · [Peekaboo 的多格式剪貼簿](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/clipboard.md)

**本次增量**新增 `mac_paste_file`，只接受使用者明確提供的本機絕對 `.png`／`.rtf` 路徑；拒絕符號連結、非本機磁碟區、其他副檔名、超限檔案及無效內容。PNG 上限為 16 MiB／16,777,216 解碼像素，RTF 上限為 4 MiB／1,000,000 解析字元。每次呼叫都需使用最新、未消耗的背景 `mac_screenshot` 或 `mac_screenshot_markup` ID，並再次核對精確 App、視窗、前景及焦點；只使用背景視窗輸入，不啟用目標。可提供同視窗中目前取得焦點的非密碼 AX 欄位 ref；若 AX 不可用，先經截圖選取欄位並擷取新圖，再以視覺鍵盤路徑貼上。剪貼簿最多保存 40 MB，僅在變更計數未改變時還原；觀察到更新時不覆蓋較新的內容。macOS 不提供剪貼簿 compare-and-swap，因此同時寫入的極窄競態無法完全排除。回應只含格式、位元組數及 `event_posted`／`delivered`／`verified` 證據，不回傳路徑、檔名或檔案內容。離線合成檔案和 protocol 測試已涵蓋；尚未完成真實 App／GUI receiver acceptance。若啟動合成 GUI 接收端，既有 Launch Services 問題仍可能阻擋：fixture 的 `LSRegisterURL` 成功，但 `mac_launch_app` 曾因 `NSWorkspace.urlsForApplications(withBundleIdentifier:)` 查不到暫存 bundle 而回 `APP_NOT_FOUND`。操作說明見[USAGE](USAGE.zh-TW.md#mac_paste_file)。

**本次剪貼簿來源增量（0.44.0／build 69）：**新增 `mac_paste_clipboard`，呼叫端明確指定 `format=png|rtf`；來源必須是目前 NSPasteboard 中恰好一個 item。讀 payload 時只要求指定 pasteboard type，不回傳內容；PNG/RTF 共用既有 bytes、解碼像素／解析字元上限與內容驗證。讀取前後比對 changeCount，且共用貼上流程會在保存剪貼簿前確認 changeCount 仍等於讀取時的值；變動、多 item、格式缺失、內容無效或超限都在貼上前拒絕，保留較新的剪貼簿，不覆蓋或送 Command-V。來源驗證後沿用 `mac_paste_file` 的截圖、背景視窗、前景／焦點、TCC／解鎖／Screen Curtain、安全鍵盤、剪貼簿保存與變更後條件式還原流程。離線測試以合成 payload/fake reader 與 changeCount 判斷為主，不存取具名或 general pasteboard；未操作真實 App，也未做 GUI receiver acceptance。

**驗收**把測試 PNG 和有粗體的文字分別貼到本機測試編輯器，從接收端核對像素及格式。若貼上期間使用者複製了別的內容，應保留使用者最後一次複製的項目。另測讀取被拒、格式超限、焦點改變，確認錯誤時不會送往其他 App。

### 19．讓 OpenAI 與 Claude 的客戶端接用 MacControl

把第 15 項的連線封裝成小型客戶端介面，讓有自己模型迴圈的程式可以用同一台 Mac 的指定視窗提供截圖、點擊、捲動、文字和按鍵。參考 OpenAI CUA sample 將模型迴圈與 Playwright 操作分開的方式，再提供 Claude API 工具的參數對應。每個配接器公開支援的動作、截圖像素空間與傳遞模式。Helper 維持本機 MCP 介面，模型憑證由呼叫端管理。[OpenAI SDK 操作範例](https://github.com/openai/openai-cua-sample-app/blob/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c/README.md#L20-L38) · [Claude API 動作定義](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) · [Cua Driver SDK](https://cua.ai/docs/cua-driver/guides/use-the-sdk)

**驗收**用兩套 API 格式的本機測試資料，對同一扇合成視窗完成相同任務並核對接收端。另測縮放圖、舊圖、未支援的手勢、一次要求多個依賴同一張舊圖的點擊。第一個輸入消耗截圖後，下一個需要座標的輸入要先重新觀察。自動化測試可離線執行，實際模型 API 的相容性另列出驗證過的 SDK 版本與結果。

**本次增量**只提供標準函式庫 Python 配接核心、呼叫端注入的同 session MCP transport、fake transport 離線測試與 [使用限制](COMPUTER_CLIENT.zh-TW.md)。單次 provider 呼叫最多可含 16 個有序 action；Claude 批次在 dispatch 前完整驗證，執行時逐項消耗並更新 screenshot token，首個失敗後停止且不重試。截圖 token 在輸入前消耗，錯誤／timeout 不重試。Claude toolset 停用不支援的 member，且只接受 MacControl 回傳視窗圖尺寸上限內的圖片，不縮圖或改座標。這個增量不實作第 15 項的連線管理、provider SDK／模型 API loop、全桌面顯示或真實 App 驗收；Claude schema 的全顯示器座標語意與 MacControl 單一視窗能力仍有限制，因此第 19 項尚未完成全部驗收。

**本次 ADAPTER-02 有界 loop core（2026-12-15）：**新增標準函式庫 `clients/maccontrol_openai_loop.py` 的同步與 async OpenAI Responses loop，沿用既有 adapter，透過 caller-owned callback 送出初始與續接 request。只序列處理單一 `computer_call`；續接使用前一 response ID 和匹配的 `computer_call_output`，保留 caller 設定並移除互斥的 `conversation`。預設模型輪數／computer call 各 8，硬上限各 16；若沒有剩餘模型輪次可接收動作結果，就在派送前以明確 bound-stop 結果停止。callback 失敗／取消後作廢 token、不重試；測試只用 fake callback／transport。此切片沒有 SDK、credential、provider network/API 或 GUI 整合，真實 SDK/API 相容性仍是 **NOT RUN／KNOWN ISSUE**，不可視為第 19 項完整驗收。

**本次 ADAPTER-02 Anthropic Messages loop core（2026-12-15）：**新增標準函式庫 `clients/maccontrol_anthropic_loop.py` 的同步／async loop，以 caller-owned callback 接收初始及續接 request，沿用既有 Anthropic adapter 的 ordered batch 與 `tool_result`。只接受 `stop_reason=tool_use` 且全為 `computer` toolset 的 tool-use blocks；IDs 跨回合必須唯一，adapter 結果須逐項匹配 tool ID、result type 和 toolset。續接會保留其他 request options，並依序附加 assistant message 與含 matched results 的 user message，不修改 caller 的初始 messages。預設最多 8 個模型回合／16 個 computer blocks，硬上限 16／32；當剩餘上限不足以接收整個批次結果時，在 dispatch 前停止。Fake callback／transport 的離線測試不代表真實 SDK、API 或 GUI 相容性，這些仍 **NOT RUN／KNOWN ISSUE**，第 19 項未完整驗收。

**本次本機 MCP stdio session manager（2026-12-15）：**新增標準函式庫 `clients/maccontrol_mcp_session.py` 的同步與 async session，使用 caller 提供 argv（不經 shell）啟動並管理本機 MCP server 子程序，完成 initialize handshake，並以 session callable 暴露可直接注入既有 adapter／loop 的 `tools/call` transport。它嚴格檢查 JSON-RPC ID correlation、object/result、UTF-8 newline frame 與大小上限；預設 frame 上限 32 MiB，可調至 64 MiB，stderr 導向 `/dev/null`，錯誤不回顯 command 或 request payload。每個 session 只容許一個 in-flight request；timeout、取消、協定錯誤或 child exit 會停止重試、best-effort cancellation 並 poison session；context close 先送 EOF，再以有限時間 terminate／kill 自己啟動的程序。同步與 async fake-process focused tests：14 項 PASS。沒有啟動真實 MacControl server、操作 GUI、連線 provider/API 或使用 SDK；這些仍 **NOT RUN／KNOWN ISSUE**，第 19 項尚未完整驗收。

**初始修飾鍵增量**在既有無 SDK、呼叫端注入 MCP transport 的核心上加入單 action modifier 對應。OpenAI Responses 的左鍵 `click` 與 `double_click` 可選 `keys`，只接受 `ctrl`/`control`、`shift`、`alt`/`option`、`meta`/`cmd`/`command`（大小寫不拘），並轉為 Mac `cmd`、`shift`、`alt`、`ctrl`；帶修飾鍵的右鍵 click、scroll 及其他非 click action 當時拒絕。OpenAI scroll modifiers 後續由 0.71.0 增量加入，見下文。Anthropic `computer_toolset_20260801` 的 `left_click`、`double_click` 可選 `text` modifier chord，只支援 `shift`、`ctrl`、`alt`、`super`（`super`→`cmd`）；帶修飾鍵的 `right_click` 拒絕。省略或空 modifiers 維持無修飾鍵行為；重複、未知及普通鍵 chord 在 MCP dispatch 前拒絕。fake MCP 單測涵蓋映射和拒絕，不呼叫真實模型 API、不操作 GUI。模型 loop、SDK/runtime integration、真實 provider API 與實機視窗驗收仍未完成；本項仍限單一 App 視窗及文件列出的 action 子集。

**本次 Anthropic drag 增量（0.67.0／build 92）：**SDK-free `AnthropicComputerAdapter` 與 async counterpart 新增 `left_click_drag`，並從 toolset 的 disabled config 移除；其餘複雜 member 維持停用。嚴格接受 `start_coordinate: [x,y]`、`coordinate: [x,y]` 兩個 exact integer 截圖像素點，拒絕缺漏／額外欄位、bool／浮點／錯形座標及超出最新截圖範圍的任一端點；可選 `text` 沿用既有 `shift`／`ctrl`／`alt`／`super` chord 驗證，`super` 映射 Mac `cmd`。每次仍只送一個 MacControl `drag`，使用最新 screenshot token，不重試且沿用既有 unknown outcome 與 timeline `drag` enum。OpenAI drag 的 path schema 不同，仍不支援。離線 fake transport sync／async 測試涵蓋參數映射、modifier、無效／重複輸入拒絕和零 MCP dispatch；沒有呼叫 provider API 或操作 GUI。完整顯示器與單一視窗座標差異及其他 provider loop／實機驗收仍未完成，本切片不代表第 19 項完整驗收。

**本次 OpenAI drag 增量（0.68.0／build 93）：**SDK-free `OpenAIComputerAdapter` 與 async counterpart 新增 Responses API `drag`。只接受 `path` 中 2–34 個 exact integer `{x,y}` 點（起終點各一，中間最多 32 個）；每點都在目前 screenshot 像素範圍內，且拒絕錯形／額外欄位。首點映射 MacControl `x`／`y`，末點映射 `to_x`／`to_y`，中間點映射 `path`；兩點直線拖曳省略中間 `path`。可選 `keys` 沿用 OpenAI modifier alias／重複別名檢查並映射至 `modifiers`。一次 response 仍只 dispatch 一個 action；沿用一次性 screenshot token、拖曳 timeline enum、unknown outcome 和不重試行為。只以 fake transport 測 sync／async 映射、waypoint 上限、bounds、modifier 與預 dispatch 拒絕，未呼叫 OpenAI API 或操作 GUI；完整 provider loop 與實機驗收仍未完成，本切片不代表第 19 項完整驗收。

**本次 OpenAI move 增量（0.69.0／build 94）：**同步與 async `OpenAIComputerAdapter` 新增 Responses API `move`，嚴格只接受 `type`、整數截圖像素 `x`／`y`，以及可選的 absent／null／空陣列 `keys`。任何非空 `keys`、多餘欄位、bool／浮點／缺漏／越界座標都在 MCP dispatch 前拒絕。映射為一次 MacControl `move`；保留一次性 screenshot token、既有 unknown outcome 和不重試語意。`OperationTimeline` 的 computer action enum 納入 `move`，因此選用時間軸可匯入、匯出與 replay 該固定 action enum，但不記座標或 caller 欄位。Fake transport 測試涵蓋 sync／async 派送與拒絕；timeline 測試涵蓋 schema 接受和 round trip，未呼叫 OpenAI API 或操作 GUI。此增量未完成完整 provider loop 或實機驗收。

**本次 OpenAI wait 增量（0.70.0／build 95）：**sync／async `OpenAIComputerAdapter` 接受僅含 `type=wait` 的 action，固定本機等待 2 秒，然後只派送一次 MacControl `action=screenshot`，用同一 provider call ID 回傳新 `computer_call_output`；不派送任何輸入、不新增 MacControl wait 或 timeline wait enum。等待前先作廢舊 screenshot token，因此 async wait 取消時也不能重用舊 token。timeline 只記真實 screenshot transport event，不記本機延遲或 wait action；malformed wait 的 extra fields 在 sleep／dispatch 前拒絕。Fake transport 測試 mock 兩秒延遲，涵蓋 sync／async 單次 screenshot、provider output、token 更新、async cancellation、錯型和 timeline 隱私；未實際等待兩秒、未呼叫 OpenAI API 或操作 GUI。本增量仍未完成完整 provider loop／實機驗收。

**本次 OpenAI scroll modifier 增量（0.71.0／build 96）：**同步與 async OpenAI adapter 的 `scroll` 現接受可選 `keys`，沿用既有 OpenAI alias，僅允許 `ctrl`／`control`、`shift`、`alt`／`option`、`meta`／`cmd`／`command`，並傳成 MacControl `modifiers`；同義重複、未知名稱、普通鍵與錯型在 MCP dispatch 前拒絕。省略、null、空陣列維持舊的無修飾鍵 arguments shape。scroll delta 換算、符號、座標 bounds、single-use screenshot token 與既有錯誤／不重試語意不變。離線 fake tests 覆蓋同步／async alias mapping、空值相容及非法鍵零派送；沒有呼叫 provider API 或操作 GUI。模型 loop 與真實視窗驗收仍未完成。

**本次 middle-click 增量（0.72.0／build 97）：**`mac_computer_use` 新增 `middle_click`，僅接受最新截圖內的整數像素 `x`／`y` 與既有唯一滑鼠 modifiers；在背景精確視窗與可見桌面路徑都建立中心按鈕 down/up 事件並沿用 screenshot token、unknown outcome 與不重試規則。`method=sky_click` 仍拒絕中鍵。OpenAI Responses `click` 的 `button: "wheel"` 映射此動作，可用既有 `keys` modifiers；Anthropic `computer_toolset_20260801` 的 `middle_click` 採明確座標，可選 `text` modifier chord 並將 `super` 映射 `cmd`。timeline action enum 接受 `middle_click`，事件不含座標、修飾鍵或 provider 欄位。離線 fake transport、protocol、timeline 與事件計畫測試涵蓋 sync／async mapping、modifier、輸入拒絕和 event flags；未呼叫真實 provider API，也未操作 GUI，因此不代表實機 App receiver 驗收或第 19 項完成。

**本次 Anthropic mouse-move 增量（0.73.0／build 98）：**同步與 async `AnthropicComputerAdapter` 將 `computer_toolset_20260801` 的 `mouse_move` 從 disabled configs 移至 supported members，只接受必填 `coordinate: [x,y]` 兩個 exact integer，並以最新截圖 bounds 驗證後映射到一次 MacControl `move`。缺少／錯形／bool／浮點／越界座標及額外欄位（含 modifiers）在 MCP dispatch 前拒絕；沿用單一 action、一次性 screenshot token、既有 `move` timeline enum、unknown delivery evidence，且不重試。離線 fake tests 涵蓋 sync／async mapping、截圖 evidence、timeline 和零派送拒絕；沒有呼叫 provider API 或操作 GUI。Anthropic 使用完整顯示器座標，而此 adapter 仍只操作指定 App 視窗；此切片不代表實機 hover 接收驗收或第 19 項完成。

**本次 Anthropic triple-click 增量（0.74.0／build 99）：**`mac_computer_use` 新增截圖綁定的 `triple_click`，只接受明確整數像素 `x`／`y`、最新截圖範圍內座標和既有 modifiers；以三組左鍵 down/up 事件送出，click state 依序為 1、2、3。Anthropic `computer_toolset_20260801` 的 `triple_click` 從 disabled members 移至支援，沿用明確座標與 `shift`／`ctrl`／`alt`／`super` chord（`super` 映射 `cmd`）；sync／async 每次只派送一個 MacControl action，消耗一次 screenshot token，不重試，事件證據仍為未驗證。`method=sky_click` 與 `hold_ms` 不支援 triple-click。Timeline enum 和 protocol schema 納入此固定 action。離線 fake／event-plan 測試涵蓋 sync／async 映射、錯誤輸入拒絕、click states、modifier flags 和隱私；沒有呼叫 provider API 或操作 GUI，因此不代表指定 App 的真實三連點驗收或第 19 項完成。

**本次 Anthropic scroll modifiers 增量（0.75.0／build 100）：**sync／async Anthropic adapter 的 `scroll` 現接受可選 `text` modifier chord，僅支援 `shift`、`ctrl`、`alt`、`super`，並把 `super` 映射為 Mac `cmd`。省略或空字串維持無 modifiers；未知、重複／同義重複、普通鍵、非字串及錯型 chord 在 MCP dispatch 前拒絕。座標仍須明確提供，scroll direction／amount 與像素 bounds 規則不變；每次只 dispatch 一次，沿用單次 screenshot token、unknown delivery、不重試和隱私安全 timeline。fake transport 測試覆蓋 sync／async 映射、空值相容、錯誤輸入零派送與時間軸隱私；未呼叫 provider API 或操作 GUI，此切片不代表第 19 項完整驗收。

**本次 Anthropic wait 增量（0.76.0／build 101）：**`AnthropicComputerAdapter` 啟用 `computer_toolset_20260801` 的 `wait` member，嚴格接受只有 finite `duration` 數值且在 0–300 秒範圍的輸入。同步 adapter 使用有限本機 sleep；async adapter await cancellable sleep。兩者都在等待前作廢舊 screenshot token，等待後只派送一次 `mac_computer_use action=screenshot`，並回傳新圖；不會送 `mac_computer_use action=wait` 或任何輸入。無效 duration 在 sleep／transport 前拒絕，async cancellation 原樣傳出且不截圖；timeline 只記實際 screenshot transport，不新增 wait 事件。離線 fake 測試覆蓋邊界、錯型、單次 screenshot、token 更新、timeline、timeout 不重試與 cancellation；未呼叫 provider API 或操作 GUI，此切片不代表第 19 項完整驗收。

**本次 OpenAI right-click modifier 增量（0.77.0／build 102）：**sync／async `OpenAIComputerAdapter` 的 Responses `click` 在 `button: "right"` 時現接受可選 `keys` modifier，沿用 `ctrl`／`control`、`shift`、`alt`／`option`、`meta`／`cmd`／`command` alias 與既有重複別名拒絕，映射成一次 MacControl `right_click` 的 `modifiers`。省略、null 或空陣列維持原本不帶 modifiers 的參數 shape；未知鍵、重複／同義別名、一般按鍵、錯型、額外欄位與越界座標仍在 dispatch 前拒絕。沿用單 action、一次性 screenshot token、既有未驗證 evidence、timeline 隱私與不重試行為；沒有新增其他 click button。Fake transport 測試覆蓋 sync／async alias mapping、空值相容、錯誤輸入零派送、evidence 與 timeline 隱私，未呼叫 OpenAI API 或操作 GUI；完整 provider loop 和實機驗收仍未完成。

**本次 Anthropic key repeat 增量（0.78.0／build 103）：**`computer_toolset_20260801` 的 `key` member 現接受 `repeat` exact integer 1–100，省略預設 1。Sync／async provider adapter 對省略與 1 維持舊 arguments shape，不送 `repeat: 1`；只有大於 1 時才在同一個 `mac_computer_use action=key` 加 repeat 欄位。原生 schema、action allowlist 和 runtime 僅對 key action 接受該欄位；native event planner 每次為一組 down/up 建立新事件並獨立進行 cancellation、window/frame/foreground 與 input-safety revalidation。Repeat 大於 1 與 `hold_ms`／held multi-key `keys` chord 不相容，fail closed；token、keyboard readiness、Secure Event Input、protected app、unknown outcome/no retry 保持既有契約。Timeline 仍只記固定 `key` enum，沒有 key name 或 repeat 數。Fake provider、protocol/schema、native event planner 測試涵蓋型別／範圍、1／100 pair 數、零派送拒絕、單次 MCP action 與隱私；未呼叫真實 provider API 或操作 GUI，未做真實 App 接收端驗收。

**本次 Anthropic zoom 增量（0.79.0／build 104）：**啟用 `computer_toolset_20260801` 的唯讀 `zoom` member，嚴格接受四個 exact integer `region: [x0,y0,x1,y1]`，使用目前完整視窗 image-pixel 座標及 half-open rectangle；右／下邊界可等於完整截圖寬高。無效／空／反向／越界／bool／float／額外欄位在 adapter dispatch 前拒絕。Native MacControl 另驗證精確整數 rectangle，消耗舊 one-use screenshot ID，並在 `background:true` 下以固定 PID、process start、window、display topology 和 foreground 重新擷取 native-resolution 同一視窗；未啟動 app、不移動游標、不送 mouse／keyboard event、也不讀 AX。從同一張 native capture 裁切 half-open pixel rectangle，crop JPEG 只按比例縮小，不大於先前完整 screenshot token 的寬高，也不超過 Anthropic 圖像尺寸／patch 上限；另將該 capture 投影回先前 full-window token 尺寸和 `full_resolution` mode，只有重新驗證完成才發新 ID。`width`／`height` 永遠描述 token 座標空間，`image_width`／`image_height` 描述 crop JPEG；保留既有 `keyboard_ready`，因此後續座標仍相對完整視窗圖。任何 capture、裁切、foreground、身份或幾何失敗都不發新 ID，舊 ID 已消耗。Timeline 只新增固定 `zoom` enum，不記區域或 image data。離線 fake sync／async、protocol schema 與 pure crop helper tests 涵蓋區域映射、邊界、crop/JPEG 上限、token 尺寸分離、錯誤／取消／timeline 隱私；未呼叫 provider API，也未在真實 App 或 GUI 驗收，Retina／視窗縮放的實際 native rendering 尚未實機驗證。本切片不代表第 19 項完整驗收。

**本次 Anthropic hold_key 增量（0.80.0／build 105）：**啟用 `computer_toolset_20260801` 的 `hold_key` member，沿用既有 Anthropic key chord／modifier alias 解析；只接受一個支援的 key 與唯一 modifier chord、exact input fields、finite numeric 秒數，並要求 duration 可精確換成整數毫秒且在 MacControl 現有 1–1000 ms 範圍。同步與 async adapter 將其映射到單次 `mac_computer_use action=key` 的 `key`、`modifiers`、`hold_ms`；無效 key／duration／額外欄位在 dispatch 前拒絕，沿用 screenshot token、既有 unknown-outcome／不重試與 timeline 固定 `key` enum，不記 key 名、chord 或 duration。`hold_key` 從 disabled members 移至 supported actions；未擴大 native hold 上限。離線 fake tests 覆蓋 sync／async chord 映射、1 ms／1000 ms 邊界、非整毫秒與錯誤輸入零派送、token 更新和 timeline 隱私；未呼叫 provider API 或操作 GUI，也未驗證真實 App 的按鍵接收情形。本增量不代表第 19 項完整驗收。

**本次 OpenAI computer batch 增量（0.81.0／build 106）：**sync／async `OpenAIComputerAdapter` 現接受 1–16 個有序 `computer_call.actions`；維持單 action 相容。批次會在 MCP dispatch 前驗證所有 action schema、鍵／修飾鍵和依目前截圖座標範圍，空清單、17 項以上、任何無效後續項目及批次中 `screenshot` 都 fail closed 且保留目前 token。有效批次逐項只 dispatch 一次、每次沿用上一個成功回傳的新 screenshot token；`wait` 仍固定本機等待 2 秒後取得新 screenshot，provider 最後只收到一張終態截圖。keyboard readiness 在每項 dispatch 前依最新回傳狀態檢查。首個 runtime error 即停止、無 retry、不送後續項目；錯誤只帶失敗 action index、先前 transport 完成數和 timeout／unknown flags，不回顯 action 內容或原始例外；部分批次會使 token 失效，已完成項目效果仍未驗證。若截圖座標尺寸變更且批次尚有座標項目，會在派送下一項前停止並要求新觀察。離線 fake sync／async tests 涵蓋 click→type token succession、16 項成功／17 項拒絕、空／中途 screenshot／後續 malformed action 預驗證拒絕、partial failure 停止、不重試及 token invalidation、座標空間變更停止與 timeline 隱私；未呼叫 OpenAI API 或操作 GUI。本增量不代表第 19 項完整驗收。

**本次 Anthropic computer batch 增量（0.82.0／build 107）：**sync／async `AnthropicComputerAdapter` 維持單一 `tool_use` 輸出相容，並新增每回應最多 16 個有序 computer `tool_use` 的批次處理。任何 dispatch 前先驗證 stop reason、ID 非空／唯一／未使用、所有 action/input schema、修飾鍵、座標範圍和批次數量；`screenshot`／`zoom` observation 只可位於最後。prevalidation 失敗時為可識別的每個 tool call 回傳 matched error result，不 dispatch 並保留當前 token。有效批次逐項沿用成功回應的新 token，依最新 keyboard readiness 與圖像尺寸在每次 dispatch 前重驗；geometry 改變且後續仍需座標時，停止於下一次座標 dispatch 前並失效 token。成功時每個 call 依序收到一個對應 `tool_result`，只讓最後成功結果附圖；執行期失敗標記 failed call、後續 call 使用固定 halt 文字，不重試，必要時把最近成功截圖附到最後成功結果。先前 transport 成功僅表示已返回，UI 效果仍未驗證。批次 `mcp_evidence` 固定為 `{batch, transport_evidence}`，只保留 action count、completed count、failure index／unknown／prevalidation flags 及 action／尺寸／boolean evidence allowlist；不含 provider IDs、target identifiers、payload 或 raw exceptions。離線 fake sync／async 測試涵蓋 click→type、ID／malformed／中途 observation／17 項拒絕與 token 保留、16 項上限、timeout stop/no retry/halt、keyboard gate、geometry 變更、cancellation 和隱私；未呼叫 Anthropic API 或操作 GUI。本增量不代表第 19 項完整驗收。

**本次 wait_region 文字差異增量（0.83.0／build 108）：**`wait_region` 新增預設關閉的 `include_text_diff`。啟用後，使用本機 Vision 分別辨識被消耗截圖的指定 ROI 與最終穩定 ROI，以既有 Unicode／空白／大小寫／變音符號正規化後比較；輸出只在 `region_stability` 加入 `text_changed: boolean`，不回傳 OCR 文字、fingerprint 或原始錯誤。若同時使用 `expected_text`，每個新觀察只做一次 OCR，再同時判斷預期文字與最終文字差異。baseline／取樣 OCR 都納入既有 deadline 與 cancellation；任何 OCR 錯誤 fail closed、不發新 screenshot token，缺省參數則保留 pixel-only 路徑。離線 helper／schema 測試涵蓋變更與不變、預設與錯型、expected_text 共用辨識、錯誤與輸出隱私；沒有操作 GUI 或真實 App，本增量不代表第 9 項或第 19 項完整驗收。

**本次 wait_region timeline 增量（0.84.0／build 109）：**`OperationTimeline.record_computer_use_call()` 的 `computer_use_visual` 固定 action enum 新增 `wait_region`，供直接操作 `mac_computer_use` 的呼叫端記錄並 round-trip `call_kind=action`、`step_kind=action`、耗時、transport 狀態及必要的固定 failure kind；OpenAI／Anthropic adapter 尚不會派送這個 action。事件不接受也不保存 ROI、OCR／expected text、`include_text_diff`／`text_changed`、screenshot ID、fingerprint 或其他 caller payload；replay 只檢視消毒事件，不派送。離線測試涵蓋 enum round-trip、額外 payload 欄位拒絕與隱私；未操作 GUI 或呼叫 provider API。此項只補齊 `wait_region` 的本機時間軸分類，不代表第 16 項完整驗收。

**本次 direct `mac_computer_use` timeline 增量（0.85.0／build 110）：**同步與 async `NativeMCPTimelineTransport`／`AsyncNativeMCPTimelineTransport` 對工具名稱完全相同的 `mac_computer_use`，只讀 arguments 的頂層 `action`；若其為既有 computer-use 固定 enum，依 transport 的實際回傳／拋出記錄到 `computer_use_visual` 路徑，包含 `wait_region`。包裝器不記錄或檢查其他 arguments、結果本文、OCR／ROI、ID 或例外細節；未知、缺少或格式錯誤的 action 仍原樣透傳一次且不產生事件。同步／async fake tests 涵蓋 action enum、隱私、錯誤分類、async cancellation 原樣傳播，以及 recorder failure best-effort；沒有真實 MCP session、provider API 或 GUI 驗收。本增量只接通 direct transport 的本機 enum telemetry，不代表第 16 項完整驗收。

**本次 `wait_region` pixel-diff 增量（0.86.0／build 111）：**新增預設關閉的 `include_pixel_diff`，使用被消耗截圖 ROI 與最終穩定 ROI 的本機 RGBA8 crop 計算精確 changed-pixel count 與全圖座標半開 bounds；像素未變時 bounds 為 `null`。輸出僅包含 `region_stability.pixel_diff.changed_pixel_count` 和 `bounds`，不回傳像素資料、OCR 文字或 fingerprint。兩個 RGBA8 crop 合計受既有 64 MiB 上限限制，運算納入既有 deadline／cancellation；格式、幾何、記憶體界線或期限失敗時 fail closed，不發新截圖 token。未啟用時維持原本 pixel-only／`include_text_diff` 行為。離線 helper 測試涵蓋相同／變更像素、分離變更群、crop offset、半開邊界、未變 null bounds 與超限拒絕；protocol 測試確認 default、schema、錯型拒絕及不暴露 pixel／OCR payload。未操作 GUI 或呼叫 provider API；本增量只完成第 9 項的局部 diff evidence，不代表第 9 項或第 19 項完整驗收。

**本次 `wait_region` changed-region 增量（0.94.0／build 119）：**`include_pixel_diff: true` 保留精確 aggregate changed-pixel count 與全圖半開 union bounds，並新增最多 64 個 8 連通變更區域，各自回傳像素數與全圖半開 bounds，依上到下、再左到右穩定排序。`regions_truncated` 表示輸出超過 64 個區域，或 8 MiB 有界暫存額度不足以完整列舉；暫存額度不足時回傳空 `regions`，但整體 count／bounds 仍精確，不宣稱區域總數。缺省 `include_pixel_diff` 時輸出維持原樣。合成影像測試涵蓋對角連通、排序、64 區域上限、暫存額度拒絕與 aggregate 不變；protocol schema 與雙語使用文件說明欄位和限制。未操作 GUI、真實 App 或呼叫 provider API。

**本次 Safari 診斷登記證據增量（0.88.0／build 113）：**`mac_diagnostics` 可在非阻塞快照成功時回報本程序內 Safari poller count 的匿名瞬時狀態：大於零為 `peer_registered_unverified`、零為 `no_peer_registered`。此數字不是 extension 連線狀態或可達性證明；`extension_connection_status` 維持 `unknown`。Safari setup／owner 不可用、poller snapshot lock 忙碌或 count 一致性檢查失敗時為 `unknown`，而 Safari 專屬快照不會抹掉已成功讀取的 Chrome／Firefox 證據。診斷不呼叫 Safari 工具、socket 或 extension API，不等待 Safari condition，也不輸出計數值、識別資訊或其他資料。離線單元與 protocol 合約測試涵蓋正數、零、unknown、schema enum 與狀態隱私；沒有呼叫瀏覽器或 GUI。本項只補充匿名登記證據，未宣稱 extension liveness 或完成第 16 項完整驗收。

**本次 AX 文字選取測試流程增量（0.87.0／build 112）：**將既有 `tests/test_ax_text_selection_gui.py` 加入 CI，執行其離線 UTF-16／焦點解析合約測試；CI 呼叫時明確清空 live GUI opt-in 與 user-idle 兩個環境旗標，因此不會建置、註冊或啟動測試 App。背景 GUI acceptance 仍只有在本機明確設定兩旗標並提供專案 server 時才執行；本次沒有執行 live GUI case，也沒有變更 TCC、權限或 Launch Services。現有 synthetic App fixture 與其 runner 保留原內容。此增量只讓純測試進入支援的 CI 流程，不代表 `mac_ax_select_text` 已完成實機 GUI 驗收。

**本次瀏覽器 snapshot-change workflow 增量（0.89.0／build 114）：**同步與 async `BrowserWorkflowRunner` 新增唯讀 `wait_for_snapshot_change` step。以同一 browser/tab 的第一份完整 DOM control snapshot 為 baseline，只在記憶體比較 role/text/tag/type/disabled/checked；ref 不參與 signature。只有新狀態連續兩次相同才成功，若變化後回到 baseline 則以固定 `state_cycle` 停止；最多觀察 64 次並沿用既有 timeout／25–1000ms polling bounds。截斷、身份不符、snapshot 欄位格式錯誤、transport error、timeout 或取消均 fail closed，不派送 mutation；後續 action 仍重新 snapshot 取得 ref。step result 僅帶固定 state、observed 布林值與 observation_count，timeline 僅記固定 step enum 和 transport outcome，不存文字、ref、hash、URL、tab ID 或 snapshot 本文。schema v1 嚴格接受此 step 的 timeout/poll 欄位。fake-only sync／async 測試涵蓋 ref-independent stable change、state cycle、timeout、invalid snapshot、64 次上限、後續 action fresh ref、timeline/結果隱私與 async cancellation；未操作 GUI、真實 App 或瀏覽器。此切片只完成第 15 項的 snapshot-change wait，不代表第 15／16 項完整驗收。

**本機瀏覽器完整快照差異 helper（0.90.0／build 115）：**新增純本機 `clients/maccontrol_browser_snapshot_diff.py`，接受兩份完整、未截斷且同 browser/tab 的 `mac_browser_snapshot` `structuredContent`。嚴格檢查 snapshot/item 欄位 allowlist、連線與 busy 狀態，限制每份最多 100 個控制項；以 role/text/tag/type/disabled/checked 多重集合比對，忽略並不回傳 refs，變動項目呈現為移除加新增。輸出只含安全控制項欄位，不含 page metadata、URL、hash、欄位值或 snapshot 原文；未知欄位、正文 content、格式錯誤及不完整快照會以固定錯誤拒絕。URL 身分只依 server 回傳的遮蔽後 URL 字串比對；因 server 遮蔽 query string 與 fragment，相同可用 URL 不證明完整 URL 相同。離線合約測試使用合成快照，未啟動瀏覽器或操作外部網站；此 caller-side Python helper 不改 app runtime 或 MCP protocol。

**本次 browser workflow 穩定快照差異 opt-in 增量（0.91.0／build 116）：**`wait_for_snapshot_change` 新增 `include_diff=True`。只有偵測到的變更連續兩次相同，且原始 baseline／穩定快照通過既有本機 diff helper 驗證並確有 added／removed 控制項時，step result 才附上僅含安全控制項欄位的 `snapshot_diff`；單純 ref 或順序變化不附空差異，cycle、錯誤、逾時、取消及無效快照不回傳差異。選項預設為 false，省略時既有 result 與 schema-v1 JSON 形狀維持不變；JSON 僅為 wait step 接受 exact bool，舊定義仍載入，false 匯出時省略。diff 不進 operation timeline；不改變工具呼叫、穩定條件或 ref 使用方式。fake-only sync／async 測試涵蓋輸出、預設隱私、失敗路徑、JSON 相容性及錯型值，未操作 GUI、真實瀏覽器或網站。

**本次 Anthropic right-click modifier 增量（0.92.0／build 117）：**同步與 async `AnthropicComputerAdapter` 現接受 `computer_toolset_20260801` `right_click` 的可選 `text` modifier chord，與左鍵／中鍵／雙擊／三擊及捲動沿用相同解析：只允許 `shift`、`ctrl`、`alt`、`super`，canonical MacControl 值依序映射為 `shift`、`ctrl`、`alt`、`cmd`。省略、`null` 或空字串仍不傳 `modifiers`，保留舊 arguments shape；未知／普通鍵、重複 chord、空 component、錯型、額外欄位或越界座標仍在 transport 前拒絕。每次只 dispatch 一個截圖綁定 `right_click`，沿用既有 unknown delivery evidence、timeline 隱私與不重試行為。離線 fake sync／async tests 覆蓋 canonical mapping、空值相容、非法 chord 零 dispatch、evidence／timeline 不暴露座標、修飾鍵或 provider IDs；未呼叫 Anthropic API 或操作 GUI，也未做真實 App receiver 驗收。

**本機時間軸 JSON 檔案匯出 helper（0.108.2/build 135）：**新增明確呼叫的 `clients/maccontrol_operation_timeline_io.py`；只有 caller 傳入目標路徑時才輸出 `OperationTimeline.to_json()` 的消毒內容，並遵守既有 JSON byte limit。先以 `0600`、排他建立的 sibling partial 寫完，再以不覆寫的原子硬連結發布；既有目標（包含 symlink）會拒絕，時間軸本身仍只在記憶體中、不會自動寫檔。發布後會再以 no-follow/stat 驗證目標是預期 regular file、inode 與 mode；若發現競態替換則不回報成功，錯誤指出目標與 partial 路徑供檢查。寫入失敗會清理 partial；若無法確認身分或安全清理失敗，也會明確報出 partial 路徑。這不保證抵禦同 UID 程序在驗證後持續競態更換目錄項目的 hostile filesystem race。標準函式庫離線測試涵蓋精確 JSON、權限、byte limit、既有檔／symlink 拒絕、寫入失敗清理、清理錯誤與發布競態 fail-closed；此切片只新增本機檔案匯出 helper，不代表第 16 項完整 GUI 驗收。

**本機時間軸 HTML 檔案匯出 helper（0.108.3/build 136）：**新增明確呼叫的 `export_operation_timeline_html(timeline, target)`，只寫 `OperationTimeline.to_html()` 的 allowlist、escaped、無 JavaScript 靜態 HTML，並遵守 `MAX_HTML_BYTES`。使用與 JSON 匯出相同的 0600、排他 no-overwrite、partial atomic publish、發布後 identity/mode 驗證及清理流程；既有檔案與 symlink 均拒絕。呼叫者必須提供目標，不會自動儲存或開啟瀏覽器。沿用 JSON helper 已註明的同 UID hostile filesystem race 限制。離線測試涵蓋 HTML bytes／mode、byte limit、既有檔／symlink 拒絕與寫入／清理失敗；JSON API 行為不變，亦未操作 GUI 或外部服務。

隱私提醒：`snapshot_diff` 雖只含固定 allowlist 欄位且不會寫入 timeline，其中的 `text` 是頁面可見文字，可能包含敏感內容；啟用 `include_diff=True` 會把變動控制項文字回傳給呼叫端，只在這些文字適合提供給該呼叫端時啟用。

## 如何判定可以交付

- MCP 欄位、舊客戶端相容性、視窗幾何、錯誤語意及鎖定競態進入 [既有 CI](../scripts/ci.sh)。無 AX 的背景操作沿用 [AppKit fixture](../tests/BackgroundInputFixture.swift) 和 [桌面驗收入口](../tests/test_background_input_fixture.py)。原生桌面驗收由明確啟用的測試執行，並記錄所用的 macOS、App 版本與顯示器配置。
- 發佈說明分別列出已在真實 App 通過的組合、只在合成視窗通過的機制、以及該次無法執行的配置。私有介面或虛擬顯示器試作即使成功編譯，也要等指定 App 的畫面、輸入和復原都通過才標示該項支援。
- 本計畫針對已登入、解鎖的 macOS 工作階段。原生鎖定與 Screen Curtain 沿用既有的獨立驗證。模型迴圈可由 Codex、Claude 或其他 MCP 客戶端承擔。OpenAI 範例中的觀察、操作、讀回流程可直接用來驗收第 2 項。[原生鎖定與簾幕設計](LOCKED_BACKGROUND_CONTROL.zh-TW.md) · [OpenAI CUA 範例](https://github.com/openai/openai-cua-sample-app/tree/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c)
