# PRD: zpi GUI —— 本地服务 + 网页界面（含老终端降级）

## 1. Introduction

zpi 目前只有终端 UI（TUI）。在老旧终端上体验很差，尤其是 **Windows 10 自带的 cmd（conhost）**：用户装不了 Windows Terminal，zpi 退出后滚动历史消失、中文乱码、真彩色失效、输入法别扭。这部分用户恰恰是最不该被排除在外的——他们的机器越老，越需要一个好的工具。

本 PRD 解决两件事：

1. **GUI（主体）**：`zpi gui` 启动一个只监听本机的 HTTP 服务，自动打开浏览器，呈现一个 Codex 风格的三栏界面（项目/线程 · 对话 · 变更审查）。网页文件嵌入二进制，零第三方依赖、零前端构建。终端 problematic 的机器上只要有浏览器就能完整使用 zpi。
2. **老终端降级（阶段 0，先行）**：在 GUI 交付前，先让 TUI 在老 cmd 上可用——inline 模式（不进备用屏幕，输出进滚动回溯区）、自动开启 UTF-8/VT、`zpi doctor` 终端能力诊断。这些能力探测代码和 GUI 共享。

GUI 不是替代 TUI，而是第三个前端：TUI、`--mode rpc`（IDE 扩展用）、GUI 共用同一个 core（agent / tools / sessions / config），共享 `~/.pi/agent` 配置和会话。

## 2. Goals

- **G1** Win10 cmd 用户在不能升级终端的前提下，`zpi gui` 一条命令 + 浏览器即可完整使用 zpi（对话、工具、会话、模型切换），全程无需理解终端能力问题。
- **G2** `zpi gui` 从执行到浏览器出现可交互界面 ≤ 2 秒（本机，M1 级机器；冷启动 ≤ 3 秒）。
- **G3** 流式输出顺滑：每秒 ≥ 30 帧的增量更新，无整页重排抖动；工具调用从开始到结束的 UI 延迟 ≤ 100 ms。
- **G4** 中文完整支持：输入法组合、字体、换行、宽度（在 GUI 中零已知问题）。
- **G5** TUI 在老 cmd 上的三大痛点至少解决两个：滚动历史可回看（inline 模式）、乱码（UTF-8/VT 开关）。
- **G6** 安全底线：本机服务不可被本机其它进程之外的任何一方访问；远程模式必须在 HTTPS 下或显式确认风险后才能启用。
- **G7** 不破坏现有：TUI 与 stdio RPC 的行为和测试全部不变；二进制仍为单文件、零依赖；`zig build` 和 Windows 交叉编译保持干净。

## 3. User Stories

### 阶段 0：老终端降级

#### US-001: `zpi doctor` 终端能力诊断
**Description:** As a zpi 用户, I want 一条命令告诉我当前终端支持什么、zpi 做了哪些降级, so that 我能知道为什么显示异常以及怎么修。

**Acceptance Criteria:**
- [ ] `zpi doctor` 输出：终端类型探测（TERM / COLORTERM / WT_SESSION / conhost / macOS Terminal / tmux）、颜色能力（truecolor / 256 / 16）、UTF-8 支持、CJK 宽度处理方式、是否检测到备用屏幕、当前生效的降级项
- [ ] 在 macOS Terminal 和 Windows conhost（通过 CI 或虚拟机）下各跑一次，输出不崩溃、字段完整
- [ ] `zpi doctor` 退出码：有降级生效时为 0（不是错误），并打印"建议：使用 zpi gui"
- [ ] 单元测试：探测逻辑对 6 组以上环境变量组合给出预期结论
- [ ] `zig build` 通过

#### US-002: inline 模式（不进备用屏幕）
**Description:** As a 老 cmd 用户, I want zpi 的输出留在终端的滚动回溯区里, so that 我能往上翻看历史，退出后内容还在。

