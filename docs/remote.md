# 远程模式 — 从其它设备使用 ycode gui

`ycode gui --host 0.0.0.0` 让 ycode 监听所有网卡，平板/手机/另一台电脑可以打开同样的界面。
**默认不开启**：不带 `--host` 时永远只监听 `127.0.0.1`。

界面本身的功能（会话、文件面板、变更审查、审批 Gate、设置页）见
[官网 wiki · 浏览器 GUI](https://ycode.yumakeji.cn/wiki/gui.html)——本文只讲远程连接与部署。

## 安全模型

| 检查 | 本机模式 | 远程模式 |
|---|---|---|
| token（Cookie / Bearer） | ✓ | ✓ |
| Host 头 | 必须是绑定的地址 | 通配绑定时跳过（见下） |
| Origin 头 | — | 必须同源或在 `--allow-origin` 列表 |
| 明文警告 | — | 终端红框 + 页面横幅（直到有 TLS） |

通配绑定（`0.0.0.0` / `::`）时 Host 无法固定——任何 IP/代理名都可能访问——所以 Host 检查跳过，
**token 成为唯一的门**。DNS rebinding 防御因此依赖 token 不可被第三方页面读取（HttpOnly Cookie）。

## 第一次连接

```
$ ycode gui --host 0.0.0.0
YCODE gui · http://127.0.0.1:37215/
  token 4a66d8e422130c31ccbc4b4532aa4b7b
  LAN addresses:
    http://192.168.1.189:37215/?token=4a66d8e4…
    http://10.8.0.2:37215/?token=4a66d8e4…

  ┌─ WARNING ────────────────────────────────────────────────────────────┐
  │ Listening on 0.0.0.0                                                 │
  │ Without a TLS reverse proxy in front, EVERYTHING travels in          │
  │ cleartext: the token, your prompts, the model's output, tool         │
  │ results. Use only on a network you trust. See docs/remote.md.        │
  └──────────────────────────────────────────────────────────────────────┘

  open in a browser: http://127.0.0.1:37215/?token=4a66d8e4…
```

在另一台设备上打开 `http://<局域网IP>:<端口>/?token=<token>`。服务端会把 token 换成 Cookie
并重定向到干净 URL。**token 只在这一次导航里出现在 URL 中**。

token 不过期——Cookie 随浏览器会话失效后（关了浏览器、清了数据、换了设备），页面会显示一个
引导页：告诉你去运行 `ycode gui` 的终端窗口，复制横幅里带 `?token=` 的完整地址重新打开即可。

## 必须做的事：TLS

没有 TLS 时，token、你的提示词、模型输出、工具结果**全部明文**经过网络。在公网或不受信任的
Wi‑Fi 上这是不可接受的。把 ycode 放在反向代理后面：

### nginx

```nginx
# /etc/nginx/conf.d/ycode.conf
server {
    listen 443 ssl http2;
    server_name ycode.home.example;          # 你的域名 / 内网 DNS 名

    ssl_certificate     /etc/letsencrypt/live/ycode.home.example/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/ycode.home.example/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:37215;  # ycode gui --port 37215（固定端口）
        proxy_http_version 1.1;
        proxy_set_header Host              $host;        # Host 校验：加 --allow-hosts ycode.home.example
        proxy_set_header X-Forwarded-Proto $scheme;      # https → Cookie 带 Secure，横幅消失
        proxy_set_header Connection        "";           # SSE 需要
        proxy_buffering off;                              # SSE：不要缓冲事件
        proxy_cache     off;
        proxy_read_timeout 3600s;                         # SSE 长连接
    }
}
```

ycode 侧：

```
ycode gui --host 0.0.0.0 --port 37215 --allow-hosts ycode.home.example
```

### Caddy（自动证书）

```
ycode.home.example {
    reverse_proxy 127.0.0.1:37215 {
        flush_interval -1          # SSE
        transport http { read_timeout 3600s }
    }
}
```

Caddy 自动设置 `X-Forwarded-Proto`，无需额外配置。

## 让 ycode gui 常驻

### macOS (launchd)

```xml
<!-- ~/Library/LaunchAgents/cn.yumakeji.ycode-gui.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>cn.yumakeji.ycode-gui</string>
  <key>ProgramArguments</key><array>
    <string>/Users/you/.local/bin/ycode</string>
    <string>gui</string>
    <string>--host</string><string>0.0.0.0</string>
    <string>--port</string><string>37215</string>
    <string>--no-browser</string>
  </array>
  <key>WorkingDirectory</key><string>/Users/you/Projects</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/ycode-gui.log</string>
  <key>StandardErrorPath</key><string>/tmp/ycode-gui.log</string>
</dict></plist>
```

`launchctl load ~/Library/LaunchAgents/cn.yumakeji.ycode-gui.plist`

### Linux (systemd user unit)

```ini
# ~/.config/systemd/user/ycode-gui.service
[Unit]
Description=ycode GUI server
After=network.target

[Service]
ExecStart=%h/.local/bin/ycode gui --host 0.0.0.0 --port 37215 --no-browser
WorkingDirectory=%h/Projects
Restart=on-failure

[Install]
WantedBy=default.target
```

`systemctl --user enable --now ycode-gui`

### 常驻时的 token

token 每次启动随机生成，重启后旧 Cookie 失效——重新从日志里取 URL：
`grep token /tmp/ycode-gui.log`。要固定 token，设环境变量 `YCODE_GUI_TOKEN`（32 位小写 hex）：

```
YCODE_GUI_TOKEN=4a66d8e422130c31ccbc4b4532aa4b7b ycode gui --port 37215
```

格式不对（不是 32 位小写 hex）只打印警告并回退随机 token，**不会变弱**。固定后横幅 URL 重启不变，
收藏的链接/书签一直有效。

## 已知限制

- 不支持直接 TLS（ycode 自己不监听 443）——必须经代理。
- 没有用户账号：拿到 token 的任何人都是"你"。
- 会话锁在同一台机器上的多个前端之间生效（TUI / 另一个 gui 进程抢同一个会话文件）；
  跨设备访问的是同一个 ycode 进程，所以多个浏览器看到的是同一个会话状态——这是设计意图
  （像 VS Code Server），不是 bug。锁被占时浏览器进只读模式，可点「接管」抢过来。