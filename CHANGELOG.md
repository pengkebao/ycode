# Changelog

所有显著变更都会记录在本文件。格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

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