**Acceptance Criteria:**
- [ ] 环境变量 `ZPI_ALT_SCREEN=0` 启动时不发送 `\x1b[?1049h`，所有输出写入主缓冲区
- [ ] 自动检测：conhost（无 `WT_SESSION`、`TERM_PROGRAM` 非 vscode 等）默认启用 inline 模式；`ZPI_ALT_SCREEN=1` 可强制关闭
- [ ] inline 模式下输入框仍固定在底部可用（每轮渲染重绘最后一行），Ctrl+C/Ctrl+D/Esc 行为与 alt-screen 模式一致
- [ ] inline 模式下流式输出只追加，不回滚清除已有内容
- [ ] `zig build` + 全部现有测试通过；TUI 测试套件新增 inline 模式用例 ≥ 3 个
- [ ] 在真实 conhost（虚拟机）验证：运行 3 轮对话后退出，终端窗口里能看到全部历史

#### US-003: Windows 终端 UTF-8 / VT 自动开启
**Description:** As a Win10 cmd 用户, I want zpi 启动时自动把控制台切到 UTF-8 并开启虚拟终端处理, so that 中文不乱码、颜色序列生效。

**Acceptance Criteria:**
- [ ] 启动时调用 `SetConsoleOutputCP(65001)` + `SetConsoleCP(65001)` + `ENABLE_VIRTUAL_TERMINAL_PROCESSING`
- [ ] 开启失败（1903 之前的 conhost）时静默降级为 16 色并禁用光标控制，不崩溃
- [ ] 在真实 Win10（虚拟机）验证：中文显示正确，`zpi doctor` 报告 truecolor 或 256 色生效
- [ ] Windows 交叉编译 `zig build -Dtarget=x86_64-windows-gnu` 无错误

---

### 阶段 1：GUI MVP

#### US-004: `zpi gui` 命令与本地服务
**Description:** As a 用户, I want 执行 `zpi gui` 后浏览器自动打开 zpi 界面, so that 我不用配置任何东西就能开始用。

**Acceptance Criteria:**
- [ ] `zpi gui` 启动 HTTP 服务，默认端口随机（`:0`），绑定 `127.0.0.1`，启动后 ≤ 2 秒内自动打开浏览器
- [ ] 终端打印一行 `zpi gui · http://127.0.0.1:<port>/?token=<token>`；`--no-browser` 只打印不打开
- [ ] `--port <n>` 指定固定端口；端口被占用时打印明确错误并提示 `--port 0`
- [ ] 服务只接受 `Host: 127.0.0.1:<port>` 或 `localhost:<port>` 的请求，其它 Host 返回 403
- [ ] 无 token 或 token 错误的请求返回 401；token 在启动时随机生成（≥ 128 bit）
- [ ] Ctrl+C 关闭服务，退出码 0；浏览器页签此时显示"连接已断开"
- [ ] 服务单元测试：Host 校验、token 校验、404、静态文件 MIME 正确
- [ ] `zpi --help` 列出 `gui` 子命令
- [ ] `zig build` 通过，二进制体积增量 ≤ 300 KB（嵌入网页前）

#### US-005: 嵌入网页与首屏
**Description:** As a 用户, I want 打开页面立刻看到界面而不是白屏, so that 我相信它在工作。

**Acceptance Criteria:**
- [ ] `src/web/` 下的 HTML/CSS/JS 通过 `@embedFile` 嵌入二进制；`/`、`/app.js`、`/app.css` 由服务提供，MIME 正确，`Cache-Control: no-store`
- [ ] 首屏（无会话）显示：左侧项目/线程栏（空态文案）、中间欢迎语 + 输入框、右侧变更栏（空态）；无 JS 错误
- [ ] 页面加载到可输入 ≤ 500 ms（本机，DevTools Performance 面板验证）
- [ ] 调色板取自 `theme.zig` dark 主题（accent `#a798d7`、userMessageBg `#213b49`、border `#5fa8cc`、bg `#0f1113` 等），在 CSS 中以变量声明并注释来源
- [ ] 零第三方 JS/CSS 依赖（`grep -c "http" src/web/*.js src/web/*.css` 不含外链）
- [ ] 在浏览器（Playwright）截图验证 1280 和 390 两种宽度无布局错乱
- [ ] `zig build` 通过

