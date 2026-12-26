# 本機瀏覽器工作流程 runner

`clients/maccontrol_browser_workflow.py` 提供標準函式庫 Python runner，讓呼叫端在同一個已初始化的 MCP session 中重用具名瀏覽器流程。runner 不建立 MCP session、不呼叫模型 API，也不包含 provider SDK 或模型迴圈。呼叫端注入現有的同步或非同步 tools/call transport；每次 `mac_browser_snapshot`、`mac_browser_action` 或 `mac_browser_navigate` 都是獨立、依序的工具呼叫。

## 定義與執行

```python
from clients.maccontrol_browser_workflow import (
    BrowserWorkflow,
    BrowserWorkflowRunner,
    WorkflowStep,
)
from clients.maccontrol_operation_timeline import OperationTimeline

# transport 必須綁定呼叫端已初始化的同一個 MCP session，
# 並遵守 transport(tool_name, arguments, timeout=...) 慣例。
timeline = OperationTimeline()  # 選用；預設不建立紀錄
runner = BrowserWorkflowRunner(existing_mcp_tools_call, timeline=timeline)
runner.register(BrowserWorkflow(
    name="synthetic_form",
    browser="chrome",
    tab_id=17,
    steps=(
        WorkflowStep.locate("locate", role="textbox", label="Search"),
        WorkflowStep.act("fill", role="textbox", label="Search",
                          action="fill_text", text="example query"),
        WorkflowStep.wait_for_text("wait", expected_text="Saved",
                                   timeout_ms=5000, poll_interval_ms=100),
        WorkflowStep.readback_text("readback", expected_text="Saved"),
    ),
))
result = runner.run("synthetic_form", timeout_ms=30000)
report = result.as_dict()
```

若呼叫端使用 async MCP transport，可改用 `AsyncBrowserWorkflowRunner`；註冊的 `BrowserWorkflow` 與步驟定義相同，執行時需 await：

```python
from clients.maccontrol_browser_workflow import (
    AsyncBrowserWorkflowRunner,
    BrowserWorkflow,
    WorkflowStep,
)
from clients.maccontrol_operation_timeline import OperationTimeline

timeline = OperationTimeline()  # 選用
runner = AsyncBrowserWorkflowRunner(existing_async_mcp_tools_call, timeline=timeline)
workflow = BrowserWorkflow(
    name="synthetic_form",
    browser="chrome",
    tab_id=17,
    steps=(
        WorkflowStep.locate("locate", role="textbox", label="Search"),
        WorkflowStep.act("fill", role="textbox", label="Search",
                          action="fill_text", text="example query"),
        WorkflowStep.wait_for_text("wait", expected_text="Saved"),
        WorkflowStep.readback_text("readback", expected_text="Saved"),
    ),
)
runner.register(workflow)
result = await runner.run("synthetic_form", timeout_ms=30000)
```

## 原生 App 搜尋欄：AX first slice

這個小型 helper 由呼叫端提供已連線 MCP session 的同一個 `tools/call` transport；它不建立 session、不啟動 App，也不建立 provider／model loop。`mac_find` 會附上 nullable `app_version`：只在所選 `NSRunningApplication` 自己的 Bundle metadata bundle identifier 與 running process 的 identifier 完全相同，且 `CFBundleShortVersionString` 通過長度與字元界線時回傳；無法確認時為 `null`，不回傳 bundle 路徑或 app data。同步入口只做一次完整唯一定位、一次背景 `set_value`、有界等待，再用新的 `mac_find` ref 獨立讀回：

```python
from clients.maccontrol_native_app_workflow import run_native_search_field_workflow

result = run_native_search_field_workflow(
    existing_mcp_tools_call,
    app="Synthetic Editor",       # exact app display name returned by mac_find
    role="AXTextField",
    label="Search",               # exact AX title or description
    value="example query",
    wait_timeout_seconds=5.0,
)
report = result.as_dict()         # fixed status and boolean evidence only
```

async 呼叫端使用相同限制與呼叫順序，並傳入同一個既有 async session transport：

```python
from clients.maccontrol_native_app_workflow import run_native_search_field_workflow_async

result = await run_native_search_field_workflow_async(
    existing_async_mcp_tools_call,
    app="Synthetic Editor",
    role="AXTextField",
    label="Search",
    value="example query",
    wait_timeout_seconds=5.0,
)
```

定位要求 `mac_find.complete == true`、app 回報名稱完全相符、唯一 ref 屬於該次 snapshot，且 role 與 `title`／`description` 標籤完全相符；欄位值必須可讀，以免把安全欄位當作一般搜尋框。呼叫端可提供 `expected_app_version`；設定後，只有完整且結構有效的第一次 `mac_find.app_version` 完全相同才會進行 AX mutation；完整回覆缺漏版本、為 `null` 或不符時，會在零 mutation 下回固定 `visual_handoff`。省略版本的通用呼叫者仍接受舊版 server 未提供 `app_version` 的回覆。截斷、歧義、格式或身份不符都在 mutation 前停止，也不會當作版本交接。完整搜尋沒有 exact match，或一般非安全欄位確認未提供 `set_value`，以及 action error 明確指出結構性 unsupported 且 `delivered:false` 時，也會回固定 `computer_use_visual` handoff。權限、密碼欄位、前景不符、timeout 或未知原因不會取得 handoff。helper 不會自行截圖或送視覺輸入；呼叫端必須另取同 App 的新背景截圖並檢視，目標不明確可見就停止。handoff 之後任何視覺動作都需要呼叫端另行授權及新 screenshot ID。

