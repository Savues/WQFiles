# WQ Files · LAN Server Fork

**在 [kolbicz/WQFiles](https://github.com/kolbicz/WQFiles) 0.9.72 之上，加了一层「局域网文件服务」：启动即开 HTTP 服务，局域网内的脚本、终端或 AI 可以直接列目录、读文件、写文件。**

`iOS 15.0 – 27.3 RC` · `GPL-3.0` · 未签名 IPA，侧载安装

> **English TL;DR** — A fork of WQ Files that runs an HTTP file server over the
> sandbox escape (worse_query on 26/27, hotd0g on 15–18 and 27.3b2+). The
> server starts with the app, listens on port 8080, authenticates with
> `wq` / `112233`, exposes a small JSON API (`/api/containers`, `/api/ls`,
> `/api/read`, `/api/write`, `/api/walk`, …) and keeps running in the
> background through silent audio, a background location session and a
> re-armed background task. Upstream's own manual is kept in
> [`docs/UPSTREAM-README.md`](docs/UPSTREAM-README.md).

---

## 这个 fork 加了什么

上游的 WQ Files 是一个「手动点」的文件管理器；这个 fork 保留它，同时把能力开放给脚本：

| 能力 | 说明 |
|---|---|
| **启动即服务** | App 一启动就在 `:8080` 起 HTTP 服务，不需要手点共享页 |
| **JSON API** | `/api/containers`、`/api/ls`、`/api/stat`、`/api/flags`、`/api/read`、`/api/write`、`/api/mkdir`、`/api/rm`、`/api/mv`、`/api/walk`、`/api/capabilities` |
| **后台保活** | 静音音频 + 后台定位会话 + 每 20 秒续期的 `beginBackgroundTask`，锁屏也不断 |
| **主页状态** | hero 卡片显示访问检查结果、服务状态、`IP:端口` 与容器数；点开是二维码 / 凭据 / 启停面板 |
| **只读锁** | 分享服务默认只读，写接口需要显式关闭开关 |
| **双逃逸路由** | 26.x / 27.3b1 走 worse_query；15–18 与 27.3b2+ 自动落到 hotd0g |
| **Linux 构建** | 没有 Mac 也能用 clang + ld64.lld + iPhoneOS SDK + ldid 出未签名 IPA |

文件管理 UI、缓存清理、备份恢复这些上游功能原样保留，用法见
[`docs/UPSTREAM-README.md`](docs/UPSTREAM-README.md)。

## 快速开始

1. 用 SideStore / AltStore / LiveContainer 安装本仓库 Release 里的未签名 IPA
2. 打开 App，主页 hero 卡片会显示 `访问检查已通过 · 服务已启动` 和 `IP:端口 · N 个容器`
3. 同一局域网内：

```bash
# 列出容器
curl -u wq:112233 http://<设备 IP>:8080/api/containers | jq '.count'

# 按名字找 App
curl -u wq:112233 'http://<设备 IP>:8080/api/containers?q=微信'

# 列目录
curl -u wq:112233 'http://<设备 IP>:8080/api/ls?p=<容器 key>/Documents&format=text'

# 读文件
curl -u wq:112233 'http://<设备 IP>:8080/api/read?p=<容器 key>/Library/Preferences/x.plist' -o x.plist

# 写文件（需要先关掉只读锁，并带 X-WQ-Edit）
curl -u wq:112233 -H 'X-WQ-Edit: 1' -T x.plist \
  'http://<设备 IP>:8080/api/write?p=<容器 key>/Library/Preferences/x.plist'
```

认证固定用户 `wq`，密码默认 `112233`，可在 设置 → Sharing Password 修改。

## API

| 端点 | 方法 | 说明 |
|---|---|---|
| `/api/containers?q=` | GET | 所有容器（key / label / 类别 / 路径） |
| `/api/ls?p=&format=text` | GET | 列目录，JSON 或 `ls` 风格文本 |
| `/api/stat?p=` | GET | 大小、mtime、版本号 |
| `/api/flags?p=` | GET/POST | 读/写 `st_flags`：`set=uchg,hidden`、`clear=uchg`、`flags=0x2`；写需 `X-WQ-Edit` |
| `/api/read?p=` | GET | 读文件（≤ 64 MB，更大用 `/file/` 流式接口） |
| `/api/write?p=` | PUT | 写文件，`If-Match` 冲突返回 409 |
| `/api/mkdir?p=` | POST | 建目录 |
| `/api/rm?p=` | DELETE | 删除，默认进回收站，`permanent=1` 直接删 |
| `/api/mv?from=&to=` | POST | 移动/改名 |
| `/api/walk?p=&depth=&files=1&max=` | GET | 服务端递归遍历，适合批量扫描 |
| `/api/find?p=&name=&depth=&max=` | GET | 服务端按文件名查找，不用先拉全树 |
| `/api/capabilities` | GET | 哪些根目录可达（Media / Library）、是否只读 |

写操作统一要求 `X-WQ-Edit: 1`，且服务未处于只读锁状态。

`/api/flags` 的完整参数、标志表和解锁 Facet 提示音锁的步骤见
[`docs/api-flags.md`](docs/api-flags.md)。

所有 JSON / 文本响应在客户端声明 `Accept-Encoding: gzip` 时自动压缩（>2 KB），`walk` 这类大列表通常能压到原来的 1/5 左右。

## 后台保活

参考 [OpenMinis](https://github.com/OpenMinis/OpenMinis) 的做法，服务运行期间同时持有三条腿：

| 腿 | 参数 |
|---|---|
| 音频 | `AVAudioEngine` + 1 秒零缓冲循环，`outputVolume = 0.001`，`mixWithOthers` |
| 定位 | `CLBackgroundActivitySession` + `CLLocationManager`，3 km 精度、不显示指示器、`pausesLocationUpdatesAutomatically = NO` |
| 后台任务 | `beginBackgroundTask` 每 20 秒重新申请一次 |

另外运行期间 `idleTimerDisabled = YES`，避免自动锁屏。

保活过程写在 App 自己容器的 `Documents/wq-server.log`，每 5 秒一行心跳，排查时直接读这个文件。

> 依赖宿主 App 的 `UIBackgroundModes` 包含 `audio` 和 `location`。本 App 已声明；在 LiveContainer 里运行时，LC 自身也声明了这些模式。

## 兼容性

| 系统 | 逃逸 | 可读范围 |
|---|---|---|
| iOS 15 / 16 / 17 | hotd0g | 容器 + Media（Library 部分可达） |
| iOS 18.x | hotd0g | 容器 + Media；**Library 被拒**（issue #98） |
| iOS 26.0–26.7.2 | worse_query | 容器 + App Group + System Data / System Group |
| iOS 27.0–27.3b1 | worse_query | 同上 |
| iOS 27.3b2+ | hotd0g | 容器 + Media + Library |

## 构建

### macOS

与上游一致，直接 `bash build.sh`，需要 Xcode 26 工具链（`actool`、`swiftc`、`codesign`）。

### Linux（无需 Mac）

```bash
# 依赖：clang、lld（含 ld64.lld）、ldid、zip、python3、iPhoneOS SDK
LDID=ldid ./build-linux.sh
# 产物：WQFiles-linux.ipa
```

细节、SDK 获取方式、以及 Linux 构建会缺哪些东西，见
[`docs/BUILD-LINUX.md`](docs/BUILD-LINUX.md)。


### 并发与稳定性

- 目录遍历加 `&stat=0` 只返回 name/kind/path，不 stat、不触发授权，快且稳
- 重负载扫描请把并发控制在 4 以内；已知 `wq_stat → wq_grant` 在持续高并发下会导致崩溃（详见 `docs/bug-concurrency-crash.md`）
- `/api/tune?hotdog=<ms>&route=<0|1|2>&nogrant=<0|1>&fields=...` 可运行时调整调试参数

## 已知限制

- **Linux 构建没有「快捷指令」**：没有 `swiftc`，`WQShortcuts.swift` 不参与编译，App Intents 不生成；其余功能一致。
- **iOS 18 及更早读不到 `/var/mobile/Library`**：短信、通话、Safari 历史在 18.x 上不可达。
- **26.x 读不到 App 包体**：App 图标显示为占位图，这是上游已知限制。
- **常驻保活会耗电**：服务在跑就一直持有音频与定位；不用时请在 App 内关掉 Start at Launch。
- 未签名 IPA，无法上架 App Store。

## 安全

- 服务用 HTTP Basic 认证，**明文传输**：只在可信局域网开启，别在公共 Wi-Fi 上跑。
- 密码显示在 App 主界面胶囊里，同一块屏幕可见；默认 `112233` 只是方便，建议改掉。
- 分享服务默认只读；写接口需要手动关闭只读锁并带 `X-WQ-Edit: 1`。
- 拿到密码的人可以读取该设备上所有 App 的容器数据，包括配置与密钥文件。

## 许可与致谢

- 本项目基于 [kolbicz/WQFiles](https://github.com/kolbicz/WQFiles)（GPL-3.0），派生同样遵循 **GPL-3.0**。
- 沙盒逃逸：[worse_query](https://github.com/forcequitOS/worse_query) by forcequitOS，
  [hotd0g](https://github.com/lostfnm/hotd0g) by Simon Münch (lostfnm)。
- 后台保活设计参考 [OpenMinis](https://github.com/OpenMinis/OpenMinis)。
- 上游完整文档：[`docs/UPSTREAM-README.md`](docs/UPSTREAM-README.md)。
