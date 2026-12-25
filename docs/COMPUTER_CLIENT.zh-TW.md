# OpenAI／Claude Computer Use 配接器

`clients/maccontrol_computer.py` 是一個使用 Python 標準函式庫的輸入配接核心。它接收呼叫端已取得的 provider tool call，透過呼叫端注入的同步或非同步 MCP `tools/call` transport 呼叫同一 session 中的 `mac_computer_use`，再把最新的 JPEG 視窗圖整理成該 provider 的 tool result。

Adapter 核心不安裝或匯入 OpenAI／Anthropic SDK、不讀取 API key，也不呼叫外部模型 API。呼叫端負責建立 MCP session、管理模型憑證和 provider 對話。另有可選的 SDK-free OpenAI Responses 與 Anthropic Messages loop core，使用呼叫端提供的 callback；它們不管理 session、憑證或 provider SDK。

## 使用方式

transport 必須已綁定一個初始化完成的 MCP session，接受 `(tool_name, arguments, timeout=seconds)`，並回傳 MCP tools/call 的 mapping 結果，其中包含 `structuredContent` 與 `content` 圖片區塊。同步 adapter 使用一般 callable；async adapter 使用能 await 的 callable，介面都不建立 session，也不接管背景工作。

```python
from clients.maccontrol_computer import OpenAIComputerAdapter
from clients.maccontrol_operation_timeline import OperationTimeline

timeline = OperationTimeline()  # 選用；只保存在記憶體
adapter = OpenAIComputerAdapter(
    caller_bound_tools_call,
    app="Safari",
    window_id=None,          # 可選；若已知目標視窗，請明確傳入 ID
    full_resolution=False,  # MacControl 的預設視窗像素模式
    timeout=60.0,
    timeline=timeline,
)

# 可交單一 action，或最多 16 個有序 action 的 Responses API computer_call。
result = adapter.handle_call(computer_call)
send_to_same_provider_conversation(result.provider_output)
inspect_locally(result.mcp_evidence)
print(timeline.to_json())  # 選擇性匯出消毒後的結構化事件
```

Anthropic 使用 `AnthropicComputerAdapter`。把 `toolset_definition()` 放進 provider 的 `tools`；呼叫端自行設定 provider 的 tool choice 與平行呼叫政策。若回應包含多個 `computer` `tool_use`，adapter 會依 content 順序處理最多 16 個並回傳一個對應的 `tool_result`。

```python
from clients.maccontrol_computer import AnthropicComputerAdapter

adapter = AnthropicComputerAdapter(caller_bound_tools_call, app="Safari")
tool_definition = adapter.toolset_definition()
result = adapter.handle_response(anthropic_message)
send_to_same_provider_conversation(result.provider_output)
```

Async transport 可使用 `AsyncOpenAIComputerAdapter` 或 `AsyncAnthropicComputerAdapter`。它們接受與同步 adapter 相同的 provider call/message shape，也回傳相同的 `DispatchResult` 格式；呼叫端需 await 每次處理：

```python
from clients.maccontrol_computer import AsyncOpenAIComputerAdapter

adapter = AsyncOpenAIComputerAdapter(caller_async_tools_call, app="Safari")
result = await adapter.handle_call(computer_call)
send_to_same_provider_conversation(result.provider_output)
```

Anthropic 使用 `await adapter.handle_response(message)`。兩個 async adapter 都不引入 SDK、不建立 MCP session、不呼叫 provider API，也不處理 provider 對話 loop。

## 有界 OpenAI Responses loop core

`clients/maccontrol_openai_loop.py` 提供同步 `run_openai_responses_loop(...)` 和 async `run_openai_responses_loop_async(...)`。呼叫端傳入自己的 `create_response(request_mapping)` callback、已設定的 OpenAI adapter 和初始 request mapping；callback 可自行使用 SDK，但本機 loop core 不匯入或安裝 SDK，也不持有 API key。

呼叫端若已建立官方 Python SDK client，可選用 `clients/maccontrol_provider_sdk.py` 的 `make_openai_responses_callback(client)` 或 `make_async_openai_responses_callback(client)`。它們只呼叫 `client.responses.create(**request)`，不建立 client、不讀取憑證，也不在建立 wrapper 時發出請求；request 欄位和值以 keyword arguments 原樣傳入。Mapping response 會原樣回傳；官方 SDK response object 則透過 `model_dump()` 或 `to_dict()` 轉成 loop 接受的 mapping。原始 SDK 例外與 async cancellation 直接傳給呼叫端。Anthropic 對應使用 `make_anthropic_messages_callback(client)` 或 `make_async_anthropic_messages_callback(client)`，呼叫 `client.messages.create(**request)`。

```python
from clients.maccontrol_provider_sdk import make_openai_responses_callback
from clients.maccontrol_openai_loop import run_openai_responses_loop

create_response = make_openai_responses_callback(caller_created_openai_client)
result = run_openai_responses_loop(create_response, adapter, initial_request)
```

Loop 逐一讀取 Responses `output`。只有一個 `computer_call` 時才交給 adapter，並以該回應的 `id` 作為下一次 `previous_response_id`，把 adapter 回傳且 `call_id` 相符的 `computer_call_output` 放進下一次 `input`。初始 request 的 `model`、`tools`、`instructions` 等欄位會保留；續接時移除 `conversation`，避免和 `previous_response_id` 同時送出。每個回應若有多個 `computer_call`、其他工具呼叫、缺少有效 response ID、狀態未完成或輸出結構錯誤，loop 會在該回應的任何電腦動作派送前停止，並丟出不帶呼叫 ID／payload 的錯誤。