`mac_ax_action` 必須使用該次 `mac_find` 的新 ref 及 `background:true`，最多呼叫一次；`mac_wait` 以新值等待，且要求唯一欄位的標籤與讀值都符合，之後仍須再做一次完整 `mac_find` 獨立讀回。前景變化、取消、逾時、permission/error 或未知 action outcome 不會降級成視覺重試；未知 outcome 只做一次 fresh read，不重送。輸出只含固定狀態與布林值，不含 app label、query 或讀回文字。既有 fake transport 單元測試涵蓋 sync／async 順序、身份和格式、歧義／截斷、handoff、unknown outcome、timeout／cancel 及隱私（21 項通過）。新增的 `tests/test_maccontrol_native_app_workflow_integration.py` 另以 production `MacControlMCPSession` 與 `AsyncMacControlMCPSession`，各自連接專用 synthetic child fixture `tests/fixtures/fake_native_ax_workflow_mcp_server.py`，驗證成功與 unknown outcome 的精確工具順序和 arguments（4 項通過）；fixture 只在記憶體核對請求，不寫入 marker，四個子程序都由 session 關閉並回收。這只驗證本機 stdio client 與 workflow helper 的接合，沒有呼叫 production MacControl handler、真實 MCP server、GUI、TCC、真實 App 或第三方對話；real-device acceptance 仍為 NOT RUN。

### 找到並開啟指定的聊天對話

`clients/maccontrol_chat_conversation.py` 的 `open_chat_conversation(...)` 與 async 版本，在背景搜尋一個名稱，開啟唯一相符的對話，並可留下未送出的草稿。它不按任何按鍵，也不會送出訊息。

```python
from clients.maccontrol_chat_conversation import open_chat_conversation

result = open_chat_conversation(
    existing_mcp_tools_call,
    app="Synthetic Chat",
    conversation="測試小林",
    search_role="AXTextField",
    search_label="搜尋聊天和訊息",
    composer_label="Message",       # 訊息輸入框的 AX 標題或描述
    draft="synthetic draft",        # 省略時只開啟對話
)
summary = result.as_dict()           # 只有固定狀態、數量與布林值，不含名稱或訊息
```

**開啟對話可能使訊息變成已讀，呼叫前須取得使用者同意。**

1. 搜尋欄必須唯一且原本是空的。流程依截圖點擊它，並由伺服器確認焦點後才輸入名稱。
2. 結果必須已依名稱篩選（搜尋前不含該名稱的文字至少消失一半），且連續三張截圖相同，才開始比對。
3. 只有剛好一個名稱完全相符、它位於該列的名稱位置（不是訊息預覽），而且看得到清單結尾，才點擊一次。全形與半形視為相同，大小寫視為不同。
4. 標題必須在兩張截圖中完全相符，且訊息輸入框是空的，才寫入草稿；之後讀回，並再核對一次標題。所有欄位只在截圖的那個視窗內尋找，不會用到同一 App 的其他視窗。

| 狀態 | 意思 |
| --- | --- |
| `opened`／`draft_ready` | 對話已開啟並核對標題／草稿也已讀回，尚未送出 |
| `stopped` | 有一項核對不成立而停止；`reason` 說明原因，例如 `conversation_ambiguous`、`results_may_continue` |
| `outcome_unknown` | 某一步可能已生效但無法確認，例如點擊後標題不符（`title_not_confirmed`）；不會重試，請先查看畫面 |
| `cancelled` | 呼叫端取消 |

`search_text_left` 為 true 時，名稱可能仍留在搜尋欄，流程不會自動清除。

**限制：**

- App 只能有一個可用視窗；1×1 之類的隱形輔助視窗會略過，另有彈出的聊天視窗時會停止（`window_ambiguous`）。
- 視窗必須完整顯示，可以在背景；只有 Stage Manager 縮圖時，會在輸入前停止。
- LINE 只搜尋目前的分頁，須先切到包含該對話的分頁。流程不會切換分頁。
- App 有元素讀不到時，預設以 `accessibility_search_incomplete` 停止。`allow_unreadable_elements=True` 可略過這些元素，但點擊仍可能被伺服器拒絕（`search_field_click_failed`）。LINE 26.7.0 需要這個設定。
- 結果列本身讀不到時（LINE 26.7.0 就是如此），點擊會被拒絕（`result_click_refused`），因為伺服器無法排除該處是密碼欄位。**`allow_unreadable_result_click=True` 會略過這項檢查，預設關閉，使用前須取得使用者同意。**它只用於已確認唯一相符的那一列，而且只在伺服器明確回報「讀不到」、且沒有送出點擊時使用；搜尋欄與其他拒絕原因都不適用。點擊前會重新截圖，視窗或清單有變動就停止（`window_changed`、`results_changed`）；點擊後仍須核對標題才寫草稿。系統的安全輸入啟用時仍會拒絕，但第三方密碼欄位若沒有啟用它，就無法辨認。`unchecked_result_click` 為 true 表示用了這種點擊。LINE 實測時已送出這種點擊，但該對話原本就開著，尚未證明它能在 LINE 切換對話。
- 清單底部固定的廣告或按鈕列，只有在搜尋前就在同一位置、位於視窗最下方四分之一，而且上方有足夠空白時，才不算清單的一部分；否則以 `results_may_continue` 停止。
- 結果多到占滿視窗，或出現「顯示更多」之類的文字時會停止，不會捲動尋找。被收合但沒有這類文字的同名對話無法發現。
- 名稱與預覽靠上下間距分辨；版面不同的 App 可能因此停止，須先實測。
- 群組標題若附上人數等文字，就不算完全相符，會在寫草稿前停止。
- 標題旁有圖示時，文字辨識可能把圖示讀成同一行的字（LINE 26.7.0 就是如此），預設會以 `title_not_confirmed` 停止。可加上 `title_role="AXButton"`：畫面上的標題行只須包含該名稱，但搜尋欄同一層必須剛好有一個該角色的控制項，其 AX 標題或描述與名稱完全相符。兩者都成立才算核對通過；控制項讀取不完整時視為不通過。
- LINE 26.7.0 以一個測試對話通過搜尋、標題核對與寫入草稿，需要 `title_role="AXButton"` 及上述兩個讀不到元素的選項；延遲更新、同名與已有草稿的情況只在合成視窗驗證，群組對話只有離線測試。WeChat 4.2.1 只有在前景輸入時才顯示搜尋結果，而且結果開在另一個視窗；這個流程只在背景執行，因此不能用在 WeChat，請改用下一節的前景流程。兩者都沒有配方。沒有命令列入口。

