#!/usr/bin/env python3
"""生成 site/wiki/*.html（共享顶栏/侧栏模板）。"""
import pathlib

ROOT = pathlib.Path(__file__).parent

SIDEBAR = """  <div class="grp">入门</div>
  <a href="start.html"{s1}>快速开始</a>
  <a href="commands.html"{s2}>命令与快捷键</a>
  <a href="gui.html"{s3}>浏览器 GUI</a>
  <div class="grp">配置</div>
  <a href="config.html"{s4}>配置详解</a>
  <a href="permissions.html"{s5}>权限门</a>
  <a href="security.html"{s6}>信任与安全模型</a>
  <div class="grp">扩展</div>
  <a href="mcp.html"{s7}>MCP 服务器</a>
  <a href="subagents.html"{s8}>Subagent 与 Skills</a>
  <div class="grp">其他</div>
  <a href="troubleshooting.html"{s9}>故障排查</a>
  <a href="changelog.html"{s10}>更新日志</a>"""


ORDER = ["start.html", "commands.html", "gui.html", "config.html", "permissions.html",
         "security.html", "mcp.html", "subagents.html", "troubleshooting.html",
         "changelog.html"]


def page(slug, title, desc, body, pn_prev=None, pn_next=None):
    marks = {f"s{i+1}": '' for i in range(len(ORDER))}
    marks[f"s{ORDER.index(slug)+1}"] = ' class="on"'
    side = SIDEBAR.format(**marks)
    prev = f'<a href="{pn_prev[0]}"><span class="dir">← 上一页</span>{pn_prev[1]}</a>' if pn_prev else '<span></span>'
    nxt = f'<a href="{pn_next[0]}"><span class="dir">下一页 →</span>{pn_next[1]}</a>' if pn_next else '<span></span>'
    return f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} · YCODE Wiki</title>
<meta name="description" content="{desc}">
<link rel="icon" type="image/svg+xml" href="/icons/favicon.svg">
<link rel="stylesheet" href="wiki.css">
</head>
<body>
<header class="top">
  <a class="brand" href="/"><img class="brand-logo-img" src="/logo-icon.png" alt="" width="28" height="28" style="border-radius:7px;vertical-align:middle"> <span style="font-weight:700;letter-spacing:0.04em">YCODE</span></a>
  <nav>
    <a href="/">首页</a>
    <a href="/#install">安装</a>
    <a href="/wiki/index.html" class="on">Wiki</a>
    <a href="https://github.com/pengkebao/ycode">GitHub</a>
    <a href="https://gitee.com/pkb/ycode">Gitee</a>
  </nav>
</header>
<div class="wrap">
<aside class="side">
{side}
</aside>
<main class="content">
{body}
  <div class="pn">
    {prev}
    {nxt}
  </div>
</main>
</div>
</body>
</html>
"""


PAGES = {}

# ---------------------------------------------------------------- 1 start
PAGES["start.html"] = page(
    "start.html", "快速开始", "ycode 安装、第一次使用、四种运行模式、命令行参数、非交互模式。",
    """<h1>快速开始</h1>
<p class="lede">从下载到第一次对话，通常不超过两分钟。</p>

<h2>安装</h2>
<h3>一键安装（推荐）</h3>
<pre><code>curl -fsSL https://ycode.yumakeji.cn/install.sh | sh        <span class="cm"># macOS / Linux</span></code></pre>
<pre><code>irm https://ycode.yumakeji.cn/install.ps1 | iex              <span class="cm"># Windows PowerShell</span></code></pre>
<p>校验 SHA256 后装到 <code>~/.local/bin/ycode</code>。主源不可达时自动切 GitHub Releases 镜像。</p>
<p>环境变量：<code>YCODE_VERSION=0.4.2</code> 指定版本、<code>YCODE_VARIANT=musl</code> 用 Linux musl 版、<code>YCODE_INSTALL_DIR=…</code> 改安装目录。</p>

<h3>离线安装</h3>
<p>二进制本身就是安装器——从官网或 GitHub Releases 拿到任意一个可执行文件：</p>
<pre><code>./ycode-macos-arm64 --install        <span class="cm"># 把自己拷到 ~/.local/bin/ycode</span></code></pre>
<p>目的地已有旧版会自动替换，全程离线。</p>

<h3>升级</h3>
<pre><code>ycode --update            <span class="cm"># 最新版</span>
ycode --update v0.4.2     <span class="cm"># 指定版本</span></code></pre>

<h3>从源码构建</h3>
<pre><code>git clone https://github.com/pengkebao/ycode && cd ycode
zig build                                        <span class="cm"># Zig 0.17，无其它依赖</span>
./zig-out/bin/ycode</code></pre>

<h2>第一次使用</h2>
<p>不需要任何初始化。启动时自动创建 <code>~/.ycode/</code>，内置 35 个 provider / 1295 个模型的目录，<strong>只显示已配置凭据的 provider</strong>：</p>
<ul>
  <li><strong>已有 API key 环境变量</strong>（<code>OPENAI_API_KEY</code> / <code>ANTHROPIC_API_KEY</code> / <code>DEEPSEEK_API_KEY</code> / <code>GEMINI_API_KEY</code> …）：直接可用，模型自动出现。</li>
  <li><strong>什么都没有</strong>：TUI 照常启动；输入 <code>/login</code> 选 provider → 粘贴 key → 写入 <code>auth.json</code> 并切到该 provider 的默认模型，立刻能对话。</li>
  <li><strong>自定义 / 兼容 OpenAI 的服务</strong>：写到 <code>~/.ycode/models.json</code>（<a href="config.html">配置详解</a>）。</li>
</ul>
<p>首次在某个目录使用会提示<strong>信任确认</strong>——这是安全门，不是报错（<a href="security.html">信任与安全模型</a>）。</p>

<h2>四种运行模式</h2>
<table>
<tr><th>模式</th><th>命令</th><th>用途</th></tr>
<tr><td>交互 TUI</td><td><code>ycode</code></td><td>日常使用，全屏终端界面</td></tr>
<tr><td>浏览器 GUI</td><td><code>ycode gui</code></td><td>网页界面（<a href="gui.html">浏览器 GUI</a>）：三栏布局、文件面板、审批 Gate、远程访问</td></tr>
<tr><td>单条模式</td><td><code>ycode -p "问题"</code></td><td>脚本/CI 里跑一次，输出到 stdout</td></tr>
<tr><td>JSON / RPC</td><td><code>ycode --mode json|rpc</code></td><td>程序化集成（事件流 / 双向控制）</td></tr>
</table>

<h2>常用命令行参数</h2>
<table>
<tr><th>参数</th><th>说明</th></tr>
<tr><td><code>-p / --print</code></td><td>单条模式：参数是 prompt，跑完退出</td></tr>
<tr><td><code>-m / --model</code></td><td>指定模型（<code>provider/model</code>，同名模型多提供方时用前缀）</td></tr>
<tr><td><code>--provider</code> / <code>--api-key</code></td><td>指定提供方 / 临时 key（不写入 auth.json）</td></tr>
<tr><td><code>-c / --continue</code></td><td>继续当前目录最近的会话</td></tr>
<tr><td><code>-r / --resume</code></td><td>恢复指定会话（不带值列出会话选择）</td></tr>
<tr><td><code>--fork</code> / <code>--name</code></td><td>从已有会话分叉 / 给会话命名</td></tr>
<tr><td><code>-t / --tools</code> / <code>-xt</code> / <code>-nt</code></td><td>限定 / 排除 / 禁用工具集</td></tr>
<tr><td><code>-a / --approve</code> / <code>-na</code></td><td>自动批准 / 关闭自动批准（<a href="permissions.html">权限门</a>）</td></tr>
<tr><td><code>--thinking</code></td><td>思考档位 off/low/medium/high/max</td></tr>
<tr><td><code>--cwd</code></td><td>指定工作目录（会话按目录隔离）</td></tr>
<tr><td><code>--no-mcp</code> / <code>--no-context-files</code></td><td>跳过 MCP 加载 / 跳过 AGENTS.md 注入</td></tr>
<tr><td><code>--list-models</code> / <code>--list-sessions</code></td><td>列出可用模型 / 会话</td></tr>
<tr><td><code>@file</code></td><td>把文件内容附加到 prompt</td></tr>
<tr><td><code>ycode mcp …</code></td><td>MCP 子命令：<code>add|remove|list|login|logout</code></td></tr>
</table>
<p class="lede">完整清单见 <code>ycode --help</code>。诊断开关：<code>--verbose</code>（stderr 输出传输/重试诊断）、<code>--quiet</code>（抑制提示）。</p>
""",
    pn_prev=("index.html", "Wiki 目录"),
    pn_next=("commands.html", "命令与快捷键"),
)

# ----------------------------------------------------------- 2 commands
PAGES["commands.html"] = page(
    "commands.html", "命令与快捷键", "ycode 全部斜杠命令与快捷键。",
    """<h1>命令与快捷键</h1>
