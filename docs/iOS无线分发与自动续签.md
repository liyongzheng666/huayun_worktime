# iOS 公司局域网无感分发与自动续签方案

> **适用目标**：你的开发笔记本编译无签名 iOS Release 包并上传 GitHub Release（或打 tag 由 GitHub Actions 自动产出），单位常驻 Mac（如 `xinxins-mac-mini`）定时拉取、用极简占位工程 1~4 秒刷满 7 天描述文件并原地深度重签，在同事连上公司 Wi-Fi 时自动完成**新版本无感升级 + 7 天免信任续签保活**。

---

## 一、三段式解耦架构

```text
[阶段 1：发版端（开发笔记本 / GitHub Actions macOS）]
  flutter build ios --release --no-codesign
    └─ 剥离 _CodeSignature / embedded.mobileprovision（零私钥、零证书、零同事 UDID）
    └─ 打包 huayun-worktime-v<版本>-ios-unsigned.zip（约 10~11 MB）+ .sha256
    └─ 挂载至同版本 GitHub Release（与 Android APK 同源对齐，零干扰）
             │
             ▼  （每 30 分钟 ETag 节流拉取；支持国内代理/镜像；断网走本地收件箱兜底）
[阶段 2：单位 Mac 分发站（零 Flutter / 零 CocoaPods / 仅需 Xcode）]
  ~/Library/HuayunWorktime/ios-distributor/
    ├─ inbox/         ← AirDrop / SCP 离线投递兜底目录
    ├─ artifacts/     ← SHA-256 校验通过的无签名 Runner.app 缓存（保留最近 3 版）
    ├─ stub/          ← 自动生成的 10 行空白占位工程 SignStub.xcodeproj（1~4 秒刷 7 天 profile）
    └─ signed/        ← 按账号组缓存的新鲜已重签 Runner.app（>6 天有效期直接复用）
             │
             ▼  （LaunchAgent 每 10 分钟轻量扫描在线已配对 iPhone）
[阶段 3：双触发 Wi-Fi 无感推送（xcrun devicectl）]
  触发 A（版本更新）：最新包 build_number > 手机已装 build_number → 连公司 Wi-Fi 立刻静默升级
  触发 B（续签保活）：证书剩余 <= 96 小时（第 3~7 天窗口）       → 到期前自动刷满 7 天免点信任
```

### 核心设计原则

1. **单位 Mac 零 Flutter/CocoaPods 依赖**：不再在单位 Mac 安装 Flutter、Dart、CocoaPods 或拉取编译整套工程，任何装有 Xcode 的 Mac（含老款 Intel Mac mini）都可充当分发站。
2. **保护 Android `releases/latest` 永不中断**：Android 的 `AppUpdateService` 只按正则匹配 `.apk`（已核实不干扰），同时发版脚本与 Actions 工作流均禁止创建不含 APK 的正式 `Latest` Release；仅推 iOS 内部尝鲜包时强制走 `--prerelease`。
3. **保护记住密码与登录态不丢失**：重签强制将 `entitlements` 的 `keychain-access-groups` 锁定为 `<TEAM_ID>.<BUNDLE_ID>`，并使用 `xcrun devicectl device install app` 覆盖安装，完整保留应用沙箱、偏好设置与钥匙串凭据。
4. **双 Mac 不互踢免费证书**：开发笔记本仅构建 `--no-codesign` 无签名包，单位 Mac 独占 Apple Development 签名职责。
5. **弱网/断网绝不中断 7 天续签**：GitHub 不可达时自动降级使用本地已缓存的最新包继续保活续签，且支持在 `config.json` 配置国内代理/镜像或直接把 `.zip + .sha256` 放进本地收件箱 `inbox/`。

---

## 二、核心脚本与工作流清单

| 文件 | 运行位置 | 职责 |
| :--- | :--- | :--- |
| `hikiot_worktime/scripts/ios_dist_common.py` | 共用核心 | 版本比较、配置与多账号池解析、描述文件解码、证书 SHA-1 精确匹配、双触发计划、SignStub 生成 |
| `hikiot_worktime/scripts/test_ios_dist_common.py` | 开发机 / CI | 核心调度与校验逻辑单元测试 |
| `hikiot_worktime/scripts/publish_ios_artifact.sh` | 开发笔记本 / CI | 编译无签名 iOS Release 包、严格核验、打 `.zip + .sha256` 并上传 GitHub Release |
| `.github/workflows/ios-artifact-release.yml` | GitHub Actions | 推 `v*` tag 时在免费 `macos-latest` 并行编译无签名包，待 Android Release 就绪后自动追加上传 |
| `hikiot_worktime/scripts/ios_lan_distributor.sh` | 单位 Mac | 产物同步、1 秒占位工程刷 7 天描述文件、原地深度重签、每 10 分钟 Wi-Fi 巡检、体检与新设备接入 |

> 既有 `hikiot_worktime/scripts/renew_ios_wireless.sh` 保持不动，仍可用于在开发笔记本本地全量源码编译并直推单机/多机。