### 只在前景搜尋的聊天 App（WeChat）

`clients/maccontrol_chat_foreground.py` 的 `open_chat_conversation_in_foreground(...)` 與 async 版本，會讓聊天 App 短暫到最前面，像真人一樣用鍵盤輸入名稱、用滑鼠點擊結果，再以鍵盤留下一行未送出的草稿，最後切回原本的 App。背景流程不會自動改用它；呼叫前須取得使用者對「短暫佔用畫面」和「開啟這個對話」的同意，執行期間不要使用電腦。

```python
result = open_chat_conversation_in_foreground(
    transport,
    app="WeChat", bundle_id="com.tencent.xinWeChat",
    conversation="測試對話的完整名稱", draft="一行草稿",
    search_role="AXTextArea", search_label="Search",
    composer_title_hints=["Hold touchpad to input by voice"],
    conversation_sections=["Most used", "Contacts", "Group Chats"],
    other_sections=["Chat History", "Favorites", "More", "Internet search results"],
)
```

- 名稱須在對話區段中剛好出現一次，AX 與畫面都要相符；網路搜尋建議即使文字完全相同也不會點。區段標題須依 App 顯示的語言完整列出；沒列出的標題會被當成上一個區段的一列。從搜尋開啟過的聯絡人，下次會改列在「Most used」而不是「Contacts」；沒列出「Most used」時，流程會以 `conversation_not_found` 停止，不會點擊。上例的標題都已在英文介面的實機看到。
- 點擊只送一次。之後以聊天輸入框的 AX 標題核對對話名稱，相符才輸入草稿；輸入框原本有文字就停止。WeChat 有時會在這個標題後直接接上語音輸入提示；把提示的完整文字列入 `composer_title_hints`，「名稱＋提示」才算相符。沒列出，或前後還有其他文字時，會以 `title_not_confirmed` 停止。
- 不按 Enter 或任何按鍵，也不點送出。逐字輸入時換行可能等於送出，因此草稿只能一行。
- 完成、停止、出錯或取消後都會切回原本的 App；使用者中途切到別的 App 時會停止，並保留使用者的選擇。無法切回時 `previous_app_restored` 為 `False`。逾時或 Ctrl-C 會讓目前的 MCP 連線失效，因此請另外提供 `recovery_transport`，由它開一個新連線來切回；async 版本被取消時會先等目前這一步結束，再切回。
- 輸入的名稱可能會送到 App 的網路搜尋服務，即使沒有按 Enter。
- 需要 0.128.38 或更新版本；0.128.37 會拒絕點擊浮動的結果視窗。已在 WeChat 4.2.1（英文介面）實測開啟一個聯絡人對話和一個群組對話並留下草稿；**WeChat 4.2.2（繁體中文與英文介面）需要 0.128.66 或更新版本，已在兩種介面各實測開啟一個聯絡人對話並留下草稿：**搜尋進行中讀取主視窗會讓 WeChat 關閉搜尋，所以流程改用 `focus` 回傳的新 `ref` 直接輸入，並以伺服器的讀回結果確認。這個版本每讀一次結果清單也會往下捲，所以流程等視窗大小固定後才讀一次，必要時以滾輪捲回頂端，直到畫面完整顯示該區段；點擊前再截圖一次，同一列必須仍在同一位置。舊版不回傳 `ref`，流程會以 `search_text_refused`／`FOCUS_LOST` 停止，不會點擊或寫入草稿。中文介面須改填畫面上實際顯示的名稱：搜尋欄為「搜尋」，已看到的區段標題有「最常使用」「聊天記錄」「收藏」「更多」「搜尋網路結果」。

### LINE 與 WeChat 固定搜尋配方

`clients/maccontrol_native_search_recipes.py` 提供 `run_native_search_recipe(...)` 與 async 版本，使用呼叫端既有的 MCP session transport。配方固定使用相容性紀錄中的 exact locator：LINE 26.6.0 的 `LINE`／`AXTextField`／繁體中文標籤「搜尋聊天和訊息」，WeChat 4.2.1 與 4.2.2 英文介面的 `WeChat`／`AXTextArea`／英文標籤 `Search`（`wechat`），以及 WeChat 4.2.2 繁體中文介面的 `WeChat`／`AXTextArea`／「搜尋」（`wechat-zh-hant`）。配方會把記錄版本作為 `expected_app_version`；只有完整且結構有效的 runtime `mac_find.app_version` 與其中一個記錄版本完全相符才會進行背景 `set_value`。完整回覆中版本欄位缺漏、為 `null` 或不同時，使用既有 `visual_handoff`，不派送 AX mutation；截斷或格式錯誤的 AX 結果會直接停止，不交接。WeChat 配方以 bundle ID `com.tencent.xinWeChat` 呼叫，並要求回覆的顯示名稱仍是 `WeChat`：WeChat 另有一個同名的內部元件，用顯示名稱呼叫時，MacControl 會要求兩者都經使用者允許。版本、app 顯示名稱和標籤文字是先前觀察記錄，配方不推測 App 語系。執行時也要求 app 名稱精確符合配方，並沿用上方 helper 的完整唯一定位、有界等待和新 ref 獨立讀回。它不按 Enter、不選搜尋結果、不觸碰聊天輸入框，也不送出訊息。**配方成功只表示文字已寫入並讀回，不表示 App 已開始搜尋：**2026-12-24 實測，WeChat 4.2.1 在背景寫入後沒有出現搜尋結果。

```python
from clients.maccontrol_native_search_recipes import run_native_search_recipe

result = run_native_search_recipe(
    existing_mcp_tools_call,
    "line",                    # 或 "wechat"、"wechat-zh-hant"
    app="LINE",                # WeChat 配方使用 app="WeChat"
    value="synthetic query",
)
summary = result.as_dict()      # fixed status and boolean evidence only
```

