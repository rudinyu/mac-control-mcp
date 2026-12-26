# macOS 背景操作功能計畫

首要目標：使用者繼續使用自己的 Mac 時，代理仍能看清另一個 App 的視窗、操作指定欄位，並讀回結果。

**狀態基準：原始碼 0.128.66（build 298），2026-12-26。**第 1～19 項多數已有程式與本機合成測試；主要缺口是實機驗收。本文件只記目標、目前狀態、阻礙和下一步；逐次紀錄在[開發紀錄](COMPUTER_USE_FEATURE_HISTORY.zh-TW.md)，實機步驟與結果在[驗收案例](REAL_DEVICE_ACCEPTANCE_CASES.zh-TW.md)。新的逐次紀錄請加到開發紀錄，不要加回這裡。

## 從哪裡開始

現版已有背景 AX、ScreenCaptureKit 與 SkyLight 視窗擷取，以及每次輸入後回傳新圖的 `mac_computer_use`。沒有可用 AX 視窗的 AppKit 測試程式，已實際收到背景捲動、點擊、Unicode 文字和一次 Enter。瀏覽器另有 Chrome、Firefox、Safari 的 DOM 擴充功能路徑。[操作說明](USAGE.zh-TW.md#mac_computer_use) · [AppKit 驗收程式](../tests/test_background_input_fixture.py) · [瀏覽器控制](BROWSER_CONTROL.zh-TW.md)

**Safari 範圍（2026-12-15）：**依使用者指示，後續不要求新增 Safari 專屬 browser 功能或實機驗收；既有 Safari 程式碼與目前不支援的能力維持現況，不列為本計畫完成條件。

**LINE、WeChat 最先需要改善的是背景畫面。**既有相容性紀錄中，LINE 26.6.0 和 WeChat 4.2.1 的搜尋欄曾通過背景 AX 寫入、讀回與清空。WeChat 同一扇視窗曾回傳完整的 2582 × 1280 像素，切換幕前調度配置後只剩 268 × 212。LINE 也曾只回傳 214 × 222。現版會比對原始視窗尺寸，只提供完整影像的座標。這兩款 App 在縮圖情境下的純畫面輸入仍待驗證。[App 相容性紀錄](USAGE.zh-TW.md#app-相容性) · [視窗擷取實作](../Sources/MacControl/ComputerUseScreen.swift)

## 尚未完成項目

「合成測試」不等於實機通過。實機案例集中在最後執行，需要使用者閒置、解鎖的桌面，並由已授權的安裝版 Helper 執行。0.128.22 起第一次使用 App 前會詢問使用者，而且從 checkout 編譯的伺服器沒有 macOS 權限；實機 runner 已能在詢問期間等待回答，但只做過離線測試，仍需要有 macOS 權限的伺服器；單純「換到沙盒外重跑」多半不會通過。Safari 依使用者指示排除。每項的完整紀錄見[開發紀錄](COMPUTER_USE_FEATURE_HISTORY.zh-TW.md)。

| 項目 | 目前狀態 | 阻礙或缺口 | 下一步 |
| --- | --- | --- | --- |
| MENU-02 展開 submenu 與執行 leaf | 0.128.35 實機通過：按下一次，接收端恰好收到一次 | 延後產生的 submenu 也不需展開；展開動作仍未測到 | 找到會隱藏 submenu 的 App 或 fixture |
| OBS-01 影像／AX 配對競態 | 0.128.34 實機通過配對、移動後重新配對；舊程序的 ref 沒有送出動作，0.128.35 起回報過期，不再誤問整個螢幕的權限，已實機重測 | 擷取途中的競態只有離線測試 | 記為限制或設計可重現的案例 |
| WIN-01 遮蔽視窗持續更新 | runner 合約完成 | 在 Chrome 啟動前停止，未驗證遮住後的新標記。通知中心視窗造成的遮擋誤判已在 0.128.36 修正，並以合成 AppKit 視窗實機通過 | runner 已會等待授權回答；改由有 macOS 權限的伺服器執行後重跑 |
| 第 9 項 `wait_region`／快照穩定 | 合成小程式的動畫停止、文字與逾時已實機通過 | 真實 App 的動畫、永久載入、捲到底未測 | 選定真實 App 後測試 |
| DOCK-01 Dock 項目探索 | 0.128.35 實機通過，含同名 App | Dock 顯示檔名；檔名與 App 名稱不同時回 `none` | 無 |
| DIAG-01 能力診斷 | 合成 MCP stdio 測試與實機唯讀診斷完成 | 真實瀏覽器回應未測 | 與 BROWSER-01 一起跑 |
| VDISP-01 虛擬顯示器 | 合成生命週期測試完成 | 0.128.60 實機通過：搬移、截圖、復原、取消、斷線與 Helper 結束（macOS 27.3、單一螢幕） | 多螢幕與使用者移動停放視窗未測；維持預設關閉 |
| HANDOFF-01 讓出控制 | 0.128.25 起可在對話裡交還控制權（`mac_request_control_return`；預設關閉，只接受已簽章桌面 App 的對話；0.128.26 起只維持 30 分鐘，之後自動再暫停；0.128.27 起要兩次選出手機驗證器 App 顯示的號碼），條件、簽章鏈、次數與檔案的離線測試通過。0.128.39 在 ChatGPT 對話實機通過：選「維持暫停」、剛用過鍵鼠時拒絕，以及從手機選兩次號碼後交還 30 分鐘並準時自動再暫停；0.128.40 從手機確認新的選項順序、「都不是」換號碼與交還都成功；0.128.41 確認簾幕開著時不詢問；0.128.42 確認選錯號碼會關閉選項，關閉後不再詢問；0.128.43 確認重新配對後可再從手機交還；0.128.45 確認 App 關閉期間到期後仍拒絕操作。0.128.21 起只避開使用者碰到的 App，之後重新觀察即可繼續，不需交還或重啟客戶端；代理使用過的 App 會先記錄再執行。規則、歸屬與紀錄的離線測試通過 | 避開使用者 App 的真實鍵鼠未驗收；對話交還的 QR code 不被其他擷取看到等情況未實測；已結束流程的外部代理不會自己再送呼叫；瀏覽器以整個 App 計算，分不出分頁 | 依驗收案例確認 |
| CURTAIN-01 簾幕與交接 | 0.128.18 修正鎖的衝突，手動開簾幕時不再暫停代理；本機 CI 通過 | 步驟 3 實機通過；0.128.43 的 `mac_curtain_enable` 回報、黑幕提示與按住 Esc 移除簾幕實機通過；其餘步驟未實機確認；簾幕與交接的判斷規則已有自動測試，視窗與真實鍵鼠沒有 | 依驗收案例確認 |
| SESSION-01 多工作階段並行 | 新 Helper 排程與 generation 完成 | 0.108.56 之前的 Helper 沒有 generation，無法得知舊觀察已失效 | 最低支援 Helper 為 0.108.56；目前版本的 Helper 在程式檔更換後會自行換版並保留連線，不需重啟客戶端；只有不會自行換版的舊 Helper 才需要重啟 |
| PROMPT-01 選單列操作指示 | 浮層已移除；0.128.18 補上短操作的顯示時間，本機 CI 通過 | 選單列畫面未驗收 | 依驗收案例確認 |
| AUTH-01 逐 App 授權 | 0.128.22 起預設在第一次使用 App 或整個螢幕前詢問；所有工具沿用逐 App 檢查，決策、路由與儲存的離線測試通過。0.128.22 詢問視窗的三個按鈕、逐連線與永遠允許、收回已於 2026-12-22 以計算機實機通過。0.128.23 起優先在客戶端的對話裡詢問，模擬客戶端測試通過；實機上 ChatGPT 對話裡的允許與不允許已於 2026-12-23 通過；Claude 桌面版的 Code 分頁無法顯示詢問，會自動取消並改用 MacControl 視窗。0.128.24 起暫停時 `mac_wait` 不再先詢問，也不再誤報「找不到元素」；同版主視窗新增的「交還控制權」按鈕已於 0.128.39 實機確認會解除暫停 | 終端機版 Claude Code 對話中的詢問、允許後的實際讀取、整個螢幕的詢問與跨工具組合未測 | 使用者在電腦前時依驗收案例繼續；再跑雙 fixture 案例 |
| INPUT-BG-01 合成背景輸入 | 主要路徑於 2026-12-22 重驗 | 備援向已消失視窗送出點擊的問題已在 0.128.36 修正，實機通過 | 補視窗仍可見的正向案例 |
| CHAT-LINE-01 LINE 搜尋欄 | 短標記寫入、讀回、清空成功 | 0.128.22 起不再限定 LINE 版本；略過無法讀取的元素後，只有剛好一個完全相符的欄位才會操作。LINE 26.7.0 實機未測 | 以 LINE 26.7.0 確認搜尋欄能唯一辨識，或記為受限 |
| CHAT-WECHAT-01 WeChat 搜尋欄 | AX 寫入、讀回、清空成功；背景輸入不會觸發搜尋，前景輸入會 | 完整 harness 未跑；前景模式以 0.128.38 在 4.2.1 英文介面實測聯絡人與群組對話成功，以 0.128.66 在 4.2.2 繁體中文與英文介面實測聯絡人對話成功；中途切換 App 會停止 | 訊息欄標題後的語音輸入提示已可處理（只有離線測試），待實測；簡體中文介面不測（使用者決定，2026-12-26） |
| CHAT-VIS-01／02 聊天 App 畫面 | 失敗時會停止，不猜測 | 背景時常只剩縮圖，截圖回 `ACTION_UNSUPPORTED`；完整畫面可截圖並辨識搜尋欄，但單靠像素無法證明焦點 | 改用「可見視窗截圖定位＋AX 確認焦點與讀回」，見[聊天 App 的截圖流程](#聊天-app-的截圖流程) |
| 第 15 項 LINE／WeChat 搜尋配方 | 合成測試完成 | LINE 不限版本；WeChat 接受 4.2.1、4.2.2 英文介面（`wechat`）與 4.2.2 繁體中文介面（`wechat-zh-hant`） | 隨 CHAT-LINE-01／WECHAT-01 驗收 |
| DIALOG-01 開啟／儲存面板 | 分類、選取、確認、接收端組合的合成測試完成 | 真實面板以 AX 直接操作通過；Python Open／Save 流程在 0.128.33 實機通過（Open 列表檢視、Save 含展開的面板），圖像檢視在 0.128.34 實機通過；直欄檢視或選到多個檔案時安全停止；呼叫由操作者轉送 | 測 Python 直接連線 |
| BROWSER-01～03 網站、導覽、下載 | fake API 合約完成 | Chrome／Firefox 端到端未跑 | 用隔離 profile 和本機網站執行 |
| BROWSER-04 網頁上傳 | 合成流程完成 | 真實瀏覽器與接收端未跑 | 排在 DIALOG-01、BROWSER-01 之後 |
| WORKFLOW-01／02 瀏覽器流程 | MCP↔擴充功能的合成交握完成 | 由瀏覽器啟動的 native host 未跑 | 隨 BROWSER-01 執行 |
| TL-01 傳輸時間軸 | 離線與合成 stdio 測試完成 | production server 未測 | 隨 OBS-01 錄一次 |
| TL-02 時間軸檢視器 | 匯入器、檢視器及跨語言匯入測試完成 | 隔離 fixture 啟動失敗，根因未確認 | 用安裝版 App 開啟合成檔案 |
| TIMELINE-01 畫面遮蔽 | 由呼叫端提供畫面的合約完成 | 真實截圖的座標對應未做 | 後續版本 |
| GESTURE-01 複合手勢 | 合成 GUI 驗收 PASS | 取消當下的放開時機未測 | 補取消案例 |
| CLIP-01／02、第 18 項 PNG／RTF 貼上 | payload 與接收端合約完成 | 背景貼上在原生文字欄（RTF）、Chrome 與 Electron（RTF、PNG）無效；Firefox 可貼上 PNG 與純文字，但 RTF 樣式遺失，且欄位須先在前景對焦；結果多半只能回報未驗證，成功回報已在自行處理 Command-V 的合成小程式確認；剪貼簿沒有不可分割的比對與貼上，保留為已知限制 | 無；CLIP-02 runner 已於 2026-12-26 實機通過（PNG、RTF） |
| VIS-01／02 截圖候選與 OCR 選點 | 0.128.35 實機通過，含拖曳穿過徽章 | 候選索引的負向參數未在實機測試 | 補負向案例 |
| AX-TEXT-01 文字選取 | 0.128.35 實機通過，含 emoji、重複文字與組合字 | 無 | 無 |
| ADAPTER-01 OpenAI／Claude 對應 | 接到 production MCP 的合成測試完成 | GUI 接收端先前在沙盒內停止 | 同 WIN-01 |
| ADAPTER-02 官方 SDK | 本機 14/14 通過（2026-12-18） | 未連真實 provider | 暫不測（使用者決定，2026-12-26）；需使用者提供帳號 |

已完成而移出上表：MENU-01、OBS-02、REGION-01／02、DIALOG-02／03（皆於 0.128.34 以合成小程式實機通過）。

### 內文列出但尚未實作

2026-12-22 以原始碼搜尋核對。以下能力寫在各項說明或驗收條件裡，但沒有對應的程式，先前也沒有列在上表。

| 項目 | 缺少的能力 | 說明 |
| --- | --- | --- |
| 第 5 項 使用者優先的背景操作 | 可自訂的全域停止快捷鍵 | 目前只有簾幕與截圖快捷鍵；停止要從選單列操作 |
| 第 5 項 | 前景操作完成後返回原 App 的選項 | 沒有對應參數 |
| 第 3 項 遮蔽視窗 | 回報視窗所屬的 Space | 沒有對應欄位 |
| 第 7 項 多工作階段 | 選用的目標視窗提示 | 只有選單列橘點，不顯示操作者與位置 |
| 第 8 項 截圖選點 | 圖示等非文字候選區域 | 候選只來自 OCR 文字 |
| 第 10 項 能力診斷 | 逐 App 驗證紀錄與匯出報告 | `app_verifications` 固定回報未知 |
| 第 13 項 網頁正文 | 選用的獨立 Chromium 設定檔 | 只有 WIN-01 測試使用 |
| 聊天 App 的截圖流程 | 確認後送出、只有縮圖時的前景模式、LINE／WeChat 配方 | 找到並開啟指定對話、留下未送出的草稿已完成，合成聊天視窗與 LINE 的一個測試對話已驗證，見下方 |
| 實機 runner | 由安裝版 Helper 執行 | 授權詢問的等待已完成並有離線測試；從命令列啟動時沒有 macOS 權限 |
| 第 15 項 多步流程 | 獨立 CLI | `clients/maccontrol_ask_cli.py` 只示範單次呼叫，沒有執行多步流程的命令列入口 |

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

**第一個可交付版本的完成線。**下列案例都要有結論：`PASS`，或在[相容性紀錄](USAGE.zh-TW.md#app-相容性)寫明受限的 App 版本、步驟、原因碼和仍可用的替代路徑。`SKIP`、`BLOCKED` 和 `NOT RUN` 都不算結論。

| 必要案例 | 目前 | 還缺什麼 |
| --- | --- | --- |
| INPUT-BG-01 合成 AppKit 背景輸入 | 主要路徑 PASS；備援在 0.128.36 拒絕已消失的視窗，實機通過 | 補視窗仍可見的正向案例 |
| OBS-01 影像與 AX 配對 | 主要路徑 PASS | 擷取途中的競態只有離線測試 |
| OBS-02 結果未知後只觀察 | PASS | 無 |
| CHAT-WECHAT-01 搜尋欄 | AX 子測試 PASS；背景觸發搜尋 FAIL；前景模式 PASS（0.128.38 英文介面的聯絡人與群組對話；0.128.66 繁體中文與英文介面的聯絡人對話，Python 直接連線約 8 秒） | 簡體中文介面不測（使用者決定，2026-12-26） |
| CHAT-LINE-01 搜尋欄 | PARTIAL PASS | 在 26.7.0 確認能唯一辨識搜尋欄；標籤找不到時，以截圖定位再用 AX 核對，仍不行才記為受限 |
| CHAT-VIS-01／02 聊天 App 背景畫面 | 截圖不可用 | 讓視窗完整顯示後截圖定位，以 AX 確認焦點與讀回；AX 讀不到時記為受限 |

其他項目不擋第一版；VDISP-01、provider 實連、TIMELINE-01 的真實截圖來源及 HANDOFF-01 的外部代理自動續做都列在後續版本。

### 聊天 App 的截圖流程

2026-12-23 依使用者的建議加入：LINE、WeChat 的背景截圖不可靠時，像人一樣看著畫面操作。

1. **取得完整畫面。**先試背景截圖；只得到縮圖時，讓視窗完整顯示再截圖。這一步會占用畫面，須由使用者明確同意，且使用者開始操作時就停止。
2. **找到搜尋欄。**從截圖辨識並點擊，再以 AX 確認焦點落在搜尋欄。單張截圖的游標像素不能證明焦點，沒有確認前不打字，以免文字進入聊天輸入框。
3. **找到對話。**輸入名稱，等結果停止變動，再截新圖辨識。只有剛好一個結果的名稱完全相符才點開；同名、信心不足或畫面改變時停下，把選項交給使用者。
4. **核對對話。**點開後截新圖，確認標題與指定名稱相符，再確認輸入框取得焦點，才寫入草稿並讀回。
5. **送出另外確認。**流程預設停在草稿。送出前須由使用者確認對象與內容，送出後只觀察結果，不重送。

**目前狀態（2026-12-24）：**第 2～4 步由 `clients/maccontrol_chat_conversation.py` 完成，用法見[流程說明](COMPUTER_WORKFLOWS.zh-TW.md#找到並開啟指定的聊天對話)。

- 第 1 步只支援背景視窗；只有縮圖時停止，沒有前景模式。
- 第 4 步不等輸入框取得焦點，改為直接設定該欄位的值並讀回；全程不按任何按鍵，因此草稿中的換行不會變成送出。
- 第 5 步尚未實作，流程永遠停在草稿。
- LINE 26.7.0 的訊息輸入框已確認（`AXTextArea`「輸入訊息」），0.128.37 也能在「全部」分頁搜尋、找到唯一相符的對話並開啟，並以 `title_role` 核對標題、寫入未送出的草稿（標題旁的圖示會被辨識成文字，因此另外核對標題控制項的名稱）。搜尋結果列有時讀不到 AX 資訊，`sky_click` 無法排除受保護的欄位而拒絕。使用者已同意只在搜尋結果列略過密碼欄位的檢查，改依畫面位置點擊；Python 流程已加入預設關閉的選項，合成 App 實測通過；LINE 實測時已送出這種點擊，但該對話原本就開著，尚未證明它能在 LINE 切換對話。見驗收案例 CHAT-OPEN-01。WeChat 4.2.1 在背景可以寫入搜尋文字，但不會出現搜尋結果；在前景輸入才會，結果開在另一個視窗，離開前景就消失。因此只在背景執行的這個流程不能用於 WeChat，須改用經使用者同意的前景流程。前景流程已實作並通過離線測試，會核對結果所在的區段，因為網路搜尋建議會出現與名稱完全相同的列；它需要能點擊浮動視窗的新版 App，安裝後才能實測，見 CHAT-WECHAT-01。兩者都沒有配方。開啟對話可能使訊息變成已讀，實機只使用使用者指定的測試對話。

**驗收**用合成聊天室放入兩個同名對話、延遲更新的結果與開啟後標題不符的情況，核對三者都沒有輸入；正確對話只收到一次草稿，送出計數為零。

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

### 4．實驗性虛擬顯示器與視窗復原

增加本機可選的「移到代理顯示器／復原」操作，預設關閉。使用者啟用後，可把指定視窗移到獨立顯示器，重新取得完整截圖，結束時移回。介面要讓使用者知道該視窗會暫時離開原桌面。上游做法需要可讀寫的頂層 AX 視窗位置。內部控制項缺少 AX 時仍值得測，連頂層 AX 視窗也取不到時則回報不可用。[上游選用條件](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L244-L263) · [上游搬移與復原實作](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/packages/OpenComputerUseKit/Sources/OpenComputerUseKit/AgentDisplay.swift#L124-L142)

**驗收時**從原本只有縮圖的配置開始，確認搬移後的完整畫面能反映輸入，再核對原顯示器、視窗位置和尺寸。由 MacControl.app 持有虛擬顯示器和復原紀錄，Helper 透過本機 IPC 協調搬移。搬移前先存妥程序啟動身分、視窗 ID 與原配置，復位確認後才移除顯示器。測試取消、MCP 斷線、Helper 異常退出及外接顯示器拔除。只有能辨認為同一扇、仍由代理放置的視窗才自動復原。使用者已手動搬動或原螢幕消失時，提供本機取回入口。任何搬移及復原都使舊截圖失效。

**安全狀態模型：**純資料 `AgentDisplayPlacementState` 把 opt-in 預設關閉、PID／程序啟動時間／window ID、原始位置尺寸、搬移目標驗證、取消與復原狀態，以及有界的復原紀錄序列化規則集中處理。注入 identity／geometry 的離線測試覆蓋身分重用、使用者已移窗、原螢幕消失、取消與復原驗證；此模型已接入下方的 App-owned journal 與 Helper 協調流程。

### 5．使用者操作時讓出控制

現版會在視覺輸入前後核對原本的前景程序。新增的行為，是當使用者從無關的 App A 切到 B 時，代理能在背景重新取得目標視窗、回傳新圖，從新座標繼續。使用者切入目標 App 或正在操作目標視窗時，代理暫停輸入。僅使用判斷忙碌所需的狀態，不收集鍵入內容。明確選擇前景操作的任務可提供完成後返回原 App 的選項，使用者中途另選視窗時尊重最新選擇。[現有前景核對](../Sources/MacControl/ComputerUseScreen.swift) · [Claude 對使用者輸入的處理](https://support.claude.com/en/articles/14128542-let-claude-use-your-computer-in-cowork)

**驗收時**同時開啟兩個使用者 App 和一個目標測試 App，分別在截圖後、送出前及送出後切換前景。舊圖不得驅動新輸入，使用者打字的欄位只收到使用者的文字。送出後才發生切換時只讀回效果，避免重複點擊或 Enter。

另提供本機「接手／交還」控制，適用於登入或需要人手選擇的系統視窗。接手期間停止排隊中的輸入，使用者交還後才從新畫面繼續。驗收時在畫面定位後接手、換到另一個欄位再交還，核對舊點擊被作廢、輸入次數為零。另測可自訂的全域停止快捷鍵與選單列停止能取消同一個工作階段。[Codex 的手動接手](https://learn.chatgpt.com/docs/computer-use) · [Claude Code CLI 的全域停止](https://code.claude.com/docs/en/computer-use)

**本機真實裝置驗收案例（尚未執行）：**只使用專案的 `BackgroundInputFixture.app`。取得 fixture 的新截圖後，從 MacControl 選單列接手，等到狀態確認交接，再用舊截圖 ID 與 AX ref 嘗試一次 fixture 點擊；Helper 在 App 持有鎖期間不得派送。打開交還確認後先取消，確認狀態及鎖仍 paused；再確認交還。0.128.21 起不需重啟 agent/MCP clients；同一個 Helper 須重新取得新的 screenshot/AX tree 後才可進行一次明確測試點擊。使用者只碰其他 App 時不會暫停，須另行確認。舊 Helper 忽略 epoch 與 App crash 釋鎖不在此 case 宣稱的保護範圍；目前版 Helper 的舊 observation 作廢由離線 regression 測試覆蓋。另在輸入鎖正忙時接手，確認選單先顯示等待，鎖釋出後才確認暫停。此案例只在本機明確執行；本次未啟動 GUI fixture。

### 6．逐 App 授權、撤銷及本機停止

**0.128.22 起，預設在代理第一次使用 App 或整個螢幕前詢問使用者。**以下為原始設計；由 MacControl.app 提供選用的 App 存取設定，可分別允許觀察、背景輸入或前景操作，並從選單列停止目前的控制。Helper 在觀察及送出動作時執行相同政策，涵蓋既有 AX、截圖和鍵鼠入口。全桌面截圖及錄影在無法排除受限 App 時拒絕擷取。瀏覽器分頁仍遵守擴充功能與網站權限。macOS TCC、MCP 客戶端審核和 MacControl 的本機授權各自生效。[App 設定入口](../App/Sources/SetupView.swift) · [Codex 的逐 App 授權](https://learn.chatgpt.com/docs/computer-use)

**驗收時**使用兩個測試 App，分別設為僅觀察和允許背景輸入。從新舊工具嘗試切換模式、在排隊時撤銷、重啟 Helper。按下停止後取消後續動作並作廢舊圖。已送出的動作回報已知進度。持久授權要能區分同名稱的不同 App，授權紀錄與程序間通訊沿用 App、Helper 各自的資料存取邊界。

### 7．多工作階段與可見操作提示

先讓同一 MCP 連線能分別保留不同視窗的觀察，再讓不同連線在確定互不影響的目標程序上並行背景操作。現有跨程序輸入鎖仍用於全域鍵鼠、前景切換、顯示器配置與簾幕。共享同一個 App 鍵盤焦點的視窗以程序為單位排隊。新舊 Helper 同時執行時，使用雙方都能遵守的鎖定方式。[既有跨程序鎖](../Sources/MacControl/SharedLock.swift) · [Codex 背景並行操作](https://openai.com/index/codex-for-almost-everything/)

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

**驗收**用模擬聊天室放入兩個同名搜尋結果。先放大讀取可區分兩者的副標。若清單在觀察後重新排序，送出前要重查目標區域，換位時回傳新圖供重新選點。更高解析度需要重新擷取時同樣換發新圖。覆蓋 Retina、不同縮放和視窗移動，核對接收端實際選到的項目。候選仍有歧義、只取得縮圖或點落在遮蔽區時，輸入次數應為零。

### 9．只回傳變化，等畫面穩定並停止無進展的重試

`mac_wait` 已能等 AX 元素出現或消失。新增同一視窗的快照差異，以及指定區域像素或文字的等待條件。客戶端可等搜尋結果停止變動後再選取，只收到新增、變更或移除的項目。比較範圍改變、前次觀察不完整或快照過期時，回傳完整的新觀察與原因。若畫面持續不動，或操作反覆回到同一組狀態，回報卡在哪一步並停止。[現有 AX 等待](USAGE.zh-TW.md#mac_wait) · [Cua 快照差異](https://cua.ai/docs/cua-driver/reference/mcp-tools/apps-windows-and-screen) · [open-computer-use 的等待及迴圈偵測](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L100-L108)

**驗收**讓搜尋結果先出舊列再換成新列，並在無關區域持續播放動畫。等待應在指定區域出現預期文字並穩定後完成。另測永久載入、A／B 兩畫面循環、清單捲到底與已關閉的視窗。全部有時間或次數上限，逾時後保留已知的動作結果。

目前 `mac_computer_use` 的 `wait_region` 可等待區域像素穩定，並可選擇要求本機 Vision 在指定 ROI 觀察到 `expected_text`、回報文字差異，或計算像素差異。`include_pixel_diff: true` 會回傳精確的整體變更像素數、半開 bounds，以及最多 64 個依畫面順序排列的 8 連通變更區域；超出上限或暫存預算時會明確標示區域清單截斷，不回傳像素或 OCR 文字。以上視覺像素差異與區域清單已由 0.86.0／0.94.0 增量實作，並有合成像素與 protocol 測試。`require_change: true` 要求當前像素異於被消耗的截圖；若畫面回到原狀（包含 A→B→A），不會成功。browser workflow 另有同步／非同步穩定 DOM snapshot diff opt-in（PR #77）。本機合成測試已覆蓋視覺 ROI 無進展與 A→B→A 停止、sync／async browser snapshot cycle、逾時、無效快照及 observation limit；0.128.34 已用合成小程式實機通過區域等待（REGION-01／02）；第 9 項剩餘缺口是真實 App 的動畫、永久載入與清單捲到底。[實測紀錄](APP_COMPATIBILITY_HARNESS.zh-TW.md)

### 10．匯出這台 Mac 實際可用的操作能力

`mac_status` 已有 TCC、顯示器和前景狀態，MacControl.app 也能檢查 Helper 的權限。增加可在另一台 Mac 本機產生的診斷摘要，列出正在回應的 Helper 版本、已連線的瀏覽器橋接、可載入的擷取方式，以及指定 App 最近驗證過的操作。每項分別記錄「元件存在」「在此環境通過」「被拒絕」「未測」與原因。客戶端未提供的審核資訊記為未知。使用者可選擇匯出只含版本、狀態、錯誤碼的報告。[現有設定檢查](../App/Sources/SetupModel.swift) · [open-computer-use 能力查詢](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L103-L108)

**驗收**分別使用缺少螢幕錄製權限、擴充功能未連線、執行中 Helper 與安裝版本不同，以及指定視窗僅有縮圖的配置。報告應能區分四種原因，唯讀檢查不會跳出權限提示。匯出檔只使用預定欄位，測試用的帳號名稱、聊天標頭、完整路徑和截圖都不會寫入。

目前 MCP 診斷回報執行中伺服器版本、TCC preflight、擷取元件載入狀態，以及虛擬顯示器 runtime class presence 和只讀 method signature compatibility aggregate。所需 class 缺少時 signature 狀態為 `not_checked`；class 全部存在時，比對既有 guarded selectors 的方法數量、return encoding 與 argument encodings，輸出只會是 `all_match` 或 `mismatch`。診斷不呼叫 selector，也不建立 private instance。即使 `all_match`，它仍只證明 runtime metadata 與 casts 相符，不證明 create/move/restore 成功；`implementation_status` 保持 `path_present_unverified`，實際 create/move/restore 仍為 `not_tested`。本機合成 fixture 測試的是注入的 metadata，沒有探測真實 runtime。安裝版 Helper 版本只在回應程序本身就是該 Helper 時回報，其他情況保留未知。Chrome／Firefox 另提供主 bridge owner 程序的記憶體 peer 登記快照；已登記不代表仍在線，沒有登記也不代表瀏覽器無法連線。次要代理程序、鎖忙碌與設定失敗都維持未知；Safari 因輪詢狀態沒有安全的非阻塞快照，也維持未知。診斷不測試實際擷取、不主動連線瀏覽器擴充功能，也沒有客戶端核准或逐 App 驗證的持久紀錄，尚未完成本項完整驗收。

### 11．在原生 App 依文字選取範圍或放置游標

現版的背景文字輸入會讀取選取範圍，公開工具能設定整個欄位。可在可編輯的 AX 文字欄位新增「選取這段文字」「將游標放在前／後」，讓客戶端只改草稿裡的一句。重複字串可用前後文辨識。送出前以該欄位的原文重新核對，並依 macOS 的 UTF-16 範圍讀回選取位置。密碼欄位沿用既有排除規則。[現有背景文字操作](../Sources/MacControl/MacControl.swift) · [open-computer-use 的文字選取](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L271-L285)

**驗收**在 TextEdit 測同一句重複兩次、繁中、組合字和多人 emoji，只替換指定的第二處，核對前後原文完整保留。欄位在定位後已修改、目標仍有歧義或 App 拒絕設定範圍時，停止後續輸入。聊天 App 的草稿案例在模擬聊天室驗收。

### 12．依完整選單路徑執行，辨認開啟與儲存對話框

現版可搜尋選單列，也會回報 AX 動作開啟的 sheet。新增依「檔案 → 輸出 → PDF」逐層列出、比對及執行項目的操作，以及綁定發起視窗的開啟／儲存面板操作。可先查看面板類型、選取項目與目標檔名，再執行指定按鈕。若面板由獨立系統程序承載，須先證明其與原視窗的關係。需要可見桌面的面板操作回報所需模式，交由使用者接手或明確選用前景。[現有選單搜尋](USAGE.zh-TW.md#mac_find) · [Peekaboo 選單路徑](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/menu.md) · [Peekaboo 檔案面板](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/dialog.md)

若某次 AXPress 已開始但後續解析或身分檢查失敗，回報 `OUTCOME_UNKNOWN`，不可直接重送。先觀察目前 UI；若 AX 路徑不可讀或狀態已改變，使用新截圖及 `mac_computer_use` 的視覺滑鼠／鍵盤路徑重新定位，不沿用舊 ref 或座標，也不把 AXPress attempt 當成成功。視覺路徑仍需依其自身的新截圖與安全條件執行。

**驗收**用兩層同名選單、兩個同時開啟的面板及已存在的同名檔案測試。核對選到的完整路徑、正確面板和實際產生的測試檔。取消、出現覆寫提示或新檔沒有寫入時，分別回報其結果。

選單列右側的狀態項目和 Dock 另有用途，例如 LINE 仍在執行、主視窗已關閉時找回入口。狀態項目可用 `mac_menu_bar_extras` 查詢；Dock app item 可用 `mac_dock_app_item` 依唯一執行中標題做唯讀比對。開啟這些選單會改動共用桌面，要標成前景操作。以兩個外觀相同、擁有者不同的測試圖示驗收，移位後須重新辨認。[Peekaboo 狀態項目](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/menubar.md) · [Peekaboo Dock](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/dock.md)

### 13．讀取網頁正文，控制已授權分頁的導覽

現版三款瀏覽器都已有分頁列舉、可見控制項快照和固定的 DOM 動作。可在擴充功能新增可見標題、段落、清單及表格的分段讀取，讓代理能閱讀沒有按鈕的結果頁。再加入指定分頁導覽和重新觀察，延續每個網站的授權。以分頁、文件和查詢範圍綁定續讀位置。換頁、重新連線或跨來源轉址後，必須重新確認文件與授權，新頁面使用新 ref。依照 Claude Code 選用結構化工具的方式，已授權網頁優先用 DOM，原生介面沿用背景 AX 與截圖。[現有 DOM 能力](BROWSER_CONTROL.zh-TW.md) · [Cua 瀏覽器正文和導覽](https://cua.ai/docs/cua-driver/guides/browsers) · [Claude Code 的工具選擇](https://code.claude.com/docs/en/computer-use)

**驗收**在本機測試網站讀取超過單頁上限的表格，再操作兩個同標題分頁，核對取得的列與目的分頁。跨到未授權網站時停止讀取，表單值、可編輯區草稿及隱藏內容不出現在輸出，也不自動改走畫面路徑。另提供選用的獨立 Chromium 測試設定檔，以假網站驗證測試登入狀態、分頁和下載資料均與日常設定檔分開。Chrome、Firefox、Safari 的實際擴充功能各自驗收。[Cua 的獨立瀏覽器設定檔](https://cua.ai/docs/cua-driver/guides/browsers#use-an-isolated-browser)

### 14．在指定網頁上傳檔案並確認下載完成

以已授權的來源、分頁和檔案欄位綁定一次選檔操作。先用原生選檔面板處理使用者指定的檔案，再依各瀏覽器實測決定能否提供直接選檔。下載可回報完成、取消或失敗，以及目的地與實際大小。擴充功能有權讀 DOM 並不足以設定原生 file input，所需的檔案存取或下載權限須在該瀏覽器另行判定。[現有擴充功能](../BrowserExtension/shared/dom-agent.js) · [Cua 上傳與下載](https://cua.ai/docs/cua-driver/guides/browsers)

**驗收**只對本機站點傳送指定的測試檔，以接收端核對內容雜湊。測取消選檔、轉址、同名下載、下載中斷及工作階段斷線。取消選檔時服務端收到的檔案數為零，下載成功必須能核對完成後的檔案，同名既有檔案需保留。

### 15．用同一連線執行有條件的多步流程

參考 Cua Driver 的批次步驟與 open-computer-use 的持續連線 CLI，增加可重用的具名流程。每步可帶等待條件、預期結果及逾時。由 Codex 或 Claude 執行時，每步沿用該宿主的工具呼叫與審核。獨立 CLI 會標明從本機終端機執行，權限取決於該連線的 Helper 及本機設定。兩種入口都要核對目標，純畫面步驟取得新圖後才選點。首批流程可提供 LINE 與 WeChat 搜尋，各自標明測過的 App 版本、語言與欄位名稱。[現有 MCP 入口](../Sources/Shared/MCPServer.swift) · [Cua 批次步驟](https://cua.ai/docs/cua-driver/reference/mcp-tools/batch-recording-and-settings) · [Cua 的 App 操作範例](https://cua.ai/docs/cua-driver/guides/recipes) · [open-computer-use 持續連線 CLI](https://github.com/iFurySt/open-computer-use/blob/v1.1.7/skills/open-computer-use/references/usage.md#L84-L106)

**驗收**在合成表單執行「定位 → 填入 → 等待 → 讀回」，並在中途取消、換窗或讓最後一次動作失去回覆。逐步結果須指出最後確定完成的一步。重新連線後要先觀察，表單的送出計數最多一次。

### 16．本機操作紀錄、時間軸與離線回放

現有錄影會輸出 MOV。可新增選用的工作階段紀錄，把每次採用的路徑、耗時、動作前後狀態、錯誤和驗證結果排在同一條時間軸。啟用後預設只記必要的結構化資訊，另行選擇才能保留指定視窗的已遮蔽畫面。回放是離線檢視，重跑流程則是第 15 項的一次新執行。紀錄可由使用者在本機匯出與清除。[現有錄影](../Sources/MacControl/RecordingScript.swift) · [OpenAI CUA sample 的 Replay JSON 與時間軸](https://github.com/openai/openai-cua-sample-app/blob/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c/README.md#L90-L99) · [Cua 每步操作紀錄](https://cua.ai/docs/cua-driver/reference/mcp-tools/batch-recording-and-settings)

**驗收**故意讓一個 AX 操作未送出、一次畫面點擊生效、一次 Enter 失去回覆。回放要看得到三種不同結果，觀看時送出的輸入為零。以含假密碼與聊天文字的情境檢查預設匯出檔，確認沒有截圖、原始按鍵內容、欄位值或 OCR 原文。

### 17．帶修飾鍵的點擊、拖曳路徑與限時按住

目前支援快捷鍵、起終點拖曳、帶修飾鍵的截圖綁定左鍵／右鍵點擊與拖曳及捲動、經過多個中間路點的拖曳，以及左鍵 click 和鍵盤「修飾鍵＋單鍵或 2–4 普通鍵」的限時按住。`type` 是逐字 Unicode 輸入，使用成對文字事件，不代表可持續按住的實體單鍵；文字按住列為 known issue，需先定義接收端行為，目前維持逐字輸入。按住操作須在取消、失焦或工作階段結束時釋放代理已按下的鍵或按鈕。[現有視窗與路徑核對](../Sources/MacControl/ComputerUseScreen.swift) · [Claude API 的按住與修飾鍵](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) · [Cua 拖曳事件](https://cua.ai/docs/cua-driver/reference/mcp-tools/pointer-cursor-and-browser)

**驗收**在合成清單核對 Shift 多選的範圍，在畫布核對經過三個標記點的一條連續筆畫。途中取消後，下一次正常點擊不得延續拖曳或 Shift。背景測試另核對實體游標及前景 App。

### 18．跨 App 傳遞圖片和格式化文字

本項目標是將使用者指定的 PNG 或富文字一次傳到指定 App 的欄位；完整流程可從本機檔案或使用者選取的剪貼簿項目開始，並在能力結果中標示需要前景的 App。[現有貼上方式](USAGE.zh-TW.md#mac_type_text) · [Peekaboo 的多格式剪貼簿](https://github.com/openclaw/Peekaboo/blob/v4.9.11/docs/commands/clipboard.md)

**驗收**把測試 PNG 和有粗體的文字分別貼到本機測試編輯器，從接收端核對像素及格式。若貼上期間使用者複製了別的內容，應保留使用者最後一次複製的項目。另測讀取被拒、格式超限、焦點改變，確認錯誤時不會送往其他 App。

### 19．讓 OpenAI 與 Claude 的客戶端接用 MacControl

把第 15 項的連線封裝成小型客戶端介面，讓有自己模型迴圈的程式可以用同一台 Mac 的指定視窗提供截圖、點擊、捲動、文字和按鍵。參考 OpenAI CUA sample 將模型迴圈與 Playwright 操作分開的方式，再提供 Claude API 工具的參數對應。每個配接器公開支援的動作、截圖像素空間與傳遞模式。Helper 維持本機 MCP 介面，模型憑證由呼叫端管理。[OpenAI SDK 操作範例](https://github.com/openai/openai-cua-sample-app/blob/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c/README.md#L20-L38) · [Claude API 動作定義](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) · [Cua Driver SDK](https://cua.ai/docs/cua-driver/guides/use-the-sdk)

**驗收**用兩套 API 格式的本機測試資料，對同一扇合成視窗完成相同任務並核對接收端。另測縮放圖、舊圖、未支援的手勢、一次要求多個依賴同一張舊圖的點擊。第一個輸入消耗截圖後，下一個需要座標的輸入要先重新觀察。自動化測試可離線執行，實際模型 API 的相容性另列出驗證過的 SDK 版本與結果。

隱私提醒：`snapshot_diff` 雖只含固定 allowlist 欄位且不會寫入 timeline，其中的 `text` 是頁面可見文字，可能包含敏感內容；啟用 `include_diff=True` 會把變動控制項文字回傳給呼叫端，只在這些文字適合提供給該呼叫端時啟用。

## 如何判定可以交付

- `scripts/ci.sh` 以隔離狀態的測試版伺服器執行協定測試，不需要也不會更動使用者的授權；測試版固定視為沒有輔助使用與螢幕錄製權限，正式版不含這個入口。隔離伺服器另外測試詢問模式、單一 App 的允許範圍、簾幕故障與使用者接手時的拒絕。0.128.22 到 0.128.35 期間，47 個協定測試因未永遠允許「整個螢幕」而全部略過，那段期間的 CI 結果不包含它們。
- MCP 欄位、舊客戶端相容性、視窗幾何、錯誤語意及鎖定競態進入 [既有 CI](../scripts/ci.sh)。無 AX 的背景操作沿用 [AppKit fixture](../tests/BackgroundInputFixture.swift) 和 [桌面驗收入口](../tests/test_background_input_fixture.py)。原生桌面驗收由明確啟用的測試執行，並記錄所用的 macOS、App 版本與顯示器配置。
- 發佈說明分別列出已在真實 App 通過的組合、只在合成視窗通過的機制、以及該次無法執行的配置。私有介面或虛擬顯示器試作即使成功編譯，也要等指定 App 的畫面、輸入和復原都通過才標示該項支援。
- 本計畫針對已登入、解鎖的 macOS 工作階段。原生鎖定與 Screen Curtain 沿用既有的獨立驗證。模型迴圈可由 Codex、Claude 或其他 MCP 客戶端承擔。OpenAI 範例中的觀察、操作、讀回流程可直接用來驗收第 2 項。[原生鎖定與簾幕設計](LOCKED_BACKGROUND_CONTROL.zh-TW.md) · [OpenAI CUA 範例](https://github.com/openai/openai-cua-sample-app/tree/6dd34b40acc1d002696ccd41aaf0a1f2f2be290c)
