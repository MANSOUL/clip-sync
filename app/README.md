# ClipPup 剪贴汪（Flutter，五端同一份代码）

剪切板同步的可安装版。服务器不变（`../server.py`），App 只是一个更好
用的客户端：桌面端常驻托盘自动同步，手机端打开就同步一次。

## 各端表现（诚实版）

| 端 | 表现 |
|---|---|
| macOS | 全自动：托盘常驻，本地 0.5 秒一查、服务器 2 秒一轮询；点托盘图标显示窗口，可看状态和历史 |
| Windows | 全自动：同上，托盘图标 + 窗口 |
| Android | 打开 App 自动同步一次，也可以点“立即同步”；系统不允许后台读剪切板，没有全自动 |
| iPhone | 打开 App 自动同步一次，也可以点“立即同步”；同上，苹果不让任何 App 后台读剪切板 |
| 网页 | 服务器同源托管（`http://8.148.235.80:8899/`），粘贴配对码加入；标签页打开时自动接收，HTTP 下浏览器不让读剪贴板，发送用首页手动寄信框，接上 HTTPS 后自动同步 |

历史页（`GET /history`）点一条就复制回本地剪切板。

## 首次使用

1. 装 App（见仓库主页的安装说明）。
2. 打开 App → 右上角齿轮 → 填三项：
   - **服务器地址**：默认 `http://8.148.235.80:8899`
   - **Token**：和服务器 `CLIP_TOKEN` 相同（App 自带是空的，每台设备第一次填一次；token 只存在系统钥匙串/凭据库里，不写文件）
   - **设备名**：默认按系统填（mac / windows / android / iphone）
3. 点“测试连接”，成功后点“保存”，再点“立即同步”。

## 本地编译

需要 Flutter 3.50+、Android SDK（编 APK 时需要）：

```bash
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --release        # Android APK: build/app/outputs/flutter-apk/app-release.apk
flutter build macos --release      # macOS: build/macos/Build/Products/Release/clip_sync.app
flutter build windows --release    # Windows: build/windows/x64/runner/Release/
flutter build ios --release --no-codesign   # 未签名的 iOS 包（见下）
flutter build web --release        # 网页版: build/web（deploy-server.py 上传到服务器同源托管）
```

CI（`.github/workflows/build.yml`）会在每次 push / tag 时编 Android、
macOS、Windows 三个包并上传为 workflow artifacts；打 `v*` tag 时还会
发一个 GitHub Release。

## iPhone：免费安装方法（无付费开发者账号）

App Store 上架需要 Apple Developer 账号（$99/年），这个仓库不做。
免费装到自己的 iPhone 上：

1. 在自己的 Mac 上装 Xcode（App Store 免费下载）。
2. 用这台 Mac 打开 `app/ios/Runner.xcworkspace`。
3. Xcode → Runner target → Signing & Capabilities → Team 选你的
   Apple ID（没有就点 Add Account 加一个；免费的 Personal Team 就行）。
4. 把 iPhone 连上 Mac，选它为运行目标，点 Run。
5. 首次运行 iPhone 会提示“不受信任的开发者”：去
   设置 → 通用 → VPN 与设备管理 → 点你的 Apple ID → 信任。
6. 注意：免费 Personal Team 装的 App 每 7 天过期，需要连 Mac 重新 Run
   一次。付费开发者账号是 1 年。

CI 的 `ios-unsigned` job 只编出一个未签名的 `Runner.app`（`flutter build
ios --release --no-codesign`），供参考；它不能直接装到手机上，还需要
经过上面第 2–4 步的签名。

## 权限说明

- Android：需要联网权限 + 明文 HTTP（服务器目前是 `http://`），已在
  `AndroidManifest.xml` 里声明 `INTERNET` 和 `usesCleartextTraffic`。
- iOS：`Info.plist` 里有 `NSAppTransportSecurity / NSAllowsArbitraryLoads`
  （同样因为服务器是 `http://`）。
- macOS：entitlements 里有 `com.apple.security.network.client`（联网）
  和 `keychain-access-groups`（`flutter_secure_storage` 存 token 用）。
- token 只存在各系统的安全存储里（iOS/macOS 钥匙串、Android
  Keystore、Windows 凭据管理器），不在 App 里写死，也不在代码、
  日志和 CI 输出里出现。

## 目录

- `lib/api.dart` — 服务器接口（push / latest / history / health）
- `lib/settings_store.dart` — 设置（token 走安全存储，其余走偏好设置）
- `lib/sync_service.dart` — 同步引擎（sha256 防回环，和脚本版同一套逻辑）
- `lib/main.dart` — 入口（桌面端托盘 + 自动同步，手机端打开同步一次）
- `lib/screens/` — 首页（状态/当前剪切板/历史）和设置页
- `test/api_test.dart` — 解析和 hash 的单元测试
