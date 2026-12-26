# 瀏覽器 DOM 控制

MacControl 新增 `mac_browser_tabs`、`mac_browser_snapshot`、`mac_browser_action`、`mac_browser_navigate`、`mac_browser_download` 與 `mac_browser_download_status`，支援 Chrome、Firefox 和 Safari。這些工具使用瀏覽器擴充功能作為獨立的控制來源，不經過 macOS 輔助使用權限。

## 設定 Chrome 和 Firefox

請將套件放在之後不會移動的位置：

```sh
sh scripts/package-browser-extensions.sh /絕對路徑/mac-control-browser-package
```

在 `chrome://extensions` 載入 `chrome/` 未封裝擴充功能，或在 `about:debugging` 將 `firefox/manifest.json` 載入為暫時附加元件。接著將 `native-host/` 中對應的 Native Messaging 主機 manifest 放進：

- Chrome：將 `com.openai.maccontrol.browser.chrome.json` 放入 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`
- Firefox：將 `com.openai.maccontrol.browser.firefox.json` 放入 `~/Library/Application Support/Mozilla/NativeMessagingHosts/`

主機 manifest 指向套件資料夾中的執行檔，因此請維持套件路徑不變。如果已建置 `MacControl.app`，manifest 會改指向已封裝的 `MacControlHelper.app` 中、已簽署的 browser-host 執行檔。MacControl 也會把已簽署的 Helper 複製到 `~/Library/Application Support/MacControl/MacControlHelper.app`，讓它取得獨立的 macOS 權限。

開啟一般的 HTTP 或 HTTPS 網頁，點選擴充功能按鈕，授權該網站並連接 MacControl。擴充功能只會要求目前網站的選擇性主機權限。`activeTab` 僅用於工具列點擊後辨識目前頁面，本身不會授予 MCP 背景存取權。每個網站都要分別授權。第一次授權後，擴充功能可能會自動重新載入一次並關閉小視窗，這是正常的；若沒有連上，再打開小視窗就會重試。Firefox 不支援帶連接埠的權限規則，因此它的權限視窗會顯示整個主機；擴充功能另外記住使用者在小視窗選擇的完整位址（含連接埠），只使用這些位址，同一主機的其他連接埠仍會拒絕。從外掛 1.0.0 更新到 1.0.1 或更新版本後，Firefox 的每個網站都要再按一次授權。瀏覽器設定頁、內部頁面與本機檔案網址不支援控制。

## 設定 Safari

套件腳本會使用 Apple 的 Safari Web Extension 打包工具產生 Xcode 專案。若要編譯產生的 app 與 app extension（不簽章、不安裝），請執行：

```sh
BUILD_SAFARI_PROJECT=1 sh scripts/package-browser-extensions.sh /絕對路徑/新的套件資料夾
```

Safari app 與 app extension 共用 `group.tw.com.eaman.MacControlBrowser`。這個 App Group 必須由簽署團隊註冊；若團隊使用其他群組 ID，請同步修改 `Sources/Shared/BrowserNativeWire.swift`、`App/Helper.entitlements` 與 `BrowserExtension/safari/AppGroup.entitlements`。Safari 原生 app extension 會透過 App Group socket 長輪詢，將受限請求轉給背景腳本。封裝的 Helper 與它複製到 Application Support 的已簽署版本都帶有相同群組 entitlement。使用者仍須在 Safari 啟用擴充功能，並在 Safari 擴充功能控制項中授權網站。

第一次呼叫瀏覽器工具並指定 `browser: "safari"` 時，Helper 才會開啟 Safari 的 App Group 連線。請使用 MacControl 安裝的已簽署 MacControlHelper。已啟用的 Safari 擴充功能與 Helper 都用同一個 App Group 簽署後，兩者的實際連線仍待驗證。

## 使用

```json
{"browser":"chrome"}
```

先呼叫 `mac_browser_tabs`，再把回傳的 `tab_id` 傳給 `mac_browser_snapshot`。快照最多回傳 100 個可見語意控制項與短標籤，並附上暫時性 ref。密碼欄位與所有表單值都不會回傳。明確標記為 `contenteditable="true"` 或 `contenteditable="plaintext-only"` 的頂層編輯區，只有提供外部 `aria-label` 或 `title` 才會以 textbox 列出；快照標籤和 ref fingerprint 不會讀取編輯區草稿文字。分頁與快照網址會保留來源與路徑，但預設遮蔽查詢字串與片段。refs 儲存在擴充功能隔離的 JavaScript 世界；每次建立新快照都會使前一份快照的 refs 失效。執行動作前，擴充功能會確認目標仍連接於頁面且可見，角色、標籤、無障礙名稱、類型與啟用狀態皆未變，並再次確認目標適用於要求的動作。頁面變更後請重新取得快照。

正文讀取預設關閉。只有在呼叫 `mac_browser_snapshot` 時明確設定 `include_content: true`，才會多回傳 `content`；其中固定欄位為 `type` 與 `text`，類型為 `heading`、`paragraph`、`list_item` 或 `table_cell`。每次最多 40 筆、每筆最多 400 字，正文總長最多 6,000 字，候選節點最多檢查 500 個；`content_truncated` 表示其中一項上限截斷了結果。每個文字節點最多掃描 8,192 個 UTF-16 code units，每次請求共用的掃描上限為 50,000 個；祖先／可見性檢查每次最多 50,000 次；任一上限用盡會提早停止並標記 `truncated` 或 `content_truncated`。只讀取可見文字，並排除隱藏祖先、表單控制項及其子樹、`contenteditable`、`role=textbox/searchbox/combobox` 編輯區，以及 `role=spinbutton/slider/scrollbar/progressbar/meter` 數值元件及其子樹，還有 script、style、template。原生非密碼表單控制項仍保留自己的標籤與 ref，但不讀取欄位值。若掃描預算不足以穩定驗證某項標籤，快照會停止列舉並標記 `truncated`，確保回傳的每個控制項都有可操作 ref。背景端會在讀取前後核對網站授權、來源與文件識別；文件或授權不一致時會丟棄正文並要求重新取得快照。未設定 `include_content` 的舊呼叫仍只回傳原本的語意項目。

若 40 筆、6,000 字或 500 個候選節點的分頁上限仍有可讀正文，回應會附上不透明的 `next_content_cursor`。下一次快照需在同一分頁再次設定 `include_content: true` 並傳入游標。游標只能使用一次、30 秒後過期，並綁定擴充功能隔離的文件、完整頁面網址、固定正文查詢版本及 DOM mutation epoch；每頁都會重新核對目前網站授權。游標重用、格式錯誤、過期、導覽、網站權限已撤銷或觀察到任何 DOM 變動都會 fail closed，要求重新取得快照；不會自動捲動。游標只儲存位置與中繼資料，不保留頁面文字。每筆仍有 400 字硬上限，超出尾段不能透過續讀取得。若無法使用 MutationObserver 或安全亂數產生器，仍可回傳正文，但會標記 `content_truncated: true` 且不發游標；其他安全掃描上限也可能截斷內容而不提供游標。

可見度檢查會保守略過任何計算樣式中 `clip` 或 `clip-path` 非預設值的正文元素與祖先。正文與控制標籤的目標矩形必須完整位於 window viewport（`innerWidth` × `innerHeight`）內；完全在 viewport 外、部分越界，或 viewport 尺寸未知／為零時都會略過，也不回傳該控制項的 aria-label、title、placeholder 或 alt。視窗外的 link 仍可能以空標籤附 ref，供 `scroll_into_view` 使用。正文節點自身若有 `overflow-x` 或 `overflow-y` 設為 `auto`、`clip`、`hidden`、`overlay` 或 `scroll`，也會略過；文字欄、選單與檔案欄例外，因為瀏覽器預設就會裁切它們的內容，而名稱來自屬性，不是內容；祖先的 overflow 裁切框則必須完整包含節點矩形，部分或完全越界的節點都會略過。文字節點若其直接父元素的計算文字色彩 alpha 為 0，也會略過；這項檢查只看文字節點的直接父元素，讓自行設定不透明文字色彩的子元素仍可讀取。這是 DOM 矩形與文字色彩檢查，不會完整模擬 CSS mask、轉換後的非矩形繪製或其他元素遮擋，因此不代表像素級可見度。

`mac_browser_action` 支援 `click`、`fill_text`、`check`、`uncheck`、`select_option` 與 `scroll_into_view`。不接受 JavaScript 或 CSS selector。`fill_text` 可填入既有非密碼文字欄位，或上述有外部名稱的頂層 contenteditable 編輯區；編輯區用純文字取代原內容並觸發 `input`／`change` 事件，不保留原有 markup。停用、`aria-disabled="true"`、`aria-readonly="true"`、不支援的編輯區值或過期 ref 都會拒絕操作。回應只含派送及布林驗證狀態，不回傳欄位或草稿內容。點擊可能送出表單或觸發其他頁面操作；重大操作前請先詢問使用者。

若目前 snapshot ref 指向 `input[type=file]`，`click` 會在派送前回 `delivered:false`、`outcome_unknown:false`、`verified:false` 與固定 `fallback:"computer_use_visual"`。請先用 `mac_computer_use` 對瀏覽器取得新截圖，再使用該截圖錨定的視覺 UI 開啟原生選檔器，只選使用者指定的檔案。之後重新取得快照時，file input 項目可能帶有選填的 exact boolean `file_selected`；`true` 只表示目前檔案清單非空。舊版擴充功能可以省略此欄。快照不回傳檔案數、檔名、路徑、MIME、大小、bytes 或內容；此狀態也不代表網頁已上傳或接收端已收到檔案。browser-to-native-chooser-to-receiver 端到端流程與接收端 hash 驗收仍未完成。

`mac_browser_navigate` 會依 `browser` 和 `tab_id` 導覽一個已存在的分頁，不會建立新分頁，也不會讀取頁面內容。導覽前，目前頁面與目的地來源都必須已在擴充功能中授權；工具不會要求或授予權限。網址必須是沒有帳號／密碼、最多 4,096 個 Unicode 字元的絕對 HTTP 或 HTTPS URL。導覽可能替換頁面及未儲存狀態。回傳網址會移除查詢字串和片段。`delivered: true` 只表示瀏覽器接受 `tabs.update` 呼叫；不會檢查頁面是否載入，因此 `verified` 一律為 false。若 `outcome_unknown` 為 true，先檢查目前分頁或重新取得快照，再決定是否重試。依 MCP 取消語意，送出後取消呼叫不會收到工具結果，因此重試前仍須先檢查分頁。後續快照會重新檢查轉址後頁面的網站授權，未授權來源不會回傳 DOM。

`mac_browser_download` 會從指定的既有 `tab_id` 開始直接下載。來源頁面與下載目的地來源都必須已在擴充功能授權；Chrome／Firefox 的擴充功能 popup 還必須由使用者點擊「啟用瀏覽器下載追蹤」，授予選擇性的 `downloads` 權限。瀏覽器在授權後才提供下載 API；若授權後仍回 `unavailable`，請把擴充功能關閉再開啟。工具本身不會要求權限。它只把網址交給瀏覽器下載 API，因此使用該瀏覽器設定檔的 cookie，並遵照瀏覽器原有的下載資料夾、檔名衝突與存檔對話框設定。呼叫端不能指定檔名、路徑、headers 或 body。結果不會包含網址、query、fragment、檔名、本機路徑或檔案內容。成功開始後會回傳不透明的 `download_ref`；`mac_browser_download_status` 必須搭配同一個 browser 和 tab，才能回報進行中、完成、中斷或取消，以及已知的 byte 數。參照資料只放在暫存工作階段，最多 32 筆、保留不超過 30 分鐘；每次讀取狀態都會重新檢查目前頁面、原始來源和目的地授權，以及選擇性的 `downloads` 權限。狀態工具唯讀，不會開啟、取消、移除下載或讀取檔案。固定的 `browser_default_downloads` 標籤不代表某個檔案的實際路徑或下載位置。此增量不支援 Safari 下載追蹤。若下載開始或保存參照的結果不明，請先查看瀏覽器下載管理員再決定是否重試；MCP 呼叫若在送出後取消，依語意不會收到工具結果，也須先檢查下載管理員。

動作結果包含 `delivered`、`outcome_unknown` 和 `verified`。若 `outcome_unknown` 為 true，`delivered` 會是 null，表示動作可能已送到頁面，但沒有收到回覆。重試前先讀取新快照並檢查頁面現況，避免重複點擊或送出表單。已確認在送出前失敗時，會回報 `delivered: false` 和 `outcome_unknown: false`。點擊已送出不代表頁面結果已確認；請再讀取新快照。多個 MacControl MCP 程序會透過使用者專屬的私有 Unix socket 共用目前的 owner。次要程序會把瀏覽器請求轉送給 owner；由 owner 保留 Native Messaging 與 Safari bridge socket，並序列化瀏覽器資料流存取。取消轉送中的請求會關閉該請求的連線，並取消 owner 的等待；已中止的 Chrome 或 Firefox 資料流會先退役，不會再供後續請求使用。擴充功能只會在 Native Messaging handshake 成功後回報 `connected`。Safari 則在成功收到輪詢回覆後才回報已連線，輪詢失敗時會回到未連線狀態。

使用受管理模式時，等待網頁回覆期間約每 0.1 秒重新核對一次 App 授權。取消 Observe 後，等待中的分頁清單、快照或下載狀態會回報被拒絕，不附網頁內容。取消動作、導覽或下載需要的授權後，工具會停止等待並回報 `outcome_unknown: true`；外掛 1.0.3 起，還沒開始執行的動作會放棄，已經開始的無法收回。更新已載入的外掛檔案後，請在瀏覽器的擴充功能頁重新載入外掛，否則瀏覽器可能繼續執行舊版。

## 等待檔案輸入選取狀態

SDK-free workflow 可在既有 browser/tab 上輪詢一個精確的 file input。呼叫端先以視覺操作完成原生選檔器，再用新步驟只觀察擴充功能快照：

```python
from clients.maccontrol_browser_workflow import (
    BrowserWorkflow,
    BrowserWorkflowRunner,
    Locator,
    WorkflowStep,
)