預設最多呼叫模型 8 輪、最多處理 8 個 computer call；呼叫端可調低或提高到硬上限 16。若目前回應要求的動作無法在上限內再送回模型，loop 會回傳 `completed=false` 和固定 `stop_reason`，不派送該動作，也不暴露未處理回應或呼叫 ID。完成時則回傳 `completed=true` 與 `final_response`。Provider callback 錯誤、取消、格式錯誤或 adapter 錯誤均不重試；先前已有 computer call 時會作廢 adapter screenshot token，再原樣拋出錯誤。

離線 `tests/test_maccontrol_openai_loop.py` 使用 fake Responses callback 和 fake MCP transport，涵蓋同步／非同步初始 request、截圖到動作再到最終回應、續接與 call ID 配對、格式錯誤、多個／不支援呼叫、有界停止、callback 失敗、adapter 失敗與取消。新增的 `tests/test_maccontrol_provider_sdk.py` 以 fake client 驗證 wrapper 建立時不發請求、kwargs 傳遞、SDK response object 正規化、例外身分保留、async cancellation 與無效 client surface 拒絕。離線測試不匯入 provider SDK、不連 API／網路、不操作 GUI。真實 SDK 安裝／互通、provider／模型／API 相容性及實機驗收仍為 **NOT RUN**。

## 有界 Anthropic Messages loop core

`clients/maccontrol_anthropic_loop.py` 提供同步 `run_anthropic_messages_loop(...)` 和 async `run_anthropic_messages_loop_async(...)`。呼叫端注入自己的 `create_message(request_mapping)` callback、已設定的 Anthropic adapter 和初始 Messages request；核心不安裝或匯入 Anthropic SDK、不建立 MCP session、不讀取 API key，也不呼叫外部 API。

只有 `stop_reason="tool_use"` 且所有 tool-use block 都是 `toolset_name="computer"` 時才會呼叫 adapter。所有 ID 必須非空，且在整個 loop 中不重複；`server_tool_use`、其他 toolset 的 `tool_use`、錯誤 stop reason 或格式不符都在該回應的任何電腦動作派送前停止。Adapter 回傳的結果須逐一依序匹配 `tool_use_id`、`type="tool_result"` 與 `toolset_name="computer"`。續接會保留其他 request options，依序把 assistant 的 `content` 和包含所有 matched tool result 的 user message 附加至新 `messages`；初始 request 和訊息清單不會由 loop 修改。

預設最多 8 個模型回合、16 個 computer blocks；硬上限分別為 16 與 32。若目前批次超過剩餘 block 上限，或沒有可將結果送回模型的回合，整批都不派送，回傳 `completed=false` 及固定 `stop_reason`，不暴露未處理的 tool ID／payload。其他 provider stop reason 會結束 loop 並回傳 `completed=true` 與 `final_response`；這只表示 loop 收到正常 stop，不代表任務效果已驗證。Callback／adapter 錯誤和 async cancellation 不重試；若前面已有 computer blocks，會作廢 screenshot token 並原樣拋出。

離線 `tests/test_maccontrol_anthropic_loop.py` 使用 fake Messages callback 和 fake MCP transport，涵蓋同步／非同步批次續接、ID/type/toolset 配對、格式錯誤、混合工具、跨回合 ID 重複、有界停止、callback／adapter 失敗及取消；前述 optional SDK callback 另有 sync／async fake-client 測試。測試不匯入 provider SDK、不連 API／網路、不操作 GUI。真實 SDK 安裝／互通、provider／API 相容性與實機驗收仍為 **NOT RUN**。

## 本機 MCP stdio session

`clients/maccontrol_mcp_session.py` 提供標準函式庫的 `MacControlMCPSession` 與 `AsyncMacControlMCPSession`。它們接收本機 server 的 argv，以 `shell=False` 建立自己管理的子程序，完成 MCP `initialize`／`notifications/initialized`，並將 session 本身作為序列化的 `tools/call` transport；可直接交給上述 sync／async adapter 或 loop。它不接受 remote endpoint、不載入 SDK、不取得憑證，也不另外建立 MCP client。

```python
from clients.maccontrol_computer import OpenAIComputerAdapter
from clients.maccontrol_mcp_session import MacControlMCPSession

with MacControlMCPSession(["/absolute/path/to/local-mcp-server", "--stdio"]) as transport:
    adapter = OpenAIComputerAdapter(transport, app="Safari")
    result = adapter.handle_call(computer_call)
```

Async 版本以 `async with AsyncMacControlMCPSession(argv) as transport` 管理生命週期，並傳給 `AsyncOpenAIComputerAdapter` 或 `AsyncAnthropicComputerAdapter`。兩種 session 都只允許單一 in-flight request，檢查 JSON-RPC response ID、UTF-8、JSON object/result 與 newline frame；預設 frame 上限 32 MiB（最大可設 64 MiB），足以承載 adapter 目前最多 20 MiB 圖片的 base64 回應。Startup 與每次操作都有期限；timeout、取消、子程序提前退出或協定錯誤都不重試，會盡力送出取消通知並 poison session，後續呼叫 fail closed。錯誤訊息不包含 argv、stderr、stdout、prompt 或 tool arguments；stderr 直接導向 `/dev/null`。結束 context 時先關閉 stdin 傳送 EOF，再於有限時間內 terminate／kill 由該 session 建立的程序。

兩種 session 都可用 `on_question` 在自己的介面顯示 MacControl 的授權詢問。有提供時才會向 server 宣告支援；沒有提供時，行為與先前相同，由 MacControl.app 開啟視窗。

```python
from clients.maccontrol_mcp_session import MacControlMCPSession, MCPQuestion

def ask(question: MCPQuestion) -> str | None:
    # 原樣顯示 question.message 與 question.choices，回傳使用者選的文字；關閉時回傳 None。
    return my_dialog(question.message, question.choices)

with MacControlMCPSession([helper_path], on_question=ask) as session:
    session("mac_find", {"app": "Calculator", "role": "AXButton"})
```

