# 广告缓存规则：Erosion 的做法与本机实测

来源：`Kianuni/Erosion-CN`（GPL-3.0）`Erosion/Tweaks/CacheCleaner/AdCacheBlockerView.swift`，
以及 2026-12-14 在 iPhone（iOS 27、LiveContainer）上的实测。

## 一、Erosion 的数据源

**没有远程规则，没有社区库，全部手工维护在代码里。**

### 1. 内置表（主力）

```swift
appSpecificAdPaths: [bundleID: [(relPath, zh, en)]]
```

- 23 个 App（微博、B站、小红书、淘宝、闲鱼、京东、美团、点评、腾讯视频、QQ音乐、拼多多等）
- 每个 App 3–6 条候选相对路径，带中英文说明
- 只在磁盘上**确实存在**时才上报

### 2. 未知 App 的启发式

```
目录名按 - _ . 数字边界切 token
→ 必须含 "ad" 或 "ads"
→ 再叠加修饰词（cache/splash/launch…）
→ 避免 download 这类误判
→ 只报可访问、确实存在的目录
→ 白名单跳过 systemgroup / 其他工具自己的 group
```

### 3. 锁死方式（哨兵）

```
目录：清空物料 → 写 0 字节 .erosion_adlock（0444）→ chmod 0555
文件（json/plist）：覆盖为合法空值 → chmod 0444
```

- 0555 防写入；哨兵让 `rmdir` 因「目录非空」失败，防止删空重建
- 用户自定义路径存 `UserDefaults`：`erosion.adBlocker.customPaths.v1`
- 白名单：`erosion.adBlocker.whitelistRules.v1`

## 二、本机实测（iPhone · iOS 27 · LC）

用 `/api/find?name=erosion_adlock` 扫 403 个应用容器，找到 **25 个哨兵、16 个 App**：

| App | 路径 |
|---|---|
| 向日葵 | `Documents/Sigmob`、`Library/Caches/buadsdk`、`Library/Caches/AdMob`、`Library/Application Support/GoogleMobileAds` |
| 小红书 | `Documents/com.xiaohongshu.SplashAds`、`Library/Caches/com.xiaohongshu.SplashAds.tmp`、`Library/Caches/com.xingin.prefetchres/xyFeedAdsCache` |
| 淘宝 | `Documents/TBDocuments/bootImagebiz`、`Documents/TBDocuments/bootImagesDoc` |
| 抖音 | `Documents/TTAdSplashSimpleCache` |
| 京东 | `Library/Caches/startADImage` |
| 点淘 | `Documents/Sigmob` |
| 养基宝 | `Documents/Sigmob` |
| 酷安 | `Library/Caches/buadsdk` |
| 云闪付 | `Documents/UPWHomeFloorADSCache` |
| 中国移动 | `Library/DownloadCenter` |
| 小米米家 | `Library/Caches/com.hackemist.SDImageCache/com.xiaomi.mihome.splashAd` |
| Amazfit | `Documents/1093292451/launchAdResources` |
| 推特 | `Library/Caches/AdMob`、`Library/Application Support/GoogleMobileAds` |
| Tuya | `Library/Caches/AdMob`、`Library/Application Support/GoogleMobileAds` |
| AppRaven | `Library/Application Support/GoogleMobileAds` |
| 游民星空（LC 内） | `Documents/Applications/com.gamersky.gamersky.app/MSAdSDK.bundle`、`CSJAdSDK.bundle` |

### 观察

- 三类高频目标：**开屏素材**（`SplashAds`/`startADImage`/`TTAdSplashSimpleCache`/`bootImage*`）、**SDK 缓存**（`Sigmob`/`buadsdk`/`AdMob`/`GoogleMobileAds`）、**资源包**（`MSAdSDK.bundle`/`CSJAdSDK.bundle`）。
- 路径形态高度集中在 `Documents/<名字>` 与 `Library/Caches/<名字>` 两层。
- 有的锁到了 **App 包内资源**（游民星空的 `.bundle` 在 LC 的 `Documents/Applications/...`），这类要谨慎：锁它可能影响 App 启动。
- 这 25 条可以直接作为「已验证存在」的种子规则，比 Erosion 的候选表更可靠。

## 三、对我们的用法

1. 以这 25 条为种子，按 bundle id 归类，作为 locklist 初版。
2. 再用 token 启发式扫其余 App，补 `Documents/*Ad*`、`Caches/*Splash*`、`Caches/AdMob`、`Sigmob`、`buadsdk` 等。
3. 每条规则记录：bundle、相对路径、类型（目录/配置）、大小、mtime、证据（存在/哨兵）。
4. 锁之前先确认不是 App 包内资源（路径含 `.app/` 的跳过）。
