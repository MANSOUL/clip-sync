# ClipPup 剪贴汪：自己的四端剪切板同步（文字 + 图片，端到端加密）

安卓手机、iPhone、Mac、Windows 之间共享剪切板，自己搭，不走第三方云。
剪贴板内容在发出前已在设备上加密，服务器只存密文。隐私政策见
`PRIVACY.md`（App 里设置 → 安全与暗号也能看）。

## 怎么工作的

```
Mac ──┐
       │  POST /clip（复制了就推） / GET /clip?since=（轮询拉）
Windows ┤      ↓
       ├─→  服务器 8.148.235.80:8899（最新一条 + 最近 100 条，落盘）
安卓 ──┤      ↑
iPhone ─┘  快捷指令点一下（推 + 拉）
```

- 服务器只认 token（`Authorization: Bearer <token>`），没有它什么都读不到。
- 多用户：每人一个 token，各自的剪切板互相隔离。App 里点“申请加入”
  就能自动领一个（`POST /request-token`，不鉴权；每 IP 每小时最多 5 个，
  全站最多 200 个用户）。服务器 `CLIP_TOKEN` 是主人的 token，
  对应 `owner`，旧数据已自动迁进主人的目录。
- 多设备：每台设备有自己的 token（扫码加入时自动换发）。设置 → 我的设备
  里能看到所有设备、让小汪忘掉任意一台、换个新登录；设备丢了就先忘掉再
  换个新暗号。接口：`GET /devices`、`POST /token/device`、
  `POST /token/revoke`、`POST /token/rotate`。
- 保留期：每人最多保留最近 100 条、最长 30 天，过期自动删除。设置 →
  安全与暗号里能清空服务器历史（`DELETE /history`）和注销账号
  （`DELETE /account`，删全部数据，不可恢复）。写操作记审计日志
  （只记动作、账号、IP，不记内容）。
- 防回环：每条剪切内容有 sha256 hash，客户端只在本地 hash 与“上次
  同步的 hash”不同时才推，拉到不同的 hash 才写剪贴板——A 推给 B，
  B 不会再原样推回来。
- v1 只同步文字（单条上限 20 万字）。图片同步（阶段 5）：复制截图或
  图片也会同步——发送端先压缩到长边 2048、转 JPEG/PNG（单张上限
  5MB），再用同一把主密钥加密后上传（`POST /clip/image`，完整密文
  存在 `blobs/<hash>`，历史里只有引用与缩略图密文；`GET /blob/<hash>`
  取完整密文，`GET /images` 只看图片）。图片历史单独计数：最近
  20 张，同样 30 天过期。桌面端自动监听剪贴板图片；手机端打开 App
  或从其他 App 分享图片进来时同步。

## 现状与诚实说明（先看这段）

| 设备 | 表现 |
|---|---|
| Mac | 全自动：launchd 常驻，复制就推、2 秒轮询拉 |
| Windows | 全自动：开机任务常驻，同上 |
| 安卓 | 半自动：Termux 里跑；开着 Termux 时轮询工作，后台读剪切板受系统限制，最稳的是点 Termux 小部件手动跑一次 |
| iPhone | 手动：点一下快捷指令（或轻点背面两下），同时推 + 拉；苹果不让任何 App 后台读剪切板，谁都绕不过 |

## 可安装的 App（Flutter，四端同一份代码）

除了上面的脚本，还有一个可安装版在 `app/`（Flutter 3.50，一份代码编
四个端）。桌面端（Mac/Windows）常驻托盘全自动同步；手机端（安卓/
iPhone）打开 App 自动同步一次 + 手动“立即同步”——系统不让手机 App
后台读剪切板，所以手机上没有全自动，这一点脚本版和 App 版一样。

- 安装包：GitHub Releases 里下载（打 `v*` tag 自动发版），或去
  Actions 里下载每次构建的 artifacts。iPhone 没有现成安装包，
  需要按 `app/README.md` 里的免费方法自己编（Xcode + 个人 Apple ID）。
- 首次打开 App 点“带小汪回家”：扫码加入或申请加入，服务器地址默认
  `http://8.148.235.80:8899`，不用手填；登录只存在系统钥匙串里。
  服务器地址、登录这些排障用的东西收在设置 → 诊断里。
- UI 是“小狗管家”方向：首页小狗状态区（`app/assets/pup/` 四张插画），
  暗号用四个爪印图案代替十六进制指纹。睡觉、困惑姿态目前没有专属
  插画，暂用大头照 + 状态徽标代替。