選項文字會隨系統語言改變，不可寫死。等待回答的時間不計入操作逾時。Async 版本的 `on_question` 是 coroutine function；server 收回詢問時會取消它，介面應隨之關閉。同步版本在使用者回答前無法得知詢問已收回。必須由人回答，不可交給模型或自動允許。`clients/maccontrol_ask_cli.py` 是可直接執行的終端機範例，從 `/dev/tty` 讀取回答，因此透過標準輸入送文字的代理無法代答。`tests/test_maccontrol_client_questions.py` 以合成 server 與實際 Helper 驗證；真人在終端機回答與「允許」後的實際操作仍為 **NOT RUN**。

離線 `tests/test_maccontrol_mcp_session.py` 只啟動 repository 內的合成 stdio 子程序，測試 sync／async handshake、連續呼叫、結果與錯誤映射、correlation、frame 上限、timeout／取消、提前退出及 cleanup。這只驗證本機 session manager contract；實際 MacControl server 子程序、GUI 與 provider SDK/API 相容性仍為 **NOT RUN／KNOWN ISSUE**，不可視為第 19 項完整驗收。

如果其他程式碼透過同一 MCP session 呼叫 `mac_computer_use`，先呼叫 `adapter.invalidate()`。若 MCP transport timeout、回應無法驗證或 session 狀態不明，adapter 會丟棄本機 token；先取得新截圖、檢查畫面，再交下一個視覺輸入。它不會自動重試。`invalidate()` 只作廢截圖 token，不會解除已固定的 PID／window ID／bundle ID；要換 App 或視窗，請建立新的 adapter instance。

## 證據與截圖 token

- 第一次呼叫需先送一個 provider `screenshot` action。後續視覺輸入只能使用 adapter 剛收到的 MacControl `screenshot_id`；ID 在 adapter 內管理，不會出現在 provider output 或 `mcp_evidence`。
- 每個 MacControl 輸入與 Anthropic `zoom` 都在 transport 呼叫前消耗本機 token。成功輸入或 zoom 會收到新的完整視窗 token；timeout、協定錯誤、stale ID、未確認或無法驗證的回應都不會重放舊動作。
- adapter 固定要求 `background: true`、`mode: "background_window"`、`coordinate_space: "image_pixels_top_left"`，並固定 PID／window ID／bundle ID 目標。座標必須是最新回傳影像中的整數像素，並落在該圖寬高內。它不支援全桌面或未縮放的桌面座標。
- MacControl 截圖回應必須是 `keyboard_ready=false`、`event_posted=false`、`delivered=false`、`verified=false`。只有 MacControl 回傳 `keyboard_ready=true` 時，adapter 才送 `type` 或 `key`；該狀態須來自同一目標視窗的 click／double click 後圖像。右鍵與拖曳會關閉此狀態；Enter、Return、Tab、Escape 也會關閉。
- `zoom` 同樣是唯讀觀察，回應必須是 `event_posted=false`、`delivered=false`、`verified=false`，並保留既有 `keyboard_ready`。MCP 的 `width`／`height` 與新 screenshot token 綁定完整視窗座標空間；`image_width`／`image_height` 描述回傳的 crop JPEG，adapter 會分開驗證，不以 crop 尺寸改變後續座標。
- 輸入成功回應必須保留 `event_posted=true`、`delivered="unknown"`、`verified=false`。這只表示事件已嘗試張貼，不表示 App 已接收或畫面效果已驗證。`mcp_evidence` 保留原始結構化證據但去除 `screenshot_id`；provider output 只包含 provider 協定要求的圖片，沒有 MCP metadata。
- 截圖 JPEG 只在記憶體中轉交 provider output，不寫入檔案或記錄。若呼叫端把圖片送給遠端模型服務，圖片仍會離開本機；這由呼叫端的 provider 流程決定。
- Claude 目前 computer toolset 的上限是最長邊 2,576 px、影像視覺 token 4,784。一般完整視窗截圖不會在 adapter 端縮圖或換算座標；`zoom` 則由 MacControl 將 native-pixel crop 等比例縮到不超過原完整視窗截圖的寬高及 Anthropic 上限，不會放大 crop，並以同一 capture 重建維持原座標尺寸的完整視窗 token。若 crop、重取視窗或幾何驗證超限／失敗，會 fail closed 且不發新 ID。

## 支援的動作

OpenAI Responses 的 `actions` 可包含 1–16 個有序項目。批次在任何 MCP 呼叫前會完整驗證 action 欄位、修飾鍵、座標與當前截圖範圍；空清單、超過 16 項、無效的後續項目，以及批次中出現的 `screenshot` 都會整批拒絕並保留目前 token。有效批次逐項呼叫 MacControl，每次使用上一項成功回傳的新 token；`wait` 仍是固定 2 秒本機等待後取得新截圖。provider 只收到最後一張截圖，不會收到中間畫面。若執行中失敗，會停止後續 action、不重試，並回報失敗的 1-based index 與先前完成 transport 的項目數；已完成項目的 UI 效果仍未驗證，partial batch 會作廢 token。若回傳截圖尺寸改變而批次尚有座標項目，會在下一項派送前停止並要求 caller 重新觀察。

