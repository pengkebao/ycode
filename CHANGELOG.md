# Changelog

所有显著变更都会记录在本文件。格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [0.5.20] - 2027-01-02

### 修复

- **TUI 选中复制整体右移一位（屏幕列 vs doc 列坐标系混用）**：真实鼠标拖拽报的是**屏幕列**（SGR `col-1` 转 0-based），transcript frame 行带 `output_pad`（默认 1）左边距；但 `selectionText` 拿这些屏幕列去 slice **原始 doc line**（`refreshDocCache` 存的是 scrollback block 行，**无边距**——padMargin 是 buildTranscript 阶段才加的），于是每次复制都右移一格：选 `eaa5474` 粘出 `aa5474`。高亮路径 `applySelectionToFrame` slice 的是**带边距的 frame**、用屏幕列恰好对——所以选中**看着对、复制错**。修复统一到屏幕列：`selectionText` slice doc line 时 `col -| pad`（clamp ≥0）；`selectDocWord`（双击选词）walk 用补偿列、anchor/focus 存回屏幕列；`osc8LinkAt`（点超链接）同样补偿。实证：新单测喂屏幕列（旧测试喂 doc 列碰巧过、掩盖了 bug），修复前 FAIL（`elected` vs `selected`）；PTY 驱动真实 TUI（ghostty + SGR 鼠标事件）拖拽选 `eaa5474`，OSC 52 剪贴板解码 = `eaa5474`，回退补偿复现 `aa5474`。
- **TUI 图片部分滚出视口后整个消失**：`buildTranscript` 的 crop 搜索找到 placement 并 `cropKitty()` 后，只在 `frame.items[0].len == 0` 时才装上；而空 spacer 行经 `padMargin` 变成 `" "`（len=1）→ 条件永不成立 → cropped 图片永远被丢弃，图片一滚出可见区就消失。修复：去掉 `len==0` 条件，无条件覆盖 `frame.items[0]`（与 pi `paintBox` 语义对齐——placement 作为 floating layer 重锚定到视口顶部）。实证：PTY 驱动真实 TUI（ghostty + 2600×1400 图）捕捉到 `cropped re-anchor`（y=0、h 收敛到视口）；回退该行单测 FAIL。
- **压缩在小 context window 上空转（findCutIndex 口径不一致）**：`findCutIndex` 的 target 用 `estimateContextTokens`（含 usage.total），而 walk 用 `estimateTokens`（chars/4）——小窗口（如 32k）下 target 偏大、cut 落在 0，compaction 每次都「压缩」出等价上下文、白白烧一轮 LLM 调用。修复：target 改用 walk 同口径 `min(keep_recent_tokens, walk_total - reserve_tokens)`。实证：E2E `cut=0`（空转）→ `cut=1`。

### 优化

- **全局记忆写入延迟到轮次边界重建（KV-cache 稳定）**：long_term memory 的 write/forget 之前**立即** rebuild 快照并重写 system prompt——一轮里写多条记忆就重建多次，且 prompt 变化打断 prompt cache。改为 Option P（对齐 pi-memory `snapshotDirty`）：write/forget 只置 `g_dirty`，agent 循环 `agent_end` 的 `commitCheckpoint()` 之后才 `consumeDirty()` + `refresh()` 一次。daily/scratchpad 写入不进 dirty（不进 system prompt）。实证：6 轮会话 cache 命中 100%。

### 内部

- **test_ui 从 7 分钟降到 47 秒 + 修既有失败测试**：`parseCmd` 测试验证「未知斜杠命令 fall-through 成消息」时真的发了 HTTP 到 `localhost:8080`（没人监听 → connect 烧满 30s budget × 重试 × backoff ≈ 390s）；测试内短路网络（`connect_budget_ms=1` + `provider_max_retries=1`）。另：`tool switched OFF` 测试的 session 没装 per-session abort flag，`isAborted()` 回退全局 `g_abort`，被同二进制里前面按过 stop/ESC 的测试污染——`isolateTestAbort` 装独立 flag。539/539 全绿。

## [0.5.19] - 2027-01-01

### 优化

- **resume/冷启动后第一次请求不再重新 prefill 历史图片**：一个 resume 的会话历史里可能带着几十张 read 工具截图（rpi-zig 主会话 101 个 image block / 16 MB base64）。resume 时 `branchMessages` 把它们 replay 进 context，第一次请求会把 ImageBudget 最新的 K 张（默认 8）作为 image_url 重新发出——该会话实测 2.46 MB base64（其中一张 1.16 MB），第一轮 prefill 白白背上几兆历史截图。文本占位符本就告诉模型「这里有张图、约 N KB」，所以第一轮全部降级成占位符几乎零成本，prefill 变纯文本。实现：`openai.OpenAiProvider.image_budget_override`（?usize，null=按 base URL 默认 8/zai 4），buildBody 优先用它；`agent.Session.degrade_images_first_request` 在 resume replay 后检测到 image block 时置位，第一次 streamDispatch 前把 override 设 0，**请求成功后才消费**（传输重试仍保持降级）；main.zig 在 resume replay 后扫描 branch 是否含 image block 并置位。实证（GUI RPC resume 4 图会话 + YCODE_DEBUG_BODY）：第一次请求 image_url=0 / placeholder=4，第二次请求恢复 image_url=4 / placeholder=0。

### 修复

- **`ycode rpc` 子命令误入 print 模式**：`mode_rpc` 只在 `--mode rpc` 分支置位，`ycode rpc`（子命令拼写）的 `rpc` 被主参数循环的 positional fallback 当成 prompt 文本——mode_rpc 仍是 false，main() 顶部的 stdin 预读（`!mode_rpc` 判断）没跳过，把 JSONL 命令流当成那条 prompt 的正文读走。模型还能「碰巧能用」（从原始 JSON 里读出 message 字段），但 context 存的是原始 JSON 行、输出是纯文本而非 JSONL 事件流。修复：在主参数循环之前消费 `rpc` 子命令（镜像 gui/doctor/mcp），置位 mode_rpc+print_mode、去掉 argv[1]、其余留给主 parser（`ycode rpc -c --cwd X` 与 `ycode --mode rpc -c --cwd X` 完全等价），原 argv 挂到 gui_original 由共享 defer 释放。`--mode rpc` 本就正确，只有子命令拼写坏了。实证：`ycode rpc` / `ycode rpc -c` 现在输出 JSONL 事件流（session/agent_start/turn_start/message_update/response）并正确解析 stdin 命令；test_rpc 218 / test_rpc_gui_sequence 237 / test_gui_server 247 / test:prompt/sse/web 全绿。

## [0.5.18] - 2026-12-31

### 优化

- **tool_search 加载工具不再打断 prompt cache（恒定 wire tools 数组）**：之前 `toolSchemasJson` 只声明 active 工具，tool_search 加载一个 deferred/codemode 工具（`setActive`）后，下一轮请求的顶层 `tools` 数组随之变化——OpenAI 兼容 API 的 prompt cache key 含 tools，**KV cache 全断，那一轮全量 re-prefill 整个上下文**。实测（直联 llama-server b13562 + qwen4）：tool_search 加载那轮 cached=0、新算 ~3k tokens；而 tools 数组恒定时每轮只新算 ~20 tokens（cache 命中快 66 倍）。修复：新增 `registry.toolSchemasJsonAll`——声明**全部已注册工具**（active + inactive 都带完整 schema），wire `tools` 数组从会话开始就字节恒定；`active` 保留在执行层语义（`execTool` 仍拒绝未加载工具的调用，引导模型先 tool_search）。不发 `defer_loading` 标记：qwen4 的 chat template（及多数非原生模板）照常渲染 deferred schema 且拒绝 `tool_reference` content part，标记只增字节无收益。plan mode / setActiveTools 的 override 列表仍走 `toolSchemasJsonAllow` 不变。实证（ycode 真实会话 + 直联 Line-Yuma）：7 轮 wire body 的 tools-hash 全同（`43d421ce7307`，38 工具），tool_search 加载 8 个 playwright 工具那轮 cacheRead=10717/11233（95.4%），全程每轮新算仅 59~516 tokens。配套：execTool 对未加载的 searchable 工具返回「call tool_search to load it」而非泛泛的「switched off in settings」；tool_search 描述同步说明「工具已声明但需加载才可调用」。新增 `test:tool-search` build step（19 个测试，含恒定数组 + hidden 过滤回归）。

## [0.5.17] - 2026-12-31

### 修复

- **停止按钮（Web ■）不终止工具执行与挂起审批**：停止 RPC 只设置 session 的 abort flag，但工具执行层一处都没读——agent 循环仅在 LLM 流式层（sse/openai/anthropic/google）检查 abort，工具轮只在所有工具返回后才检查。后果：①图片识别（read 大图）/grep/find 等工具执行中途按停止，当前工具跑完才停，多工具轮次里后续工具照常启动；②审批开关开启时工具 park 在 pre_tool_call 等用户点击，停止按钮完全无效。修复：`execToolTimed`/`execTool` 入口检查 `isAborted()` 直接返回错误结果（tool_call 保持配对，轮次边界终止 turn）；审批 Gate 的 park 循环从 `wait()` 改为 `waitTimeout(100ms)` + abort 检查，abort 时释放为 denied。TUI 同样受益（read 大图/grep 无 abort_check 的路径）。
- **loop guard FNV-1a 乘法 Debug 模式整数溢出**：`execToolTimed` 的循环守卫哈希 `h *= 0x100000001b3` 在 Debug 构建（RuntimeSafety on）溢出 panic——新回归测试第一次直接调用 execToolTimed 暴露（之前没有测试走到过）。FNV-1a 语义本就是 wrap 乘法，全部改 `*%`（含 messageHash 同款 13 处）。
- **Web 端排队任务「一条一条发」不生效（两条一起发）**：Web 设置页保存 followUpMode/steeringMode 走 `set_setting` → `cmdSetSetting` 只 reload cfg，从不碰 session——而 agent 循环读的是 session 自己的 flag，且两处默认值相反（Session 默认 true=all，Config 默认 false=one-at-a-time），Web 端 session 永远是 all → drainFollowUpAll 一次性取出全部。修复五处同步：Session 默认值对齐 Config；`cmdSetSetting` 保存后同步 session；tab 创建从 live cfg 读模式；runGui + TUI/headless 启动从 cfg 同步；TUI `/reload` 补同步。实证：排队 2 条 follow_up，事件顺序 turn_start → follow_up_started ×2（间隔 12 事件行各自跑完一个 turn）→ turn_end，依次执行 ✅。TUI 设置行本就双写 cfg+session，不受影响。

## [0.5.16] - 2026-12-31

### 修复