---

## 三、开发笔记本日常发版流程

### 方式 A：正式双端发版（推荐，最省心）

按既有 Android 发版流程更新 `pubspec.yaml` 版本号并推 tag：

```bash
git tag v2.14.2+36
git push origin v2.14.2+36
```

- `Android Release`（Ubuntu）与 `iOS Unsigned Artifact Release`（免费 macOS）会并行启动；
- 待 `Android Release` 创建正式 Release（含 APK）后，iOS 工作流自动将 `huayun-worktime-v2.14.2+36-ios-unsigned.zip` 与 `.sha256` 追加挂载至同一 Release；
- 如果不想等云端 macOS 跑 6~8 分钟，也可以在正式 Release 建好后，直接在笔记本 **30 秒本地编完并覆盖上传**：

```bash
cd hikiot_worktime
./scripts/publish_ios_artifact.sh --skip-tests
```

### 方式 B：只给 iOS 同事推内部抢先测试版（不动 Android 正式版）

```bash
cd hikiot_worktime
./scripts/publish_ios_artifact.sh --prerelease
```

- 会上传到 `v<版本>-ios` 预发布 Release（`--prerelease --latest=false`），完全不影响 Android 用户；
- 单位 Mac 如需订阅预发布测试版，只需在 `config.json` 将 `github_channel` 改为 `"prerelease"`。

### 方式 C：公司断网 / GitHub 彻底不可达时的本地投递兜底

```bash
# 1. 笔记本本地打无签名包
cd hikiot_worktime
./scripts/publish_ios_artifact.sh --build-only --skip-tests

# 2. 通过 Tailscale SCP 或隔空投送拷贝到单位 Mac 收件箱
scp build/ios/artifacts/huayun-worktime-v*-ios-unsigned.zip* \
    <单位Mac用户名>@100.124.38.116:~/Library/HuayunWorktime/ios-distributor/inbox/
```

单位 Mac 下个 10 分钟巡检周期（或运行 `--sync-now`）会自动校验 SHA-256、吸收解压并开始通过公司 Wi-Fi 推送。

---

## 四、单位 Mac（`xinxins-mac-mini`）首次部署步骤

### 1. 基础环境准备（仅 1 次）

1. 安装 **Xcode** 并完成首次启动与许可接受：`sudo xcodebuild -license accept`；
2. 打开 **Xcode → Settings → Components**，安装 iOS 平台支持组件（见 [踩坑记录.md](踩坑记录.md) 1.2 / 1.4）；
3. 打开 **Xcode → Settings → Accounts**，登录用于签发的免费 Apple ID（点击 **Manage Certificates** 确认已生成有效 `Apple Development` 证书）；
4. **7×24 无人值守加固**（防止类似午休自动休眠导致 Tailscale 与续签失联）：
   ```bash
   # 禁止系统休眠与磁盘休眠，开启网络唤醒与断电自启
   sudo pmset -a sleep 0 disksleep 0 womp 1 autorestart 1

   # 取消登录钥匙串超时自动锁定，防止锁屏后 codesign 挂起卡死
   security set-keychain-settings ~/Library/Keychains/login.keychain-db
   ```
   > 保持该 macOS 图形桌面账号处于**已登录状态**（可以锁屏，不要注销退出账号）。首次重签若弹出钥匙串授权框，请务必点击**「始终允许」**。

### 2. 部署分发脚本并做 30 秒体检

只需把两个脚本文件拷贝到单位 Mac（无需 clone 整仓，也无需装 Flutter）：

```bash
mkdir -p ~/huayun-ios-dist
# 从开发笔记本通过 Tailscale 传入（或直接 git clone 仓库）
scp hikiot_worktime/scripts/ios_lan_distributor.sh \
    hikiot_worktime/scripts/ios_dist_common.py \
    <单位Mac用户名>@100.124.38.116:~/huayun-ios-dist/

# 在单位 Mac 上执行体检与部署
cd ~/huayun-ios-dist
chmod +x ios_lan_distributor.sh ios_dist_common.py
./ios_lan_distributor.sh --check-env
./ios_lan_distributor.sh --install-agent
```

部署完成后，脚本自动常驻在不受 `~/Desktop` TCC 拦截的目录：
`~/Library/HuayunWorktime/ios-distributor/`，后续可直接执行：

```bash
~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --status
```

### 3. 核验配置与国内 GitHub 镜像 / 代理（按需）

配置文件位于 `~/Library/HuayunWorktime/ios-distributor/config.json`：

```json
{
  "github_repo": "liyongzheng666/huayun_worktime",
  "github_channel": "stable",
  "github_api_proxy": "",
  "github_download_mirrors": [
    "https://gh-proxy.com/"
  ],
  "http_proxy": "",
  "poll_interval_sec": 600,
  "github_check_interval_sec": 1800,
  "renew_threshold_hours": 96,
  "keep_artifacts": 3,
  "default_profile": "default",
  "profiles": {
    "default": {
      "team_id": "M8CJHU44FL",
      "bundle_id": "com.hikiot.worktime.todaypreview",
      "cert_sha1": ""
    }
  },
  "device_profiles": {}
}
```