若搜尋配方遇到允許視覺交接的結果，可改用 `run_native_search_recipe_with_visual_handoff(...)` 或 async 版本。完整零筆結果、可讀的一般欄位沒有支援 setter、精確的結構性 `ACTION_UNSUPPORTED`，或完整有效的 AX 結果版本缺漏／不符，都只會取得同 App 的一張背景截圖；版本交接發生於 AX mutation 前。歧義、搜尋不完整、權限、stale ref、timeout 或 action 未知結果都不會截圖。

```python
from clients.maccontrol_native_search_recipes import (
    run_native_search_recipe_with_visual_handoff,
)

result = run_native_search_recipe_with_visual_handoff(
    existing_mcp_tools_call,
    "line",                    # 或 "wechat"、"wechat-zh-hant"
    app="LINE",                # WeChat 配方使用 app="WeChat"
    value="synthetic query",
)
if result.status == "ready_for_review":
    inspect_image(result.image_content)  # 必須先檢視，再考慮其他操作
    screenshot_id = result.screenshot_id
```

async 呼叫端沿用同一個既有 async transport：

```python
from clients.maccontrol_native_search_recipes import (
    run_native_search_recipe_with_visual_handoff_async,
)

result = await run_native_search_recipe_with_visual_handoff_async(
    existing_async_mcp_tools_call,
    "wechat",
    app="WeChat",
    value="synthetic query",
)
if result.status == "ready_for_review":
    inspect_image(result.image_content)
    screenshot_id = result.screenshot_id
```

`ready_for_review` 只提供待檢視的原始 image block 與該圖的 `screenshot_id`；入口不會自動點擊、打字或按鍵。必須先檢視截圖；任何後續視覺動作都要另行授權，並使用該張截圖的 ID。

配方單元測試與本機 stdio 整合測試涵蓋 sync／async 的 exact version 正常 AX 路徑，以及 mismatch／unknown 零 mutation、恰一張同 App 背景截圖；舊 server 回覆未附版本時，未設定預期版本的一般 workflow 仍相容。測試使用合成 MCP child，沒有啟動 LINE／WeChat 或操作第三方對話；真實 App 驗收仍排在最後。

若希望在結構性 handoff 時一併取得一張待檢視截圖，可使用組合入口。它與 AX workflow 共用 caller 傳入的 transport；只有精確的 `visual_handoff` 結果會接著呼叫一次同 App 的 `mac_computer_use` screenshot，並要求 `background:true`。同步與 async 分別使用 `run_native_search_field_workflow_with_visual_handoff` 和 `_async`：

```python
from clients.maccontrol_native_app_visual_handoff import (
    run_native_search_field_workflow_with_visual_handoff,
)

result = run_native_search_field_workflow_with_visual_handoff(
    existing_mcp_tools_call,
    app="Synthetic Editor",
    role="AXTextField",
    label="Search",
    value="example query",
)
summary = result.as_dict()             # fixed status only; no app/query/image payload
if result.status == "ready_for_review":
    inspect_image(result.image_content) # inspect before considering any action
    # Any later visual action needs separate authorization and this screenshot_id.
    screenshot_id = result.screenshot_id
```

只有回覆完整符合同 App、背景視窗、未派送輸入、前景未變、fresh `screenshot_id` 與唯一 JPEG image block 時，狀態才是 `ready_for_review`；helper 原樣提供 image content，但不解碼、記錄或序列化圖片，也不會點擊、打字、按鍵或呼叫其他輸入工具。其餘結果只回固定狀態與布林值。呼叫端必須先檢視 image；任何後續視覺動作都需另行授權，並只使用該回傳圖像的 `screenshot_id`。本機 sync／async fake tests 覆蓋 handoff 閘門、順序、無輸入呼叫、錯誤／逾時／取消及截圖格式；production sync／async stdio client 另連接專用 synthetic child，沒有 GUI、TCC、真實 MCP handler、真實 App 或第三方對話。

### 將同一張 AX handoff 截圖交給 computer adapter

若要接續使用既有 OpenAI 或 Anthropic sync／async adapter，先檢查 handoff 狀態並由呼叫端檢視同一張 image，再以 `prime_visual_handoff(result)` 將其有效證據設為 adapter 的 screenshot baseline：

```python
from clients.maccontrol_computer import OpenAIComputerAdapter

if result.status == "ready_for_review":
    inspect_image(result.image_content)  # 必須先檢視，再考慮任何輸入
    adapter = OpenAIComputerAdapter(existing_mcp_tools_call, app="Synthetic Editor")
    adapter.prime_visual_handoff(result)  # 不呼叫 MCP，也不送出 action
    # 只有在另行授權後，才把後續模型 action 交給 adapter。
    dispatch_result = adapter.handle_call(computer_call)
```

`AnthropicComputerAdapter`、`AsyncOpenAIComputerAdapter` 與 `AsyncAnthropicComputerAdapter` 使用相同方法；async adapter 的 `prime_visual_handoff` 也是同步的本機驗證，不需 `await`。只接受 helper 原始產生且未被修改的 exact `ready_for_review` 結果，並重新檢查 MCP screenshot metadata、target PID/window、adapter 的 app／window／`full_resolution` 設定及 JPEG bytes。adapter 會由 handoff 證據 pin 截圖回報的 PID/window；若呼叫端預先指定 `window_id`，也必須完全相符。任一 adapter 已有 baseline 時不會被覆寫；同一 adapter 已使用過的 ID 不可再次採用。拒絕發生在 MCP dispatch 前。成功採用後，adapter 的第一個 visual input 會消耗 handoff 的 `screenshot_id`；該 action 回覆的 fresh ID 再供 adapter 後續動作使用，不會為採用流程另拍 screenshot。結果的 `repr`／`as_dict()` 不包含 app、query、image bytes 或 token；僅明確的 `adapter_evidence()` 路徑提供 adapter 做本機重新驗證所需的 evidence。不要在檢視圖片或取得該次輸入授權前呼叫 adapter action。9 項 sync／async fake adapter 測試與 4 項新的 local stdio adapter integration cases，均在 Python 3.15.3 與 Apple Python 3.9.6 通過；測試只用 synthetic transport／stdio fixture，沒有 GUI、production handler、provider API 或真實 App。