Anthropic `computer` `tool_use` 同樣支援最多 16 個有序項目，且維持單一 `tool_use` 的既有輸出格式。批次 ID、動作名稱與每項輸入會在任何 MCP dispatch 前完整驗證；無效／重複／已使用的 ID、無效的後續動作、超限數量，以及非最後一項的 `screenshot`／`zoom` observation 都會整批拒絕，回傳可匹配的 error `tool_result`，並保留目前 token。有效批次逐項使用前一項成功回傳的新 token，並在每次派送前依最新 `keyboard_ready` 與截圖尺寸重新驗證；若剩餘座標項目面臨不同截圖尺寸，會在下一次座標派送前停止、作廢 token 並要求新 observation。只有最後一項成功結果附圖片；若中途失敗，最後一個成功結果會補上最近的截圖供檢查。失敗項目標記 `is_error: true`；所有後續項目使用固定文字 `Not executed: an earlier computer action in this turn failed.`。不重試；已完成項目的 UI 效果仍未驗證。

Anthropic 單次呼叫的 `mcp_evidence` shape 維持既有結構；批次改用 `{batch, transport_evidence}` 聚合 shape。`batch` 只含 action 數、已完成 action 數、失敗項目 index、unknown flag 與 prevalidation flag；`transport_evidence` 只含成功回傳且通過 adapter 驗證的固定 action、圖像尺寸、`keyboard_ready`、`event_posted`、`delivered`、`verified` 與 `foreground_changed`。這些摘要不含 provider ID、App／視窗 ID、座標、輸入、回應本文或原始例外；timeline 則照常記錄每次實際 transport，包括 transport 例外。

| Provider | 支援的 action | MacControl 對應與限制 |
| --- | --- | --- |
| OpenAI Responses | `screenshot` | 回傳 `computer_call_output`，含 `computer_screenshot` type 與 JPEG data URL；不附加未定義欄位。 |
| OpenAI Responses | `wait` | 僅接受 `{type: "wait"}`。client 固定本機等待 2 秒，先作廢舊 screenshot token，再只呼叫一次 `mac_computer_use action=screenshot`；不送輸入。回傳新 `computer_call_output`，timeline 只記 transport 的 `screenshot`。 |
| OpenAI Responses | `click`（left/right/wheel）、`double_click` | 僅支援明確整數像素座標。三種 click button 與 double click 都可選 `keys` 修飾鍵陣列；接受 `ctrl`/`control`、`shift`、`alt`/`option`、`meta`/`cmd`/`command`（不分大小寫），分別映射到 Mac `ctrl`、`shift`、`alt`、`cmd`。wheel click 映射為 MacControl `middle_click`，right click 映射為 `right_click`；只接受修飾鍵，不接受普通按鍵或重複別名。省略、null 或空陣列維持不帶 modifiers。 |
| OpenAI Responses | `drag` | `path` 必須含 2–34 個只有整數 `x`／`y` 的座標物件；第一點和最後一點作為起點／終點，中間最多 32 點映射 MacControl `path`，每點都需在最新截圖範圍內。可選 `keys` 只接受既有 OpenAI 修飾鍵 alias，並映射 MacControl `modifiers`。 |
| OpenAI Responses | `move` | 必須提供截圖像素整數 `x`／`y` 並在最新截圖範圍內。`keys` 只接受省略、null 或空陣列；MacControl move 不支援修飾鍵。映射為一次背景 `mouseMoved` 動作。 |
| OpenAI Responses | `scroll` | 需要 x/y、`scroll_x` 和 `scroll_y`；採官方 integration recipe 的 `max(1, abs(round(delta / 100)))`，ties-to-even，並反轉水平／垂直符號以符合 MacControl 的 positive-left/up 線數。可選 `keys` 僅接受 `ctrl`／`control`、`shift`、`alt`／`option`、`meta`／`cmd`／`command`，映射到 MacControl `modifiers`；省略、null 或空陣列不帶修飾鍵。 |
| OpenAI Responses | `type`、`keypress` | `type` 為 1–2,000 字元；`keypress` 限一個 MacControl 支援的字元或命名鍵，可含唯一的 `cmd`、`shift`、`alt`、`ctrl` 對應修飾鍵。 |
| Anthropic `computer_toolset_20260801` | `screenshot` | 回傳匹配 `tool_use_id`、`toolset_name: "computer"` 的 `tool_result`，附 JPEG image block。文字明示圖片只涵蓋所選 App 視窗，座標原點在圖片左上。 |
| Anthropic `computer_toolset_20260801` | `zoom` | 僅接受 `region: [x0, y0, x1, y1]` 四個 exact integer，使用目前完整視窗截圖的 half-open pixel rectangle；`x1`／`y1` 可等於右／下邊界。只讀、不送 mouse／keyboard／AX。MacControl 以同一 exact background window 的 native-resolution capture 產生 crop，並回傳 crop JPEG；新的 screenshot token 仍是完整視窗、保留先前 token 尺寸與 `full_resolution` 模式，`width`／`height` 是座標大小，`image_width`／`image_height` 是 crop JPEG 大小。Crop 只等比例縮小，不會超過原完整圖尺寸或 Anthropic image 上限；下游座標仍相對原完整圖。 |
| Anthropic `computer_toolset_20260801` | `left_click`、`right_click`、`middle_click`、`double_click`、`triple_click` | 必須提供明確整數 `coordinate`。`left_click`、`middle_click`、`double_click`、`triple_click` 可選 `text` chord，僅支援 `shift`、`ctrl`、`alt`、`super`，其中 `super` 映射為 Mac `cmd`；右鍵 click 不接受非空 chord。`middle_click` 映射為 MacControl 截圖綁定的中心按鈕事件；`triple_click` 以三組左鍵 down/up 事件送出，click state 依序為 1、2、3，三組沿用相同 modifiers。 |
| Anthropic `computer_toolset_20260801` | `left_mouse_down`、`left_mouse_up` | 只接受空 object。Down 需要同一 adapter instance 先成功執行過 `mouse_move`，以該座標作虛擬游標起點；down 和後續最多 33 個 `mouse_move` 點都只暫存在記憶體、不呼叫 MCP。配對 up 時才以最新 screenshot token 派送一次完整 click（沒有位移）或 drag（最多 32 個中間 waypoint）。逾時、取消、錯誤、未知／不相容動作或 screenshot／目標／尺寸變更會清除手勢並 fail closed，不送部分輸入。 |
| Anthropic `computer_toolset_20260801` | `mouse_move` | 必須提供 `coordinate: [x, y]` 的兩個整數截圖像素座標；兩個座標均須在最新 MacControl 視窗截圖範圍內。沒有待完成手勢時，映射成一次 `mac_computer_use action=move`，並只把座標綁到該次回應的新 screenshot token 作為虛擬游標；手勢期間則只暫存座標、不派送。兩種情形都不接受額外欄位或 modifiers。 |
| Anthropic `computer_toolset_20260801` | `left_click_drag` | 必須提供 `start_coordinate` 與 `coordinate` 兩個截圖像素整數點，可選 `text` chord（僅支援 `shift`、`ctrl`、`alt`、`super`，`super` 映射為 Mac `cmd`）；起點映射 MacControl drag 的 `x`／`y`，終點映射 `to_x`／`to_y`。兩點都必須落在目前截圖範圍內。 |
| Anthropic `computer_toolset_20260801` | `scroll` | 必須提供明確整數 `coordinate`、方向與 1–20 的整數 `scroll_amount`；仍不接受省略座標。可選 `text` modifier chord 僅支援 `shift`、`ctrl`、`alt`、`super`，其中 `super` 映射 Mac `cmd`；省略或空值維持無 modifiers。 |
| Anthropic `computer_toolset_20260801` | `wait` | 僅接受有限數字 `duration`（秒），範圍 0–300，不接受額外欄位。Adapter 在本機等待後只派送一次唯讀 `screenshot`，並回傳該新圖；等待前會作廢舊 screenshot token。Async adapter 的等待可由 task cancellation 中止。timeline 只記實際 screenshot transport。 |
| Anthropic `computer_toolset_20260801` | `type`、`key` | `type` 為 1–2,000 字元；`key` 支援一個 key/chord，`repeat` 可省略或為 exact integer 1–100（預設 1）。省略或 1 不加 MacControl 欄位；大於 1 時以一次 `mac_computer_use action=key` 傳入 `repeat`。 |
| Anthropic `computer_toolset_20260801` | `hold_key` | `text` 支援一個 key 與唯一 modifier chord；`duration` 必須是 0.001–1 秒、可精確換成整數毫秒的有限數字。映射為一次 `mac_computer_use action=key` 並使用 `hold_ms`；按住期間以不超過 25 ms 的間隔重新驗證安全狀態，取消或驗證失敗時 best-effort 放開已按下的鍵。Anthropic 規格允許到 300 秒，但 MacControl 原生上限為 1,000 ms；超出此範圍會在派送前拒絕，沒有延長按住或分段重送。 |

