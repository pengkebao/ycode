<div align="center">
  <img src="assets/logo/ycode-horse-256x254.png" width="120" alt="YCODE logo"><br>
  <h1>YCODE</h1>
  <p><em>CODING AGENT · 终端里的编码智能体</em></p>
</div>

> 一个用纯 Zig 写的终端编程智能体 —— YCODE（御码网络）的自研 Agent

![Zig](https://img.shields.io/badge/zig-0.17.0-orange) ![License](https://img.shields.io/badge/license-MIT-blue) ![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Linux%20%7C%20Windows-lightgrey) ![Tests](https://img.shields.io/badge/tests-1379-brightgreen)

**零第三方依赖 · 单二进制 · 配置在 `~/.ycode`**

*杭州御码网络科技有限公司*

YCODE 提供完整的终端智能体体验 —— 流式 Markdown、差分渲染 TUI、MCP 工具生态、技能与提示模板、会话树与压缩、跨会话记忆与子代理 —— 用 Zig 标准库从零实现。没有 Node，没有运行时，编译产物就是一个可以扔进 `$PATH` 的可执行文件。

> v0.3.0 起品牌由 zpi 更名为 **YCODE**，配置目录固定在 `~/.ycode`。

## 为什么是 Zig

- **零依赖**：仅 `std`，不引任何第三方包。所有协议解析（SSE / JSON / ANSI / MCP）均为手写实现
- **单二进制**：`zig build` 产出一个静态倾向的可执行文件，拷贝即用
- **性能**：ReleaseFast 构建 4.4–5.7MB；渲染路径为帧预算精确设计（增量 markdown 渲染、DECSTBM 原生滚动、差分帧）；无 Node 启动开销，`YCODE_DEBUG=1` 可输出分阶段启动计时
- **跨平台**：macOS / Linux / Windows（conhost + Windows Terminal，VT 模式）各一个二进制，`zig build -Dtarget=x86_64-windows-gnu` 直接交叉编译出 `ycode.exe`

## 特性

**智能体内核**

- OpenAI 兼容 SSE 流式协议（text / thinking / tool_calls 增量；逐行解析，包级到达即渲染）
- 四种线路协议：openai-completions / anthropic-messages / openai-responses / google-generative-ai
- 工具：bash、read、write、edit（diff 预览）、grep、ls、find、tool_search；进程树级 kill（abort/timeout 不留孤儿进程）
- **图片输入**：`read` 读图、alt+v / ctrl+v 粘贴图片（Windows Terminal 需用 **alt+v**，WT 会拦截 ctrl+v）、`@file` 附件——发送前**纯 Zig 实现**的 PNG/JPEG 解码 → 等比缩放到 2000×2000 上限 → 重编码（取 PNG/JPEG 中更小者），并附 `[Image: original WxH, displayed WxH]` 坐标换算注释；`Auto-resize` / `Block images` 设置可控，非视觉模型自动替换为说明文字
- 会话持久化（jsonl）+ `-c`/`-r` 继续会话（模型上下文与 TUI 界面双恢复）；**存储加固**：无效 UTF-8 工具输出清理为 U+FFFD（JSONL 不再因二进制字节损坏整行）、原子持久化（tmp + rename，写一半崩溃不截断会话文件）
- 上下文压缩：手动 `/compact` + 阈值自动压缩，压缩摘要块入转写
- 成本 / 缓存命中率 / token 统计（footer 实时显示）
- **运行中可干预**（steering / follow-up）：流式期间 Enter 排入 steering（下个 LLM 请求前注入上下文）、alt+Enter 排入 follow-up（本回合结束后跑新回合），编辑器上方实时显示 `Steering: …` / `Follow-up: …` pending 行；ESC 中断时全部排队消息恢复回编辑器（不丢失）；`steeringMode` / `followUpMode` 设置（all / one-at-a-time）从 settings.json 读取
- **运行中完整交互**：流式期间编辑器不只是能打字——`/` 补全菜单、`/model` `/thinking` 选择器、Cmd+V 整块粘贴、ctrl+v/alt+v 剪贴板（图片→临时路径 / 文本直插；Windows Terminal 用 alt+v）、鼠标点击折叠块/拖选复制全部实时响应；会重建回合数据的命令（`/new` `/resume` `/fork` `/clear` `/compact` 等）会提示先按 Esc 而不是悄悄炸掉当前回合。工具卡片的 `Elapsed x.xs` 在回合期间每秒推进（独立于主循环的计时线程，安静命令如 `sleep` 也不会冻住），结束后定格为 `Took`
- **流式韧性**（三层防护：重试 / 溢出恢复 / 截断恢复）：
  - **空闲看门狗**：网络读取是阻塞 `read(2)`，看门狗线程轮询 abort 标志 + 空闲计时（默认 5 min，`/settings` → HTTP idle timeout 可选 30s/1m/2m/5m/disabled，`$YCODE_HTTP_IDLE_TIMEOUT_MS` 环境变量优先，`0` 关闭），超时或对 ESC 时 `shutdown(fd)` 解除阻塞。看门狗从**建连/发送/等待响应头**阶段即启动（响应头到达后绑定 fd），覆盖请求全生命周期——网关静默挂起不再卡死，ESC 即时响应。另有一层 **data-line 超时**：代理以 keep-alive 心跳维持 TCP 但上游已停时，字节级超时看不见，`data:` 行级超时能
  - **空响应自动重试**：网关偶发返回 200 但空/截断 SSE 体时，指数退避重试（默认 3 次，1s/2s/4s），不再静默 `EmptyResponse` 死回合
  - **长度截断恢复**：`finish_reason=length` 且 `output < max_tokens` 时判定上下文压力/网关截断，一次性压缩并重试
  - **纯思考回合轻推**：某轮只产出 thinking（无文本无工具调用）时注入一次 continue 提示，防止模型把输出预算耗在推理上后静默停滞
  - **无轮次上限**：工具轮循环只在模型停止调用工具或用户 ESC 中断时结束，长任务不会被中途切断
- **失败可见性**（不再静默死回合）：重试 / 自动压缩等恢复提示同时写入转写（灰色 `·` 行，不再 1.5 秒闪没）；回合失败时错误行自动滚入视口（钉底跟随），并持久化为会话条目——重启后红色内联重放，事后可追溯
- MCP 客户端：stdio + HTTP 传输、OAuth 登录、工具注册与热重载、`ycode mcp add/remove/list` 全套管理
- **MCP 工具按需加载**（上下文优化）：服务器默认 `exposure: codemode`/`deferred` 时工具**不进请求**，`tool_search`（BM25，自动激活）按需搜出并加载——实测 40 个 MCP 工具的 schema 从每请求 ~11.6K token 降到 ~0.9K；加载后的声明用 **summary 模式**（描述只留首句、参数注释截到 120 字符，结构原样），每个工具再省 ~40%；`toolExposure` 支持按工具名/`*` 模式单独覆盖（常用工具设 `direct` 走完整声明，其余走搜索）
- **跨会话记忆**（`memory` 工具）：`MEMORY.md`（长期事实，每会话自动注入上下文）+ `SCRATCHPAD.md`（待办清单）+ `daily/`（日志），全部是 `~/.ycode/memory/` 下可手改的纯 markdown。对模型说"记住：我们公司是 XX"即可写入；`forget` 删除并回显被删行。长记忆写入后系统提示块原地刷新（KV-cache 单次边界）。两个独立开关任意组合：`"memory": {"useGlobal": true, "useProject": true}`（全局+项目双库：A 项目只要全局就只留 useGlobal，B 项目只要项目就 useGlobal=false + useProject=true，C 两个都要全 true，D `"enabled": false` 全关）；`<项目>/.ycode/settings.json` 里设这些键只影响该项目（继承语义：不写的键跟全局走）；旧 `"scope"` 键仍兼容。**凭据防误存**：token/key/password 形状的文本默认拒写
（避免明文密钥进全局记忆后每轮注入所有会话）；两个豁免入口——单次用 `[allow-secret] `
前缀，或全局开关 `"memory": {"allowSecret": true}`（TUI `/settings` 第 23 项
"Memory credentials"，Web 设置页常规 section「凭据豁免」）。豁免的条目**原样落盘**
（memory 是明文 markdown，本来就装得下密钥，但会随记忆注入每轮提示词，开开关前想清楚）
- **子代理**（`subagent` 工具）：在 `~/.ycode/agents/<名字>.md` 定义（frontmatter：name / description / tools 白名单 / model / thinking，正文 = 系统提示词），然后对模型说"用 reviewer 审这个 diff"。三种模式：前台单个；**parallel** 最多 4 个子代理线程并发（各自独立 provider/registry/上下文）；**background** 立即返回 job id、`bg_wait` 收报告。子代理的报告回传为主工具结果，不污染主会话上下文；禁止嵌套
- **目标循环**（`/goal <条件>`，Claude Code /goal 原生实现）：设定完成条件后模型持续朝目标工作——每轮结束由评估器判定 met / not-met / impossible，未达成自动续跑（评估理由作为下一轮引导），达成自动清除；连续 4 轮无进展自动暂停防打转。目标持久化于会话，resume 恢复；`/goal clear` 提前停止
- **代码检查点**（`/rewind`）：每轮 edit/write 后自动把改动文件快照进 per-session 的 shadow git 仓库（项目自身 git 完全不受影响）。`/rewind` 列出检查点、`/rewind <n>` 把**代码**回滚（会话历史不动）；快照跨 resume 持久
- **权限规则**（原生权限引擎）：settings.json `"permission"` 里按工具名和 bash 命令模式配 allow / ask / deny（`*` 通配、后规则覆盖前规则、项目级叠加全局）。TUI `/settings` → Permissions 三档（off / strict / custom）实时切换；GUI 走审批门
- **CLI 工具绑定**（`commandTools`）：settings.json 里声明式地把 shell 命令注册成模型可调用的工具（构建/部署/测试脚本等），支持 argv 模板（`${key}` 占位 + schema 白名单防注入）与 stdin JSON 两种参数协议，可配超时/输出上限/环境变量；全局 + 项目叠加合并，详见下方[绑定 CLI 工具](#绑定-cli-工具commandtools)
- **联网工具**（`web_search` / `fetch_content`）：搜索链 Tavily → Brave → 博查（env key 或 settings.json `webSearch.apiKey`），`/settings` → Web search 可开关并钉选引擎（off / auto / tavily / brave / bocha）；fetch_content 无需 key，网页转干净文本，SSRF 防护拒绝内网地址，自动走系统代理
- 技能（Skills）与提示模板（Prompts）：SKILL.md 发现机制；`/skill:name` 调用时**完整技能体发给模型，但转写只占一行** `[skill] name (ctrl+o to expand)`——点击或 Ctrl+O 才展开正文（不再把整个 SKILL.md 刷屏）；**会话列表预览智能折叠**：`/skill:name` 提交后首条 user 消息是整块 `<skill>` XML，会话列表自动折叠为 `skill: <name>`（裸调用）或用户实际输入的参数（带 args），不再显示一大坨 SKILL.md 头
- 事件总线 + hooks.json 钩子（session_start / pre_tool_call / post_tool_call / compaction）
- **per-model thinking 默认值**：`/settings` → Default thinking level per model，为每个模型单独设默认档位，切模型时优先于 models.json

**TUI**

- 差分帧渲染：DECSTBM 原生滚动 + 垂直位移检测（逐行校验，失败自动回退全量重绘）
- 屏幕层合成：滚动条（auto 显隐 + 拖拽 + 点击）、`Jump to latest message` 提示、搜索浮层
- 流式 Markdown **块级增量渲染**（段间拼接与全量渲染逐字节一致，帧成本与流长度解耦）
- 工具块 / thinking 块：折叠展开、点击切换单块、耗时与错误着色
- 补全菜单（`/` 命令、模型名、`!` bash）、转写内搜索（高亮 + 前后导航）
- 滚动体验：follow-end 钉底、滚轮加速度计、到底惰性（no-op 拉拽零字节）
- 鼠标：点击折叠块、拖拽选区、松开复制（OSC52；`Fullscreen copy on select` 关闭时改用 ctrl+x）、水平滚轮过滤、滚轮加速度计（`Fullscreen wheel scrolling` 可固定行数）
- 编辑器：鼠标拖拽选区 + 双击选词（CJK 逐字）+ 三击选行、滚轮滚动编辑区；粘贴走 bracketed paste（多行整体粘贴，不再逐行提交）；**字素簇级光标**（`Intl.Segmenter` 语义）——ZWJ 组合 emoji 👨‍👩‍👧、肤色修饰、旗帜 🇨🇳、组合符号都作为一个整体移动/删除，光标永不落在组合 emoji 中间；输入区折叠时上下边框显示 `↑ N more` / `↓ N more`
- **双 Esc 动作**：空编辑器 500ms 内连按两次 Esc → 打开 `/tree`（默认）/ `/fork` / 无动作
- 剪贴板双通道：OSC 52（SSH/远程终端）+ 系统剪贴板（macOS pbcopy / Linux xclip·wl-copy / Windows PowerShell），覆盖 Terminal.app 忽略 OSC 52 的场景
- 启动欢迎头：品牌 logo、双态键位提示（Ctrl+O 展开）、Model scope、技能/模板清单；`Quiet startup` 三档（完整 / 只留 header / 只留 logo）
- **OSC 9;4 终端进度**：回合运行时在终端标签页显示进行中状态（`Terminal progress` 开关，默认关），部分终端会超时丢弃，所以每秒重发一次 keepalive
- **主题系统**（JSON 主题引擎）：53 个颜色 token，支持 hex / `okhsl()` / `oklch()` / 256 色索引 / `var()` 引用，内置 dark / light 双主题，`/themes` 打开选择器（输入过滤、Enter 应用、✓ 标记当前主题）；自定义主题放 `~/.ycode/themes/*.json`，选择自动写入 settings.json 的 `theme` 字段并在下次启动时加载
- **图片内联渲染**：`read` 工具读取图片文件（PNG/GIF/WebP/JPEG）时，在 Kitty 图形协议终端（Ghostty / WezTerm / Kitty，自动按环境变量检测）内联渲染，宽度受 `Image width` 设置限制、按宽高比占多行，改宽度即时重编码；不支持协议的终端降级为 `[Image: image/png 1280x720]` 文本指示；`Show images` 开关（默认开）

## 快速开始

**安装（推荐）**——预编译二进制，校验 SHA256，装到 `~/.local/bin`：

```bash
curl -fsSL https://ycode.yumakeji.cn/install.sh | sh        # macOS / Linux
```

```powershell
irm https://ycode.yumakeji.cn/install.ps1 | iex              # Windows PowerShell
```

主源 `ycode.yumakeji.cn`，不可达时自动切 GitHub Releases 镜像。手动下载与校验和见 [ycode.yumakeji.cn](https://ycode.yumakeji.cn/)。环境变量：`YCODE_VERSION=0.1.0` 指定版本、`YCODE_VARIANT=musl` 用 Linux musl 版、`YCODE_INSTALL_DIR=…` 改安装目录。

**离线安装**——二进制本身就是安装器。从官网/GitHub Releases（或任何渠道）拿到一个 YCODE 可执行文件后：

```bash
./ycode-macos-arm64 --install        # macOS / Linux（Windows：ycode.exe --install）
```

把自己拷贝到 `~/.local/bin/ycode`（Windows：`%LOCALAPPDATA%\ycode\ycode.exe`）；目的地已存在则对比版本，相同跳过、更旧直接替换。全程离线，`YCODE_INSTALL_DIR` 可改目的地。

**升级**——已安装后联网拉新版本：

```bash
ycode --update            # 最新版；主站失败自动切 GitHub Releases
ycode --update v0.4.2     # 指定版本
```

**从源码构建**（Zig 0.17.0，无其它依赖）：

```bash
git clone https://github.com/pengkebao/ycode && cd ycode
zig build                                        # macOS / Linux（默认 ReleaseFast）
zig build -Dtarget=x86_64-windows-gnu            # 交叉编译 → zig-out/bin/ycode.exe

# 运行
./zig-out/bin/ycode            # 交互 TUI
./zig-out/bin/ycode -c         # 继续当前目录最近会话
./zig-out/bin/ycode -p "问题"   # 单条模式（输出到 stdout）
ycode -m provider/model        # 指定模型（同名模型多提供方时用 provider/id）
```

Windows：`ycode.exe` 在 conhost（需 VT 模式，程序自动开启）和 Windows Terminal 下均可运行；输入走 Win32 控制台 API（不是 ANSI 流），键位与 macOS/Linux 一致。

首次在某个目录使用会提示信任确认。

### 第一次使用

不需要任何初始化。ycode 启动时会自动创建 `~/.ycode/`，内置 34 个 provider / 1295 个模型的目录，**只显示已配置凭据的 provider**。

- **已有 API key 环境变量**（`OPENAI_API_KEY` / `ANTHROPIC_API_KEY` / `DEEPSEEK_API_KEY` / `GEMINI_API_KEY` …）：直接可用，模型自动出现
- **什么都没有**：TUI 照常启动，footer 显示 `unknown`；输入 `/login` 选 provider → 粘贴 key → 自动写入 `auth.json` 并切到该 provider 的默认模型，立刻可以对话
- 自定义 / 兼容 OpenAI 的服务：写到 `~/.ycode/models.json`（格式见下文「配置」）
- `-p` 等非交互模式在零模型时会给出上述指引并以 rc=1 退出，不会发出请求

`--help` / `--version` 不依赖任何配置，在任何机器上都能运行。

### 命令行参数

命令行参数：`-p/--print`、`-m/--model`、`--model-id`、`--provider`、`--api-key`、`--models`、`--mode text|json|rpc`、`--thinking`、`-c/--continue`、`-r/--resume`、`--session`、`--session-id`、`--session-dir`、`--fork`、`--name`、`--no-session`、`--list-sessions`、`--list-models`、`--cwd`、`--no-tui`、`-t/--tools`、`-xt/--exclude-tools`、`-nt/--no-tools`、`-nbt/--no-builtin-tools`、`-a/--approve`、`-na/--no-approve`、`--append-system-prompt`、`--system-prompt`、`@file` 附加文件、子命令 `ycode mcp …`。

诊断开关：`--version`、`--no-mcp`（跳过 MCP 服务器加载）、`--no-context-files`（跳过 AGENTS.md/CLAUDE.md 注入）、`--quiet`（抑制匹配提示等诊断输出）、`--verbose`（stderr 输出传输/重试诊断）。

## 配置

智能体目录：默认 `~/.ycode`（可用 `YCODE_AGENT_DIR` 覆盖）——模型、凭据、技能、提示模板、会话历史全在这一个目录里。

`models.json` — 自定义提供方/模型：

```json
{
  "providers": {
    "my-provider": {
      "baseUrl": "https://api.example.com/v1",
      "api": "openai-completions",
      "apiKey": "sk-...",
      "models": [{ "id": "my-model", "name": "My Model",
                   "contextWindow": 128000, "maxTokens": 8192, "reasoning": true }]
    }
  }
}
```

`settings.json` — 默认模型与行为开关：

```json
{
  "defaultProvider": "my-provider", "defaultModel": "my-model",
  "theme": "dark", "tuiMode": "fullscreen",
  "compaction": { "enabled": true, "reserveTokens": 16384, "keepRecentTokens": 20000 }
}
```

`/settings` 里的 35 项设置（见下文）每一项都会写回这个文件；**只写非默认值的键**，文件保持精简；未识别的键原样保留。

`theme` 取值 `dark` / `light` / 自定义主题名（`~/.ycode/themes/<name>.json` 的文件名，不含 `.json`）；缺省为 `dark`，也可在运行时用 `/themes` 切换（自动写回该字段）。

自定义主题也可以**按项目放**：`<项目>/.ycode/themes/*.json`（受项目信任门控），同名主题项目级优先（shadow 全局）。

apiKey 支持 字面量 / `$ENV_VAR` / `!command` 三种写法；凭据回退顺序：models.json apiKey → auth.json → 内置环境变量。内置提供方（zai-coding-cn 等）定价内置于 catalog。

### 项目级资源（`<项目>/.ycode/`）

受信任项目可以放一组项目级资源（未信任项目一律跳过）：

| 文件/目录 | 作用 |
|---|---|
| `settings.json` | 项目设置，覆盖全局同名键（`permission`/`commandTools` 追加合并）；含 [CLI 工具绑定](#绑定-cli-工具commandtools) |
| `mcp.json` | 项目 MCP 服务器 |
| `skills/`、`prompts/`、`agents/` | 项目技能 / prompt 模板 / 子代理定义（同名 shadow 用户级） |
| `SYSTEM.md` | **整替换**内置系统提示词（项目优先，全局 `~/.ycode/SYSTEM.md` 兜底） |
| `APPEND_SYSTEM.md` | 在系统提示词后追加一段（同上优先级；CLI 旗标优先于两者） |
| `themes/*.json` | 项目主题（同名 shadow 全局） |
| `memory/`（需 `"memory": {"useProject": true}`） | 项目记忆库 |

项目根（及祖先目录）的 `AGENTS.override.md` / `AGENTS.md` / `CLAUDE.md` 自动注入为 `<project_instructions>`；settings 设 `"contextFiles": false` 或 CLI `--no-context-files` 可关闭。

### 绑定 CLI 工具（`commandTools`）

把项目里的 shell 命令（构建/部署/测试脚本等）注册成模型可直接调用的工具，无需写代码——往 `settings.json`（项目级在 `<项目>/.ycode/settings.json`，需先 `/trust`；全局在 `~/.ycode/settings.json`）加一段：

```json
{
  "commandTools": [
    {
      "name": "release",
      "command": "bash tools/release.sh ${version}",
      "description": "Build + sign a release. version: semver like 0.4.2",
      "argsStyle": "argv",
      "timeoutSec": 600,
      "schema": {
        "type": "object",
        "properties": { "version": { "type": "string", "description": "semver, e.g. 0.4.2" } },
        "required": ["version"]
      }
    },
    {
      "name": "deploy_site",
      "command": "deploy/deploy.sh --dl",
      "description": "Publish site + download tree (no args)"
    }
  ]
}
```

保存后重启 ycode（或 `/reload`）即生效；`/settings` 里的 `Command tools / env` 行会显示已绑定的数量。

| 字段 | 说明 |
|---|---|
| `name` | 工具名，仅 `[A-Za-z0-9_]`；同名条目后者覆盖前者 |
| `command` | shell 命令，经 `/bin/sh -c` 执行，工作目录为当前项目 |
| `description` | 给模型看的说明（建议写清参数含义） |
| `argsStyle` | `argv`：`command` 是模板，`${key}` 替换为 shell-quoted 参数值，schema 未声明的 key 直接拒绝（防注入）；缺省 `stdin`：JSON 参数整体从 stdin 管入 |
| `schema` | JSON Schema，声明模型可传的参数（`argv` 模式必须声明，`required` 可强制必填） |
| `timeoutSec` | 单次超时，默认 120，上限 3600 |
| `maxOutputBytes` | stdout 捕获上限，默认 4KiB，上限 8MiB |

- **结果协议**：stdout 是结果文本；非零退出码 → 工具报错并附上 stderr。
- **环境变量**：同文件 `"env": { "DEPLOY_HOST": "..." }`，值支持 字面量 / `$ENV_VAR` / `!command` 三种写法；全局 + 项目合并，项目同名覆盖。
- **合并规则**：项目条目追加在全局条目之后，同名时项目覆盖全局；未信任项目不加载项目级条目。
- **权限**：commandTools 与 bash 工具一样受 permission 规则约束（`permission.tools` 可按工具名放行或拦截）。

需要流式输出、多轮交互或资源型工具时，改用 MCP（`mcp.json`，见 `/mcp`）。

## 快捷键

| 键 | 功能 |
|---|---|
| Enter | 提交（**运行中** = 排入 steering 队列） |
| alt+Enter | 运行中排入 follow-up 队列（结束后作为新回合执行） |
| alt+↑ | 恢复全部排队消息到编辑器 |
| esc | 中止运行中的回合（排队消息先恢复回编辑器）；**空闲 + 空编辑器时连按两次** → `/tree`（可设为 `/fork` 或关闭） |
| ctrl+c | 清空编辑器；空时退出 |
| ctrl+d | 空编辑器时退出 |
| ctrl+z | 挂起后台（fg 恢复） |
| shift+tab | thinking 档位循环 off→low→…→max |
| ctrl+s | 保存当前 thinking 档位为默认 |
| ctrl+t | 显示/隐藏 thinking 块 |
| ctrl+p / shift+ctrl+p | 循环切换模型（下一个 / 上一个） |
| ctrl+l | 显示模型列表 |
| ctrl+o | 工具输出 折叠/展开（同时切换启动头形态） |
| ctrl+x | 复制选区（无选区时复制最后回复） |
| ctrl+v / alt+v | 剪贴板粘贴：图片→临时文件路径入编辑器，文本直插（**运行中同样可用**）。Windows 下推荐 **alt+v**：Windows Terminal 默认把 ctrl+v 绑定为自己的粘贴动作（图片不转发、文本走 WT 自带粘贴），alt+v 始终直达 ycode |
| ctrl+g | 用 $EDITOR 编辑当前输入 |
| ctrl+↑ / ctrl+↓ | 上一条 / 下一条用户消息 |
| ctrl+home / ctrl+end | 转写顶部 / 回到最新 |
| pageUp / pageDown | 上翻 / 下翻（保留 4 行上下文） |
| ctrl+shift+f | 转写内搜索（enter / ctrl+g 前后导航，esc 关闭） |
| shift+enter / ctrl+j | 编辑器内换行 |
| `!cmd` | 直接运行 bash（`!!cmd` 不入上下文） |
| `/help` | 全部命令 |

## 斜杠命令

常用：`/help` `/model` `/think` `/compact` `/new` `/session` `/name` `/tree` `/fork` `/resume` `/settings` `/mcp` `/skills` `/trust` `/login` `/logout` `/copy` `/export` `/themes` `/reload` `/bug` `/debug` 等 26+ 个。**规划与回滚**：`/plan`（只读规划模式，TUI 与 Web 模式均可用，续接恢复）、`/goal`（目标循环，见上）、`/rewind`（代码检查点回滚，见上）。

亮点：

- **`/settings`**：**35 项**设置，每一项都真实生效并持久化（边框内渲染 + type-to-search + Enter/Space 循环值）：
  - 外观：Theme、TUI mode（regular/fullscreen 可热切换）、Fullscreen scrollbar / copy-on-select / wheel scrolling / exit output、Editor padding、Output padding
  - 模型：Steering mode、Follow-up mode、Default thinking level per model（子菜单，每模型一行）、HTTP idle timeout
  - 上下文：Auto-compact、Quiet startup、Hide thinking
  - 图片：Show images、Image width、Auto-resize、Block images
  - 行为：Double-escape action、Tree filter mode（default / no-tools / user-only / labeled-only / all）、Default project trust、Skill commands、Autocomplete max items、Clear on shrink、Terminal progress、Web search、Permissions
  - 工具：Tools（子菜单，每个内置工具一行 on/off 开关；拨动即 diff 成 `+name`/`-name` 修饰符写回 settings.json `defaultTools` 并热生效，与 Web 设置页语义完全一致；MCP / commandTools 不受此管）
  - 仅持久化项（值写入 settings.json 供外部工具读取）：Cache warming、Mermaid、Collapse changelog
- **`/mcp`**：MCP 服务器管理器（状态/工具浏览、重连、全局/项目配置），`ycode mcp add|remove|list|login|logout` 命令行全套
- **`/model`** `/scoped-models`：模型选择器与 Ctrl+P 循环范围管理
- **`/tree` `/fork` `/resume`**：会话树、分支继承、跨目录恢复

## 架构

```
main.zig                CLI 入口：参数、模式分发（TUI / print / json / rpc）、启动时序
src/
├── core/               智能体循环、会话、配置（settings.json 读写）、压缩、存储、MCP、事件、hooks、技能、信任
├── ai/                 四协议 SSE 客户端（openai / anthropic / responses / google）+ 流式看门狗
├── tools/              bash / read / write / edit / grep / ls / find / tool_search；纯 Zig PNG·JPEG 解码/编码/缩放
└── ui/                 TUI 引擎：差分渲染、markdown、滚动视图、编辑器（字素簇感知）、搜索、补全、主题；终端层 POSIX/Windows 双实现
```

约 7.3 万行 Zig（src 下 92 个文件，另有约 9千行根目录测试代码），零第三方依赖。所有解析器均为手写：SSE 逐行解码、JSON、ANSI 序列与字素簇宽度、MCP stdio/HTTP 传输、PNG/JPEG 编解码、okhsl/oklch 色彩空间。

设计决策与完整功能审计史见 [PLAN.md](PLAN.md)。

## 测试

共 **1379** 个测试，全部 `zig test` 直跑、无测试框架依赖：

```bash
zig test test_ui.zig                  # 453  UI / 编辑器 / 工具块 / markdown / 滚动 / 字素簇
zig test leak_g2.zig                  # 365  泄漏回归（SafeAllocator 全路径）
zig test test_pending.zig             # 363  steering / follow-up 队列
zig test src/tools/image_png.zig      #  32  PNG 解码/编码
zig test src/tools/image_jpeg.zig     #  32  JPEG 解码（含 fdct/idct 逆变换）
zig test src/tools/image_resize.zig   #  32  缩放 + 重编码 + 尺寸注记
zig test src/ui/keys.zig              #  21  按键 / 鼠标 / Kitty 协议序列解析
zig test test_openai.zig              #  15  SSE 协议解析
zig test src/ui/theme.zig             #  13  主题引擎
zig test test_tool_search.zig         #  13  tool_search（BM25 / 按需加载 / 首句摘要）
zig test test_mcp.zig                 #  12  MCP 客户端（toolExposure / schema 压缩）
zig test src/ai/stream_guard.zig      #   7  流式看门狗（空闲 / data-line / 回绕）
zig test test_ss_list.zig             #   7  会话列表
zig test src/ai/sse.zig               #   6  SSE 错误分类
zig test test_pt.zig                  #   4  bracketed paste
zig test test_clip.zig                #   2  剪贴板
zig test src/ui/oklab.zig             #   2  okhsl/oklch → sRGB
```

另有 `zig build test:<name>` 步骤（shell / connect / sse / web / permissions 等，含 connect 阶段中断与 shell 超时精度的集成测试），CI 全部接入。

渲染性能基准（改渲染路径前后对比，数字应为：滚动帧 <1ms、流式整帧 <0.5ms 且不随流长度增长）：

```bash
zig run -lc bench_scroll.zig     # 滚动一帧：markdown 转写 vs 纯文本
zig run -lc bench_stream.zig     # 流式每 chunk 重渲染 vs 流长度（4/16/48KB）+ spinner 整帧
zig run -lc bench_markdown.zig   # markdown 渲染器微基准
```

开发流程还有两层验证：**pty 端到端**（Python `pty` 驱动真实二进制，解析屏幕字节流，断言 Elapsed 计时推进、设置写入、picker 打开等真实行为）和 **双平台构建门禁**（每个提交同时过 `zig build` 和 `zig build -Dtarget=x86_64-windows-gnu`）。

## 配置与约定

| 维度 | 说明 |
|---|---|
| 配置 | `~/.ycode`（models.json / settings.json / auth.json），一个目录管全部 |
| 会话 | jsonl 持久化，`ycode -c` 继续、`-r` 选择历史会话 |
| 技能/模板 | SKILL.md 与提示模板，`skills/` `prompts/`，user + project 两级 |
| MCP | `~/.ycode/mcp.json`（项目可用 `"mcp": {"useGlobal": false}` 关闭全局、只用 `<项目>/.ycode/mcp.json`），工具命名 `mcp__server__tool` |
| 设置 | `/settings` 35 项（含 Web search / Permissions / Tools 开关），读写 settings.json |
| 交互 | 统一键位、斜杠命令、启动头、工具卡片（Elapsed/Took 格式） |

## Roadmap

- [x] 图片输入（ctrl+v 粘贴图片、`@file` 附件；纯 Zig 缩放 + 重编码）
- [x] 会话导出（`/export` HTML / JSONL）
- [x] 主题体系（多主题选择器，`/themes` + `~/.ycode/themes/`）
- [x] Windows 终端支持（conhost + Windows Terminal，`ycode.exe` 交叉编译）
- [x] skills 校验诊断（`[Skill warnings]` 启动节）
- [x] `/settings` 35 项全部接线 + 持久化
- [x] 原生工具箱：todo / memory / subagent（前台+并行+后台）/ goal 循环 / 代码检查点（/rewind）/ 权限引擎 / web_search+fetch_content，全部零依赖
- [x] `/plan` 原生规划模式（TUI + Web 双端，会话持久化）
- [x] Mermaid → Unicode 图渲染（flowchart/sequence 紧凑渲染，其余回退源码；/settings → Mermaid diagrams 三档：off / final / streaming）

## 发布

`tools/release.sh` 一键构建 8 个目标（macOS arm64/x64、Linux x64/arm64 各 glibc 静态 + musl、Windows x64/arm64；32 位 x86 因 Zig 0.17 链接问题刻意不出），每个 4.4–5.7MB，产出 `dist/<version>/` + `SHA256SUMS` + `version.txt`；`--github` 同时发布到 GitHub Releases（需 `GITHUB_TOKEN`）。`deploy/deploy.sh --dl` rsync 到服务器并原子切换 `dl/latest`。版本号通过 `-Dversion=` 注入，`ycode --version` 输出 `ycode v0.1.0 (commit, date)`。

## License

[MIT](LICENSE)

© 2026 杭州御码网络科技有限公司

## 联系

- 公司：杭州御码网络科技有限公司
- 邮箱：84665381@qq.com
- Issue：[github.com/pengkebao/ycode/issues](https://github.com/pengkebao/ycode/issues)