<p class="lede">输入 <code>/</code> 会弹出命令补全；<code>/help</code> 在 TUI 里列出全部命令，<code>/hotkeys</code> 列出全部快捷键。</p>

<h2>斜杠命令（26 个）</h2>
<h3>会话管理</h3>
<table>
<tr><th>命令</th><th>说明</th></tr>
<tr><td><code>/new</code></td><td>开新会话</td></tr>
<tr><td><code>/resume</code></td><td>恢复另一个会话（跨目录）</td></tr>
<tr><td><code>/tree</code></td><td>会话树导航——在消息分支间切换</td></tr>
<tr><td><code>/fork</code></td><td>从某条历史用户消息分叉出新的分支</td></tr>
<tr><td><code>/clone</code></td><td>在当前位置复制当前会话</td></tr>
<tr><td><code>/rewind [n]</code></td><td>代码检查点列表；<code>/rewind 1</code> 回滚到最新检查点（自动保存的代码快照）</td></tr>
<tr><td><code>/compact</code></td><td>手动压缩上下文（自动压缩在接近窗口上限时触发）</td></tr>
<tr><td><code>/export [path]</code></td><td>导出会话（默认 HTML，可指 .html / .jsonl）</td></tr>
<tr><td><code>/import</code></td><td>导入 JSONL 会话（保留原 ID 与工作目录）</td></tr>
<tr><td><code>/name</code></td><td>给会话起显示名</td></tr>
<tr><td><code>/session</code></td><td>当前会话信息与统计</td></tr>
</table>

<h3>模型与思考</h3>
<table>
<tr><th>命令</th><th>说明</th></tr>
<tr><td><code>/model [id]</code></td><td>模型选择器（不带参数打开 UI）</td></tr>
<tr><td><code>/scoped-models</code></td><td>管理 Ctrl+P 循环切换的模型范围</td></tr>
<tr><td><code>/thinking &lt;档位&gt;</code></td><td>设思考档位 off/low/medium/high/max（也可 shift+tab 循环）</td></tr>
<tr><td><code>/login [provider]</code></td><td>配置 provider 凭据（写 auth.json）</td></tr>
<tr><td><code>/logout</code></td><td>移除 provider 凭据</td></tr>
<tr><td><code>/llama</code></td><td>管理 llama.cpp 本地模型路由</td></tr>
</table>

<h3>行为控制</h3>
<table>
<tr><th>命令</th><th>说明</th></tr>
<tr><td><code>/plan</code></td><td>切换规划模式——只读探索，不写文件不改状态，适合先想清楚再动手</td></tr>
<tr><td><code>/goal &lt;文本&gt;</code></td><td>设定目标，会话持续朝目标工作；<code>/goal clear</code> 停止（配合自动续跑）</td></tr>
<tr><td><code>/trust</code></td><td>保存当前项目的信任决定，以后不再问（<a href="security.html">信任与安全模型</a>）</td></tr>
<tr><td><code>/reload</code></td><td>热重载 keybindings / 扩展 / 技能 / 提示模板 / 主题 / 上下文文件（改完配置不用重启）</td></tr>
<tr><td><code>/mcp</code></td><td>MCP 服务器管理器：状态、工具浏览、重连、配置</td></tr>
</table>

<h3>界面与信息</h3>
<table>
<tr><th>命令</th><th>说明</th></tr>
<tr><td><code>/settings</code></td><td>35 项设置菜单（外观 / 模型 / 上下文 / 图片 / 行为 / 工具 / 记忆），每项即时生效并持久化</td></tr>
<tr><td><code>/project-settings</code></td><td>打开项目级 <code>&lt;cwd&gt;/.ycode/settings.json</code></td></tr>
<tr><td><code>/themes</code></td><td>选主题（内置 dark/light + 自定义）</td></tr>
<tr><td><code>/hotkeys</code></td><td>全部快捷键</td></tr>
<tr><td><code>/copy</code></td><td>复制最后一条 agent 消息到剪贴板</td></tr>
<tr><td><code>/changelog</code></td><td>更新日志</td></tr>
<tr><td><code>/bug</code></td><td>生成 bug 报告</td></tr>
<tr><td><code>/debug</code></td><td>诊断信息</td></tr>
<tr><td><code>/quit</code> / <code>/exit</code></td><td>退出</td></tr>
</table>

<h3>/settings 里的 35 项（按组）</h3>
<ul>
  <li><strong>外观</strong>：Theme、TUI mode（regular/fullscreen 热切换）、Fullscreen scrollbar / copy-on-select / wheel scrolling / exit output、Editor padding、Output padding</li>
  <li><strong>模型</strong>：Steering mode、Follow-up mode、每模型默认思考档位（子菜单）、HTTP idle timeout</li>
  <li><strong>上下文</strong>：Auto-compact、Quiet startup、Hide thinking</li>
  <li><strong>图片</strong>：Show images、Image width、Auto-resize、Block images</li>
  <li><strong>行为</strong>：Double-escape action、Tree filter mode、Default project trust、Skill commands、Autocomplete max items、Clear on shrink、Terminal progress、Web search、Permissions</li>
  <li><strong>工具</strong>：Tools（子菜单，每个内置工具一行 on/off 开关；拨动即 diff 成 <code>+name</code>/<code>-name</code> 修饰符写回 settings.json <code>defaultTools</code> 并热生效，与 Web 设置页语义一致；MCP / commandTools 不受此管）</li>
  <li><strong>记忆</strong>：Memory credentials（凭据豁免开关——开启后 memory 可直接存 token/密钥，默认拒绝需 <code>[allow-secret]</code> 前缀）</li>
</ul>

<h2>快捷键</h2>
<table>
<tr><th>键</th><th>功能</th></tr>
<tr><td>Enter</td><td>提交；<strong>运行中</strong>按 Enter = 排入 steering 队列（插进当前回合）</td></tr>
<tr><td>alt+Enter</td><td>运行中排入 follow-up 队列（回合结束后作为新消息执行）</td></tr>
<tr><td>alt+↑</td><td>把全部排队消息恢复回编辑器</td></tr>
<tr><td>esc</td><td>中止运行中的回合；<strong>空闲且编辑器为空时连按两次</strong> → <code>/tree</code>（可设为 <code>/fork</code> 或关闭）</td></tr>
<tr><td>ctrl+c</td><td>清空编辑器；编辑器为空时退出</td></tr>
<tr><td>ctrl+d</td><td>编辑器为空时退出</td></tr>
<tr><td>ctrl+z</td><td>挂起到后台（<code>fg</code> 恢复）</td></tr>
<tr><td>shift+tab</td><td>思考档位循环 off→low→…→max</td></tr>
<tr><td>ctrl+s</td><td>把当前思考档位存为默认</td></tr>
<tr><td>ctrl+t</td><td>显示/隐藏 thinking 块</td></tr>
<tr><td>ctrl+p / shift+ctrl+p</td><td>循环切换模型（下一个 / 上一个）</td></tr>
<tr><td>ctrl+l</td><td>模型列表</td></tr>
<tr><td>ctrl+o</td><td>工具输出折叠/展开</td></tr>
<tr><td>ctrl+x</td><td>复制选区（无选区时复制最后回复）</td></tr>
<tr><td>ctrl+v / alt+v</td><td>粘贴：图片→临时文件路径，文本直插（运行中也可用）。Windows Terminal 下用 <strong>alt+v</strong>（WT 默认拦截 ctrl+v 作为自身粘贴，图片不转发）</td></tr>
<tr><td>ctrl+g</td><td>用 $EDITOR 编辑当前输入</td></tr>
<tr><td>ctrl+↑ / ctrl+↓</td><td>上一条 / 下一条用户消息</td></tr>
<tr><td>ctrl+home / ctrl+end</td><td>跳到转写顶部 / 最新</td></tr>
<tr><td>pageUp / pageDown</td><td>翻页（保留 4 行上下文）</td></tr>
<tr><td>ctrl+shift+f</td><td>转写内搜索（enter 导航，esc 关闭）</td></tr>
<tr><td>shift+enter / ctrl+j</td><td>编辑器内换行</td></tr>
<tr><td><code>!cmd</code></td><td>直接跑 bash；<code>!!cmd</code> 跑但不入上下文</td></tr>
</table>