#### US-006: 会话流式对话
**Description:** As a 用户, I want 在网页里发消息并看到流式回复, so that 我像在 TUI 里一样和模型对话。

**Acceptance Criteria:**
- [ ] 输入框支持多行（Enter 发送 / Shift+Enter 换行），中文输入法组合期间 Enter 不触发发送
- [ ] 发送后用户消息立即出现在对话区（乐观渲染），通过 SSE 收到的助手增量按 token 追加，不整段替换
- [ ] 流式期间输入框可用（可继续输入），发送按钮变为"停止"，点击后 ≤ 100 ms 内发送 abort，模型输出停止并标记"已中断"
- [ ] Markdown 渲染：代码块带语言标签和复制按钮；行内 code；列表；标题；粗体
- [ ] 错误（模型 4xx/5xx、网络断）在对话流内联显示为红色错误块 + "重试"按钮，不弹窗、不白屏
- [ ] 用 mock provider（本地 SSE fixture）跑 Playwright E2E：发送 → 收到 3 个 chunk → 完成；中途 abort → 已中断；模拟 500 → 错误块 + 重试
- [ ] `zig build` 通过；SSE 协议处理单元测试 ≥ 5 个

#### US-007: 工具调用块
**Description:** As a 用户, I want 每次工具调用显示为一行可展开的块, so that 我知道 zpi 在做什么而不被输出淹没。

**Acceptance Criteria:**
- [ ] 工具开始时显示 `▸ read src/ai/sse.zig`（图标 + 名称 + 参数摘要），运行中显示旋转指示，结束后显示耗时 + 成功/失败状态色
- [ ] 点击块展开完整参数与输出（输出超过 20 行时内部滚动）
- [ ] 同一轮内多个工具调用按时间顺序排列；进行中的块有视觉区分（accent 边框）
- [ ] 展开状态在该会话内保持（切换会话再回来仍是展开）
- [ ] Playwright 验证：mock 一次含 2 个工具调用的回复，两个块按序出现，状态色正确
- [ ] `zig build` 通过

#### US-008: 模型 / 思考等级 / 命令
**Description:** As a 用户, I want 在界面上切换模型和思考等级、使用 `/` 命令, so that 我不用回终端。

**Acceptance Criteria:**
- [ ] 输入框上方工具条：模型选择器（按供应商分组）、思考等级选择器（off/minimal/low/medium/high/xhigh，只显示当前模型支持的档位）
- [ ] 切换模型后 `get_state` 确认生效；切换立即对下一条消息生效
- [ ] 输入 `/` 弹出命令面板（来自 `get_commands`），支持键盘上下选择、Enter 执行、Esc 关闭
- [ ] `/new`、`/model`、`/help` 等命令在 GUI 中可用；命令结果以系统消息形式显示
- [ ] 零模型环境：首屏显示引导卡（"还没有配置模型" + `/login` 等价入口 + 文档链接），不崩溃
- [ ] Playwright 验证：切换模型 → 发送 → 请求体 model 字段正确（通过 mock 记录）
- [ ] `zig build` 通过

#### US-009: 会话列表与恢复
**Description:** As a 用户, I want 看到历史会话并切换、继续对话, so that 关掉浏览器也不丢东西。

**Acceptance Criteria:**
- [ ] 左栏按项目（cwd）分组列出会话，每组可折叠；当前会话高亮
- [ ] 点击会话加载完整消息历史（含工具块），≤ 1 秒内渲染完成（100 条消息以内）
- [ ] "新会话"按钮创建会话并清空对话区；会话标题取首条用户消息前 30 字
- [ ] 刷新页面后恢复到当前会话（URL 或 localStorage 记住 session id）
- [ ] 会话锁：同一会话被 TUI 占用时显示只读横幅"此会话正在终端中使用"
- [ ] Playwright 验证：创建 2 个会话 → 切换 → 刷新页面 → 仍在第 2 个会话
- [ ] `zig build` 通过

