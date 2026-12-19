# Changelog

所有显著变更都会记录在本文件。格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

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