<div class="note"><span class="tag">提示</span>运行中按 Enter 排队的消息会在当前工具调用结束后注入——这是 steering（转向），不是新回合。alt+Enter 的 follow-up 则严格等新回合。两者都可以用 alt+↑ 撤回。</div>
""",
    pn_prev=("start.html", "快速开始"),
    pn_next=("gui.html", "浏览器 GUI"),
)

# --------------------------------------------------------------- 3 gui
PAGES["gui.html"] = page(
    "gui.html", "浏览器 GUI", "ycode 网页界面：启动与 token、远程模式、文件面板、审批 Gate、设置页。",
    """<h1>浏览器 GUI</h1>
<p class="lede">同一个智能体，两种壳：<a href="start.html">TUI</a> 在终端里跑；<code>ycode gui</code> 把同样的会话、同样的配置搬到浏览器——手机上用、平板上看、或者终端被别的事占着的时候用。配置、会话、MCP、技能全部共用 <code>~/.ycode/</code>，不是一份独立的状态。</p>

<h2>启动</h2>
<pre><code>ycode gui                     <span class="cm"># 监听 127.0.0.1，随机端口，自动开浏览器</span>
ycode gui --port 37215        <span class="cm"># 固定端口（长期服务/反代必须）</span>
ycode gui --no-browser        <span class="cm"># 不开浏览器，只打印 URL</span>
ycode gui --host 0.0.0.0      <span class="cm"># 远程模式：监听所有网卡</span>
ycode gui -m GLM/zai-glm-5.3  <span class="cm"># 后面的参数原样传给主程序（模型/思考级等）</span></code></pre>
<p>启动横幅打印三样东西：URL（带 <code>?token=</code>）、token 本体、通配绑定时的每个 LAN IP 一行。绑定 <code>0.0.0.0</code> 时终端还会打红框警告（无 TLS 明文）。<code>--port 0</code> 显式要随机端口；默认就是随机（[20000, 60000) 区间试到空闲为止）。</p>

<h2>Token 与认证</h2>
<table>
<tr><th>方式</th><th>说明</th></tr>
<tr><td>横幅 URL</td><td>打开带 <code>?token=…</code> 的地址 → 服务端 303 换成 HttpOnly Cookie 并回干净 URL，<strong>token 只出现在这一次导航</strong></td></tr>
<tr><td>401 引导页</td><td>没带 token 直接访问 → 不是干巴巴的 JSON，而是一个 HTML 页告诉你「去终端横幅复制 URL」</td></tr>
<tr><td>固定 token</td><td>环境变量 <code>YCODE_GUI_TOKEN</code>（32 位小写 hex）——常驻服务重启后 URL 不变；格式不对只警告并回退随机，<strong>不会变弱</strong></td></tr>
<tr><td>API 调用</td><td>Cookie 或 <code>Authorization: Bearer</code> 都认</td></tr>
</table>
<p>通配绑定（<code>0.0.0.0</code>/<code>::</code>）时 Host 头无法固定、检查跳过——<strong>token 成为唯一的门</strong>，DNS rebinding 防御完全依赖它不被第三方页面读到（HttpOnly Cookie 兜底）。反代场景用 <code>--allow-hosts</code>/<code>--allow-origin</code> 白名单。</p>

<h2>远程模式</h2>
<p>从手机/平板/另一台电脑访问：横幅会列出本机每个 LAN IP + 端口，直接开。要点：</p>
<ul>
  <li><strong>没有 TLS 时一切明文</strong>——token、提示词、模型输出、工具结果全部裸奔。公网/不可信 Wi-Fi 必须挂反代（nginx 配置见仓库 <code>docs/remote.md</code>：SSE 要 <code>proxy_buffering off</code> + 长 <code>proxy_read_timeout</code>，HTTPS 下 Cookie 带 Secure、横幅自动消失）。</li>
  <li>ycode 自己不监听 443，必须经代理终结 TLS。</li>
  <li>没有用户账号：拿到 token 的任何人都是「你」。</li>
</ul>

<h2>界面结构</h2>
<p>三栏布局（≤900px 收进抽屉）：左栏会话列表、中间对话区、右栏「文件 / 变更」两个 tab。顶栏有主题按钮（◐）、右栏开关（▤）、设置（⚙）。</p>

<h3>对话区</h3>
<ul>
  <li>消息流：用户块（蓝底全宽）/ 助手块（markdown：标题、列表、表格、围栏代码块、行内码、链接）/ 工具块（绿底标题 + 可折叠输出）/ 思考块（可折叠）。</li>
  <li><strong>工具块折叠预览</strong>（TUI 同款规则）：bash 显示尾部 5 行、edit 显示 diff 前 12 行、write 显示前 10 行、read 读图片直接内嵌缩略图（点击开灯箱）。</li>
  <li><strong>代码块</strong>：长块默认折叠（「展开（N 行）」按钮），每块带复制按钮。</li>
  <li><strong>@ 文件引用</strong>：行首打 <code>@</code> 弹文件搜索面板（<code>search_files</code>：git 跟踪 + 未跟踪文件模糊匹配）。</li>
  <li><strong>/ 命令面板</strong>：行首打 <code>/</code> 列出全部命令（含发现的 <code>/skill:&lt;name&gt;</code>）；<code>/plan</code>、<code>/goal</code>、<code>/compact</code>、<code>/rewind</code> 由后端直接执行。</li>
  <li><strong>输入框</strong>：Enter 发送；流式中 Enter = steering（转向，当前工具调用结束后注入）、alt/ctrl+Enter = follow-up（排队下一回合）；Shift+Enter 换行；拖拽/粘贴图片（最多 4 张，随消息发送）。</li>
  <li><strong>状态</strong>：输入框上沿嵌 <code>── ⠹ 工作中 12s ──</code> 状态签（TUI 同款）；压缩上下文中显示「压缩上下文中…」。</li>
  <li><strong>工具栏</strong>：模型下拉（按 provider 分组、识图能力标注）、思考等级下拉、用量条（↑↓ R 缓存 $ 费用 %/窗口）、审批开关。</li>
  <li><strong>计划模式</strong>：发 <code>/plan</code> 切换，标题旁出现 <code>planning</code> 徽章。</li>
</ul>

<h3>右栏 · 文件</h3>
<ul>
  <li>浏览当前项目（按 tab 各自的会话路由，多标签各看各的）：面包屑、目录优先、大小显示。</li>
  <li>下载（<code>dl=1</code> 强制 attachment，移动端不会被浏览器渲染掉）、上传（≤256MiB，重名自动 <code>name(1).ext</code>）、改名（重名自动编号）。</li>
  <li>触屏：点行=下载/进目录，长按=改名；桌面：图标悬停显示。</li>
  <li><strong>安全</strong>：路径校验只认项目根（绝对路径、<code>..</code>、盘符/UNC 全拒）；下载时 .html/.svg 故意不 inline（防存储型 XSS），其余文本/图片/pdf 可预览。</li>
</ul>

<h3>右栏 · 变更</h3>
<ul>
  <li>本会话改动的文件列表（git 工作树对比），每文件可看 diff、单独撤销；「全部撤销」有确认框。</li>
  <li>撤销实现：tracked → <code>git checkout HEAD --</code>；untracked → <code>git clean -f --</code>。非 git 目录显示「无法对比差异」。</li>