### Mutation 前的檔案選取閘門

需要在按下表單送出等 mutation 前確認指定 file input 已有選取項目時，可在該 action step 明確設定 `require_file_selected`：

```python
from clients.maccontrol_browser_workflow import Locator, WorkflowStep

WorkflowStep.act(
    "submit", role="button", label="Upload", action="click",
    require_file_selected=Locator(role="file", label="Choose a test file"),
)
```

這個選項只接受 action step。runner 以同一份最新、完整、未截斷的 snapshot 同時解析 action target 與 file input；必須只有一個符合指定 role／label 的 `input[type=file]`，且 `file_selected` 是 exact boolean `true` 才派送 action。false、缺欄、錯型、非 file input、重複 match、snapshot 不完整或 browser/tab 身分不符都會停止，且不派送 mutation。沒有設定此選項的既有 workflow 行為不變；同步與 async runner 使用相同規則。結果與 timeline 不包含 file count、檔名、路徑、bytes 或 File 物件，且不會把 `true` 當成已上傳證明。action 回覆未知時仍停止、不重送。

兩種 runner 都由呼叫端持有 MCP session 與 transport。async runner 每次只 await 一次已派送的工具呼叫；`wait_for_text` 會依輪詢間隔發出多次獨立的唯讀 snapshot。

同步與 async runner 都提供 `unregister(name) -> bool`，可移除該 runner 記憶體 registry 中指定的 workflow：成功移除回傳 `True`，名稱不存在回傳 `False`，非字串名稱會丟出 `TypeError`。此操作不呼叫 transport、不寫檔，也不更動 timeline。它只丟棄 runner 對定義的參照；呼叫端若另有 workflow 物件或副本，仍須自行管理，不代表安全記憶體抹除。

## 明確呼叫的可見正文 reader

若程式要把目前分頁中可見的正文交給自己的後續邏輯，可明確呼叫獨立 reader。它接收同一個 caller-owned MCP transport，並在每次呼叫時指定 browser 和 tab：

```python
from clients.maccontrol_browser_workflow import BrowserVisibleContentReader

reader = BrowserVisibleContentReader(existing_mcp_tools_call)
blocks = reader.read(browser="chrome", tab_id=17)
for block in blocks:
    consume_visible_text(block.type, block.text)
```

async transport 可使用 `AsyncBrowserVisibleContentReader`，呼叫方式需 await：

```python
from clients.maccontrol_browser_workflow import AsyncBrowserVisibleContentReader

reader = AsyncBrowserVisibleContentReader(existing_async_mcp_tools_call)
blocks = await reader.read(browser="chrome", tab_id=17)
```

reader 只呼叫 `mac_browser_snapshot`，固定使用 `include_content:true`，不會 action、導覽、捲動或讀取頁面以外資料。最多掃描 16 頁（含第一頁），只接受 `heading`、`paragraph`、`list_item`、`table_cell` 文字 blocks；每頁最多 40 blocks／6,000 字元，每 block 最多 400 個 UTF-16 code units。可用 `max_total_text_chars` 設定更低的總文字上限，預設及硬上限為 96,000 個 Python 字元。cursor 只在同一 browser/tab 的下一個唯讀 snapshot 中續讀，完成後不回傳 cursor、ref、URL 或分頁識別。

只有完整且通過 schema／身份驗證的讀取才回傳不可變 block tuple。MCP error、timeout、取消、身份不符、內容格式錯誤、無效／重複 cursor、超過頁數或總文字上限時，reader 會以 `VisibleContentReadError.reason` 回報固定原因並丟棄所有已讀部分，不會回傳部分文字。async reader 會傳遞 caller task cancellation；兩種 reader 都不建立 timeline、不寫檔，也不會在 workflow runner 中自動呼叫。sync transport 必須遵守收到的 `timeout`。async reader 也會傳入 per-call timeout，並用 `asyncio.wait_for` 在 deadline 到期時取消 in-flight transport；transport 必須配合取消並完成清理，因 `wait_for` 會等取消處理結束後才返回。若 async transport 壓下取消或忽略期限，reader 的返回可能延後。

## Workflow 定義 JSON

呼叫端可用 `BrowserWorkflow.to_json()` 取得確定排序、緊湊的 schema v1 JSON，再自行決定是否及如何保存；`BrowserWorkflow.from_json(raw, tab_id=...)` 只解析並驗證定義，不建立 runner、不呼叫 transport，也不讀寫檔案。JSON 不包含 session-scoped `tab_id`；載入時必須由 caller 提供目前 session 中已核對的非負 tab ID，不能沿用保存時的 ID。匯出與匯入都限制在 64 KiB UTF-8 JSON；匯入會依現有 workflow 規則重新驗證，並 fail closed 拒絕重複鍵、未知或缺少欄位、非有限數值、錯誤型別及無效定義。

預設 `include_sensitive_text=False`。若定義包含 locator label、action 輸入文字、wait/readback 預期文字或 navigate URL，序列化會直接拒絕，不會部分匯出或將值替換成可執行性不同的資料；目前每種可執行 step 都至少包含其中一種值，所以一般 workflow 預設會拒絕匯出。只有呼叫端明確指定 `include_sensitive_text=True` 才會把這些 bounded 值放進 JSON；它們可能包含敏感內容，保存、存取控制、保留期限和刪除都由呼叫端負責。

`WorkflowStep.navigate_to(step_id, url)` 會把目的 URL 放進工作流程定義。URL 同樣視為敏感文字：預設 JSON 匯出會拒絕含 URL 的定義，只有明確使用 `include_sensitive_text=True` 才會匯出。匯入時仍會重新驗證 URL，且由 caller 用目前已核對的 tab ID 重新綁定。

```python
definition_json = workflow.to_json(include_sensitive_text=True)
current_tab_id = 17  # caller 已在目前 session 核對目標分頁
restored_definition = BrowserWorkflow.from_json(definition_json, tab_id=current_tab_id)
# definition_json 是否寫入檔案或其他儲存空間，由呼叫端決定
```