#### US-010: 会话锁
**Description:** As a 同时开 TUI 和 GUI 的用户, I want 同一会话不被两个前端同时写, so that 历史不会互相覆盖。

**Acceptance Criteria:**
- [ ] 会话目录下写入锁文件 `<session>.lock`（pid + 前端标识 + 时间戳），TUI 和 GUI 获取写权限前都尝试加锁
- [ ] 锁持有者进程不存在（pid 已死）时锁自动失效
- [ ] 未获锁的前端对会话只读：输入框禁用并显示横幅；可"接管"（强制获取锁，原持有者下次写入时收到只读提示）
- [ ] `switch_session` / `get_messages` 等 RPC 对未加锁会话仍可读
- [ ] 单元测试：加锁 / 已锁 / 死进程锁 / 接管 四种场景
- [ ] `zig build` 通过；TUI 测试套件无回归

#### US-011: 远程模式 `--host`
**Description:** As a 想从平板操作开发机的用户, I want `zpi gui --host` 让我在其它设备上打开 zpi, so that 我不在电脑前也能用。

**Acceptance Criteria:**
- [ ] `--host 0.0.0.0`（或指定地址）监听非回环地址；未指定 `--host` 时永远是 `127.0.0.1`
- [ ] 非 HTTPS 部署（直连 `http://<ip>:<port>`）时终端打印醒目警告："token 与对话内容将以明文传输，建议通过 nginx 配置 HTTPS"；启动继续
- [ ] 请求 `Origin` 校验：`Origin` 不在白名单（与 Host 同源，或 `--allow-origin` 列表）时返回 403 —— 防 DNS rebinding 与跨站
- [ ] 文档：`docs/remote.md` 给出 nginx 反向代理配置片段（`proxy_pass`、SSE 的 `proxy_buffering off`、`X-Forwarded-Proto` 识别 HTTPS 以抑制警告）
- [ ] 通过 `http://<lan-ip>:<port>/?token=` 在另一台设备浏览器打开并完成一轮对话
- [ ] `zig build` 通过

#### US-012: 审批模式
**Description:** As a 谨慎的用户, I want 一个开关让工具执行前需要我确认, so that 我能控制 zpi 的动作。

**Acceptance Criteria:**
- [ ] 工具条上有审批模式开关，默认关闭（与 TUI 行为一致：自动执行）
- [ ] 开启后每个工具调用在执行前显示"允许 / 拒绝"按钮，对话暂停等待；允许后继续，拒绝后该工具返回"用户拒绝"给模型
- [ ] 等待审批时有醒目的状态提示；可随时关闭审批模式，关闭后待审批项自动放行
- [ ] Playwright 验证：开启审批 → mock 触发工具 → 出现按钮 → 点允许 → 工具执行
- [ ] `zig build` 通过

---

### 阶段 2：Codex 化

#### US-013: 变更审查右栏（简化版）
**Description:** As a 用户, I want 右栏列出本会话修改过的文件并能看 diff, so that 我能审查 zpi 改了什么。

**Acceptance Criteria:**
- [ ] 右栏显示本会话中 `write` / `edit` 工具触碰的文件列表（状态：M / A / D），实时更新
- [x] 点击文件显示该文件本会话累计 diff（统一视图，+/- 行高亮）
- [ ] "全部撤销"按钮：对本会话触碰的文件执行 git checkout（有确认对话框）；单文件撤销按钮同理
- [ ] 没有变更时右栏显示空态文案
- [ ] Playwright 验证：mock 两次 edit → 列表 2 个文件 → 点击看 diff → 撤销一个 → 列表剩 1 个
- [ ] `zig build` 通过