Claude toolset 的 `cursor_position` 仍由 `toolset_definition()` 以 `{"enabled": false}` 明確停用，因為實體游標位置不能當成背景視窗截圖座標。Anthropic 分段 down/up 僅在同一 adapter instance 內保留固定 5 秒的記憶體狀態；虛擬游標只來自成功 `mouse_move`，手勢座標不進 timeline、MCP evidence 或持久化資料。Anthropic `hold_key` 不支援超過 MacControl 1,000 ms 原生上限的 duration；zoom 的 bool／float／反向／空／越界或多餘區域欄位，其他 unsupported member、未知／重複／非修飾鍵 chord、OpenAI 不支援的 click button、缺少／格式錯誤／非空的 OpenAI `pending_safety_checks`、不完整 provider call、空／超限／含中途 screenshot 的 OpenAI batch，以及 batch 中任何預驗證失敗都在 MCP dispatch 前拒絕。OpenAI `keys` 與 Anthropic `text` 若省略或為空，維持不加 modifier 的既有行為。

OpenAI action 中其他 click buttons，以及上表未明列支援 modifier 的動作仍不支援。OpenAI `drag` 使用 `path` 座標物件陣列；Anthropic `left_click_drag` 則使用 `start_coordinate`／`coordinate` pair，兩者分別嚴格映射到 MacControl 起點、終點和最多 32 個中間 waypoint。Anthropic 工具規格描述完整顯示器，而 MacControl adapter 僅能提供並操作一個指定 App 視窗，不能視為完整 Anthropic 桌面環境。

## 錯誤處理

- MacControl 明確回報沒有送出（`delivered` 為 `false`，且錯誤代碼已知）時，單一動作與批次錯誤都會說明「沒有送出」，並以 `refusal_code` 與固定文字說明原因，例如 `PERMISSION_DENIED`；`outcome_unknown` 為 `False`。伺服器的原始訊息不會轉出。其他無法確認的失敗，輸入仍視為可能已送出。兩種情況都不會自動重試，也都要先取新截圖。
- 單 action Python 呼叫遇到 timeout 或 MCP 錯誤時會拋 `MCPDispatchError`，其中 `outcome_unknown` 區分截圖觀察和可能已送出的輸入。OpenAI 批次會用 `OpenAIComputerBatchError` 提供失敗 index、已完成項數和 unknown／timeout 狀態，不帶原始 action／transport 錯誤文字。協定或回應證據不符時會拋 `MCPProtocolError`；若視覺輸入可能已張貼，錯誤文字會要求不要重送並先取新截圖。
- Anthropic tool call 以 `tool_result` 和 `is_error: true` 回報拒絕／失敗。若輸入已送出、回覆未知或圖片無法提供，錯誤文字會明示可能已張貼、效果未確認、禁止直接重送，且應先擷取新圖。
- 單一動作或批次 action 錯誤都不會自動重試。OpenAI 批次失敗時會停止後續項目；若已有項目完成，token 會作廢，錯誤只回報索引、完成數與 unknown 狀態，不包含原始 action 或例外文字。Anthropic 批次 prevalidation 失敗時不 dispatch 並保留 token；執行期錯誤停止後續項目、將後續 call 標成未執行，且不包含原始 action 或例外文字。若錯誤發生於 transport 呼叫中，該次 one-use token 已消耗；如果是在派送前的 readiness gate 停止，剛取得的截圖仍可由 caller 使用。