### 明確本機 JSON 檔案 helper

`clients.maccontrol_browser_workflow_io` 提供標準函式庫的 `export_browser_workflow_json(workflow, target, *, include_sensitive_text=False)` 與 `import_browser_workflow_json(source, *, tab_id=...)`。匯出一定要由 caller 指定新檔目標；helper 先使用既有 `BrowserWorkflow.to_json()` 驗證並序列化，再以同目錄的 0600 暫存檔原子發布，拒絕覆寫既有檔案或 symlink，並限制為 64 KiB UTF-8 JSON。預設會沿用 `to_json()` 的敏感文字拒絕；只有 exact bool `include_sensitive_text=True` 才可把 locator label、action／expected text 或 URL 寫入檔案。若啟用此選項，輸出內容可能敏感，檔案位置、存取控制、保留期限與刪除由 caller 負責。 atomic publish 後會核對檔案身分與權限，但同 UID 程序仍可能在最後一次核對後替換目錄項目；此 helper 不防禦 hostile same-UID filesystem race。

匯入只接受 64 KiB 內的 regular file，拒絕 symlink，並將內容交給 `BrowserWorkflow.from_json(..., tab_id=current_tab_id)` 重新解析和驗證。載入時必須由 caller 提供目前已核對的 tab ID；檔案不保存舊 tab ID。此 helper 不建立 `BrowserWorkflowRunner`、transport 或 browser session，也不會執行 workflow。離線 fake tests 不啟動瀏覽器或 GUI。

每個 step ID 只能是簡短識別字，且在同一流程中不可重複。runner 先驗證整份定義，再開始呼叫工具；每個流程最多 32 步，總逾時最多 120 秒，每個 step 最多 30 秒。等待輪詢間隔為 25–1000 毫秒。

`navigate_to` 只接受最多 4,096 個 Unicode 字元的絕對 HTTP(S) URL，必須有 host，不接受 credentials、空白／控制字元或無效 port；runner 會在本機先拒絕，錯誤不會回顯 URL。派送時只呼叫一次 `mac_browser_navigate`，固定使用 workflow 的 browser/tab，不建立分頁，也不請求或繞過權限；是否授權仍完全由既有 MCP server／browser extension 檢查。`delivered:false` 或 `user_action_required:true` 會停止；`delivered:null`、`outcome_unknown:true`、transport timeout、回應 schema 錯誤或 browser/tab/目的地不符都標為 `outcome_unknown` 並停止，不自動重送。`delivered:true` 僅表示 server 確認 tabs.update 已派送；step 一律是 `dispatched_unverified`、`verified:false`。若需確認載入後狀態，caller 必須明確安排後續 snapshot、`locate` 或可見文字 readback。async task 取消會原樣傳出，不派送下一步。

`locate` 與 `action` 的 `label` 會和最新 `mac_browser_snapshot` 項目的 `text` 完全相等比對，並同時比對 `role`。`locate` 和預設 action 的零個命中、多個命中都會停止流程；唯一命中才會繼續。明確設為 `skip_if_missing=True` 的 action 對零個命中例外，行為如下段所述；多個命中仍會停止為 `ambiguous`。若控制項清單有 `truncated:true`、項目格式不完整，或 browser/tab 身分不符，runner 無法證明唯一性時會拒絕操作。每次可能派送的 mutation 前，runner 都重新取得 snapshot，再以該次 snapshot 的 ref 呼叫一個 `mac_browser_action`。舊 ref 不會沿用。

`WorkflowStep.act(..., skip_if_missing=False)` 預設維持零個 exact role/text 命中時以 `not_found` 停止。設為 `True` 時，只有完整、有效且身分相符的最新 snapshot 確認零個命中，該步才以 `state="skipped"`、`match_count=0` 完成並繼續流程，且不呼叫 `mac_browser_action`。一個命中仍使用新 snapshot 的 ref 派送一次原有 action；多個命中立即 `ambiguous`。截斷／格式錯誤／身分不符 snapshot、取消、timeout、MCP 或 transport error 都會停止，不能當成缺少目標而略過；不重試。欄位僅適用 action 且必須是 exact bool。schema v1 JSON 舊 action 定義缺少此欄時按 `False` 載入；匯出省略 `False`，只序列化 `True`，其他 step kind 不接受此欄。locator label 仍是敏感文字，需明確使用 `include_sensitive_text=True` 才會匯出。

`WorkflowStep.wait_for_locator(step_id, role=..., label=..., present=True)` 會在同一 browser/tab 以唯讀 `mac_browser_snapshot` 有界輪詢同一個 exact role/text。預設 `present=True` 時，零個命中會繼續等、一個命中以 `state="observed"`、`match_count=1` 完成該步；指定 `present=False` 時，單一命中會繼續等，零個命中以 `state="observed"`、`match_count=0` 完成該步。無論等待出現或消失，多個命中都立即以 `ambiguous` 停止。後續 action 仍會先重新 snapshot 再使用新 ref；截斷清單、格式錯誤、身份不符或 transport error 會 fail closed；timeout 與 caller cancellation 也會停止，永不派送 action。`poll_interval_ms` 限於 25–1000 毫秒，沿用既有 step／整體逾時上限。JSON schema v1 的 `present` 僅適用 wait_for_locator；舊定義缺少此欄時按 `true` 載入，預設匯出省略 `true`、只有 `false` 才序列化，其他 step kind 不接受此欄。欄位必須是 exact bool。locator label 仍是敏感文字，預設拒絕序列化，只有 `include_sensitive_text=True` 才保存，匯入時 caller 仍須重新綁定目前 tab。