#### US-014: `@文件` 提及与图片附件
**Description:** As a 用户, I want 输入 `@` 搜索文件、拖拽图片进来, so that 我能给模型提供上下文。

**Acceptance Criteria:**
- [ ] 输入 `@` 弹出文件搜索（基于 `git ls-files` + 未跟踪文件，fuzzy 匹配），选择后插入 `@path/to/file`
- [ ] 拖拽或粘贴图片到输入框，显示缩略图和文件名，随消息发送（复用 TUI 的图片附件链路）
- [ ] 图片大小超过 provider 限制时提示并阻止发送
- [ ] Playwright 验证：`@` 搜索 → 选择 → 发送 → mock 收到的消息含 `@path`
- [ ] `zig build` 通过

#### US-015: 底部终端面板
**Description:** As a 用户, I want 一个可折叠的终端面板看 bash 工具的实时输出, so that 长命令的输出我能完整看到。

**Acceptance Criteria:**
- [ ] 底部面板默认折叠为一条 "终端" 标签；展开后显示 bash 工具的 stdout/stderr 流（ANSI 颜色渲染为对应样式）
- [ ] 面板展开时对话区高度自适应，不出现双滚动条
- [ ] 面板有"清空"按钮
- [ ] Playwright 验证：mock bash 输出 50 行 → 展开面板 → 可滚动查看全部
- [ ] `zig build` 通过

---

## 4. Functional Requirements

**服务与安全**
- FR-1: 系统必须在 `zpi gui` 启动时生成 ≥ 128 bit 随机 token，所有 API 请求必须携带（Cookie 或 `Authorization` 头）。
- FR-2: 系统必须只绑定 `127.0.0.1`，除非显式传入 `--host`。
- FR-3: 系统必须校验 `Host` 头；远程模式还必须校验 `Origin` 头。
- FR-4: 系统必须在非 HTTPS 的远程模式下打印明文风险警告。
- FR-5: 系统必须在 GUI 和 TUI 之间实施会话锁（US-010）。

**协议**
- FR-6: 系统必须通过 SSE 推送事件（`agent_start`、`message_update`、`tool_start`、`tool_update`、`tool_end`、`turn_end`、`turn_error` 等，与 RPC 事件同名同构）。
- FR-7: 系统必须通过 `POST /api/rpc` 接受命令，命令名与 stdio RPC 一致（`prompt`、`abort`、`new_session`、`switch_session`、`get_state`、`set_model`、`get_commands`、`get_messages` …）。
- FR-8: SSE 连接断开后，客户端必须能用 `Last-Event-ID` 或 `get_messages` 补齐错过的事件，不丢消息。

**UI**
- FR-9: 系统必须呈现三栏布局（左：项目/会话；中：对话 + 输入；右：变更审查），宽度 < 900px 时右栏折叠为抽屉。
- FR-10: 系统必须支持 Enter 发送 / Shift+Enter 换行，并在 IME 组合期间忽略 Enter。
- FR-11: 系统必须以折叠块展示每次工具调用，可展开查看参数与输出。
- FR-12: 系统必须在零模型环境下显示引导而不是报错。
- FR-13: 系统必须提供审批模式开关，默认关闭。
- FR-14: 系统必须在 `/` 输入时显示命令面板。

**TUI 降级**
- FR-15: 系统必须支持 `ZPI_ALT_SCREEN=0|1` 覆盖备用屏幕行为，并在 conhost 上默认 inline。
- FR-16: 系统必须在 Windows 启动时尝试开启 UTF-8 代码页与 VT 处理，失败时降级。
- FR-17: 系统必须提供 `zpi doctor` 子命令输出终端能力报告。

## 5. Non-Goals