## 選用的本機操作時間軸

`OpenAIComputerAdapter`、`AnthropicComputerAdapter` 和兩個 async counterpart 都接受 `timeline=OperationTimeline()`；省略時不記錄。Adapter 每次實際呼叫 transport 後，只記固定 `computer_use_visual` 路徑、`screenshot`／`zoom`／`click`／`double_click`／`right_click`／`middle_click`／`drag`／`move`／`scroll`／`type`／`key` enum、耗時毫秒，以及 `transport_returned` 或 `transport_raised`。直接呼叫原生 `mac_computer_use` 時，timeline wrapper 只查看頂層 `action` 值；僅在它是既有固定 computer-use enum（包括 `wait_region`）時，才以 `computer_use_visual` 路徑記錄該 enum。缺少／格式錯誤／未知 action 仍原樣透傳一次、不記錄。事件不含 ROI、OCR 文字、`include_text_diff`、`text_changed`、screenshot ID 或任何其他參數。時間軸 schema v4 保留 v1／v2／v3 嚴格匯入；舊版未修改匯出時保留原 schema 和 legacy v1 prefix marker。只有 transport 拋錯時才記固定 `failure_kind`：`timeout`、`transport_error` 或 `interrupted`。目前 adapter 不支援的動作不會被派送，也不會產生事件。

事件不包含 App／視窗識別、provider call/tool ID、座標、修飾鍵、鍵名、輸入文字、URL、截圖 ID、JPEG／OCR、回應本文、例外類別／文字／物件。原生 MCP wrapper 只會從已允許工具的回傳結果辨認固定 `result_classification`：`tool_reported_error`、`tool_reported_delivery` 或 `no_delivery_evidence`；有明確 delivery 值時另記 `delivered_true`／`delivered_false`／`delivered_unknown`。這些值標示工具回報的內容，不證明實際效果或完成驗證。時間軸只在記憶體保存；呼叫端可自行使用 `to_json()` 匯出，`replay()` 只檢視已消毒事件且不派送任何 transport。未修改的 v1／v2／v3 JSON 匯入後保留原版本與原有欄位；新增事件或 frame 時升級至 v4。記錄器已滿或記錄過程拋錯時會略過該筆，adapter 的 dispatch、token 消耗、錯誤處理及回傳圖片維持原有行為。此選項不會額外呼叫 provider API 或增加桌面輸入。

只有 caller 明確呼叫 `OperationTimeline.attach_redacted_frame(...)` 才會加入 frame；caller 必須提供既有 event sequence、RGBA bytes、寬高和以像素表示的 `(x, y, width, height)` 遮罩矩形，每個 event 最多關聯一張 frame，且每 frame 必須提供 1–64 個矩形。每個矩形在 PNG 編碼前固定填成不透明黑色。程式不自動擷取畫面、不掃描工具結果，也不保留 caller 的 raw RGBA buffer；timeline 只保存不可變的 frame review record 與遮罩後 PNG bytes。限制為每邊最多 4,096 像素、每 frame 最多 4,000,000 pixels／2 MiB PNG、每個時間軸最多 16 個 frame／4 MiB PNG。v4 JSON 只匯出 PNG 的 base64、尺寸、event sequence 和矩形；匯入會限制結構及大小、檢查 PNG chunk/checksum/像素形狀，並確認所宣告的矩形在解碼後仍是固定的不透明黑色。HTML 是靜態、無 JavaScript 的檢視頁，只嵌入已驗證 PNG，固定使用 `Redacted screenshot frame` alt 文字。JSON 限 6 MiB、HTML 限 8 MiB，超出即拒絕。這是 caller 管理像素與遮罩的本機合成資料路徑；尚未接上實際 screenshot 擷取或在真實裝置／live source 驗證遮罩位置。

caller 若已有 PNG bytes，也可明確呼叫 `OperationTimeline.attach_redacted_png_frame(...)`。輸入最多 2 MiB，只接受 non-interlaced 8-bit RGB/RGBA PNG，結構限於 `IHDR`、連續 `IDAT`、`IEND`、可丟棄的 `tEXt`，以及至多一個、必須位於 `IDAT` 前的 `sRGB` 和 `eXIf`。`sRGB` 必須恰為一個 byte，rendering intent 為 0–3；`eXIf` 只接受有界 classic TIFF，檢查 chunk CRC、TIFF byte order／目錄／欄位範圍，Orientation tag 必須缺席或為 SHORT/count=1/value=1，其他方向值和 malformed TIFF 都拒絕。`tEXt`、`sRGB`、`eXIf` 都不會保留。其他 ancillary／critical chunks、色彩型別、bit depth、interlace 或壓縮形式都會拒絕。方法先解碼成 bounded RGBA，再使用相同遮罩流程；輸出只保留 canonical、metadata-free PNG，不保留來源 PNG 或 metadata。這也支援 AppKit PNG 常見的 `IHDR,sRGB,eXIf,IDAT,IEND` chunk 順序。