目前支援 `click`、`fill_text`、`check`、`uncheck`、`select_option`、`scroll_into_view`。`fill_text` 與 `select_option` 的文字必須由 caller 明確提供，最多 2,000 字。`wait_for_text` 與 `readback_text` 只使用 `include_content:true` 的唯讀 snapshot；若回應含 `next_content_cursor`，runner 會以 `content_cursor` 在同一 browser/tab 續讀，且 cursor 只用於 snapshot，不會傳給 action 或當作 ref。cursor 必須符合 `bcp-` 加 48 個小寫十六進位字元的格式；每次文字掃描最多讀 16 頁，不自動捲動。重複／格式錯誤的 cursor、錯型或與 cursor 不一致的 `content_truncated`、內容標示截斷卻沒有續讀 cursor，或第 16 頁仍未找到預期文字且有下一 cursor，都會 fail closed 並停止該步；已在第 16 頁找到預期文字時可完成該步。若舊回應提供 cursor 但沒有 `content_truncated`，仍會驗證 cursor 格式並續讀。過期 cursor、MCP error 或無效 snapshot 也會停止，不會重送 mutation。

`WorkflowStep.wait_for_text(..., present=True)` 預設沿用既有語意：唯讀掃描看到預期文字就以 `state="observed"` 完成，否則繼續輪詢。指定 `present=False` 時，看到文字會繼續輪詢；只有一輪完整、有效、身分相符且（需要時）已走完 cursor 分頁的掃描確認文字不存在，才以 `state="observed"` 完成。逾時、取消、頁數上限、截斷／錯誤內容、格式錯誤／重複／過期 cursor、MCP error 或 transport error 都會停止，不能被當作文字不存在。`StepEvidence.observed` 保留最近一次有效的 presence observation：只要經驗證的內容頁找到文字就記 `true`；只有完整掃完必要 cursor 頁且沒有找到文字才記 `false`；失敗或不完整掃描不會把它改成 false。成功等待消失時為 `false`，若 timeout 時文字仍在則為 `true`。JSON schema v1 的 `present` 僅適用 `wait_for_text` 和 `wait_for_locator`；舊定義缺少欄位時都按 `true` 載入，匯出省略 `true`、只在 `false` 時序列化，其他 step kind 不接受此欄且值必須是 exact bool。`readback_text` 仍是一次性讀回驗證，不接受 `present`。文字只在 runner 記憶體內比對；頁面文字和 cursor 都不會寫入結果或 timeline。欄位值不會由 `mac_browser_snapshot` 提供，因此讀回只能確認可見正文中的預期文字，不能讀取或聲稱驗證輸入欄位的值。

`WorkflowStep.wait_for_snapshot_change(step_id, timeout_ms=..., poll_interval_ms=..., include_diff=False)` 以唯讀 snapshot 比較同一 browser/tab 的完整 DOM control list。第一份有效 snapshot 是 baseline；比較時只在記憶體內使用控制項的 `role`、`text`、`tag`、`type`、`disabled`、`checked`，以及 file input 選填的 exact boolean `file_selected`；每次更新的 `ref` 不參與比較。`file_selected` 只表示 file list 是否非空，不會讀取或輸出檔案資料；舊版快照可省略，若出現則只接受 `input[type=file]` 上的 bool。這個布林值的 true／false 轉換會形成狀態變化。新狀態必須連續兩次相同才以 `state="observed"` 完成；若變化後回到 baseline，立即以固定 `state_cycle` 停止。最多觀察 64 次；未穩定、逾時或達上限會停止，不派送 mutation。截斷、身份不符、結構欄位錯誤、transport error 或取消也 fail closed。後續 action 仍獨立取得新 snapshot 和 ref。預設輸出只含固定狀態、`observed` 布林值和 `observation_count`；count 僅計有效完整 snapshot，起始為 0。呼叫端設 `include_diff=True` 後，只有變更狀態穩定、兩份快照通過本機 diff helper 驗證且確有 added／removed 控制項時，result 才額外含 `snapshot_diff`，其清單只列安全控制項欄位，其中 file input 可包含 `file_selected` 布林值；單純 ref 或順序變化不附空差異，cycle、錯誤或其他停止結果不附 diff。snapshot 本文、ref、hash、URL、title、browser/tab ID、未變項目與 diff 都不進 operation timeline。JSON schema v1 舊定義缺少 `include_diff` 時按 `False` 載入；匯出省略 `False`、只序列化 `True`，且此欄只接受此 step 的 exact bool。timeout、poll interval 與輪詢範圍維持原值（25–1000 毫秒）。

隱私提醒：`snapshot_diff` 雖只回傳固定 allowlist 欄位且不會進 timeline，其中的 `text` 是頁面可見文字，可能包含敏感內容。`include_diff=True` 會把變動控制項文字提供給呼叫端；只有在這些文字適合提供給該呼叫端時才啟用。

## 本機完整快照差異 helper

`clients/maccontrol_browser_snapshot_diff.py` 提供純本機函式 `diff_browser_snapshots(before, after)`。傳入兩份 `mac_browser_snapshot` 的 `structuredContent`，且呼叫時省略 `include_content` 或設為 `false`。兩份輸入都必須符合完整欄位及項目 allowlist、已連線、未忙碌、沒有作用中的 bridge owner 或使用者接手要求，且控制項清單未截斷、每份最多 100 項；選填 `file_selected` 只接受 file input 上的 exact bool，舊版快照可省略。其他欄位（包括正文 `content`）、未知欄位、錯型及格式不完整的項目都會以固定錯誤拒絕，不回顯輸入資料。

兩份快照必須具有相同 browser、tab ID，以及完全相同的 server 回傳 `url` 字串。server 會遮蔽 URL 的 query string 與 fragment，因此 helper 只比對可取得的遮蔽後 URL；兩個完整 URL 若只在 query 或 fragment 不同，從此欄位無法辨別。不得把這項比較視為完整 URL 身分證明。比較時只使用控制項的 `role`、`text`、`tag`、`type`、`disabled`、`checked`、`file_selected` 多重集合；`ref` 只做輸入格式驗證，不參與比較，也不會輸出。結果僅列新增和移除的上述安全欄位；語意欄位改變會表示為移除舊項並新增新項，未變項目、排序差異和 refs 變更不會列入結果。函式不呼叫瀏覽器、不派送動作、不修改輸入，亦不輸出 title、message、browser、tab ID、URL、hash 或欄位值。