- **国内加速**：可填公司代理 `http_proxy`（如 `"http://127.0.0.1:7890"`），或在 `github_download_mirrors` 中按优先级填写多个镜像前缀（支持前缀拼接或 `{url}` 模板），脚本会自动按顺序尝试并保留 GitHub 直连兜底。
- **注意修改 `poll_interval_sec` 后**重新执行一次 `--install-agent` 以刷新 `LaunchAgent` 间隔。

### 4. 公司公网 Wi-Fi AP 隔离实测（头号关键检查）

1. 让单位 Mac 与 1 台已配对测试 iPhone **连到同一个公司 Wi-Fi**，拔掉 USB 数据线；
2. 亮屏解锁测试 iPhone，在单位 Mac 运行：
   ```bash
   ~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --check-env
   ```
3. 查看第 `[7/7]` 项输出：
   - 若显示 `transport=localNetwork, tunnel=connected`（或 `available`）：**恭喜！公司 Wi-Fi 允许 Bonjour / CoreDevice 局域网隧道，全自动无线分发可直接生效！**
   - 若手机已亮屏连同一 Wi-Fi 却长期显示 `unavailable`：说明该“公网 Wi-Fi”开启了 **AP 客户端隔离**或跨 VLAN 阻断了 mDNS。解决方式：将单位 Mac 与同事手机统一连至未开启隔离的办公 Wi-Fi，或在单位 Mac 旁挂一台百元小型路由器/利用有线网开启 macOS 热点作为办公无线续签接入点。

---

## 五、新同事首次接入流程（仅需插线 2 分钟，此后永久无感）

1. 同事用数据线将 iPhone 插入单位 Mac，解锁手机点击**「信任此电脑」**；
2. 手机打开 **设置 → 隐私与安全性 → 开发者模式**（若未开启，按提示重启一次）；
3. 单位 Mac 打开 **Xcode → Window → Devices and Simulators**，选中该手机并勾选 **「Connect via network」**；
4. 在单位 Mac 执行一键接入：
   ```bash
   ~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --onboard
   ```
5. 首次安装完成后，同事在手机 **设置 → 通用 → VPN 与设备管理 → 开发者 App** 点击 **「信任」** 一次；
6. 拔掉数据线！此后只要同事**每 7 天内连过一次公司 Wi-Fi**，新版本升级与 7 天续签均自动在后台静默完成，零插线、零弹窗、不丢数据。

---

## 六、后续扩展：超过 3 台同事 iPhone 时启用多免费账号池

单个免费 Personal Team Apple ID 约限制 **3 台注册设备**。当需要覆盖第 4 台及以上同事手机且保持零成本时，无需改动任何脚本代码：

1. 在单位 Mac 的 **Xcode → Settings → Accounts** 登录第 2 个免费 Apple ID（记下新的 Team ID，并生成对应的 `Apple Development` 证书）；
2. 在 `~/Library/HuayunWorktime/ios-distributor/config.json` 的 `profiles` 新增第二组配置（**不同 Team 需使用全局唯一的 `bundle_id`**），并在 `device_profiles` 把新同事 UDID 映射到该组：
   ```json
   "profiles": {
     "default": {
       "team_id": "M8CJHU44FL",
       "bundle_id": "com.hikiot.worktime.todaypreview",
       "cert_sha1": ""
     },
     "pool_b": {
       "team_id": "NEWTEAMID2",
       "bundle_id": "com.hikiot.worktime.poolb",
       "cert_sha1": ""
     }
   },
   "device_profiles": {
     "00008160-NEW-COLLEAGUE-UDID": "pool_b"
   }
   ```
3. 分发站会自动按账号组独立刷 7 天描述文件、按证书指纹精确匹配对应钥匙串证书并重签分发，彼此零冲突。

---

## 七、日常运维与排障速查

| 场景 | 命令或处理方式 |
| :--- | :--- |
| 查看全局版本与所有同事到期状态 | `~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --status` |
| 刚发新版想不等 30 分钟立刻拉取推送 | `~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --sync-now` |
| 强制给当前在线手机立刻重推一次 | `~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --sync-now --force` |
| 不连接真机验证重签链路是否健康 | `~/Library/HuayunWorktime/ios-distributor/bin/ios_lan_distributor.sh --resign-only` |
| 查看最近运行日志 | `tail -n 80 ~/Library/HuayunWorktime/ios-distributor/distributor.log` |
| Xcode Apple ID 登录态过期导致签发失败 | 打开单位 Mac 的 Xcode → Settings → Accounts 重新输入一次密码即可自动恢复 |
| 单位 Mac 接管后关闭本机旧定时任务 | `./hikiot_worktime/scripts/renew_ios_wireless.sh --uninstall-agent` |