</ul>

<h3>左栏 · 会话</h3>
<ul>
  <li>按项目分组（回退平铺），运行中的会话显示转圈（压缩中显示 ✂），运行中不可删。</li>
  <li>删除走确认框 → 移入回收站（<strong>项目文件不受影响</strong>），设置 → 回收站可还原或彻底删除。</li>
  <li>顶部「＋ 新会话」：列出已有项目（点选即在该目录开会话），也可输入新路径直接建。</li>
</ul>

<h3>设置页（⚙）</h3>
<p>全屏接管式设置，10 个分区：常规 / 外观 / 模型设置 / 记忆 / 工具 / MCP 服务器 / 技能 / 子代理 / 项目设置 / 回收站 / 关于。<strong>每项改动即时保存</strong>（写回 settings.json，TUI 读同一份）；深链 <code>#settings/&lt;分区&gt;</code> 可分享。</p>

<h2>审批 Gate</h2>
<p>工具栏的「审批」开关打开后，会改世界的工具（bash / write / edit …）在 <code>pre_tool_call</code> 处停住，等浏览器点<strong>允许 / 拒绝</strong>；只读工具（read / grep / ls / find / glob / web_fetch / web_search）永不暂停。关开关时所有挂起调用自动放行。审批等待时：页面可见 → 工具块内联按钮；页面不可见/失焦 → 系统通知（无通知 API 则页内黄条兜底）。</p>

<h2>会话锁</h2>
<p>同一台机器上 TUI / 另一个 <code>ycode gui</code> 进程会抢同一个会话锁——后开的浏览器进<strong>只读</strong>模式（横幅提示「此会话正在 XX 中使用」），点「接管」可抢过来。跨设备访问的是同一个进程，所以多个浏览器看到同一个会话状态——这是设计意图（像 VS Code Server），不是 bug。</p>

<h2>通知</h2>
<p>回合完成（agent_end）和等待审批时，页面<strong>不可见或失焦</strong>才发系统通知（每回合至多一次；审批按 callId 去重）。页面可见且聚焦时用户本来就看着流式输出，不发。</p>