## 停止與輸出

runner 回傳每個 step 的最後狀態，以及 `last_confirmed_step_id`。頂層 `state: "completed"` 只表示定義中的步驟都已執行完；若最後一步是 mutation，step 仍可能是 `dispatched_unverified`，且不會更新 `last_confirmed_step_id`。這不代表頁面效果已確認。結果只保留流程／step 識別字、狀態、命中數、可用時的 `delivered`／`verified` 布林值和 `observed`，以及 snapshot-change wait 的 `observation_count`；檔案輸入點交接時另可含固定 enum `fallback: "computer_use_visual"`。不包含 locator label、填入值、頁面文字、網址或原始錯誤訊息。`dispatched_unverified` 表示工具確認已送出，但沒有確認頁面效果。

若 `mac_browser_action` 的 `click` 回應同時明確表示 `delivered:false`、`outcome_unknown:false`、`verified:false`，並帶固定 `fallback: "computer_use_visual"`，該 step 會以 `state: "visual_fallback_required"` 停止，結果的 `stop_reason` 也會是 `visual_fallback_required`。這只表示工具在 DOM 派送前拒絕點擊 `input[type=file]` 並提供視覺交接；runner 不會自動重試 click、再取 snapshot、開啟選檔器或送出任何檔案。呼叫端可檢查此固定訊號，再自行判斷是否另開一段 `mac_computer_use` 新截圖流程；每個新畫面只授權一次動作，動作後須檢查回傳畫面。無效或互相矛盾的 fallback 證據會停止為 `outcome_unknown`，不會回報交接 enum。交接不代表已選檔、上傳或驗證接收端。

取消、逾時、bridge／owner 不可用、snapshot 無效、ref 過期、零命中或多重命中都會停止流程。`run(..., cancelled=...)` 接受呼叫端的取消檢查函式，runner 在工具呼叫前後與 polling 間隔檢查；同步 transport 本身必須遵守收到的 `timeout`。async transport 也必須自行遵守每次收到的 `timeout`，配合 task cancellation 並傳出 `CancelledError`；runner 無法強制終止忽略期限或取消的 transport。async runner 也接受相同的取消檢查函式；若呼叫端取消正在等待的 task，runner 會記錄 in-flight transport 的中斷並原樣傳出 `CancelledError`，不會派送下一步。動作或導覽呼叫開始後若 transport timeout、回覆格式錯誤、`delivered:null` 或 `outcome_unknown:true`，該 step 標為 `outcome_unknown`；runner 絕不重送。先用新的 snapshot 檢查頁面，再由 caller 決定後續步驟。取消若發生於 mutation dispatch 後，MCP server 也可能抑制結果；此時 caller 應先重新觀察，不能盲目重試。

## 範圍

`wait_for_snapshot_change` 的每次 snapshot transport outcome 只記固定 `step_kind=wait_for_snapshot_change` enum。即使啟用 `include_diff`，Timeline 也不保存 semantic signature、diff、文字、ref 或 observation count。

選用的 `OperationTimeline` 只記錄每次 browser transport 呼叫的固定 `browser_dom` 路徑、snapshot/action 類型、固定 step/action enum（導覽只記 `step_kind=navigate`／`action=navigate`；定位與 snapshot-change 等待只記各自固定 wait step enum 的 snapshot outcome）、耗時，以及 transport `transport_returned`／`transport_raised` 狀態。只有 transport 拋錯時才加上固定 `failure_kind`：`timeout`、`transport_error` 或 `interrupted`；MCP 回傳 `isError` 仍是 `transport_returned`。這些狀態只描述本機 transport 的呼叫結果，不代表 action 已送達或頁面效果已驗證；workflow 的 `outcome_unknown` 仍維持未知。每筆事件都不含 workflow 名稱、step ID、locator role/label、輸入或預期文字、頁面內容、URL/origin、browser/tab ID、ref、截圖、圖片、OCR 或錯誤字串。

`OperationTimeline` 預設不建立；明確傳給 runner 才會在記憶體內記錄，最多 256 筆。新時間軸的 `to_json()` 輸出 deterministic schema v4 JSON，整份最多 6 MiB；未修改的 v1／v2／v3 timeline 匯入再匯出保留原版本和 legacy v1-prefix marker。它不寫檔。只有 caller 明確呼叫 `attach_redacted_frame()` 並提供既有 event、RGBA bytes 和像素遮罩矩形才會加入 frame；每個 event 最多一張，遮罩在 PNG 編碼前固定填成不透明黑色，timeline 只保留遮罩 PNG。每邊最多 4,096 像素、每 frame 最多 4,000,000 pixels／2 MiB PNG、每 timeline 最多 16 frames／4 MiB、每 frame 需提供 1–64 個矩形。沒有自動擷取或結果掃描。`from_json()` 對重複欄位、未知欄位、錯誤 enum/type、超量事件／frame／JSON、PNG 結構及遮罩像素 fail closed；HTML 是最多 8 MiB 的靜態、無 JavaScript 輸出。`replay()` 只逐筆讀取已消毒的不可變事件，不接受或呼叫 transport，也不連線瀏覽器或送出輸入；`clear()` 清除此物件的事件和 frame。達到紀錄上限或紀錄器發生錯誤時，runner 仍照原有流程執行，不改變呼叫順序、停止條件或重試行為。

```python
exported = timeline.to_json()  # 呼叫端可自行決定是否保留這個字串
offline_copy = OperationTimeline.from_json(exported)
events = tuple(event.as_dict() for event in offline_copy.replay())  # 只檢視，不會重跑 workflow
timeline.clear()
```

這是 caller-owned 的本機 Python helper；已註冊的定義與選用時間軸都只存於記憶體，沒有 MCP batch tool、背景工作、provider SDK、模型迴圈或自動檔案寫入。fake transport 測試使用合成表單，未啟動真實瀏覽器、第三方頁面或 GUI。真實瀏覽器接收端與 provider/model loop acceptance 尚未完成。
