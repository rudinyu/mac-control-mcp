# 瀏覽器 DOM 控制

MacControl 新增 `mac_browser_tabs`、`mac_browser_snapshot` 與 `mac_browser_action`，支援 Chrome、Firefox 和 Safari。這些工具使用瀏覽器擴充功能作為獨立的控制來源，不經過 macOS 輔助使用權限。

## 設定 Chrome 和 Firefox

請將套件放在之後不會移動的位置：

```sh
sh scripts/package-browser-extensions.sh /絕對路徑/mac-control-browser-package
```

在 `chrome://extensions` 載入 `chrome/` 未封裝擴充功能，或在 `about:debugging` 將 `firefox/manifest.json` 載入為暫時附加元件。接著將 `native-host/` 中對應的 Native Messaging 主機 manifest 放進：

- Chrome：將 `com.openai.maccontrol.browser.chrome.json` 放入 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`
- Firefox：將 `com.openai.maccontrol.browser.firefox.json` 放入 `~/Library/Application Support/Mozilla/NativeMessagingHosts/`

主機 manifest 指向套件資料夾中的執行檔，因此請維持套件路徑不變。如果已建置 `MacControl.app`，manifest 會改指向已封裝的 `MacControlHelper.app` 中、已簽署的 browser-host 執行檔。MacControl 也會把已簽署的 Helper 複製到 `~/Library/Application Support/MacControl/MacControlHelper.app`，讓它取得獨立的 macOS 權限。

開啟一般的 HTTP 或 HTTPS 網頁，點選擴充功能按鈕，授權該網站並連接 MacControl。擴充功能只會要求目前網站的選擇性主機權限。`activeTab` 僅用於工具列點擊後辨識目前頁面，本身不會授予 MCP 背景存取權。每個網站都要分別授權。瀏覽器設定頁、內部頁面與本機檔案網址不支援控制。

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

先呼叫 `mac_browser_tabs`，再把回傳的 `tab_id` 傳給 `mac_browser_snapshot`。快照最多回傳 100 個可見語意控制項與短標籤，並附上暫時性 ref。密碼欄位與所有表單值都不會回傳。分頁與快照網址會保留來源與路徑，但預設遮蔽查詢字串與片段。refs 儲存在擴充功能隔離的 JavaScript 世界；每次建立新快照都會使前一份快照的 refs 失效。執行動作前，擴充功能會確認目標仍連接於頁面且可見，角色、標籤、無障礙名稱、類型與啟用狀態皆未變，並再次確認目標適用於要求的動作。頁面變更後請重新取得快照。

`mac_browser_action` 支援 `click`、`fill_text`、`check`、`uncheck`、`select_option` 與 `scroll_into_view`。不接受 JavaScript 或 CSS selector。`fill_text` 會拒絕密碼欄位與非文字輸入欄位，不會回傳欄位內容，並回報輸入文字是否與讀回結果相符。點擊可能送出表單或觸發其他頁面操作；重大操作前請先詢問使用者。

動作結果包含 `delivered`、`outcome_unknown` 和 `verified`。若 `outcome_unknown` 為 true，`delivered` 會是 null，表示動作可能已送到頁面，但沒有收到回覆。重試前先讀取新快照並檢查頁面現況，避免重複點擊或送出表單。已確認在送出前失敗時，會回報 `delivered: false` 和 `outcome_unknown: false`。點擊已送出不代表頁面結果已確認；請再讀取新快照。多個 MacControl MCP 程序會透過使用者專屬的私有 Unix socket 共用目前的 owner。次要程序會把瀏覽器請求轉送給 owner；由 owner 保留 Native Messaging 與 Safari bridge socket，並序列化瀏覽器資料流存取。取消轉送中的請求會關閉該請求的連線，並取消 owner 的等待；已中止的 Chrome 或 Firefox 資料流會先退役，不會再供後續請求使用。擴充功能只會在 Native Messaging handshake 成功後回報 `connected`。Safari 則在成功收到輪詢回覆後才回報已連線，輪詢失敗時會回到未連線狀態。