- **图片附件（拖图/粘贴/CLI @file）绕过压缩**：`runPromptWithImages` 把附件直接 dupe 进 user message，完全不走 read 工具的压缩策略——read 压、附件静默不压。新增 `resizeImageAttachment`：base64 解码 → `image_resize.process`（2000×2000 / 4.5MB base64，PNG/JPEG 取小）→ base64 重编码回 wire 格式；不支持格式（gif/webp/bmp）与解码失败原样透传（与 read fallback 同语义），`no_resize` 跟随设置。实证：2600×1400 的 91-IDAT PNG 附件 1.98MB → 72KB JPEG（2000×1077）。
- **PNG IDAT 段列表 64 上限（v0.5.15 修复自带的回归）**：上一轮多 IDAT 修复把段列表写成固定 `[64]` 数组——超过 64 段的图静默丢段，拼接流截断，inflate `ReadFailed` → Corrupt → 原样发送。2600×1400 截图就有 91 段（217 实机 46 段的图能修好、更大的图仍不压的原因）。改 `ArrayList` 无界收集，新增「>64 段」回归测试（16 字节重切）。

## [0.5.15] - 2026-12-30

### 新增

- **Web/RPC 端项目信任决策（/trust 对齐 TUI）**：新 RPC 命令 `set_trust`，支持 pi 的五种决策（信任 / 信任父目录 / 仅本会话信任 / 不信任 / 仅本会话不信任），经 trust store 落库并翻转 live 标志；`get_state` 新增 `projectTrusted` 字段。Web 设置页「项目设置」新增信任行：未信任时四个决策按钮，已信任时可取消信任，决策后自动刷新——不用再回 TUI 里敲 /trust。信任决策走 bypass 路径（streaming 中可点）；`cwd` 参数支持跨项目决策；新标签页的信任标志改从 boot Rpc 现读（网页改完立即生效）。

### 修复

- **多 IDAT 分块截图全部未压缩（PNG 解码 Corrupt）**：真实截图（macOS screencapture / Playwright / 多数编码器）按 16KB 分块写多个 IDAT chunk，而 PNG 解码器的 IDAT 连续性检查把「上一段数据结束」与「下一段 data_start（已跳过 len+type）」比较——相差 12 字节的 chunk 框架，永远不相等，所有多 IDAT PNG 被判 Corrupt，read 工具静默 fallback 原样发送（不压缩）。实证：26k 消息会话中 99 张 read 图片里 14 张超 2000px 全部未压缩（3024×1802 的 369KB 截图原样进模型上下文）。修复为 IDAT 段列表 + inflate 前拼接，并补 500 字节分块重切的回归测试。修复后同图 369KB PNG → 110KB JPEG（2000×1192，省 70%）。

## [0.5.14] - 2026-12-28

### 性能

- **24k 消息会话的加载与输入卡顿（方案 A）**：leafPath O(N²)→O(N) 索引（1048→413ms）、escape 快路径（2457→91ms，get_messages 全链 0.08s/42MB）、list 元数据缓存 (mtime,size) 键（listProjects 3973→5ms 热）、render.js parts 引用缓存（原每帧~10万次 querySelector）、refreshLists 2s 防抖。
- **历史分页（方案 B）**：`get_messages` 支持 `limit`/`before_count`（响应带 `total_count`/`window_start`，默认无参数=全量向后兼容）；`Store.branchWindow` 两趟遍历只解析窗口 JSON——24k 会话取 300 条从 850ms→5ms（170x）；前端窗口化：state.messages 只持最近 300 条，向上滚到顶自动 PREPEND 更早一页（视口锚定修正），点击按钮兜底。

### 修复（分页四轮）

- **分页窗口状态残留**：switchTab/selectSession 只清 messages 不清 windowStart/totalCount，残留值使新首页被误判成更旧页 PREPEND、最新 300 条被挤走。统一 resetTranscriptWindow。
- **加载更早页后最新消息滑出视口**：锚点高度被晚布局的图片/代码块谎报；paint 前记录 (scrollTop,scrollHeight,clientHeight)，prepend 后底部余量变小则按绝对位置恢复；scroll() 抢滚动由 _skipNextScroll 独占一帧。
- **before_count 语义错位**：服务端是「窗口末尾距 leaf 的倒数距离」（end=total-before_count），前端却传绝对索引 windowStart——第二页返回了最老 300 条。改传 totalCount - windowStart。
- **响应重复 reduce（根因）**：每个 RPC 响应到达前端两次（SSE 流 + rpc() Promise 链），幂等 reducer 掩盖了它，但 get_messages 不幂等：加载更早的响应第一次 PREPEND、第二次（快照已清、windowStart 已前移）判 false 走 REPLACE——两页被替换成单独一页旧消息，「最新页消失、滚动条在底部」。reduce 入口按 RPC id 去重（Set 有界）。

### 改进（Web）

- **流式输出实时渲染 Markdown**：旧逻辑流式中纯 textContent、输出完才替换 markdown——全程看原始语法汤。renderMarkdown 纯函数且对未闭合语法安全（fence 未闭合渲染到末尾），流式中每帧 reparse，终态一致无跳变。
- **Markdown 语法补齐**：嵌套列表（按缩进递归）、GFM 任务清单（- [ ]）、引用块（> 嵌套）、分隔线、删除线、裸 URL 自动链接；blockquote/hr/tasklist/del 配套 CSS。
- **工具运行中显示活 Elapsed 计时**：TUI parity——running 时每秒跳动的 `Elapsed X.Xs`（`Xm Ys`/`Xh Ym Ys` 同 tool_block.zig formatDuration），结束后 `Took X.Xs`。
- **streaming 中允许向上滚加载历史**：旧限制是 scroll-anchor 时代产物，三个前置修复落地后已无必要。
- **「加载更早的消息」按钮移除**：滚动到顶自动加载（静默），旧按钮和加载中指示器删除；顺带修 loadingOlder 标志泄漏（REPLACE 路径不清标志致指示器卡死屏上）。
- **代码块复制修复**：navigator.clipboard 仅存在于安全上下文（HTTPS/localhost），LAN HTTP 访问时为 undefined——旧代码静默不复制但按钮闪「已复制」。加 execCommand 降级，双路径失败明示「复制失败」。
- **工具栏与输入框间距加大**：「工作中」标签骑在 composer 顶边框上，与上方模型选择器擦边重叠；间距 6→14px。
- **会话 cookie 改名**：zpi_token → ycode_token（品牌统一；已登录浏览器会话需重新 ?token= 授权一次）。

### 改进（文档/官网）

- wiki 新增「浏览器 GUI」页；remote.md 远程模式文档更新（实测 LAN 横幅、删过时引用）；官网 hero 演示框高保真对齐 TUI（Working 线定稿）+ 首页数据校准。

## [0.5.13] - 2026-12-26

### 修复

- **MCP 工具调用卡死 6 分钟、Esc 无法中断**：`request()` 的 `readLine` 是纯阻塞 `read(2)`，server 不响应 `tools/call` 时永久 park（`mcp.json` 的 `timeout` 只约束 connect 握手，工具调用完全不设防）。修法：`requestOpts` 加 per-request deadline（`timeout`，默认 60s）+ `abort_check` 轮询（Esc/中断）；`readLinePoll` 每轮先查 deadline/abort 再 sleep 再 read；`requestWatchdog` 线程在 deadline 到期时只发 SIGTERM 不 reap——子进程死、管道关、阻塞 read 返回 EOF，主线程 `teardownProcess` 正常 kill+wait4（zombie 容忍 kill，无 double-reap panic）。真实验证：hang stub + 真模型 → 3s 超时 → 模型收到 `MCP call failed: Timeout` 正常收尾（不再 6 分钟）。

### 改进（官网）

- **hero 演示框高保真对齐 TUI**：用户消息块 `userMessageBg #213b49` 全宽背景、tool 块 `toolSuccessBg #254131` 绿块（头部 bold + 输出 muted）、Took 行块外；底部区常驻（Working 边框 → 输入框 → cwd 行 → 状态行）；Working spinner braille 10 帧 80ms/帧（与 TUI `spinnerLoop` 同速）；内容区固定高度滚动跟随。
- **Working 边框定稿**：文字嵌在线的垂直中线（`── ⠋ Working ──`），线从文字两侧延伸、左短右长（左线 0.8em）；模型信息靠右（statusLine 的 padding 对齐）。


## [0.5.12] - 2026-12-26

### 修复

- **新会话/切换会话后 AI 看到的还是启动目录的工作目录**：`<cwd>` + `<project_context>` 段是 GUI 启动时用启动目录一次性渲染进 system prompt 的，`new_session`/`switch_session` 只 adoptStore（换 store + 工具执行目录），从不重建 prompt——模型读的是 system prompt 里的 `<cwd>`，工具跑的是 exec_ctx.cwd，两者脱节。新建项目才会暴露（旧项目下 AI 会自己跑 bash pwd 探出真目录，掩盖了问题）。修法：`rebuildSystemPrompt(cwd)` 全量重建（skills/tools/model/context 全从当前状态重读），cmdNewSession/cmdSwitchSession adopt 后调用；runGui 接 prompt_flags（与启动 prompt 同一套开关）。回归断言入 test_rpc_gui_sequence（217 全过）。

### 改进（移动端 Web）

- **工具状态挪到 Took 同一行**：`✓`/`✗ 失败`/`⟳` 从工具头右上角移到块底 `.tfoot`，在 `Took X.Xs` 左侧同行右对齐——手机窄屏头部不再被状态挤掉命令文字宽度。
- **去掉输入框工具栏的「＋ 对话」按钮**：手机窄屏放不下；左上角「＋ 新会话」菜单（项目列表 + 输入新项目路径）功能覆盖。⌘⇧O 快捷键保留。
- **输入框内容被裁只露一行**（内部滚动条）：autosize 只信 scrollHeight，真机上偏小（webfont fallback 行高、IME 未提交文本、取整差异）→ 内容在 textarea 内部滚动而不是撑高框。修法：canvas 逐字符宽度测量精确模拟 wrap 数真实渲染行数，取 max 兜底；IME composing 期间跳过（compositionend 后补）；上限 40vh→45vh。
- **输入框提示语统一短文案**：placeholder 全局「输入消息…」（原来长文案在窄屏 wrap 2-3 行被裁、桌面也太长）；完整提示（@ 引用文件 · / 调用 skill · Shift+Enter 换行）移到 title tooltip。真凶在 render.js 的 paint() 每次重设——index.html 静态短文案 + render.js 默认分支改短，两处都改才生效。
- **移动端工具栏布局锁死**：同样宽度下换会话/换模型整排重排（select 宽度跟选项文字长度变）。修法：#model/#thinking 固定比例 calc(58%-4px)/calc(42%-4px) + min-width:0 让长选项 ellipsis；固定两行——第一行模型+thinking，第二行上下文信息+审批。



