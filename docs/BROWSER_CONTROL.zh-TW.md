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

主機 manifest 指向套件資料夾中的執行檔，因此請維持套件路徑不變。如果已建置 `MacControl.app`，manifest 會改指向 `MacControlHelper.app` 內的執行檔。

開啟一般的 HTTP 或 HTTPS 網頁，點選擴充功能按鈕，授權該網站並連接 MacControl。擴充功能只會要求目前網站的選擇性主機權限。`activeTab` 僅用於工具列點擊後辨識目前頁面，本身不會授予 MCP 背景存取權。每個網站都要分別授權。瀏覽器設定頁、內部頁面與本機檔案網址不支援控制。

## 設定 Safari

套件腳本會使用 Apple 的 Safari Web Extension 打包工具產生 Xcode 專案。若要編譯產生的 app 與 app extension（不簽章、不安裝），請執行：

```sh
BUILD_SAFARI_PROJECT=1 sh scripts/package-browser-extensions.sh /絕對路徑/新的套件資料夾
```

Safari app 與 app extension 共用 `group.tw.com.eaman.MacControlBrowser`。這個 App Group 必須由簽署團隊註冊；若團隊使用其他群組 ID，請同步修改 `Sources/Shared/BrowserNativeWire.swift`、`App/Helper.entitlements` 與 `BrowserExtension/safari/AppGroup.entitlements`。Safari 原生 app extension 會透過 App Group socket 長輪詢，將受限請求轉給背景腳本。套件中的 `MacControlHelper.app` 也帶有相同群組 entitlement。使用者仍須在 Safari 啟用擴充功能，並在 Safari 擴充功能控制項中授權網站。

未簽署 entitlement 的獨立 `mac-control-mcp` 程序無法使用 App Group 路徑。Safari 需透過已封裝的 helper 執行。App Group 路徑已完成編譯檢查，但尚未做執行期測試；該測試需要簽署並啟用 Safari 擴充功能與 MacControlHelper。

## 使用

```json
{"browser":"chrome"}
```

先呼叫 `mac_browser_tabs`，再把回傳的 `tab_id` 傳給 `mac_browser_snapshot`。快照最多回傳 100 個可見語意控制項與短標籤，並附上暫時性 ref。密碼欄位與所有表單值都不會回傳。refs 儲存在擴充功能隔離的 JavaScript 世界，重新整理頁面或重設內容執行環境後就會失效。

`mac_browser_action` 支援 `click`、`fill_text`、`check`、`uncheck`、`select_option` 與 `scroll_into_view`。不接受 JavaScript 或 CSS selector。`fill_text` 會拒絕密碼欄位與非文字輸入欄位，不會回傳欄位內容，並回報輸入文字是否與讀回結果相符。點擊可能送出表單或觸發其他頁面操作；重大操作前請先詢問使用者。

動作結果包含 `delivered`、`outcome_unknown` 和 `verified`。若 `outcome_unknown` 為 true，`delivered` 會是 null，表示動作可能已送到頁面，但沒有收到回覆。重試前先讀取新快照並檢查頁面現況，避免重複點擊或送出表單。已確認在送出前失敗時，會回報 `delivered: false` 和 `outcome_unknown: false`。點擊已送出不代表頁面結果已確認；請再讀取新快照。若另一個 MacControl MCP server 已取得使用者層級的 bridge，結果會包含 `busy: true` 和 `owner_active: true`；同一時間只有目前 owner 可使用瀏覽器 bridge。