- 详细说明、本地编译和 iPhone 安装步骤见 `app/README.md`。

## 服务器（已部署）

- 地址：`http://8.148.235.80:8899`，Docker 容器 `clip-sync`，数据在
  `clip-sync-data` 卷里（重启不丢）。
- token 在服务器 `/opt/clip-sync/.env` 的 `CLIP_TOKEN` 里；换 token 就
  改它 + 重启容器 + 各端配置同步改。
- 看日志：`docker logs clip-sync`（日志只记请求行，不记剪切内容）。
- 接口：`POST /clip`、`GET /clip?since=<hash>`、`GET /history?limit=20`、
  `GET /health`（不鉴权，只报存活）、`POST /request-token`（不鉴权，
  自动发 token）、`GET /me`、`GET /devices`、`POST /token/device`、
  `POST /token/revoke`、`POST /token/rotate`、`DELETE /history`、
  `DELETE /account`、`POST /clip/image`、`GET /blob/<hash>`、
  `GET /images?limit=20`（图片接口单独限速：每 IP 每小时 30 次）。

## 各端安装

### Mac

```bash
mkdir -p ~/clip-sync ~/.config/clip-sync
cp clip-sync.py ~/clip-sync/
# 配置（二选一）：写配置文件，或设环境变量
cat > ~/.config/clip-sync/config.json <<'EOF'
{"server": "http://8.148.235.80:8899", "token": "__TOKEN__"}
EOF
# 先手动跑一次看日志：
python3 ~/clip-sync/clip-sync.py
# 没问题后常驻：把 com.user.clipsync.plist 里的 REPLACE_ME 换成你的用户名，
# 放到 ~/Library/LaunchAgents/，然后：
launchctl load ~/Library/LaunchAgents/com.user.clipsync.plist
```

### Windows

1. 把 `clip-sync.ps1` 存到 `C:\Tools\clip-sync\`（里面的 `$Token` 已填好）。
2. 管理员 PowerShell 注册开机自启：
```powershell
$a = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-WindowStyle Hidden -ExecutionPolicy Bypass -File C:\Tools\clip-sync\clip-sync.ps1"
Register-ScheduledTask -TaskName "ClipSync" -Action $a -Trigger (New-ScheduledTaskTrigger -AtLogOn) -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0)
```
3. 手动跑一次测试：`powershell -ExecutionPolicy Bypass -File C:\Tools\clip-sync\clip-sync.ps1`

### 安卓（Termux）

1. 装 Termux + Termux:API（F-Droid）。
2. Termux 里：
```bash
pkg install python termux-api -y
mkdir -p ~/clip-sync ~/.config/clip-sync
cp clip-sync.py ~/clip-sync/
cat > ~/.config/clip-sync/config.json <<'EOF'
{"server": "http://8.148.235.80:8899", "token": "__TOKEN__"}
EOF
termux-wake-lock
nohup python3 ~/clip-sync/clip-sync.py > ~/clip-sync.log 2>&1 &
```
3. 最稳的用法：Termux 小部件里放一个启动脚本，复制东西后点一下；
   开着 Termux 时轮询也会自动同步。开机自启可用 Termux:Boot（可选）。

### iPhone

见 `ios-README.md`：新建一个“同步剪切板”快捷指令（约 3 分钟），
触发用轻点背面两下或主屏幕图标。token 在该文件里已填好。

## 排错

- 复制了对方没收到：先看服务器活着没：`curl http://8.148.235.80:8899/health`
  应返回 `{"ok": true}`；再看客户端日志（Mac：`~/Library/Logs/clip-sync.log`；
  安卓：`~/clip-sync.log`；Windows：任务计划程序里看上次运行结果）。
- token 错了：服务器返回 401，客户端日志会写“拉取失败 HTTP 401”/“推送失败”。
- 同一条反复出现：客户端记的“上次同步 hash”丢了（比如删了
  iPhone 的 `clip-last.txt`），下次会重新推一次当前剪切板，之后正常。
- 服务器重启：数据在卷里，不丢；最新一条还在。

## 以后再加（没做，别等）

- https / 走 Tailscale 内网（现在是 http + token，但内容在发出前已加密，
  公网上只能看到密文；介意的话下一步就上 https）。
- iOS 上架 App Store（需要 Apple Developer 账号）。