## [0.5.11] - 2026-12-26

### 修复

- **手机浏览器输入框被推出屏外**：`.shell` 高度从 `100vh` 改为 `100dvh`（保留 100vh 回落）——`100vh` 恒等于 URL 栏收起后的最大视口高度，手机 Chrome 首屏 URL 栏展开时实际可视高度更小，底部输入框落在可视区外只露一条边（微信内置浏览器无可收起 URL 栏所以正常）。`dvh` 跟随 URL 栏伸缩，输入框始终在屏内。

## [0.5.10] - 2026-12-26

### 修复

- **`ycode gui --host 0.0.0.0` 的 banner 直接列出局域网地址**：原来只有 loopback URL 加一句「用本机 LAN IP + 端口」——用户得自己跑 ifconfig 拼地址。现在启动时枚举本机私网 IPv4（10.x / 172.16-31.x / 192.168.x，POSIX getifaddrs + Windows GetAdaptersAddresses），每个打一行可直接打开的 `http://<lan-ip>:port/?token=…`。远程模式的「未加密连接」banner 变成**可关闭**（✕ 记住该文案，同一提示不再回来；换了 host 或真的上了 TLS 的新提示仍会显示）。

- **移动端会话内容区去掉横向滚动**：内容本身没有超宽（全部 pre-wrap + break-word），横向条来自子像素/负 margin 伪溢出——手机浏览器对 1px 溢出也显示滚动条。`.transcript` 加 `overflow-x: hidden` 一刀切断（代码块自身的横向滚动不受影响，那是在块内部）；`.welcome` 的 `max-width: 72ch` 在窄屏（72ch ≈ 700px > 390px 视口）会撑出真溢出，改成 `min(72ch, calc(100% - 48px))`。