runner = BrowserWorkflowRunner(existing_tools_call)  # caller's existing MCP session
workflow = BrowserWorkflow(
    name="upload_ready",
    browser="chrome",
    tab_id=17,
    steps=(
        WorkflowStep.wait_for_file_selected(
            "file_ready",
            Locator("file", "Attach a file"),
            timeout_ms=10_000,
            poll_interval_ms=250,
        ),
    ),
)
runner.register(workflow)  # runner uses the caller's existing MCP transport
result = runner.run("upload_ready")
```

`Locator("file", label)` 必須唯一對應同一分頁快照中的 `input[type=file]`；只有 exact boolean `file_selected: true` 才成功，`false` 會繼續輪詢。timeout 限 1–30,000 ms，poll interval 限 25–1,000 ms。缺少或無效欄位、多個相符控制項、截斷快照、分頁／browser identity 不符、取消或 transport 錯誤都會停止；擴充功能若省略 `file_selected` 也會停止。此步驟只使用完整快照，不會讀取或輸出檔名、路徑、檔案數、bytes 或內容，也不會派送瀏覽器動作。此功能目前只有離線 fake fixture 覆蓋；原生選檔器與真實瀏覽器驗收留待最後的 real-device 階段。

多個 MacControl 程序共用同一個橋接。持有橋接的程序結束後，下一次瀏覽器請求會讓另一個程序接手，擴充功能再連到它。每種瀏覽器同時只能連接一個設定檔：第二個會被拒絕，彈出視窗會說明原因，並每 30 秒再試一次。