- 不做原生窗口（Win32 / Cocoa / X11），不做 .app/.exe 安装包（阶段 3 考虑 WebView 壳）。
- 不做多人协作、不做云端账号、不做数据同步。
- 不引入前端框架、打包器、npm 依赖；不引入 Zig 第三方库。
- 不改动 TUI 的 alt-screen 默认行为（仅新增 inline 模式作为选项/自动降级）。
- 不改动 stdio RPC 协议的语义（只做传输层复用）。
- MVP 不做主题切换、动画打磨、无障碍完整审计（但要求语义化 HTML 和键盘可达）。
- 不在 GUI 中实现 TUI 的全部快捷键（仅输入相关）。
- 不解决 Windows 下 bash 工具的 PowerShell 语义差异（独立 issue）。

## 6. Design Considerations

- **视觉**：与 TUI/官网同一调色板（`theme.zig` dark）。等宽字体为主（JetBrains Mono → PingFang SC 回退）。无渐变、无卡片阴影堆叠；信息密度接近终端而非营销页。
- **布局**：Codex 式三栏。左栏 260px 可折叠；右栏 360px 可折叠为抽屉；底部终端面板高 240px 可折叠。
- **消息块形状**：用户消息为整宽色块（`userMessageBg`），与 TUI 一致；助手消息无背景；工具块为单行 + 展开。
- **零构建前端**：原生 ES Modules，`<script type="module">`；状态为一个事件Reducer（state + dispatch），DOM 更新按块粒度（每条消息/工具块一个节点，流式只改最后一个节点）。
- **复用**：RPC 命令处理从 `main.zig` 抽到 `src/core/rpc_dispatch.zig`，传输层（stdio / HTTP）各自实现 `emit`。

## 7. Technical Considerations

- **HTTP 服务**：`std.http.Server`（Zig 0.17 已有）；SSE 用 chunked 响应 + `text/event-stream`，每条事件 `data: <json>\n\n`，每 15 秒 `: ping\n\n` 保活。
- **嵌入**：`@embedFile("src/web/index.html")` 等；构建时无资源处理步骤。
- **线程模型**：agent 执行线程与 HTTP 服务线程分离，事件总线（已有的 `events.zig`）扇出到 SSE 订阅者。
- **打开浏览器**：macOS `open`，Linux `xdg-open`（失败静默），Windows `cmd /c start`。
- **锁文件**：`~/.pi/agent/sessions/<id>.lock`，`O_EXCL` 创建，内容 pid；进程存在性检查跨平台（`kill -0` / `OpenProcess`）。
- **Windows 控制台**：通过 `kernel32` 的 `SetConsoleOutputCP` / `SetConsoleMode`（extern 声明，不引第三方）。
- **性能**：SSE 每事件 JSON 序列化开销 < 0.1 ms（消息 < 4 KB）；前端流式追加不触发整列表 reflow。
- **兼容**：全部改动必须保持 `zig build` 与 Windows 交叉编译干净；现有 1046 个测试不回归。

## 8. Success Metrics

- Win10 cmd 用户（真实环境 3 人）在无指导下 3 分钟内通过 GUI 完成第一个任务。
- `zpi gui` 启动到可输入 ≤ 2 秒（M1），冷启动 ≤ 3 秒。
- Playwright E2E 覆盖核心路径：发送/流式/中断/错误/工具块/会话切换/审批，全部通过。
- GUI 新增单元测试 ≥ 40 个（服务安全、SSE 协议、锁、终端探测）。
- 老 cmd 上 TUI 三大痛点至少两个解决，并在 `zpi doctor` 中可观测。

## 9. Open Questions

- 远程模式下 token 的传递：URL `?token=`（首次，之后 Cookie）是否足够？是否需要二维码？
- 会话锁被接管时原持有者的体验（只读提示的位置与时机）需在 spec 中细化。
- 阶段 2 的 diff 视图：统一视图先做，并排视图是否需要？
- `@文件` 搜索的索引范围：是否包含 `.gitignore` 的文件？
- WebView 壳（阶段 3）在 Linux 上的最低要求（webkit2gtk 版本）待调研。