格式邊界：`mac_screenshot_markup` 的 image block 是 PNG；一般 `mac_screenshot` 與 `mac_computer_use` image blocks 是 JPEG。PNG 方法不接受 JPEG，也不會從 MCP response 自動擷取或掃描圖片；caller 必須自行明確提供支援的 PNG bytes。live screenshot source integration、真實畫面遮罩位置和實機隱私仍未完成。

若 caller 已明確選定 MCP `ImageContent` image block，也可呼叫 `OperationTimeline.attach_redacted_mcp_image_block(...)`。此方法接受具備 `type`、`mimeType`、`data` 屬性的 SDK-style 物件，或恰含這三個鍵的 mapping；只接受 `type="image"`、`mimeType="image/png"`，並要求 `data` 是標準、帶 padding 的嚴格 base64。編碼字串上限由 2 MiB PNG 上限推導（最多 2,796,204 個 ASCII 字元），解碼後仍須通過原有受限 PNG parser。呼叫端仍必須自行傳入既有 event sequence 和 1–64 個遮罩矩形；不會搜尋 tool result、挑選其中圖片或忽略遮罩要求。SDK-style 物件上的其他欄位不會讀取或保存；mapping 若多出欄位即拒絕。失敗不會改變時間軸。此 API 仍不接受 JPEG，也不代表已接上 live MCP response 或 screenshot source。

```python
frame = timeline.attach_redacted_frame(
    event_sequence=event.sequence,
    width=image_width,
    height=image_height,
    rgba_pixels=caller_supplied_rgba_bytes,
    mask_rectangles=((left, top, mask_width, mask_height),),
)
```

```python
frame = timeline.attach_redacted_png_frame(
    event.sequence,
    png_bytes=caller_supplied_png_bytes,
    mask_rectangles=((left, top, mask_width, mask_height),),
)
```

```python
frame = timeline.attach_redacted_mcp_image_block(
    event.sequence,
    image_block=caller_selected_image_content,
    mask_rectangles=((left, top, mask_width, mask_height),),
)
```

若 caller 明確要從先前匯出的 JSON 檔案離線檢視，可使用 `clients.maccontrol_operation_timeline_io.import_operation_timeline_json(source)`。source 必須由 caller 提供；helper 以 `O_NOFOLLOW` 開啟 read-only 檔案，若平台沒有此旗標則 fail closed，並以 `O_NONBLOCK` 避免 FIFO 開啟時等待。只接受 regular file，最多讀取 `MAX_JSON_BYTES + 1` bytes，再交給 `OperationTimeline.from_json(bytes)` 做既有嚴格 schema 驗證；symlink、非 regular file、超量、格式錯誤或非 UTF-8 輸入都會拒絕，錯誤不回顯檔案內容。

匯入只回傳新的 in-memory `OperationTimeline`；之後呼叫 `replay()` 仍只是離線讀取事件。helper 不建立 runner／transport、不派送 action、不開啟 HTML 或 browser，也不寫入或刪除任何檔案；沒有自動載入路徑。檔案不會被鎖定，另一個同 UID 程序仍可能在讀取期間修改已開啟的檔案內容；單次匯入只會驗證實際讀到且不超過 byte limit 的 bytes。

```python
from clients.maccontrol_operation_timeline_io import import_operation_timeline_json

offline_timeline = import_operation_timeline_json(caller_selected_json_path)
events = tuple(event.as_dict() for event in offline_timeline.replay())
```

若程式直接呼叫原生 MCP 工具，可用同步包裝器 `NativeMCPTimelineTransport` 包住同一個 caller-owned transport：

```python
from clients.maccontrol_operation_timeline import OperationTimeline
from clients.maccontrol_timeline_transport import NativeMCPTimelineTransport

timeline = OperationTimeline()
native_transport = NativeMCPTimelineTransport(caller_bound_tools_call, timeline)
result = native_transport(tool_name, arguments, timeout=10.0)
```

若 caller 的 MCP session 提供 async tools/call transport，使用 `AsyncNativeMCPTimelineTransport`：

```python
from clients.maccontrol_operation_timeline import OperationTimeline
from clients.maccontrol_timeline_transport import AsyncNativeMCPTimelineTransport

timeline = OperationTimeline()
async_transport = AsyncNativeMCPTimelineTransport(caller_async_tools_call, timeline)
result = await async_transport(tool_name, arguments, timeout=10.0)
```

兩個 native MCP wrapper 都可選擇 `capture_redacted_markup_images=True`，但預設為 `False`。明確啟用且工具名稱為 `mac_screenshot_markup` 時，wrapper 會複製呼叫參數中的非空 `redactions` 清單供該次呼叫使用；只有成功回傳後，才檢查 `structuredContent.width`／`height` 和 response 中唯一的 PNG image block。其他文字區塊的內容和 OCR／候選文字欄位不會被讀取；為計算 image block 數量，wrapper 只檢查各區塊的 `type`。每個遮蔽矩形必須是 MacControl 使用的 0..1 正規化座標，像素範圍向外取整，再交由 `attach_redacted_mcp_image_block(...)` 解碼並以不透明黑色重新遮蔽。PNG 尺寸須與明確回傳的尺寸相符，且沿用既有 base64、PNG、frame 和 timeline 上限。附加只關聯 recorder 為該次呼叫回傳的 event sequence；記錄或附加失敗都不改變原始 MCP 回傳值。沒有有效遮蔽、成功狀態、尺寸或唯一 PNG 時不附加 frame。

```python
native_transport = NativeMCPTimelineTransport(
    caller_bound_tools_call,
    timeline,
    capture_redacted_markup_images=True,
)
```

此選項不會修改或補上呼叫參數。原生 MCP event 仍只包含固定 enum 與狀態；frame record 則依既有 schema 保存遮蔽後 PNG、尺寸和像素遮罩矩形。預設關閉時，wrapper 不檢查 screenshot 的 redactions 參數或 image blocks。這是本機 fixture 驗證的 opt-in 路徑，沒有驗證實際畫面、遮罩位置或實機隱私。

