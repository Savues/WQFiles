# 在 Linux（Ubuntu / WSL）上构建未签名 IPA

没有 Mac、也不想等 GitHub 的 macOS runner 时，这条路可以出**功能等价**的未签名 IPA。
代价是**没有「快捷指令」（App Intents）**，因为 Linux 上没有 `swiftc`。

一次完整构建（26 个 `.m` + 链接 + 打包签名）在 18 核 x86 上约 **21 秒**。

---

## 1. 依赖

```bash
sudo apt install clang lld libplist-utils zip python3 curl
```

Ubuntu 的 `lld` 不带 `ld64.lld`（Mach-O 链接器），需要建一个软链让 lld 以 darwin 风味运行：

```bash
sudo ln -sf /usr/bin/lld /usr/local/bin/ld64.lld
ld64.lld --version
```

`ldid`（签名）用官方预编译包：

```bash
curl -L -o /usr/local/bin/ldid \
  https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_x86_64
chmod +x /usr/local/bin/ldid
```

> 如果执行时报 `Text file busy`，复制一份到别的路径再运行即可（overlayfs 的已知现象）。

## 2. iPhoneOS SDK

构建需要一份完整的 `iPhoneOS*.sdk`（`usr/include`、`System/Library/*Frameworks`、`usr/lib` 等）。

- 合法来源：从 Xcode 的 `.xip` 中提取（`Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/`）。
- 也可以从已有的 Mac 构建机上整目录拷过来。

本仓库默认路径 `/opt/sdk/iPhoneOS26.4.sdk`，可用环境变量覆盖：

```bash
SDK=/path/to/iPhoneOS26.4.sdk ./build-linux.sh
```

## 3. 需要预先准备的两个资源

Linux 上没有 `actool`，图标目录无法在构建时编译，所以脚本从 `build-assets/` 取现成产物：

```
build-assets/Assets.car                 从任意一次 macOS 构建的 IPA 里提取
build-assets/AppIcon60x60@2x.png
build-assets/AppIcon76x76@2x~ipad.png
```

提取方法：

```bash
unzip -j WQFiles.ipa 'Payload/WQFiles.app/Assets.car' 'Payload/WQFiles.app/AppIcon*.png' -d build-assets/
```

图标不变时这份 `Assets.car` 可以一直复用。

## 4. 构建

```bash
LDID=ldid ./build-linux.sh
# built: ./WQFiles-linux.ipa
```

可用环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `SDK` | `/opt/sdk/iPhoneOS26.4.sdk` | SDK 路径 |
| `MIN` | `15.0` | 最低 iOS 版本 |
| `OUT` | `./build-linux` | 中间产物目录 |
| `LDID` | `ldid` | 签名工具路径 |
| `ENTITLEMENTS` | `entitlements-hotd0g.plist` | 签名用的 entitlements |

## 5. 脚本做了什么

1. 用 `clang -target arm64-apple-ios15.0 -isysroot $SDK` 逐个编译 `build.sh` 里的源文件；
2. 用 `ld64.lld`（经 `-fuse-ld=lld`）链接成 Mach-O，框架列表写在脚本里；
3. 生成 `Info.plist`，补上 `CFBundleIconName`，拷 `Assets.car`、图标、`.lproj`、主题与发行说明；
4. `ldid -S<entitlements>` 签名；
5. 打成 `Payload/WQFiles.app` 的 zip，扩展名 `.ipa`。

## 6. Linux 与 macOS 构建的差异

| 项 | macOS | Linux |
|---|---|---|
| 快捷指令（App Intents） | ✅ | ❌ 无 `swiftc` |
| 图标 | `actool` 现场编译 | 复用 `build-assets/Assets.car` |
| 签名 | `codesign` ad-hoc | `ldid` |
| 语言 | 全部 | 全部（`.lproj` 直接拷贝） |
| 二进制 | 等价 | 等价（无 Swift 运行时依赖） |

## 7. 踩过的坑

### `_LocationEssentials.framework` 找不到

用 iOS 26 SDK 直接 `-framework CoreLocation` 会把 `_LocationEssentials` 写进硬依赖，
而 iOS 18 没有这个框架，App 一启动就 `dlopen` 失败。

解决：**不要链接 CoreLocation**，改成运行时 `dlopen` + `NSClassFromString`（本仓库已这么做）。

### `__isPlatformVersionAtLeast` 未定义

`@available` 检查由 compiler-rt 提供这个符号，Linux 的 clang 没有 iOS 版。
本仓库用 `build-support/availability.m` 按 `NSProcessInfo` 实现了一份。

### `could not build module 'Foundation'`

Linux 上 clang modules 与 Apple SDK 的 module map 不兼容，**不要加 `-fmodules`**，
改用显式 `-framework` 列表（脚本里已列全）。

### 缺少私有框架头文件

UIKit 会引用 `System/Library/{Private,Sub}Frameworks` 下的头文件，编译/链接都要加：

```
-iframework $SDK/System/Library/PrivateFrameworks
-iframework $SDK/System/Library/SubFrameworks
```

### 版本号

Linux 构建直接读 `Info.plist`，改版本只需改那里；`CFBundleVersion` 记得递增。