<h2>PWA 与离线</h2>
<p>manifest + Service Worker：应用壳（JS/CSS/图标）预缓存，网络优先、离线回落缓存副本；<code>/api/*</code> 永不拦截（SSE/RPC 必须实时）。SW 的版本号带 <strong>boot 时间戳</strong>——每次重启二进制 worker 字节都不同，浏览器自动重装新壳，不会卡在旧构建上。仅 secure context（https/localhost）注册 SW。</p>

<h2>零模型引导</h2>
<p>还没配任何模型时打开 GUI：欢迎区显示引导卡（「终端里 <code>ycode</code> → <code>/login</code>」），配好后刷新即可——不报错、不拦截。</p>

<h2>已知限制</h2>
<ul>
  <li>不支持直接 TLS——必须经反代（ycode 只监听 HTTP）。</li>
  <li>没有用户体系：token = 身份。</li>
  <li>平板输入 32 位 token 麻烦——复制粘贴横幅 URL 最省事。</li>
</ul>
""",
    pn_prev=("commands.html", "命令与快捷键"),
    pn_next=("config.html", "配置详解"),
)

# ------------------------------------------------------------- 3 config
PAGES["config.html"] = page(
    "config.html", "配置详解", "ycode settings.json、models.json、项目级配置、CLI 工具绑定。",
    """<h1>配置详解</h1>
<p class="lede">所有配置都在智能体目录 <code>~/.ycode/</code>（环境变量 <code>YCODE_AGENT_DIR</code> 可改位置）。TUI 里 <code>/settings</code> 的每一项都会写回 <code>settings.json</code>——只写非默认值的键，文件保持精简。</p>

<h2>文件一览</h2>
<table>
<tr><th>文件</th><th>作用</th></tr>
<tr><td><code>settings.json</code></td><td>默认模型、主题、行为开关（35 项）</td></tr>
<tr><td><code>models.json</code></td><td>自定义 provider / 模型</td></tr>
<tr><td><code>auth.json</code></td><td>provider 凭据（<code>/login</code> 写入）</td></tr>
<tr><td><code>mcp.json</code></td><td>MCP 服务器（<a href="mcp.html">MCP</a>）</td></tr>
<tr><td><code>trust.json</code></td><td>项目信任决定（<a href="security.html">信任</a>）</td></tr>
<tr><td><code>themes/*.json</code></td><td>自定义主题</td></tr>
<tr><td><code>skills/</code>、<code>prompts/</code>、<code>agents/</code></td><td>技能 / prompt 模板 / 子代理（<a href="subagents.html">扩展</a>）</td></tr>
<tr><td><code>SYSTEM.md</code></td><td>整替换内置系统提示词</td></tr>
<tr><td><code>APPEND_SYSTEM.md</code></td><td>在系统提示词后追加一段</td></tr>
</table>

<h2>settings.json</h2>
<pre><code>{
  <span class="kw">"defaultProvider"</span>: "my-provider",
  <span class="kw">"defaultModel"</span>: "my-model",
  <span class="kw">"theme"</span>: "dark",                    <span class="cm">// dark | light | 自定义主题名</span>
  <span class="kw">"tuiMode"</span>: "fullscreen",            <span class="cm">// auto | regular | fullscreen</span>
  <span class="kw">"permissionMode"</span>: "custom",         <span class="cm">// off | strict | custom（见权限门）</span>
  <span class="kw">"compaction"</span>: { <span class="kw">"enabled"</span>: true, <span class="kw">"reserveTokens"</span>: 16384, <span class="kw">"keepRecentTokens"</span>: 20000 },
  <span class="kw">"retry"</span>: { <span class="kw">"enabled"</span>: true, <span class="kw">"max_retries"</span>: 3, <span class="kw">"base_delay_ms"</span>: 2000 },
  <span class="kw">"webSearch"</span>: { <span class="kw">"provider"</span>: "auto", <span class="kw">"tavilyKey"</span>: "..." },
  <span class="kw">"memory"</span>: { <span class="kw">"useProject"</span>: true }    <span class="cm">// 启用项目级记忆库</span>
}</code></pre>
<p>常用键速查：</p>
<table>
<tr><th>键</th><th>说明</th></tr>
<tr><td><code>theme</code></td><td>主题名；自定义主题放 <code>themes/&lt;name&gt;.json</code></td></tr>
<tr><td><code>tuiMode</code></td><td><code>fullscreen</code>（默认，备用屏）/ <code>regular</code>（普通滚动）</td></tr>
<tr><td><code>defaultThinkingLevel</code></td><td>默认思考档位；每模型可单独设（<code>/settings</code> 子菜单）</td></tr>
<tr><td><code>enabledModels</code></td><td>模型过滤模式（<code>provider/id</code> 或通配）</td></tr>
<tr><td><code>showImages</code> / <code>imageWidthCells</code></td><td>工具结果图片渲染开关 / 宽度（默认 60 列）</td></tr>
<tr><td><code>steeringMode</code> / <code>followUpMode</code></td><td>运行中排队消息的处理方式（one-at-a-time / all）</td></tr>
<tr><td><code>defaultProjectTrust</code></td><td>新项目默认信任行为：ask（默认）/ always / never</td></tr>
<tr><td><code>contextFiles</code></td><td>是否注入 AGENTS.md / CLAUDE.md（默认 true）</td></tr>
<tr><td><code>hideThinkingBlock</code></td><td>隐藏思考块</td></tr>
<tr><td><code>memory</code></td><td>记忆库开关：<code>enabled</code>（总开关）/ <code>useGlobal</code>（~/.ycode/memory/）/ <code>useProject</code>（&lt;项目&gt;/.ycode/memory/）任意组合；<code>allowSecret</code> 见下</td></tr>
</table>

<h2>记忆与凭据豁免（memory.allowSecret）</h2>
<p><code>memory</code> 工具的写入有一条防误存规则：<strong>token/key/password 形状的文本默认拒写</strong>——
避免明文密钥进了全局记忆后，被注入之后<strong>每一个</strong>会话的提示词。两个豁免入口：</p>
<ul>
<li><strong>单次豁免</strong>：写入文本加前缀 <code>[allow-secret] </code>（如 memory 工具传
<code>[allow-secret] gitee_token=xxx</code>），只对这一条生效，前缀会被剥掉、内容原样落盘。</li>
<li><strong>全局开关</strong>：<code>"memory": {"allowSecret": true}</code>——开启后凭据形状文本直接放行，
不再需要前缀。TUI 在 <code>/settings</code> 第 23 项「Memory credentials」（Enter 循环），
Web 设置页在「常规」section 的「凭据豁免」开关，改完即热生效。</li>
</ul>
<p>豁免的条目<strong>原样落盘、不打码</strong>——memory 是明文 markdown（<code>~/.ycode/memory/MEMORY.md</code>），
本来就装得下密钥；但注意它会随记忆注入每轮提示词，开全局开关前想清楚。</p>

<h2>models.json — 自定义 provider</h2>
<pre><code>{
  <span class="kw">"providers"</span>: {
    <span class="kw">"my-provider"</span>: {
      <span class="kw">"baseUrl"</span>: "https://api.example.com/v1",
      <span class="kw">"api"</span>: "openai-completions",
      <span class="kw">"apiKey"</span>: "sk-...",
      <span class="kw">"models"</span>: [{
        <span class="kw">"id"</span>: "my-model",
        <span class="kw">"name"</span>: "My Model",
        <span class="kw">"contextWindow"</span>: 128000,
        <span class="kw">"maxTokens"</span>: 8192,
        <span class="kw">"reasoning"</span>: true
      }]
    }
  }
}</code></pre>
<p><code>apiKey</code> 支持三种写法：字面量、<code>$ENV_VAR</code>（从环境变量取）、<code>!command</code>（命令输出）。凭据回退顺序：models.json apiKey → auth.json → 内置环境变量。</p>

<h2>项目级配置（&lt;项目&gt;/.ycode/）</h2>
<p>受信任的项目可以放一组项目级资源，<strong>未信任的项目一律跳过</strong>：</p>
<table>
<tr><th>文件/目录</th><th>作用</th></tr>
<tr><td><code>settings.json</code></td><td>覆盖全局同名键（<code>permission</code> / <code>commandTools</code> 是追加合并）</td></tr>
<tr><td><code>mcp.json</code></td><td>项目 MCP 服务器（同名覆盖全局）</td></tr>
<tr><td><code>skills/</code> <code>prompts/</code> <code>agents/</code></td><td>项目技能 / 模板 / 子代理（同名 shadow 用户级）</td></tr>
<tr><td><code>SYSTEM.md</code></td><td>整替换系统提示词（项目优先，全局兜底）</td></tr>
<tr><td><code>themes/*.json</code></td><td>项目主题</td></tr>
<tr><td><code>memory/</code></td><td>项目记忆库（需全局 <code>"memory": {"useProject": true}</code>）</td></tr>
</table>
<p>项目根（及祖先目录）的 <code>AGENTS.md</code> / <code>CLAUDE.md</code> 自动注入为项目指令；<code>contextFiles: false</code> 或 <code>--no-context-files</code> 关闭。</p>

<h2>commandTools — 绑定 CLI 工具</h2>
<p>把 shell 命令注册成模型可直接调用的工具，不用写代码：</p>
<pre><code>{
  <span class="kw">"commandTools"</span>: [{
    <span class="kw">"name"</span>: "release",
    <span class="kw">"command"</span>: "bash tools/release.sh ${version}",
    <span class="kw">"description"</span>: "Build a release. version: semver like 0.4.2",
    <span class="kw">"argsStyle"</span>: "argv",
    <span class="kw">"timeoutSec"</span>: 600,
    <span class="kw">"schema"</span>: {
      <span class="kw">"type"</span>: "object",
      <span class="kw">"properties"</span>: { <span class="kw">"version"</span>: { <span class="kw">"type"</span>: "string" } },
      <span class="kw">"required"</span>: ["version"]
    }
  }]
}</code></pre>
<table>
<tr><th>字段</th><th>说明</th></tr>
<tr><td><code>name</code></td><td>仅 <code>[A-Za-z0-9_]</code>；同名后者覆盖前者</td></tr>
<tr><td><code>command</code></td><td>经 <code>/bin/sh -c</code> 执行，工作目录为当前项目</td></tr>
<tr><td><code>argsStyle</code></td><td><code>argv</code>：<code>${key}</code> 替换为 shell-quoted 参数（schema 未声明的 key 直接拒绝，防注入）；缺省 <code>stdin</code>：JSON 参数整体从 stdin 管入</td></tr>
<tr><td><code>schema</code></td><td>JSON Schema，声明模型可传的参数（argv 模式必须声明）</td></tr>
<tr><td><code>timeoutSec</code></td><td>默认 120，上限 3600</td></tr>
<tr><td><code>maxOutputBytes</code></td><td>stdout 捕获上限，默认 4KiB，上限 8MiB</td></tr>
</table>
<p>结果协议：stdout 是结果文本；非零退出码 → 工具报错并附 stderr。同文件 <code>"env": { "KEY": "..." }</code> 注入环境变量（支持字面量 / <code>$ENV</code> / <code>!cmd</code>）。保存后 <code>/reload</code> 或重启生效。commandTools 与 bash 一样受<a href="permissions.html">权限规则</a>约束。</p>
""",
    pn_prev=("gui.html", "浏览器 GUI"),
    pn_next=("permissions.html", "权限门"),
)

# -------------------------------------------------------- 4 permissions
PAGES["permissions.html"] = page(
    "permissions.html", "权限门", "ycode 权限系统：allow/ask/deny 规则、permissionMode 三种模式。",
    """<h1>权限门</h1>
<p class="lede">ycode 的每个工具调用（写文件、跑命令、联网）都先过权限规则。规则写在 <code>settings.json</code> 的 <code>permission</code> 键里（全局 <code>~/.ycode/settings.json</code> 或项目 <code>.ycode/settings.json</code>）。</p>

<h2>三种动作</h2>
<table>
<tr><th>动作</th><th>行为</th></tr>
<tr><td><code>allow</code></td><td>静默执行</td></tr>
<tr><td><code>ask</code></td><td>弹出批准面板，等你确认（GUI 用审批 Gate；TUI 内联确认）</td></tr>
<tr><td><code>deny</code></td><td>拒绝，并把错误反馈给模型（模型知道被拒了，会换思路）</td></tr>
</table>

<h2>规则写法</h2>
<pre><code>{
  <span class="kw">"permission"</span>: {
    <span class="kw">"tools"</span>: {
      <span class="kw">"read"</span>: "allow",
      <span class="kw">"edit"</span>: "ask",
      <span class="kw">"rm"</span>: "deny",
      <span class="kw">"web_*"</span>: "ask"
    },
    <span class="kw">"bash"</span>: {
      <span class="kw">"git push*"</span>: "ask",
      <span class="kw">"npm install*"</span>: "ask",
      <span class="kw">"rm *"</span>: "deny",
      <span class="kw">"git status*"</span>: "allow",
      <span class="kw">"*"</span>: "allow"
    },
    <span class="kw">"default"</span>: "allow"
  }
}</code></pre>
<ul>
  <li><code>tools</code>：按工具名匹配，支持 <code>*</code> 通配（<code>web_*</code> 命中 <code>web_search</code> / <code>web_fetch</code>）。</li>
  <li><code>bash</code>：按命令前缀通配匹配整条 shell 命令。<code>"*"</code> 是兜底规则。</li>
  <li><strong>匹配顺序：具体规则优先于通配</strong>——<code>git status*</code> 的 allow 会盖过 <code>*</code> 的 ask。</li>
  <li>没匹配到任何规则 → 用 <code>default</code>（默认 <code>allow</code>）。</li>
</ul>

<h2>permissionMode 三种模式</h2>
<table>
<tr><th>模式</th><th>settings.json</th><th>行为</th></tr>
<tr><td>off（默认）</td><td>不写或 <code>"off"</code></td><td>只用 <code>permission</code> 规则；没规则就默认放行</td></tr>
<tr><td>strict</td><td><code>"strict"</code></td><td>所有 <code>ask</code> 降级为 <code>deny</code>——没有交互批准渠道时（headless <code>-p</code>、TUI 无审批通道）ask 直接拒绝，而不是放行</td></tr>
<tr><td>custom</td><td><code>"custom"</code></td><td>显式启用 <code>permission</code> 规则集（规则行为与 off 相同，此值用于标记"我在用自定义规则"）</td></tr>
</table>
<div class="note warn"><span class="tag">注意</span>非交互模式（<code>-p</code>）没有交互批准渠道：<code>ask</code> 默认<strong>降级为 allow</strong>（放行）。headless 场景建议 <code>--strict-permissions</code> 语义（<code>permissionMode: "strict"</code>）——宁可拒绝也不静默放行。</div>

<h2>CLI 开关</h2>
<table>
<tr><th>参数</th><th>效果</th></tr>
<tr><td><code>-a / --approve</code></td><td>自动批准所有 ask（yolo 模式）</td></tr>
<tr><td><code>-na / --no-approve</code></td><td>关闭自动批准</td></tr>
<tr><td><code>-t / --tools</code></td><td>只启用指定工具（限定工具集，规则仍生效）</td></tr>
<tr><td><code>-xt / --exclude-tools</code></td><td>排除指定工具</td></tr>
<tr><td><code>-nt / --no-tools</code></td><td>禁用全部工具（纯对话）</td></tr>
</table>

<h2>典型配方</h2>
<h3>只读分析（安全）</h3>
<pre><code>{ <span class="kw">"permission"</span>: { <span class="kw">"tools"</span>: { <span class="kw">"*"</span>: "deny", <span class="kw">"read"</span>: "allow", <span class="kw">"grep"</span>: "allow", <span class="kw">"find"</span>: "allow", <span class="kw">"ls"</span>: "allow" }, <span class="kw">"default"</span>: "deny" } }</code></pre>
<h3>开发流（写放行、危险命令确认）</h3>
<pre><code>{
  <span class="kw">"permission"</span>: {
    <span class="kw">"tools"</span>: { <span class="kw">"web_*"</span>: "ask" },
    <span class="kw">"bash"</span>: { <span class="kw">"git push*"</span>: "ask", <span class="kw">"rm *"</span>: "deny", <span class="kw">"sudo *"</span>: "deny", <span class="kw">"*"</span>: "allow" },
    <span class="kw">"default"</span>: "allow"
  }
}</code></pre>
<h3>CI / headless（拒绝一切需确认的）</h3>
<pre><code><span class="cm">// settings.json</span>
{ <span class="kw">"permissionMode"</span>: "strict" }</code></pre>
""",
    pn_prev=("config.html", "配置详解"),
    pn_next=("security.html", "信任与安全模型"),
)

# ----------------------------------------------------------- 5 security
PAGES["security.html"] = page(
    "security.html", "信任与安全模型", "ycode 项目信任（/trust）机制：保护什么、何时提示、如何管理。",
    """<h1>信任与安全模型</h1>
<p class="lede">ycode 会执行模型生成的命令、读写你的文件。为了不让<strong>恶意仓库</strong>借模型之手干坏事，ycode 区分「信任的项目」和「未信任的项目」。</p>

<h2>信任是什么</h2>
<p>每个工作目录（按规范化绝对路径）在 <code>~/.ycode/trust.json</code> 里有一个信任状态。启动时如果当前目录没有记录，TUI 会弹出信任面板（三选一）：</p>
<ul>
  <li><strong>信任本项目</strong>——加载该项目 <code>.ycode/</code> 下的全部项目级资源</li>
  <li><strong>不信任</strong>——只用全局配置，项目级资源一律跳过</li>
  <li><strong>记住这个选择</strong>——写入 trust.json，以后不再问</li>
</ul>
<p><code>/trust</code> 命令可随时重新保存/修改当前项目的信任决定。</p>

<h2>信任门控了什么</h2>
<p>未信任的项目，以下内容<strong>全部跳过</strong>：</p>
<table>
<tr><th>项目级资源</th><th>未信任时</th></tr>
<tr><td><code>.ycode/settings.json</code></td><td>不加载（含 permission 规则、commandTools）</td></tr>
<tr><td><code>.ycode/mcp.json</code></td><td>不启动项目 MCP 服务器</td></tr>
<tr><td><code>.ycode/skills/</code> <code>prompts/</code> <code>agents/</code></td><td>不加载</td></tr>
<tr><td><code>.ycode/SYSTEM.md</code> / <code>APPEND_SYSTEM.md</code></td><td>不注入</td></tr>
<tr><td><code>.ycode/themes/</code></td><td>不加载</td></tr>
<tr><td><code>AGENTS.md</code> / <code>CLAUDE.md</code>（上下文文件）</td><td>不注入</td></tr>
</table>
<div class="note ok"><span class="tag">设计意图</span>这些文件本质上是「仓库对 agent 的指令」。一个你没审过的仓库如果能在 settings.json 里塞 <code>commandTools</code> 或 MCP 服务器，模型就可能执行任意代码。信任 = 你确认过这个项目的这些文件。</div>

<h2>全局行为开关</h2>
<p><code>settings.json</code> 的 <code>defaultProjectTrust</code> 控制<strong>没有记录</strong>的目录的默认行为：</p>
<table>
<tr><th>值</th><th>行为</th></tr>
<tr><td><code>ask</code>（默认）</td><td>启动时弹面板询问</td></tr>
<tr><td><code>always</code></td><td>默认信任（跳过询问；适合容器/一次性环境）</td></tr>
<tr><td><code>never</code></td><td>默认不信任（跳过询问，项目资源一律不加载）</td></tr>
</table>

<h2>和权限门的关系</h2>
<p>两层独立：</p>
<ul>
  <li><strong>信任</strong>决定「项目级配置/资源加载不加载」——是配置层的门。</li>
  <li><strong>权限规则</strong>（<a href="permissions.html">permission</a>）决定「每次工具调用放行/询问/拒绝」——是执行层的门。</li>
</ul>
<p>典型组合：信任你自己的工作目录（加载项目配置），但用权限规则把 <code>git push*</code>、<code>rm *</code> 设成 ask/deny。</p>

<h2>常见问题</h2>
<ul>
  <li><strong>「为什么每次进这个目录都问？」</strong>——上次选了「不记住」，或 trust.json 被清。用 <code>/trust</code> 保存决定。</li>
  <li><strong>「CI 里不想被问」</strong>——<code>defaultProjectTrust: "never"</code> 或 <code>"always"</code>（视你要不要加载项目配置）。</li>
  <li><strong>「换了目录/软链后信任失效」</strong>——trust 按规范化绝对路径匹配，符号链接会解析到真实路径。</li>
</ul>
""",
    pn_prev=("permissions.html", "权限门"),
    pn_next=("mcp.html", "MCP 服务器"),
)

# ---------------------------------------------------------------- 6 mcp
PAGES["mcp.html"] = page(
    "mcp.html", "MCP 服务器", "ycode MCP 配置：mcp.json 格式、stdio/HTTP 传输、工具暴露策略。",
    """<h1>MCP 服务器</h1>
<p class="lede">MCP（Model Context Protocol）让 ycode 接入外部工具服务器——数据库、浏览器、内部 API。配置在 <code>mcp.json</code>，TUI 里 <code>/mcp</code> 管理，命令行 <code>ycode mcp add|remove|list|login|logout</code>。</p>

<h2>配置文件</h2>
<table>
<tr><th>位置</th><th>作用域</th></tr>
<tr><td><code>~/.ycode/mcp.json</code></td><td>全局（所有项目可用）</td></tr>
<tr><td><code>&lt;项目&gt;/.ycode/mcp.json</code></td><td>项目级（受<a href="security.html">信任</a>门控，同名覆盖全局）</td></tr>
</table>

<h2>格式（stdio 服务器）</h2>
<pre><code>{
  <span class="kw">"servers"</span>: {
    <span class="kw">"filesystem"</span>: {
      <span class="kw">"command"</span>: "npx",
      <span class="kw">"args"</span>: ["-y", "@modelcontextprotocol/server-filesystem", "/path/to/dir"],
      <span class="kw">"env"</span>: { <span class="kw">"SOME_KEY"</span>: "value" },
      <span class="kw">"cwd"</span>: "/path/to/dir",
      <span class="kw">"enabled"</span>: true,
      <span class="kw">"timeout"</span>: 60
    }
  }
}</code></pre>

<h2>格式（HTTP 服务器）</h2>
<pre><code>{
  <span class="kw">"servers"</span>: {
    <span class="kw">"my-api"</span>: {
      <span class="kw">"kind"</span>: "http",
      <span class="kw">"url"</span>: "https://mcp.example.com/sse",
      <span class="kw">"headers"</span>: { <span class="kw">"Authorization"</span>: "Bearer $MCP_TOKEN" }
    }
  }
}</code></pre>

<h3>字段说明</h3>
<table>
<tr><th>字段</th><th>说明</th></tr>
<tr><td><code>kind</code></td><td><code>stdio</code>（默认，起子进程走 stdin/stdout）或 <code>http</code>（Streamable HTTP）</td></tr>
<tr><td><code>command</code> / <code>args</code></td><td>stdio 模式：要启动的程序与参数</td></tr>
<tr><td><code>env</code></td><td>注入的环境变量（支持字面量 / <code>$ENV_VAR</code> / <code>!command</code>）</td></tr>
<tr><td><code>url</code> / <code>headers</code></td><td>http 模式：端点与请求头</td></tr>
<tr><td><code>cwd</code></td><td>子进程工作目录（默认当前项目）</td></tr>
<tr><td><code>enabled</code></td><td>false = 跳过（保留配置）</td></tr>
<tr><td><code>timeout</code></td><td>单请求超时秒数（默认 60），也约束连接握手</td></tr>
<tr><td><code>protocol</code></td><td><code>auto</code>（默认，先试新版协议，被拒回退）或 <code>2026-07-28</code>（仅 stateless）</td></tr>
<tr><td><code>exposure</code></td><td>工具暴露策略，见下</td></tr>
</table>

<h2>工具注册与暴露策略</h2>
<p>服务器握手成功后，它的每个工具注册为 <code>mcp__&lt;server&gt;__&lt;tool&gt;</code>（例如 <code>mcp__filesystem__read_file</code>）。<code>exposure</code> 控制这些工具怎么呈现给模型：</p>
<table>
<tr><th>值</th><th>行为</th></tr>
<tr><td><code>codemode</code>（默认）</td><td>不预先声明，模型用 <code>tool_search</code> 按需发现并激活</td></tr>
<tr><td><code>deferred</code></td><td>同上（延迟发现）</td></tr>
<tr><td><code>direct</code></td><td>启动即声明，模型直接可见（工具少时用这个）</td></tr>
<tr><td><code>hidden</code></td><td>完全不注册</td></tr>
</table>
<p>per-tool 覆盖：<code>toolExposure</code> 字段，键是工具名或 <code>*</code> 模式，精确名优先。</p>
<div class="note"><span class="tag">怎么选</span>工具多（&gt;10）用默认 codemode——省上下文窗口；小服务器（2-3 个工具）用 direct，模型不用多一步搜索。</div>

<h2>命令行管理</h2>
<pre><code>ycode mcp list                    <span class="cm"># 列出服务器与状态</span>
ycode mcp add fs -- npx -y @modelcontextprotocol/server-filesystem /data
ycode mcp remove fs
ycode mcp login &lt;server&gt;          <span class="cm"># http 服务器凭据</span>
ycode mcp logout &lt;server&gt;</code></pre>
<p>TUI 里 <code>/mcp</code>：看每个服务器的连接状态、浏览它提供的工具、重连、切换全局/项目配置。</p>

<h2>排错</h2>
<ul>
  <li><strong>服务器一直 connecting</strong>：手动跑 <code>command + args</code> 确认能启动并输出 JSON-RPC；<code>--verbose</code> 看握手日志。</li>
  <li><strong>工具没出现</strong>：<code>/mcp</code> 里看该服务器是否 connected；exposure 是 codemode 时要用 <code>tool_search</code> 才能看到。</li>
  <li><strong>项目服务器不加载</strong>：项目未信任（<a href="security.html">信任</a>）。</li>
  <li><strong>想临时跳过全部 MCP</strong>：<code>--no-mcp</code>。</li>
</ul>
""",
    pn_prev=("security.html", "信任与安全模型"),
    pn_next=("subagents.html", "Subagent 与 Skills"),
)

# -------------------------------------------------------- 7 subagents
PAGES["subagents.html"] = page(
    "subagents.html", "Subagent 与 Skills", "ycode 自定义子代理（agents/*.md）与技能包（SKILL.md）。",
    """<h1>Subagent 与 Skills</h1>
<p class="lede">两种扩展机制：subagent 是「派给专家的分身」（独立上下文、独立工具集、可换模型）；skill 是「按需加载的说明书」（模型自己决定何时读）。</p>

<h2>Subagent（子代理）</h2>
<p>定义在 <code>~/.ycode/agents/&lt;name&gt;.md</code>（全局）或 <code>&lt;项目&gt;/.ycode/agents/&lt;name&gt;.md</code>（项目，同名覆盖全局）。格式：frontmatter + 系统提示词正文：</p>
<pre><code>---
name: reviewer
description: 代码审查专家——审 diff、计划、方案，用证据说话
tools: read, grep, find, ls        <span class="cm"># 省略 = 继承父会话默认工具集</span>
model: glm-4.6                     <span class="cm"># 省略 = 用父会话模型</span>
thinking: high                     <span class="cm"># off/low/medium/high/max，可选</span>
---
你是代码审查专家。审查时：
1. 只基于 diff 和实际文件下结论，引用文件:行号
2. 按严重度分级：blocker / major / minor
3. 给出可执行的修改建议，不要空泛评价</code></pre>
<p>模型通过 <code>subagent</code> 工具调用它：<code>subagent({ agent: "reviewer", task: "review this diff" })</code>。子代理在<strong>独立上下文</strong>里跑——不污染主会话窗口，适合长任务（全库扫描、深度审查）。</p>
<p>内置 agent 见 <code>src/tools/subagent.zig</code>；<code>/settings</code> 的 subagent 相关项可控制并发（todo-parallel）。</p>

<h2>Skills（技能包）</h2>
<p>一个 skill 是一个目录：<code>SKILL.md</code>（frontmatter + 指令）+ 可选的辅助文件（scripts/、references/、assets/）。发现位置（同名先发现者胜）：</p>
<table>
<tr><th>位置</th><th>作用域</th></tr>
<tr><td><code>~/.ycode/skills/</code></td><td>用户级</td></tr>
<tr><td><code>~/.agents/skills/</code></td><td>用户级（跨工具共享目录）</td></tr>
<tr><td><code>&lt;项目&gt;/.ycode/skills/</code></td><td>项目级（受信任门控）</td></tr>
<tr><td><code>&lt;项目&gt;/.agents/skills/</code></td><td>项目级</td></tr>
</table>
<p><code>SKILL.md</code> 格式（YAML 子集，单层 key: value）：</p>
<pre><code>---
name: pdf
description: 处理 PDF 文件——读取、创建、审查，渲染优先
disable-model-invocation: false    <span class="cm"># true = 模型不能主动用，只能 /skill:name 强制</span>
---
（正文：给模型的详细指令，模型按需 read 这个文件）</code></pre>
<p>工作机制：</p>
<ul>
  <li>启动时只把每个 skill 的 <strong>name + description</strong> 放进系统提示词（省上下文）。</li>
  <li>模型判断任务匹配时，自己用 <code>read</code> 工具读完整 <code>SKILL.md</code> 再干活。</li>
  <li>你也可以 <code>/skill:pdf</code> 强制加载（<code>/settings</code> 的 Skill commands 开关控制）。</li>
</ul>
<div class="note"><span class="tag">subagent vs skill</span>subagent = 换一个人干（独立上下文/模型/工具）；skill = 给当前的人一份说明书（同上下文，按需展开）。长而独立的任务用 subagent，领域知识/操作规范用 skill。</div>

<h2>Prompt 模板</h2>
<p><code>~/.ycode/prompts/&lt;name&gt;.md</code> 是纯文本模板，<code>/&lt;name&gt;</code> 调用（类似 skill 但无 frontmatter、直接展开为消息）。项目级 <code>.ycode/prompts/</code> 同名覆盖。</p>
""",
    pn_prev=("mcp.html", "MCP 服务器"),
    pn_next=("troubleshooting.html", "故障排查"),
)

# ---------------------------------------------------- 8 troubleshooting
PAGES["troubleshooting.html"] = page(
    "troubleshooting.html", "故障排查", "ycode 常见问题：连接、权限、终端显示、会话。",
    """<h1>故障排查</h1>
<p class="lede">按症状找答案。多数问题先看 <code>/debug</code> 和 <code>--verbose</code> 输出。</p>

<h2>连接与模型</h2>
<ul>
  <li><strong>footer 显示 unknown / 没有模型</strong>——没有已配置的凭据。<code>/login</code> 选 provider 粘贴 key，或设 <code>OPENAI_API_KEY</code> 等环境变量后重启。</li>
  <li><strong>请求超时 / 卡住</strong>——<code>--verbose</code> 看传输诊断；代理环境检查 <code>https_proxy</code>；<code>/settings</code> 里调 HTTP idle timeout。v0.4.3 起 connect 阶段有 30s 预算且 ESC 可随时中断；之前版本 TCP 黑洞会等系统超时（~75s）。</li>
  <li><strong>重试不停</strong>——<code>esc</code> 可取消自动重试；<code>settings.json</code> 的 <code>retry.max_retries</code> 调小或 <code>"retry": {"enabled": false}</code> 关闭。</li>
  <li><strong>自定义服务 401/404</strong>——检查 <code>models.json</code> 的 <code>baseUrl</code>（要不要带 <code>/v1</code>）、<code>api</code> 类型、apiKey 写法（<code>$ENV_VAR</code> 要环境变量真的存在）。</li>
</ul>

<h2>权限与信任</h2>
<ul>
  <li><strong>每次写文件都问</strong>——权限规则把 <code>edit</code> 设成了 ask；<a href="permissions.html">权限门</a>里改 allow，或 <code>-a</code> 启动。</li>
  <li><strong>headless（-p）静默放行了不该放行的</strong>——非交互模式 ask 默认降级 allow。要「宁拒勿放」用 <code>"permissionMode": "strict"</code>。</li>
  <li><strong>项目配置不生效</strong>——项目未信任。进项目跑 <code>/trust</code> 信任它；或检查 <code>defaultProjectTrust</code>。</li>
  <li><strong>commandTools 没出现</strong>——保存后需 <code>/reload</code> 或重启；项目级条目要求项目已信任；<code>name</code> 只能 <code>[A-Za-z0-9_]</code>。</li>
</ul>

<h2>终端显示</h2>
<ul>
  <li><strong>退出后残留面板/乱码</strong>——旧版本问题，<code>ycode --update</code>。v0.4.2 已修复 trust 面板残留与 CPR 泄露。</li>
  <li><strong>shell 命令超时比设置的长</strong>——v0.4.2 及之前在 macOS 上会超 ~20-30%（nanosleep 超睡 + 循环累加计时）；v0.4.3 起按真实时钟触发。</li>
  <li><strong>工具输出面板展开/收起不生效</strong>——<code>ctrl+o</code> 全局切换、点击面板切换单个；状态持久化到 settings.json（v0.4.3 起）。write 进行中与 edit 完成后均可切换。</li>
  <li><strong>中文宽度不对（边框错位）</strong>——确认终端支持 Unicode 宽度 9（Noto Sans Mono CJK / 等宽中文字体）；Ghostty / iTerm2 / Windows Terminal 均可。</li>
  <li><strong>Windows 上颜色/光标异常</strong>——conhost 需 VT 模式（ycode 自动开启）；建议 Windows Terminal。</li>
  <li><strong>图片不显示</strong>——<code>/settings</code> 的 Show images 是否开着；宽度 <code>imageWidthCells</code> 调小。</li>
  <li><strong>字体缺 braille 点（spinner 变方块）</strong>——换字体，或旧版 conhost 会自动降级为条状 spinner。</li>
</ul>

<h2>会话</h2>
<ul>
  <li><strong>恢复不了之前的会话</strong>——会话按工作目录隔离：<code>-r</code> 在<strong>原目录</code>下跑；<code>--list-sessions</code> 看有哪些。会话存在 <code>~/.ycode/sessions/</code>。</li>
  <li><strong>上下文太长想瘦身</strong>——<code>/compact</code> 手动压缩；自动压缩在接近窗口上限时触发（<code>compaction.reserveTokens</code> 可调）。</li>
  <li><strong>想回到改动前的代码</strong>——<code>/rewind</code> 列检查点，<code>/rewind 1</code> 回滚最新。检查点是代码快照，独立于会话树。</li>
  <li><strong>分叉实验</strong>——<code>/tree</code> 切分支、<code>/fork</code> 从历史消息分叉，原分支不受影响。</li>
</ul>

<h2>性能</h2>
<ul>
  <li><strong>启动慢</strong>——MCP 服务器握手占大头：<code>--no-mcp</code> 验证；给慢服务器调 <code>timeout</code>。</li>
  <li><strong>退出慢</strong>——旧版本无条件排水 300ms+；v0.4.2 起只在发生过 CPR 时等 100ms。</li>
  <li><strong>大仓库 read 慢</strong>——read 工具默认截断 2000 行 / 50KB，用 offset/limit 分段读。</li>
</ul>

<h2>求助</h2>
<p><code>/bug</code> 生成带环境信息的报告 → <a href="https://github.com/pengkebao/ycode/issues">GitHub Issues</a>。报告里别贴 API key（<code>auth.json</code> 内容会自动脱敏）。</p>
""",
    pn_prev=("subagents.html", "Subagent 与 Skills"),
    pn_next=("changelog.html", "更新日志"),
)

# ---------------------------------------------------- 9 changelog（解析仓库根 CHANGELOG.md）
def md_inline(s):
    """CHANGELOG 的行内 markdown 子集：**bold**、`code`、[link](url)。"""
    import re
    s = s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    s = re.sub(r"`([^`]+)`", r"<code>\1</code>", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r'<a href="\2">\1</a>', s)
    return s

def changelog_body():
    md = (ROOT.parent.parent / "CHANGELOG.md").read_text(encoding="utf-8")
    out = ['<h1>更新日志</h1>',
           '<p class="lede">每个版本的变更摘要。完整提交历史见 <a href="https://github.com/pengkebao/ycode/commits/main">GitHub</a>；本页由仓库根的 CHANGELOG.md 自动生成。</p>']
    for raw in md.splitlines():
        line = raw.rstrip()
        if not line or line.startswith("<!--"):
            continue
        if line.startswith("## "):
            ver = line[3:].strip()
            anchor = ver.split("]")[0].strip("[]").replace(" ", "-")
            out.append(f'<h2 id="{anchor}">{md_inline(ver)}</h2>')
        elif line.startswith("### "):
            out.append(f'<h3>{md_inline(line[4:])}</h3>')
        elif line.startswith("- "):
            out.append(f'<li>{md_inline(line[2:])}</li>')
        elif line.startswith("#"):
            continue  # 文档标题 H1 跳过（页面已有自己的 h1）
        else:
            out.append(f'<p>{md_inline(line)}</p>')
    # 相邻 <li> 包进 <ul>（Keep-a-Changelog 每节都是连续列表）
    fixed, ul_open = [], False
    for el in out:
        if el.startswith("<li>"):
            if not ul_open:
                fixed.append("<ul>"); ul_open = True
            fixed.append(el)
        else:
            if ul_open:
                fixed.append("</ul>"); ul_open = False
            fixed.append(el)
    if ul_open:
        fixed.append("</ul>")
    return "\n".join(fixed)

PAGES["changelog.html"] = page(
    "changelog.html", "更新日志", "ycode 每个版本的变更摘要：修复、新增、测试。",
    changelog_body(),
    pn_prev=("troubleshooting.html", "故障排查"),
    pn_next=None,
)

for slug, html in PAGES.items():
    (ROOT / slug).write_text(html, encoding='utf-8')
    print(f"wrote {slug} ({len(html)} bytes)")
print("done")