Async wrapper 只 `await` 一次並原樣轉交工具名稱、arguments 物件及 timeout，原樣回傳結果；未知工具也會 await 並透傳，但不記錄事件。取消不會被 shield；收到取消後只做同步 best-effort 記錄，隨即原樣重新拋出。transport 拋出的原例外或取消物件會原樣重新拋出。`asyncio.CancelledError` 和其他非 `Exception` 的 `BaseException` 都只記 `interrupted`。同步 wrapper 維持同步呼叫方式。

包裝器只為固定 allowlist 記錄 `native_mcp` 路徑和工具名稱 enum：`mac_find`／`mac_menu_resolve` 固定標成 `snapshot` + `locate`；`mac_ui_tree`／`mac_screenshot`／`mac_screenshot_markup` 固定標成 `snapshot` + `readback`；`mac_ax_action`、`mac_ax_select_text`、`mac_mouse`、`mac_scroll`、`mac_type_text`、`mac_key` 固定標成 `action` + `action`。對名稱完全相同的 `mac_computer_use`，wrapper 只讀頂層 `action` 欄位；值符合既有 computer-use 固定 enum 時，改記 `computer_use_visual` 路徑與該 action enum（含 `wait_region`），不記入 `native_mcp` 工具清單。缺少、非字串、未知 action 或非 mapping arguments 都只透傳一次、不記錄。其他工具名稱仍原樣轉送但不記錄。wrapper 不查看其他 arguments；對 allowlist 工具的 mapping result，只檢查 exact-bool `isError`：`false` 時可記錄 `structuredContent.delivered` 中的 exact `true`／`false`／`"unknown"`；`true` 時記為 `tool_reported_error`，並且只在單一 text content、UTF-8 不超過 4 KiB、JSON 無重複 key 時讀取 `error.delivered`。其他 response 欄位、錯誤文字、圖片和 exception 詳情都不保存。transport 拋錯時仍只記 `timeout`、`transport_error` 或 `interrupted` 固定分類；MCP `isError` 是正常回傳，與 `transport_raised` 分開。原 transport 收到同一個工具名稱、arguments 物件和 timeout，回傳物件與拋出的例外也保持原樣。這不會加重試或呼叫 provider API；使用時仍由呼叫端決定原工具的參數與操作。

原生 MCP 事件不包含工具參數或回應中的任何值，包括 App／視窗、ID、URL、截圖、OCR、文字、座標、按鍵或修飾鍵。記錄器滿載或拋錯時會略過該筆，不改變 transport 呼叫、回傳或錯誤。此 wrapper 同樣只在記憶體記錄；`replay()` 仍是離線檢視，不會派送 MCP 呼叫。

## 驗證狀態與限制

`python3 -B tests/test_computer_client.py` 使用合成 JPEG marker 與 fake MCP transport，離線檢查 provider 參數和 mouse modifier 映射、Anthropic zoom sync／async 區域驗證、crop 與完整 token 尺寸分離、hold_key key/chord 映射和整數毫秒界線、錯誤 duration 預派送拒絕、唯讀 evidence、失敗／取消時 token 作廢、輸入座標仍限於完整視窗尺寸、錯誤 chord／zoom 欄位在 dispatch 前拒絕、target pinning、OpenAI 與 Anthropic sync／async 1–16 action 批次的 click→type token 更新、空／17 項超限／中途 observation／後續格式錯誤的整批預驗證拒絕、ID 檢查、timeout stop/halt/no retry、keyboard readiness、partial result 的最後成功截圖、尺寸變更時停止座標派送、async cancellation 傳播、provider result shape，以及兩 provider adapter 的 timeline 隱私／記錄器行為。`ComputerUseZoomTests.swift` 覆蓋 half-open pixel mapping、邊界與無效區域、實際 crop 尺寸、Anthropic JPEG 上限與比例。`test_protocol.py` 檢查 MCP schema 的 zoom action、region 和分離的 JPEG 尺寸欄位。這些是離線合成測試；未呼叫 provider API，也未操作真實 GUI 或視窗。`python3 -B tests/test_maccontrol_browser_workflow.py` 覆蓋 browser workflow transport 行為。`python3 -B tests/test_maccontrol_operation_timeline.py` 驗證 v1／v2／v3 byte-stable round-trip、legacy v1 prefix marker、v4 upgrade 和合成 RGBA mask／PNG JSON／HTML import/export、size limits 與 clear；並檢查 computer-use／native MCP enum（含 `wait_region`）、工具回傳結果分類的有限 allowlist 與隱私、HTML 標籤及 replay 不派送。合成像素測試不代表真實截圖來源或實機遮罩驗收；真實 macOS MCP session 的 transport 仍由呼叫端供應，這也沒有完成第 19 項或實機 hold_key／zoom／batch 驗收。

## 官方 schema 來源

- [OpenAI Computer use guide](https://developers.openai.com/api/docs/guides/tools-computer-use)：Responses `computer_call` 的 ordered `actions[]`、`status` 和 `computer_call_output` 圖片回傳。
- [OpenAI Computer use integration recipes](https://developers.openai.com/api/docs/guides/tools-computer-use-integration)：動作按鍵／button 對應、scroll delta 至 wheel click 的 ties-to-even 換算。
- [OpenAI Responses API reference](https://developers.openai.com/api/reference/resources/responses/methods/create)：computer action/output 欄位和 `pending_safety_checks`。
- [Anthropic Computer use tool](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool)：`computer_toolset_20260801` member、tool result、configs、座標及圖片尺寸限制。