- **下载保存名变成 file.txt**：下载按钮原来走 inline 类型的响应（text/*、pdf 等浏览器直接在标签页**渲染**而不是保存），移动浏览器此时的「另存」用 URL 末段猜名字——`/api/file?tag=…&p=…` 的末段就是字面 `file.txt`。修法：下载按钮的请求带 `&dl=1`，服务端强制 `Content-Disposition: attachment`（带 RFC 5987 中文文件名）；不带 `dl=1` 的预览行为保留（`.html`/`.svg` 仍不 inline 防 stored-XSS）。

- **移动端长按改名后列表滚动锁死**：`<dialog>` showModal→close 后 iOS Safari 的触摸路由不自动恢复（长按还可能唤起系统菜单加剧）。修法：dialog 关闭时 blur 活动元素并把焦点归还 `<body>`（重新锚定触摸）；长按 `pointerdown` 触发改名时 `preventDefault` + 行级 `contextmenu` 阻止（系统菜单不再和弹窗打架）；`touch-action: pan-y` + `overscroll-behavior: contain` 显式声明纵向滚动语义。另修长按改名后紧跟着的 `click` 会误触下载（加 longPressFired 抑制）。
- **文件面板面包屑固定不滚**：「项目根 / 子目录」那行原来在滚动容器里，列表一长就被滚走。改成 sticky 顶部（`position: sticky; top: 0` + 背景色），滚动时目录切换始终可达。

- **文件行操作按钮换成小图标**：`下载`/`改名` 文字按钮（各占一块）换成 24px 幽灵图标 `⬇`/`✎`——平时淡化（桌面 hover/聚焦该行才完全显现，触屏设备常显 55% 透明度保证可点），行高从 44px 缩到 37px，文件名拿回大部分行宽；title/aria-label 保留语义。

- **工具块的 `Took X.Xs` 挪到区块内容下方**：原来挤在标题行右侧（`.tool-head` 里），长命令在手机上换行后被时间戳偷走宽度、视觉上也挤。现在是一行右对齐的小字 footer（`.tfoot`），running 中（无时长）不占行。

- **改名弹窗换成美化的对话框**：原来用原生 `prompt()`（系统样式，与 UI 割裂）。新增通用 `promptDialog`（复用确认弹窗的 modal 样式 + 输入框），预填原名并**自动选中词干**（「报告.txt」选中「报告」——直接打字替换名字、保留后缀）；Enter 确认 / Esc 或点遮罩取消。

- **移动端右栏（文件/变更）改成抽屉**：窄屏（≤900px）原来只是把三栏 grid 压成单栏，右栏叠在对话**下方**占掉 250px 高度、transcript 只剩 400px。现在与左栏一致：固定覆盖抽屉（min(340px, 92vw) 全高、滑入滑出、右上角 ✕ 关闭），对话保持全屏高度；桌面行为不变（三栏并列、✕ 隐藏）。文件行加高触达、操作按钮加大。
### 新增

- **Web 端项目文件面板**（右栏新增「文件」tab，与「变更」并列）：浏览当前会话所属项目的文件（目录懒展开、面包屑导航、目录/文件图标、大小、按目录优先排序）；每个文件可**下载**（文本/图片/PDF 浏览器内预览，其余走 `Content-Disposition`，RFC 5987 支持中文文件名）和**改名**（目标名冲突时自动尝试 `名字(1).后缀`…）；**上传**到项目根目录（多选、同名自动改名），上传成功后会话里追加一条「已上传」系统消息（AI 下一轮可见，`@` 引用即可发给模型）。会话/tab 切换时面板跟随切换（tag 路由，各 tab 看到各自项目的文件）。实现：RPC 新增 `list_files`（单层目录、跳过 `.git`/`node_modules` 等噪音目录）与 `rename_file`；HTTP 新增 `GET /api/file`（下载）与 `POST /api/upload`（≤256 MiB，`X-Tag`/`X-File-Path` 头，后者经 `encodeURIComponent`——HTTP header 不允许非 ISO-8859-1 字节）。所有路径经同一个越狱门（`resolveUnderRootPub`）：绝对路径、`..`、Windows 盘符/UNC 一律拒绝（403）；上传文件名只取 basename、剥前后点/空格与控制字符；`.html`/`.svg` 不做 inline 预览（stored-XSS），全部响应带 `nosniff`。

### 修复
### 修复

- **GUI「token 只能用一次」**：两个叠加的 bug。① 访问 `?token=…` 成功后关掉页面，再访问**同一个 URL** 报 `net::ERR_INVALID_RESPONSE 404`——路由匹配用了含 query 的完整 target（`/?token=…` ≠ `/`），9 处路由全 miss；之前没暴露是因为无 cookie 时 auth 先拦下走 303 handoff，从没到路由，有 cookie 时 auth 放行就直接 404。现在 dispatch 剥掉 query 再匹配。② 无 cookie 裸访问干净 URL 时返回裸 `{"error":"unauthorized"}` JSON，用户不知道去哪拿 token——现在顶层导航返回 HTML 引导页（token 在服务端永不过期，cookie 是 session 级、随浏览器会话销毁；打开终端 banner 里带 `?token=` 的地址即可重设 cookie），API 路径保持 JSON。
- **`test_rpc_gui_sequence` 从 ~7 分钟提速到 ~37 秒**：fixture 模型从 `localhost:8080` 改指 `127.0.0.1:1`（立即 ECONNREFUSED）；会真发模型请求的测试里压小 connect 预算 / provider 重试 / agent 层重试——`global_single_threaded` 的 `async_limit = .nothing` 让 connect_guard 的 request/poll 赛跑退化成串行（poll 的 30s sleep 挡住 await），默认配置下每个 prompt 测试白等 30 秒+重试退避。顺带修 `headerCwd` 64KB 缓冲成功路径泄漏（SafeAllocator 抓到）。

## [0.5.9] - 2026-12-25

两个 v0.5.8 回归修复（都是用户可感知的 TUI 体验问题）。

### 修复

- **`/settings` 里光标移到某些行整个屏幕变空白、只剩光标**（v0.5.8 回归，`clearOnShrink` 开启时）：「Clear on shrink」的消费逻辑把**布局变化**误判成内容收缩——描述变长的设置项（Web search / Cache warming / Memory credentials 等）让列表区变高、transcript 区缩小、整个画面上移，底部行由有内容变空，被当成「收缩」；随后硬清屏并**丢掉本帧**等下一帧重画，但菜单光标移动是单帧事件，不按键就没有下一帧 → 屏幕只剩 `2J` 后的空白 + 光标，鼠标点一下（触发新帧）才恢复。小终端不触发是因为 transcript 区只有 1 行、无可收缩；只影响开了该开关的 profile（默认关）。修法：① 收缩判定排除 `transcript_h` 变化的帧（布局位移 ≠ 内容收缩）；② 硬清后**当帧**全量重画，绝不丢帧。PTY 实证（`clearOnShrink: true`、50×120、/settings ↓ 18 行）：修复前黑屏 7 次（第 2/6/8/12/14/16/19 行，屏幕 0/50 行），修复后 0 次。

- **全屏退出时对话内容闪一下往上滚就没了**（v0.5.8 回归）：`fullscreen_exit_output` 的 transcript 打印位置错了——写在 `run()` 尾部，此时还在备用屏（alt-screen）里，`restoreTerminal` 紧接着发 `?1049l` 切回主屏，备用屏连同刚写的 transcript 一起丢弃；用户看到的就是备用屏被灌入纯文本、快速滚屏的那一瞬间。对齐 pi `TuiAltScreen.afterTerminalStop`（`preserveScreen=false`）：① 挪到 `?1049l` **之后**（落在主屏、进真正的 scrollback）；② 只输出**视口**（最后 `height` 行）而不是整个 scrollback，行内容经 `padMargin` 与帧渲染一致；③ **保留 ANSI 颜色**（旧代码 `stripSequences` 剥光）；④ 整块包在 `?2026h…?2026l` **同步输出**里原子呈现，行间 `?7l` 关自动换行防止超宽行折叠错位；⑤ `restoreTerminal` 在 watcher join 后持 `render_mutex` 刷一次 `doc_lines` 缓存，避免退出时读到过时文档。PTY 实证（`tools/tui_exit_output_pty.py`）：`?1049l` 在 transcript 前、同步块完整、15 行 ≤ 24 高、颜色保留、resume-hint 同样在 `?1049l` 后。

### 变更

- **帧渲染对齐 pi 的 alt-screen 画法**（防御性，随上面两个修复一起）：① `paintRow` 每行都用绝对 CUP 定位（`\x1b[行;1H`），不再用 `\r\n` 链推进行——`\r\n` 链只在该行真实占宽与模型计数完全一致时才正确，任何一列偏差都会让光标停在 autowrap-pending 态、下一个 `\r\n` 推两行；② 一帧里 ≥80% 的行变化且无原生滚动时先 `\x1b[2J` 再全量重画（pi 的 fullRedraw 路径），而不是逐行 EL 几十行。

### 测试

- 新增 `tools/tui_exit_output_pty.py`（退出输出时序：`?1049l` 在 transcript 前、同步块完整、行数 = 视口、颜色保留、resume-hint）；`clearOnShrink` 黑屏 PTY 复现（修复前 7 次黑 / 修复后 0 次）。test_ui 532/532、test_rpc 200/200。

## [0.5.8] - 2026-12-25

### 新增

- **TUI `/settings` → Tools 子菜单**：35 项设置新增「Tools」行（Enter 进子菜单），每个内置工具一行 on/off 开关（默认集 9 个在前、tool_search 等集外内置在后；MCP / commandTools 不受此管）。拨动即三步生效：`registry.setActive`（三道闸门：toolSchemasJson / system prompt `<tools>` 段 / execTool）→ `patchModelSection` 同步提示词 → diff 成 `+name`/`-name` 修饰符写回 settings.json `defaultTools` 并持久化。**diff 基准恒为内置默认集**（与 Web 设置页 `saveToolSwitches` / rpc `builtinDefaultTools` 语义完全一致），拨一个工具不丢另一个的修饰符；TUI ↔ Web ↔ settings.json 三方真同步。`config.persistSettings` 补 `defaultTools` 数组/null 写入（此前 TUI 路径的持久化缺口）；`freeDefaultTools` 改 pub 供 TUI 覆盖前释放旧值。PTY 实证：toggle read off → `defaultTools: ["-read", "+tool_search"]`，toggle 回 on → `["+tool_search"]`。test_rpc 200/200、test_ui 532/532、test:tool-switch / test:prompt 全过。

### 修复（Windows 成批）

- **Windows 粘贴 CRLF 毒杀（单行粘贴完全无效）**：PowerShell `Get-Clipboard` 输出带尾部 `\r\n`，`readClipboardText` 只 trim 判空却返回原文，`editor.insertBytes` 见 `\r` 整体静默拒绝 → 粘贴路径等单行文本毫无反应。clipboard.zig 归一 CRLF→LF 并真正裁剪返回；`editor.pasteText` 再兜底剥离尾部 `\r\n`。

- **中文剪贴板 GBK 乱码**：`Get-Clipboard` 按 ANSI 代码页（GBK）输出，中文文本粘进输入框变「锛…」乱码。读路强制 `[Console]::OutputEncoding=UTF8`（Windows/WSL 两处），写路 `Set-Clipboard` 前置 `InputEncoding=UTF8`（坏编码会污染剪贴板本身）；对非 UTF-8 字节再走 `shell.ansiToUtf8` 兜底。

- **粘贴图片堆崩溃（0xC0000374）**：加 YCODE_PASTE_LOG 调试时误插了第二行 `defer alloc.free(img.bytes)`（双重释放）→ 粘贴图片必崩、进程直接退出。删除重复 free；另增 YCODE_PASTE_LOG/YCODE_KEY_TRACE 环境变量门控的粘贴/按键 trace（默认关闭）。真 conhost + Clipboard::SetImage 剪贴板放图 harness 验证存活 + 路径插入 + PNG 文件正常。

- **DA1 回复吞键（老 CMD 粘贴无响应的时序性根因）**：conhost 把 DA1 回复（`ESC[?1;0c`）拆成逐字符 KEY_EVENT 注入输入队列，若用户按键（alt+v = ESC+v）撞在 DA 字节流中间，`seqLenAt` 把两串拼成假 CSI 整体吞掉。CSI 扫描遇第二个 ESC 时 resync（丢弃头部垃圾）+ 单元测试。

- **markdown 全文细下划线泄漏**：H1 下划线用 C_RESET 收尾但 SGR 4 不被 C_RESET 清除 → 后续全文都带细下划线。markdown.zig 改用显式 C_UNDER/C_UNDER_OFF；五处 base 空串 appendSlice 守卫；`wrapStyled` 收尾关闭残留 SGR/OSC 8；`tui.paintRow` 每行 CLEAR_EOL 后补 `ESC[0m`。build.zig 新增 `test:markdown` 步骤（此前只能手跑）。

- **Windows Terminal 多行粘贴逐行提交**：WT 1.25 在 ConPTY 控制台会话里粘贴**不包括号**（实测 `ESC[200~ present: False`，每个粘贴行尾是一个裸 `\r` KEY_EVENT），ycode 发的 `?2004h` 形同虚设，到达输入层就是「文本…Enter 文本…Enter」→ 第一行直接被发出。输入层加粘贴聚合兜底（`KeyReader.nextKey` + watcher 两处）：裸 `\r` 到达时，若缓冲里已有后续字节直接判定粘贴（ConPTY 一次性交付的常态——dev.2 栽在这里：全在缓冲里却去等新数据、探测超时误判 Enter）；否则开 50ms 静默窗口探测，静默才是真 Enter。判定粘贴后 `\r` 全部改写 `\n` 收进 paste 收集器，静默后整块多行插入编辑器。单测 + 真 conhost 冒烟 + WT 真机验证通过。

- **Windows 会话存活时 --update 必败 DestBusy**：move-aside 用 `Dir.rename`，其 Windows 实现打开源文件要 GENERIC_WRITE|DELETE，内核拒绝对已映射映像的 WRITE 共享打开 → 「close running ycode sessions and retry」永远出现。新 `renameAsideLiveImage`：NtCreateFile 以 DELETE-only 打开运行中 exe + NtSetInformationFile(FileRenameInformation, ReplaceIfExists) 按句柄改名（映像锁只锁 WRITE，不锁改名）；NT 相对路径不带 \\\\?\\\\ 前缀。3 会话存活真机验证全路径成功。

### 变更

- **Windows 粘贴键位**：Windows 上 `paste_clipboard` 同时绑定 **ctrl+v 与 alt+v**（`keybindings.zig` 默认表）。实测 Windows Terminal 默认把 ctrl+v 绑定为自身粘贴动作（`Terminal.PasteFromClipboard`）：图片剪贴板时 WT 不转发任何字节，ycode 收不到 ctrl+v（`0x16`）；alt+v 不受拦截、始终直达。已验证：经 ConPTY 注入 `0x16` ycode 粘贴正常（图片→临时路径 / 文本直插均工作），`INJ1` 文本注入输入框可见。README / wiki 键位表已标注 Windows 下推荐 alt+v。

### 测试

- 真 conhost 注入验证 harness（CREATE_NEW_CONSOLE + AttachConsole + WriteConsoleInputW 注入合成 INPUT_RECORD + ReadConsoleOutputCharacterW 读屏 diff）、selfupdate Windows e2e、ConPTY 自动化脚本；`test:markdown` 进 build 步骤。test_rpc 200/200、test_ui 532/532、test:tool-switch 172/172。

## [0.5.7] - 2026-12-24

### 修复

- **memory 凭据检测误杀中文长句**：两条根因——① `looksLikeSecret` 的关键词规则扫**全文**而非关键词之后；② 值段按**字节**累计，CJK 每字 3 字节且中文无空格 → 6 个汉字（18 字节）即越过阈值。含 token 词 + 中文说明的句子（如「access_token 走查询参数…」）被整条拒写。改为：从关键词位置起只数可打印 ASCII（`0x21..0x7f`），CJK/全角标点断段，阈值 16 → 20。

### 新增

- **凭据豁免双入口**：memory 写入 token/key/password 形状文本默认拒写（防明文密钥进全局记忆后每轮注入所有会话）。豁免：① 单次 `[allow-secret] ` 前缀（剥标记、**原样落盘不打码**）；② 全局开关 `"memory": {"allowSecret": true}`——TUI `/settings` 第 37 项「Memory credentials」（Enter 循环、即时生效）+ Web 设置页常规 section「凭据豁免」开关。`set_setting`/`get_settings` 全链路支持，`persistSettings` 合并写 memory 对象。

### 测试

- memory 单测 10 → 11；RPC 链路（默认拒 → 开 → 写成功 → 关 → 拒）、Playwright（toggle 落盘 + 热生效）、TUI PTY（37 项计数 + 搜索 + 循环落盘）三端验证。

## [0.5.6] - 2026-12-24

本版三件事：修掉 v0.5.5 的 edit 工具崩溃事故；模型识图能力（input:[text,image]）在 TUI/Web 全面体现；tool_search 支持中文查询。另含 Mermaid 图渲染与 Session share 设置项移除。

### 修复

- **edit 工具双重释放崩溃（v0.5.5 线上事故）**：`applyEditsDetailed` 在 3 处「手动清理 + `return error`」——Zig 的 `return error` 会执行所有 `errdefer`，同一内存被 free 两次（`malloc: pointer being freed was not allocated`，TUI 直接崩溃）。触发条件：某次 edit 的 `oldText` 与 `newText` 相同（NoChange 路径）或 `oldText` 为空。修法：每个资源只保留一个释放点，全部交给 `errdefer`；回归测试改用 `std.testing.allocator`（旧测试全用 ArenaAllocator，free 是空操作，永远测不出来），并把修复前的函数体拼回去反向验证会 `panic: double free`。
- **tool_search 中文查询完全失效**：`normalizeText` 只保留 ASCII 字母数字，中文查询（如「截图」）分词后为 0 个 token，BM25 ranker 直接返回空——中文用户永远无法通过名称或中文描述发现 deferred/codemode MCP 工具。修复：非 ASCII 字母保留为完整 UTF-8 序列（全角标点仍作分隔符）；CJK 词段按「单字 + 相邻二字组合」分词（无词典近似 Intl.Segmenter，召回优先）；查询侧补过归一化（顺带修复 camelCase 查询不拆词的既有 bug）。
- **Linux 构建**：全部 test 模块显式 `link_libc`（"dependency on libc must be explicitly specified"）。

### 新增

- **模型识图能力（`input:["text","image"]`）三处体现**：Web 设置页模型行新增「识图」checkbox 列（取消勾选保存后 `models.json` 的 `input` 落盘为 `["text"]`）；`availableModels` 响应带 `supportsImages` 字段，模型下拉显示 `txt · 无识图` 标记 + title 提示；TUI 模型行显示 `识图 262K` 能力标签，text-only 模型加 `[text]` 标记，模型搜索支持按 image/text 过滤。
- **Mermaid → Unicode 图渲染**：新模块 `src/ui/mermaid.zig`，flowchart/sequence 图紧凑渲染为终端字符图，其余类型回退源码显示；`MermaidMode` 设置项 off/final/streaming 三档；TUI 设置页可切换；`test:mermaid` 10 项 + PTY e2e 3/3。
- **发布流程**：CI 移除（免费 runner 15 分钟硬墙 + linux libc 差异，发布本就全走本地 `tools/release.sh`）。

### 移除

- **Session share destination 设置项**：`/share` 从未实现，国内网络用不上——config/TUI/RPC 整链路删除，设置页保持 36 项。

### 测试

- `tools/tool_search_cjk_e2e.py`：PTY + mock MCP（中文描述的 deferred 工具）+ 中文查询 e2e；反向验证旧代码 FAIL。
- `tools/edit_nochange_e2e.py`：真实 TUI + mock 模型复现 v0.5.5 崩溃路径。
- `tools/mermaid_e2e.py`：PTY e2e 3/3。
- 识图能力 Playwright 无头浏览器验证（下拉 title、设置页 checkbox、保存落盘）。


## [0.5.5] - 2026-12-23

本版三件事：Windows 字符编码与路径的成批修复（终端乱码）；subagent 并行调用的坏 JSON 修复；侧栏项目行交互收尾。

### 修复

- **Windows 终端乱码（bash 工具输出）**：native 命令输出 ANSI 代码页字节（中文 Windows = GBK/cp936）直接透传 → ycode 按 UTF-8 解码变 `\uFFFD`。现在子进程输出统一编码修复：合法 UTF-8 原样（git/node 不受影响）；无效字节在 Windows 上按系统 ANSI 代码页经 `MultiByteToWideChar` 重解码为 UTF-8；两种解码都不行的字节 → U+FFFD。
- **GUI 启动横幅乱码**：`runGui` 没调 `enableVirtualTerminal()`（TUI 分支早有）→ banner 在 GBK conhost 下乱码。补调。
- **subagent 并行调用坏 JSON**：SSE 解析 `tool_calls` 数组元素缺 `index` 字段时（部分 OpenAI 兼容网关）全落 slot 0，两个调用的 arguments 拼成非法 JSON → 模型收到 "truncated or invalid JSON"。缺 index 的元素现按数组内位置各占一个 slot。
- **subagent bg_wait 死等**：永不完成的 job 会把 session 队列线程永久挂死。加 10 分钟上限 + 忙等改 10ms sleep + 超时明确提示。
- **Web 新会话在 Windows 失败**：`resolveProjectPath` 按编译目标判 Windows/POSIX → GUI 在 Windows 上收到 POSIX 形状路径解析错。改为按输入/base 的形状判断（盘符 `X:\` / UNC `\\` → Windows 规则）；`~` 展开后继续归一化（避免混合分隔符编码出不同会话桶）。
- **node_modules 过滤在 Windows 失效**：`shouldSkipPath` 按 `/` 切组件，walker 的反斜杠路径整条一个组件。改双分隔符 tokenize。
- **find/grep 的 glob 在 Windows 永不匹配**：globs 用 `/` 语义，target 是反斜杠路径。匹配前先转 POSIX。
- **checkpoint 路径在 Windows 拼错**：`path[0]=='/'` 判绝对 → `C:\x` 被当相对路径拼成 `<cwd>/C:\x`。按形状判（与 `resolveProjectPath` 同款）。
- **Windows 下 tab 名显示全路径**：前端 `split('/')` 不认反斜杠。改双分隔符正则（tab 名 / 删除确认框文件行 / 设置页）。
- **侧栏项目行 spinner 的 `d` 未定义**：项目行循环用了 `sessionBtn` 闭包里的 `d` → ReferenceError → 侧栏全空。补 `const d = this.doc`。
- **`cmdQueue` 内存释放错误**：`free(ev.items)` → `ev.deinit()`（SafeAllocator 在 capacity>len 时 abort）。

### 新增

- **删除项目 = 移入回收站（两级删除）**：侧栏项目行 hover 出 `×` → 会话桶移入 `<base_dir>/trash/`（项目文件永不触碰）；设置页「回收站」section 可还原/彻底删除（`delete_project` / `list_trash` / `restore_trash` / `purge_trash`）。活动会话 + 他进程持锁拒绝；桶名由 `encodeCwd` 重算（防路径逃逸）。
- **确认框统一美化**：新共享模块 `dialog.js`，settings 页 5 处原生 `confirm` 全部换成美化版（供应商/记忆/MCP/子代理/回收站真删）。
- **侧栏项目行**：去掉 `＋`（顶部新对话已覆盖）；项目有会话进行中 → 旋转 spinner 替代 `×`（不可删）。
- **system prompt**：`pi` → `Ycode`（用户可见的产品名）。

### 测试

- `tools/subagent_e2e.py` / `tools/subagent_bg_e2e.py`（新）：subagent 三模式 + 后台完整往返。
- `tools/trash_e2e.py`（新）：回收站 6 场景。
- `tools/new_session_e2e.py`：mock 补 `data: [DONE]`（缺它 hang 住 job 线程）。
- `test_rpc.zig`：+`resolveProjectPath` 形状判断等测试。

## [0.5.4] - 2026-12-23

本版三件事：新会话 cwd 真实生效（bash 跑在项目目录）；删除项目 = 移入回收站（两级删除，项目文件不受影响）；侧栏项目行交互优化（去 ＋ 号、running 项目禁删）。

### 修复

- **新会话 cwd 不生效**：`new_session` 的 cwd 只用于创建 Store，bash 工具仍跑在进程启动目录。现在 `ExecOptions` 加 `cwd` 字段，`executeBash`/`executePowerShell`/`cmdBash` 全部透传；TUI 的 `runUserBash` 同样传 `cwd_abs`。
- **路径平台感知绝对化**：新增 `resolveProjectPath`——`~` 展开、POSIX/Windows 绝对判定、相对路径 join base、`.`/`..` 词法清理（128 层上限）、尾分隔符归一。`new_session` 的 cwd 先绝对化再建目录。
- **项目行 spinner 的 `d` 未定义**：`sessions()` 里项目行循环用了 `d.createElement` 但 `d` 只在 `sessionBtn` 闭包里定义 → ReferenceError → 侧栏渲染中断、项目全消失。加 `const d = this.doc` 到 `sessions()` 顶部。
- **`cmdQueue` 内存释放错误**：`self.alloc.free(ev.items)` → `ev.deinit()`（`Managed(u8)` 的 items 是 buffer 内 slice，`free(slice)` 用 `slice.len` 当 size，capacity>len 时 SafeAllocator abort）。
- **`test_pending.zig` 编译错误**：`web.httpGet` 少传 `authorization` 参数（`62662d5` 加参后没跟上）。

### 新增

- **删除项目 = 移入回收站**（两级删除）：侧栏项目行 hover 出 `×` → `delete_project` 把会话桶 rename 到 `<base_dir>/trash/<ms>--<enc>/`（项目文件永不触碰）；设置页新增「回收站」section：列表 + 还原 + 彻底删除（`purge_trash` → `deleteTree`，不可恢复）。桶名由 `Store.encodeCwd` 重新推导（不信任请求路径，防逃逸）；活动会话 + 他进程持锁则整体拒绝。
- **`list_trash` / `restore_trash` / `purge_trash` 三个 RPC**：`list_trash` 进 `isReadOnlyCommand`（bypass，mid-turn 可查）；cwd 从会话头解码（目录名编码有损）。
- **确认框统一美化**：新模块 `dialog.js`（`escapeHtml` + `confirmDialog` 从 app.js 抽出，settings.js 不能 import app.js——循环依赖），settings.js 的 5 处 `window.confirm` 全部换成美化版（供应商/记忆/MCP/子代理/回收站彻底删除）。
- **侧栏项目行交互优化**：去掉 ＋ 号（顶部新对话已覆盖）；项目有会话进行中 → 显示旋转 spinner 替代 ×（不可删），复用 `busyIds`（`tabBusy`/`tabCompacting` → sessionId）。

### 测试

- `tools/trash_e2e.py`（新）：移入→列表→还原→再删→真删→活动保护 6 场景 ALL PASS。
- `tools/new_session_e2e.py`：mock 模型补 `data: [DONE]`（缺它会 hang 住 job 线程，后续队列命令全超时）。
- `test_rpc.zig` 加 4 个 `resolveProjectPath` 测试（191 全绿）。

## [0.5.3] - 2026-12-23

本版两件事：权限系统从「有壳没核」到真实生效并新增 TUI 审批弹窗；记忆注入不再漏密、不再吃满上下文。

### 修复

- **新开的 tab 权限完全不存在**：`main.zig` 只给 boot session 绑了 `session.permission`，GUI/server 创建 tab session 时从未绑定 → `execTool` 里整块权限判定被跳过，任何规则（包括 deny）都不生效。现在 tab 创建时同样绑定，且绑定的是 `*const PermissionMode` 指针而非值拷贝。
- **设置页切权限模式要重启才生效**：模式只在启动时读一次，运行中的 session 仍是旧值。现在每次工具调用实时读指针，所有 tab 自动同步。
- **「关闭（off）— 不做权限检查」是假的**：切到 off 后规则对象里的规则照样执行。现在 off 真正跳过整个权限引擎。
- **并发审批错位**：`execTool` 发审批事件时 `call_id` 写死空串，两个并发工具调用时 `decide("")` 永远命中第一个——对第二个点的拒绝会作用到第一个上。现在透传真实 tool-call id。
- **规则 ask 与「审批」开关耦合**：开关关 → 规则的 ask 静默放行（规则形同虚设）；开关开 → 无规则也对所有写操作弹窗。现在 pre_tool_call 带来源标志（`from_rule` 规则 ask 总是弹、`blanket` 开关弹），规则 deny 直接拒绝不弹窗、规则 ask 弹一次、规则 allow/无规则才轮到开关。

### 新增

- **TUI 审批弹窗**：ask 规则在 TUI 下此前从不询问（custom 直接放行、strict 直接拒绝）。现在工具触发 ask 时终端弹出模态对话框（「Waiting for your approval」+ 参数摘要），`y` 允许，`n` / `Esc` / `Ctrl+C` 拒绝（Ctrl+C 只取消这次调用，不退出），菜单被顶掉时决定后恢复。对话框由渲染线程打开、读键线程回答，与 GUI 浏览器弹窗、headless 降级三端语义统一。
- **记忆注入按条目截断**：此前头尾字节硬切，多字节中文被切成半截产生非法 UTF-8；现在按条目解析（整条进出），超限丢最旧并明示「N older entries not loaded — 可用 memory 工具读全文」，同文条目去重只留最新。
- **记忆写入拒绝明文凭据**：GitHub PAT / `ghp_` / `sk-` / `AKIA` / 20+ 位 hex 串 / `token=`+长值等模式在写入时被拒（scratchpad 豁免），错误消息引导模型存「凭据的角色」而非值。

## [0.5.2] - 2026-12-22

本版是一批修复：三个会导致进程崩溃或界面错位的问题、Web 设置页在手机上的可用性，以及工具开关「关了还能被调用」的安全漏洞。

### 修复

- **`web_search` 调用时进程崩溃、终端满屏乱码**：tavily / brave / bocha 的解析把指向 JSON 临时内存的字符串切片直接存进结果列表，解析函数一返回那块内存就被释放，清理时对已释放的内存再 free 一次 → 系统直接 abort。进程崩溃时终端还留在 raw + 备用屏幕，shell 的输出失去换行处理，表现为「程序退出 + 狂打乱码」。现在每条结果的三个字段都复制一份自己持有（`appendHit`），四处解析器统一走它；bing / 360 解析里分配失败时的泄漏一并修掉。这是老 bug，0.5.1 免费引擎上线后 `web_search` 被频繁调用才暴露。
- **`web_search` 在网络不好时挂住十几分钟**：自动链最多 5 个引擎，每个都能各等 5 分钟空闲超时。现在整个链路共享 25 秒总预算（`YCODE_WEB_SEARCH_BUDGET_MS` 可调），到点即停。
- **TUI 滚动时出现两个 `Working` 边框、对话文字画进输入框**：ycode 在 macOS / Linux 上把「东亚歧义宽度」字符（`↑ ↓ ← → · × ≤ ≥`）一律按 1 格算，而 Ghostty / iTerm2 / kitty 默认画 2 格（`─` 边框除外，仍 1 格）。一行被截到正好终端宽度却含这类字符时实际多出 1–2 列，终端自动换行，之后每一行都落低一行，渲染模型与屏幕错位。现在启动后用光标位置探针让**终端自己报告**每个字符画几格（Windows 早已如此，POSIX 此前漏了），写完即清、肉眼不见；终端不回应则 1.5 秒后放弃。
- **含 `☰` 的内容滚动错位**：`☰..☷`（八卦）及 Unicode 15/16 新增的 18 个 emoji 是固定 2 格宽，但宽度表漏了它们，按 1 格算——与上一条同样的错位，探针抓不到（不是歧义类，是表不全）。已补全，并加两个完整性测试枚举全部标准宽字符区间，防止再漏。
- **视图未滚动时一行内容原位变化被判成滚动**（`detectShift`）：待执行工具的 `Elapsed` 计时行每秒刷新时可能被当成一次向上滚动，终端真的滚了而模型不知情。现在只要本帧报告了滚动位置且增量为零，就不再走底部增长的回退判定。
- **工具开关关了还能被调用**（Web 设置页 → 工具）：关闭的工具只是不再声明给模型，执行入口却不看开关状态，模型幻觉出一个被关闭的工具名照样执行——例如关掉 `bash` 后命令仍可能跑。现在执行时拒绝（返回 `switched off in settings`）。同页另外两个问题一并修复：把所有开关拨回「默认」时发 `null`，后端解析只认数组，旧值一直留着，关掉的工具再也打不开；拨动任一内置开关会把 commandTools 全部静默关掉。

### 新增

- **Web 设置页适配手机**：此前只有工作页有窄屏布局，设置页在手机上左侧菜单占掉三分之一屏、表单字段溢出。现在 ≤900px 时菜单变为抽屉（内容区左上角 ☰ 按钮打开，点遮罩或选一项自动关闭），表单纵向堆叠、字段全宽，模型编辑器由 6 列表格改为每个模型一张两列卡片。桌面端布局不变。

## [0.5.1] - 2026-12-22

### 修复

- **Windows `--update` 自我替换被 OS 锁死**：运行中的 exe 被内核锁住，`installBinary` 的「写 sibling → rename 覆盖」在目标就是运行中的自己时返回 sharing violation，报 `cannot replace …\ycode.exe — close running ycode sessions and retry`（在 ycode 里跑 `ycode --update` 自己锁自己）。现在检测自我替换时先把旧文件 rename 到 `ycode.exe.old`（Windows 允许 rename 已打开的 exe），新 exe 就位后尽力清理；失败时回滚不留半成品。POSIX 不受影响。

### 新增

- **Web 设置页「子代理」section**：subagent 定义（`~/.ycode/agents/*.md` 全局 + `<项目>/.ycode/agents/*.md` 项目）之前只能手改文件，现在有完整管理界面——全局/项目两段列表（`discoverSplit` 拆分，项目同名条目带「覆盖全局」徽标）、卡片展示名称/描述/工具/模型/思考等级、齿轮行内编辑（frontmatter 全字段 + 系统提示词 textarea）、删除、添加表单（作用域全局/项目）。新增 `set_agent` RPC（add/update/remove，序列化 frontmatter + 正文写盘，写后重新 discover + `subagent_tool.install` 热生效——模型的工具描述里 agent 名单即时更新）。`get_settings` 返回 `agentUser`/`agentProject`。

## [0.5.0] - 2026-12-21

### 新增

- **Web 设置页「工具」section 完整可用**：内置工具开关列表（13 个注册工具，初始状态取自解析后的默认集 `defaultToolSet`，按 +/- 修饰符语义保存 `defaultTools` 并热生效——`resolveDefaultTools` → `activateOnly`，MCP 工具保持 active 不受影响）、权限模式（off/strict/custom）+ 权限规则编辑器（tools/bash 两组 pattern→action 规则，增删改 + default 兜底动作，写全局 settings.json）、commandTools 编辑器（name/command/description/argsStyle/timeoutSec 增删改，保存后后端重注册热生效）、MCP 工具只读小节（由 MCP 设置管理）。`get_settings` 相应补全 `registryTools`（注册表全量 + active/mcp 标志）、`defaultToolSet`、`permission`（合并后）、`permissionGlobal`（全局文件原文，避免项目规则被折叠进全局保存）、`commandTools`。
- **Web 设置页项目切换**：设置页之前锁定在 GUI 启动目录的项目（`get_settings` 用进程 cwd），现在顶部有项目下拉——默认「跟随当前会话」（侧边栏切换会话时设置页自动跟进该项目），也可手动锁定任意已知项目。项目覆盖设置、项目记忆、项目 MCP、项目技能、信任状态都按目标项目回答；`get_settings`/`set_setting`(project)/`set_memory`/`set_mcp` 接受 `cwd` 参数，信任状态按目标项目动态解析（复用 TUI 的解析顺序：已存决定 → 无受控资源 → defaultProjectTrust）。

### 变更

- **Web「模型设置」section 细化**：供应商列表带模型数角标；API 协议下拉按 wire protocol 过滤；「拉取模型」按钮（OpenAI 兼容端点 `GET {baseUrl}/models`，已有模型保留用户编辑的 ctx/max/reasoning 不覆盖，新模型追加，双重去重）；API Key 留空保留原值（浅合并）。
- **Web「MCP 服务器」section 细化**：全局（~/.ycode/mcp.json）/项目（.ycode/mcp.json）两段独立列表（`loadSplit` 拆分，不再合并），项目同名条目带「覆盖全局」徽标；每条支持启用/禁用切换、齿轮图标行内编辑（stdio: command/args/env；http: url/headers）、删除；添加表单支持类型（stdio/http）+ 作用域（全局/项目）+ 环境变量；表单两列 grid 对齐。
- **Web 搜索免 key 引擎（bing / 360）**：`web_search` 原来只有 3 个要 API key 的引擎（tavily/brave/bocha），零配置直接报「no search provider configured」。新增两个免 key 引擎兜底——**bing**（cn.bing.com HTML 解析，大陆可直连）和 **360 搜索**（www.so.com；`SO_USE_MOBILE=1` 切 m.so.com）；auto 链变为 tavily → brave → bocha → bing → so，**零配置开箱即用**，也可 pin 单一免费引擎（TUI `/settings` 与 Web 设置页下拉同步加选项）。百度/搜狗实测是 302 验证码墙（桌面+移动均然），放弃。顺带修掉 `urlEncode` 两个潜伏 bug（bufPrint 返回值被忽略导致每次转义泄漏 2 字节未初始化垃圾；`%` 前缀丢失把空格编码成 `20` 而非 `%20`——brave 搜索一直带着垃圾字节没人发现），`decodeHtmlEntity` 补 `&ensp;/&emsp;/&thinsp;/&zwnj;/&zwj;`（bing 摘要实体），bing/so 各加一次瞬时失败重试。
- **循环守卫（loop guard）**：模型有时会用完全相同的参数反复调用同一个工具（pi issue #9637 实测 220+ 次 `bash echo noop`），每次重读全量缓存上下文、毫无进展。pi 核心至今没有防护（loop-guard 扩展 #9539 未合入），ycode 原生实现：FNV 指纹 + 连续计数，第 3 次相同调用警告，第 6 次起直接 block（返回模型可见的 error 提示换参数/换工具/文字作答），任何不同的调用重置计数，每个 prompt 重置。
- **Web 常规页「Web 搜索」细化**：开关之外新增「搜索引擎」下拉（auto/tavily/brave/bocha，auto = 依次尝试已配置密钥的引擎）+「搜索 API Key」输入（get_settings 返回掩码 ••••+后 4 位，留空保留原密钥，填 `__CLEAR__` 清除）。`set_setting` 对 webSearch 浅合并，页面只发 `{provider}` 或 `{apiKey}` 不会丢 `enabled`。
- **Web 设置页输入框/下拉框统一美化**：MCP 添加/编辑表单的控件用 `sfield text` 类但 CSS 只定义了 `.select.sfield`，这些控件完全没样式、回退到浏览器原生外观。改为统一 `.sfield` 基础规则：圆角 8px、subtle 底色、hover 边框提亮、focus 紫色光晕、placeholder 淡化；select 去掉原生箭头改自绘 SVG 箭头；textarea 可纵向拉伸。
- **Web 设置页开关行对齐**：toggle() 之前把名称+开关整体塞右列，各行开关位置随名称长度浮动。改为名称+提示放左列、开关本体右对齐——与下拉/输入行同一布局，常规/项目设置/工具三页统一。
- **Web 工具开关拨动即保存**：内置工具开关之前只改本地状态、要点「应用工具开关」按钮才落盘——拨了不点按钮，重进页面还是原状态，容易被误认为开关不生效。现在与其余 section 一致：拨动即持久化 + 热生效，按钮移除。

### 修复

- **工具开关「只能开一个」**：+/- 修饰符的 diff 基准之前是解析后的当前集（已吸收早期自定义），保存 B 时 A 的修饰符丢失——开 find 就把 grep 关掉。基准改为内置默认集（`get_settings` 新增 `builtinDefaultTools`）。
- **记忆工具/项目记忆开不了（项目 overlay 遮蔽）**：与权限模式同根因——项目 `.ycode/settings.json` 的 `memory` 条目在 reload（全局→项目）时遮蔽全局值，设置页读合并结果，保存后立即被弹回。全局保存 `memory`/`webSearch` 时自动 strip 项目 overlay 的同名键（`stripProjectKey` 泛化自 permissionMode 版）。
- **权限模式保存无效（项目 overlay 遮蔽）**：项目 `.ycode/settings.json` 里的 `permissionMode` 在 reload 时总是覆盖全局值，UI 弹回原值。全局作用域保存 `permissionMode` 时自动 strip 项目 overlay 的同名键。
- **旧 Service Worker 回退无 ⚙ 按钮的旧页面**：sw.js 导航请求是 network-first + 缓存回退，服务器不可达时端出 v0.4.7 时代的缓存 index.html（无 ⚙ 按钮、无 stale-worker guard），旧页面又永远检测不到自己过期。导航改 network-only：服务器死了就诚实失败，不再回退旧壳。
- **设置页保存后切 section 往返显示旧值**：`data` 是打开设置页时缓存的 `get_settings` 快照，保存成功后不刷新——拨工具开关 toast 显示已保存（settings.json 确实改了），切到别的 section 再切回却显示保存前的值，看起来像保存没生效。`saveSetting` 成功后现在失效快照并重新拉取渲染，所有 section 的即时保存都受益。
- **`get_settings` 输出的 `permission.default` 多一个引号（`""allow""`）导致整个响应非法 JSON**：设置页所有 section 永久「加载中…」（前端 `JSON.parse` 静默丢弃），curl 肉眼不可见、浏览器 fetch-stream 才能定位。此前 MCP env 双引号是同类问题的一处，这处是第二处。
- **`get_settings` 响应被 MCP env 双重引号破坏成非法 JSON**：`jsonMcpServer` 的 env 块在 `escape()`（自带引号）外又手动加了一层引号，生成 `""NODE_PATH"":""/path""`——整个响应变成非法 JSON，前端 `JSON.parse` 静默丢弃，设置页永远「加载中…」。只影响 mcp.json 里带 `env` 的服务器（mock 测试环境没有，之前验证没抓到）。env 键值改走 `escape()` 单引号，加回归测试。
- **Web 设置页刷新后空白/永远「加载中…」（deep-link 启动竞态）**：刷新/书签直接落在 `#settings/<section>` 时，deep-link 在脚本加载时就 `openSettings()` → `get_settings`，但 app 的 SSE 流要等 `/api/health` 完成后才建立——早发的响应广播给 0 个订阅者即丢失，`await rpc(...)` 永久挂起，页面卡在「加载中…」且无任何报错。现在三层防护：① `openSettings` 立即渲染（菜单是静态数据，不依赖 `data`）+「加载中…」占位，永远不再空白；② `api.rpc` 全局加连接守卫（SSE 未连上时先等，15s 上限）+ 30s 往返超时（回合类命令 prompt/steer/follow_up/bash 豁免——它们的响应本来就要等回合结束才回来），任何 RPC 不再可能永久挂起；③ `ensureLoaded` 失败自动重试 3 次（每次有界），断连窗口/响应丢失都会自动恢复。另外：同文档 hash 导航（地址栏敲 `#settings/…`）现在也会打开设置页。

## [0.4.8] - 2026-12-20

### 新增

- **Web 设置页（⚙，参考 zcode 布局）**：header 新增 ⚙ 按钮，打开全屏设置页（Esc / 返回键退出），左侧分组菜单（基础设置 / Agent 能力 / 项目 / 其他）+ 搜索过滤，右侧九个 section：
  - **常规**：默认模型/供应商、思考级别、自动压缩、记忆/上下文文件/图片/Web 搜索等开关，即时保存（`set_setting`，全局/项目两个作用域）。
  - **外观**：主题网格（内置 + 自定义主题），点击即换。
  - **模型设置**：供应商双栏编辑器（列表 + 详情），名称/ID/Base URL/API 协议/API Key（掩码 + 👁 显隐，留空保留原值）/模型行（id/名/上下文/上限/推理）增删改；保存后后端热重载 `cfg.models`，聊天模型下拉即时同步（`set_provider`）。
  - **记忆**：全局/项目记忆条目列表（与 TUI 的 memory 工具共享同一批 MEMORY.md 文件，带时间戳），一键添加（长期/今日/待办三目标）与删除（`set_memory`，复用 memory.zig 的 writeEntry/forgetLines 同路径）；删除后自动清理孤儿时间戳行。
  - **工具**：权限模式、默认工具列表（留空 = 全部）、commandTools 只读展示。
  - **MCP 服务器**：全局/项目服务器列表（状态点 + 来源标签 + 删除），底部 stdio 添加表单（`set_mcp`，TUI 下热重连）。
  - **技能**：已发现技能只读列表（名称/描述/路径）。
  - **项目设置**：跟随当前项目 cwd，记忆用全局/用项目、MCP 用全局三个开关，只写 `<项目>/.ycode/settings.json`，不影响全局。
  - **关于**：版本、Agent 目录、项目信任状态 + 官网/GitHub/Gitee 链接。
- **`get_settings` 只读 RPC**：一次性聚合返回版本、全局/项目设置快照、providers（apiKey 掩码）、MCP 服务器、记忆原文、技能列表、项目信任状态，供设置页渲染。

### 变更

- **Web 压缩上下文改用 `/compact` 命令**：工具栏的 ≡ 压缩按钮移除，压缩统一从输入框的 `/compact`（可带压缩指令，如 `/compact 保留关键决策`）触发，与 TUI 的斜杠命令对齐；走的是同一压缩实现、同一响应格式（压缩后的 usage、转写重同步、失败时的具体 HTTP 错误都照旧）。

### 修复

- **JSON 重复键导致写命令静默丢弃（DuplicateField）**：Zig 0.17 的动态 JSON 解析器对同一对象内的重复键直接报 `DuplicateField`；而 RPC 信封本身带顶层 `id`（响应关联 id），`set_provider` 的 payload 又带一个顶层 `id`（供应商 id）——服务端 `enqueue` 预解析失败后既不提交任务也不回显 id，客户端的 `await rpc(...)` 永久挂起（保存按钮点了没反应、无报错）。现在供应商 id 改走 `providerId` 字段，payload 顶层不再有重复键；`handleLine` 的兜底解析同理受益。
- **`get_settings` 的 MCP 列表输出非法 JSON**：`jsonMcpServer` 里 `source` 字段手动拼了开/闭引号、值又经 `escape`（自带引号）输出，生成 `"source":""user""` 双引号——MCP 列表非空时整个响应 JSON 非法，客户端 `JSON.parse` 抛异常后设置页卡死（空列表时侥幸合法所以一直未暴露）。现在去掉手动引号，统一由 `escape` 输出。
- **Web 错误信息缺失具体原因**：网络/限流失败时 Web 只显示 `prompt failed: HttpError`，真正的服务端报错（如 429 的“您已达到每周/每月使用上限，您的限额将在 … 重置”）只打印在终端日志里。现在 prompt/steer/follow_up 的失败响应带上 provider 记录的错误详情（HTTP 状态 + 服务端 body），与 TUI 的 `addErrorLine` 同源。
- **Web 命令菜单方向键选中项滚出视野**：`/` 命令菜单和 `@` 文件菜单是可滚动窗口（最高 280px），方向键移动选中项时从不滚动容器，选中项走到屏幕外后只能用鼠标滚轮跟。现在移动选中项时 `scrollIntoView({block:'nearest'})` 最小距离滚动跟随，可见时不跳。
- **Web 上下文比例虚高（缓存双重计数）**：OpenAI 兼容接口的 `prompt_tokens` **已包含** `cached_tokens`，但 Web 用量条用 `input + cacheRead + output` 算上下文，把缓存前缀数了两遍（实际 46% 的上下文显示成 90%；刷新"变正常"是因为 get_state 走的是字符估算而非 usage）。现在各协议适配器在解析 usage 时按各自语义算出真实的 `context` 字段（OpenAI/Responses/Google 的 input 已含缓存；Anthropic 的 input 不含、需加回），Web 用量条直接用它，与 TUI 一致。
- **Web 回合结束后卡在"工作中"**：`agent_settled` 是 fire-and-forget 的 SSE 事件，EventSource 断连重连时会丢；丢了后客户端 `tabBusy` 永远为 true——界面卡在"工作中"（时间停在 0s）、之后每条消息都走 streaming→steer 分支（"steering 永远发不出去"）。现在 prompt 的 RPC 响应（成功**和**失败都带）携带服务端的真实回合状态（`isStreaming`/`turnStartedAt`/`queued`），客户端在每次 prompt 应答时与服务器对账；`agent_settled` 同时清掉 `tabStartedAt`（残留的上一轮开始时刻正是"时间 0s"的来源）。
- **Web 空闲时 steer/follow-up 永久卡队列**：队列只有**运行中**的回合才会消费；当客户端 streaming 标志陈旧（丢了 `agent_settled`）而服务端其实空闲时，排队的消息永远不被消费。现在服务端是回合活跃性的权威：`steer`/`follow_up` 到达时若无活跃回合，直接用它开一个新回合（并发出 `steering_injected`/`follow_up_started` 事件让客户端清掉 pending 行、显示用户气泡），不再静默入队。

## [0.4.7] - 2026-12-19

### 修复

- **GUI Light 主题输入卡顿**：亮色主题派生 token 大量使用 `color-mix(in srgb, var(...) ...)`，而自定义属性以原始 token 列表继承——每个使用它的元素都在计算值阶段重算该 mix，长会话下每次强制回流（输入框逐键 autosize 测量）都会对每个节点重跑几十个 color-mix，导致亮色打字明显滞后、暗色（全字面量 token）正常。现改为预计算字面量色值（与原 var() 形式对内置亮色调色板产出的结果一致），暗色主题不受影响。
- **TUI 编辑器拖选/滚动修复**：编辑器窗口常只有单行文本，相邻两行边框现在也算编辑器目标（钳到首/末可见行），点落到边框上不再吞掉整个拖拽手势（"输入框文字难选中"）；拖拽钉在编辑器上/下边缘外时按 tick 自动滚动（原先只在恰好到达滚轮事件时才推进，拖出边缘后选择卡住）；流式期间指针悬停编辑器行时滚轮优先滚编辑器窗口、拖拽钉边优先于滚轮方向，到滚动尽头再落回下方正文。
- **TUI 双击选词复制的双重解锁**：双击选词路径的 `defer unlock` + 手动 unlock 组合在复制分支（`copyToClipboard` 内部会再锁渲染互斥量写 OSC 52）上双重解锁、损坏互斥量状态（编辑器选词卡顿）。改为单一出口统一解锁。
- **HTTP 错误响应导致进程崩溃（use-after-invalidate）**：`std.http` 的 `head.bytes` 指向 reader 内部缓冲，文档明确其“在后续消费流时失效”；而 OpenAI/SSE 错误分支先读完错误 body、再读 `head.bytes` 取 `retry-after`/`x-should-retry`——踩中已失效内存（测试中表现为毒化地址 `0xaaaa…` segfault）。任何一次 4xx/5xx（限流、鉴权失败、代理拦截页）都可能让 ycode 整个崩掉。现在在读 body 之前先取出重试提示；`retryAfterMs`/`shouldRetryHeader` 另对无 CRLF 的畸形 head 加了防御（`HeaderIterator.init` 遇到会直接 panic）。
- **非 tty stdin 下 TUI 看门狗崩溃**：`watchMain` 对 fd 0 无条件 `tcgetattr`，而 `std.posix.tcgetattr` 对非 ENOTTY 的 errno 走 `unexpectedErrno` 直接 abort（`catch return` 没机会执行）——测试、管道 stdin 等场景整个进程崩掉。现在先 `isatty` 检查，非 tty 用 `poll` 超时读代替 termios VTIME。
- **GUI 侧边栏“工作中”转圈动画消失**：zpi→ycode 改名（`4c8435f`）时 `render.js` 已用 `ycode-spin` 类，但 CSS 仍定义 `.zpi-spin`——类名不匹配导致 6 个圆点 `opacity: 0` 且无布局，spinner 完全不可见。CSS 统一改回 `ycode-spin`（含 `--ycode-spin-dot/gap` 变量），并清理 `zpi-run-pulse`/`zpi-pulse`/`zpi-modal-in` 等残留 keyframes 名称。

## [0.4.6] - 2026-12-19

### 修复

- **滚动条错位回归（v0.4.5 引入）**：滚动条字形是带 SGR 颜色序列的样式串，`overlay.zig` 用 `visualWidth()` 测宽时把转义字节算成可见列（≈10–20 列），"宽字形左移"分支在所有平台误触发——滚动条被画到离右边缘十几列的屏幕中间、补位空格覆盖正文。改用 `visibleWidthEsc()`（跳过转义、只算可见格）并补样式字形回归测试。
- **图片区域滚动条断开**：Kitty 图片放置前预清空占据的整行（含滚动条列），而滚动条增量绘制按旧状态跳过这些行，导致滚动条在图片高度内整段消失。现在图片分支清行后标记覆盖行强制补画，图片行改直接在滚动条列画裸字形（不再重发整个 APC payload）。
- **GUI Light 主题重制**：修复亮色模式"灰蒙蒙"——派生色不再走暗色混色公式（原 `--bg-term` 把 `#f5f5f5` 混黑成脏灰）；纯白画布 + 浅冷灰侧栏/代码卡分层、高对比墨色排版；错误框/告警条/审查徽章/Diff 增删配色/弹窗阴影/遮罩全部换亮色语义 token；工具块亮色卡片化、`color-scheme: dark light`、亮色滚动条。暗色主题像素级不变。
- **GUI 无模型引导页 `pi.dev/providers` 残留链接**：改为 ycode 自己的 Wiki 配置文档（`ycode.yumakeji.cn/wiki/config.html`）。

## [0.4.5] - 2026-12-19

### 修复

- **Steering 队列收尾续跑（对齐 Node pi `runLoop`）**：当模型输出最终总结时，排队的 steering 消息不再只追加进上下文就提前结束，而是继续驱动下一轮执行直至队列清空（同时保持 steering 优先于 follow-up 及 one-at-a-time / all 语义）。
- **`edit` 工具中文匹配修复**：新增 Unicode 17.0 NFKC 规范化（`src/tools/nfkc.zig`），解决全角标点、全角空格、零宽字符导致的中文替换匹配失败；修复 `edit_diff.zig` 模糊匹配 UAF/泄漏、`registry.zig` 字符串化 `edits` 参数 UAF 及 UTF-8 边界截断越界。
- **流式工具调用中途按 ESC 打断后不再永久 HTTP 500**：修复 OpenAI / Anthropic / Responses / Google 四家协议适配器与 `src/core/agent.zig` 在 ESC 中断后残留截断 JSON `tool_calls`（缺少闭合引号）导致后续请求永久 500 报错的问题。
- **子进程彻底脱离控制终端（`spawnNoTty`）**：POSIX 下使用 `setsid()` 脱离控制终端（Windows 下使用 `CREATE_NO_WINDOW`），并移除 `GPG_TTY`、设置 `SUDO_ASKPASS=false`，杜绝 `bash` 后台命令（如 `nohup`、`sudo`、`ssh`、`git`）向 TUI 输入框写入 `Password:` 等原始提示。
- **`fetch_content` 乱码与 TUI 界面错乱修复**：请求显式携带 `accept-encoding: identity`（保留 gzip/deflate/zstd 解压兜底），新增 GBK/GB18030/Windows-1252 字符集检测转码、HTML 实体解码、UTF-8/C0/C1/bidi 清洗与 UTF-8 安全截断；同步加固 `tool_block.zig` 与 `width.zig` 的 UTF-8 校验。
- **Windows 默认 `cmd.exe`（conhost）全链路修复**：`terminal.zig` 修正 22 字节 `CONSOLE_SCREEN_BUFFER_INFO` 并以可见视口 `srWindow` 替代 9001 行滚动缓冲 `dwSize`，`enterRawMode` 补齐 `ENABLE_EXTENDED_FLAGS | ENABLE_MOUSE_INPUT | ENABLE_WINDOW_INPUT`（关闭 QuickEdit 冻结并开启缩放事件），`probeCharWidth` 保存并恢复光标；`keys_windows.zig` / `keys.zig` 改用 `WaitForSingleObject` 事件驱动并排空 `KEY_UP`（ESC 延迟从 ~495ms 降至 ~20ms），修正 `srWindow` 鼠标坐标偏移、带修饰键的 `Delete/PgUp/PgDn/F1-F12` 与欧洲键盘 `AltGr`；`terminal_probe.zig` 为现代 VT conhost 开放 24-bit TrueColor；`width.zig` / `overlay.zig` 补全 `×/±/°` 歧义宽并防止 2 格宽滚动条溢出换行；`sanitize.zig` 在 Windows Terminal 中保留 Emoji；`registry.zig` / `shell.zig` / `platform.zig` 为 Windows 下 `bash` 工具补齐 PowerShell UTF-8 前缀与退出码后缀、零初始化 `taskkillTree` 的 `STARTUPINFOW` 并使用 `CREATE_NO_WINDOW`，为 `windowsEnvGet` 增加自旋锁与 8 KiB 缓冲。

## [0.4.4] - 2026-12-18

### Fixed

- **Windows PowerShell 5.1 安装修复**（官网 `irm | iex` 路径）：`?` 空合并运算符仅 PS7+ 支持导致 5.1 解析报错、注释 em dash 在 5.1 的 ISO-8859-1 解码下乱码、5.1 默认不加载 `System.Net.Http` 需 `Add-Type`；`--install` 现在会设置用户 PATH。
- **`/login` 列表截断**：`LOGIN_MAX` 32 → 64，catalog 全部 34 家 provider 都能列出（此前按名称排序后 `zai` / `zai-coding-cn`（GLM）被静默截断）。

## [0.4.3] - 2026-12-18

### 修复

- **网络黑洞时 connect 阶段 ESC 无法中断**（`26e9fa8`）——DNS/TCP/TLS 卡在裸阻塞 syscall 上时，
  working 状态按 ESC 完全无效（SYN 黑洞 ~75s，TLS 握手黑洞无限挂死）。新模块 `connect_guard`：
  把 `client.request()` 丢进 `Io.Select` 竞速，主线程 50ms 轮询 abort + 30s connect 预算。
  接线全部 7 处网络调用点（4 个 provider 的 SSE、web 三件套、llama watch、models_api）；
  budget 超时还会短路 provider retry（原来不可达网关 3×30s+backoff=93s 静默重试 → 现在一次报错）。
  实测：黑洞 + ESC → 5.1s 退出；黑洞无 ESC → 30.2s 一次明确报错。
- **write/edit 块展开收起与 pi 对齐**（`c526d79`）——流式中的 write 块不响应 Ctrl+O（渲染时
  没传 expanded，切换也不重建 live 行）；edit 完成后的 diff 全量渲染无法收起。对齐 pi：
  live 块随全局状态渲染；edit diff 收起时预览 6 行 + `ctrl+o to expand` 提示，展开上限
  40 行（pi DIFF_LINE_CAP），仍截断时提示翻转为 `to collapse`。
- **shell 工具超时严重滞后**（`2abb124`）——timeout 90s 实际 ~2 分钟、900s 实际 ~20 分钟。
  根因：轮询循环靠 `elapsed += 10ms` 累加计时，而 macOS 的 nanosleep 每次超睡 ~2ms
  （实测 +23%）。改为读真实时钟算 deadline，5s 超时实测过冲仅 7-10ms。
- **fetch_content 标题分支 double-free**、**web 工具 ESC 中断与 segfault**（0.4.2 后期，详见对应 commit）

### 新增

- **Ctrl+O 展开状态持久化**（`dcb54f3`）——对齐 pi `display.tool_outputs_expanded`：
  Ctrl+O 切换时写回 settings.json，重启 / `-c` 恢复会话后保持；settings 菜单新增
  "Tool output expanded" 项，切换即生效并重绘全部工具面板。
- **官网使用 Wiki**（`819e843`）——8 页手册：快速开始 / 命令与快捷键 / 配置详解 / 权限门 /
  信任与安全模型 / MCP 服务器 / Subagent 与 Skills / 故障排查（ycode.yumakeji.cn/wiki/）。

### 测试

- 新增 `test:connect` 套件（黑洞竞速 / budget / ConnectionRefused 透传），CI 同步接入。

## [0.4.2] - 2026-12-17

### 修复

- **web 工具**：ESC 中断卡死的 fetch_content/web_search（原来 5 分钟挂死）+ 修复 segfault（`b9ef4ee`）
- **fetch_content**：`std 0.17 request()` 需要 `sendBodiless()`，此前总是失败（`21ed243`）；
  标题分支 double-free（`357bdcd`）
- **TUI 退出速度**：teardown 排水原本无条件等 300ms+1.5s，现按需触发（`1a5e555`）
- **trust 面板系列**：启动信任提示不可见（`bf37277`）、面板残留到主屏（`a1a5622`）、
  信任后退出 CPR 泄露（`f505750` 等）、CPR 自愈风暴（`4d55e96`）、DSR 回显泄露（`cae03eb`）
- **CI**：修复 release 触发、权限、Windows runner 路径/解压、zig 安装目录等系列问题

## [0.4.1]

- 早期修复版本，详见 git log。

## [0.4.0]

- 首个公开大版本：多 provider SSE 流式、MCP、subagent、权限门、checkpoint 等。
