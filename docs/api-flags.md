# `/api/flags` — 读写文件标志（st_flags）

`/api/flags` 读、写文件的 BSD 标志位，也就是 `ls -lO` 里那一列（`uchg`、`schg`、`hidden`…）。  
它操作的是 `struct stat.st_flags`，**不是**权限位 `mode`。权限位请用 `/api/stat` 看。

从 `0.9.72-wqweb.45` 起可用。

## 读

```bash
curl -u wq:<password> \
  'http://<device-ip>:8080/api/flags?p=/private/var/mobile/Library/CallServices/Greetings/default/StartDisclosureWithTone.m4a'
```

```json
{
  "ok": true,
  "path": "/private/var/mobile/Library/CallServices/Greetings/default/StartDisclosureWithTone.m4a",
  "flags": 2,
  "hex": "0x2",
  "names": ["uchg"],
  "locked": true
}
```

| 字段 | 说明 |
|---|---|
| `flags` | 十进制 `st_flags` |
| `hex` | 十六进制，便于和源码常量对照 |
| `names` | 已知标志的名称（`ls -lO` 风格）；没有置位就是空数组 |
| `locked` | `UF_IMMUTABLE` 或 `SF_IMMUTABLE` 任一置位时为 true |
| `unknown` | 只有存在本版本不认识的位时才出现，值是十六进制 |

## 写

写操作和 `/api/write` 走同一道闸：

- App 里 **Allow Edits** 必须打开（只读锁关闭）；
- 请求必须带 `X-WQ-Edit: 1`。

否则返回 `403 {"error":"forbidden"}`。

### 三个参数

| 参数 | 作用 |
|---|---|
| `set=uchg,hidden` | 只把列出的位置 1，其它位不动 |
| `clear=uchg` | 只把列出的位清 0，其它位不动 |
| `flags=0x2` | 直接替换整个 `st_flags`（`0x…` 或十进制） |

`set` / `clear` 可以同时出现，先 `flags=` 定基值，再叠加 `set`，最后减 `clear`。名称不区分大小写，逗号、空格、`+` 都能分隔。

### 例：加锁 / 解锁

```bash
# 加用户级不可变（普通 App 与系统都不能改这个文件）
curl -u wq:<password> -X POST -H 'X-WQ-Edit: 1' \
  'http://<device-ip>:8080/api/flags?p=<path>&set=uchg'

# 解锁
curl -u wq:<password> -X POST -H 'X-WQ-Edit: 1' \
  'http://<device-ip>:8080/api/flags?p=<path>&clear=uchg'
```

### 例：隐藏文件

```bash
curl -u wq:<password> -X POST -H 'X-WQ-Edit: 1' \
  'http://<device-ip>:8080/api/flags?p=<path>&set=hidden'
```

### 例：清零

```bash
curl -u wq:<password> -X POST -H 'X-WQ-Edit: 1' \
  'http://<device-ip>:8080/api/flags?p=<path>&flags=0x0'
```

`flags=0x0` 会清掉**所有**标志（包括 `compressed`、`datavault` 这类），只在你明确要这么做时用。

## 支持的名称

| 名称 | 十六进制 | 含义 |
|---|---:|---|
| `nodump` | `0x1` | 备份时跳过 |
| `uchg` | `0x2` | 用户级不可变；属主可清 |
| `uappnd` | `0x4` | 只能追加 |
| `opaque` | `0x8` | 目录对 union 不透明 |
| `compressed` | `0x20` | 文件已压缩 |
| `tracked` | `0x40` | 被跟踪 |
| `datavault` | `0x80` | 读取需要 entitlement |
| `hidden` | `0x8000` | 在 UI 中隐藏 |
| `archived` | `0x10000` | 已归档 |
| `schg` | `0x20000` | 系统级不可变；root 才能清 |
| `sappnd` | `0x40000` | 系统级只能追加 |
| `restricted` | `0x80000` | 写入需要 entitlement |
| `nounlink` | `0x100000` | 不能删除/改名 |
| `firmlink` | `0x800000` | 系统 firmlink（只读合成位） |
| `dataless` | `0x40000000` | 数据未落地（iCloud 等，只读合成位） |

输入别名：`immutable` = `uchg`，`append` = `uappnd`，`system-immutable` = `schg`，`system-append` = `sappnd`。

## 实现与边界

- 使用 `lchflags()`，**不跟随符号链接**：对 symlink 操作的是链接本身。要改目标文件，请传目标路径。
- 遇到 `EACCES` / `EPERM` 会重新申请一次沙盒 grant 再试；仍失败则返回：

```json
{"ok":false,"error":"chflags_failed","errno":1,"message":"chflags: Operation not permitted"}
```

- `UF_*`（用户级）由文件属主或 root 清除，普通 App 以 `mobile` 运行时只能操作属于 `mobile` 的文件。
- `SF_*`（系统级）需要 root：`mobile` 身份设置会得到 `EPERM`，这是内核限制。
- `st_flags` 由内核 VFS 执行：置了 `uchg` 之后，写入、删除、改名都会失败，**不依赖任何 App 的约定**。
- 读到 `locked: true` 只说明文件不可变，不代表是谁设的；标志本身不记录设置者。

## 案例：检查并解开 Facet 的提示音锁

Facet 的 **Lock tone files** 就是对三个提示音文件设置 `UF_IMMUTABLE`，没有额外哨兵文件。通话录音提示音位于：

```
/private/var/mobile/Library/CallServices/Greetings/default/
  StartDisclosureWithTone.m4a
  StartDisclosure.caf
  StopDisclosure.caf
  .facet-backups/                  # Facet 保存的原件
```

### 1. 确认锁

```bash
for f in StartDisclosureWithTone.m4a StartDisclosure.caf StopDisclosure.caf; do
  curl -s -u wq:<password> \
    "http://<device-ip>:8080/api/flags?p=/private/var/mobile/Library/CallServices/Greetings/default/$f"
  echo
done
```

锁定状态应返回 `"flags":2,"names":["uchg"],"locked":true`。备份目录里的文件应当是 `"flags":0`。

### 2. 解锁

```bash
for f in StartDisclosureWithTone.m4a StartDisclosure.caf StopDisclosure.caf; do
  curl -s -u wq:<password> -X POST -H 'X-WQ-Edit: 1' \
    "http://<device-ip>:8080/api/flags?p=/private/var/mobile/Library/CallServices/Greetings/default/$f&clear=uchg"
  echo
done
```

三个都返回 `"flags":0` 后，Facet 的 **Restore original tones** 才能写回；也可以在确认路径无误后直接把 `.facet-backups/` 里的三个文件覆盖回上级目录。

### 3. 想继续锁着

不做任何操作即可。Facet 的锁会一直保留，直到：

- 用 Facet 解开；
- 用本接口 `clear=uchg`；
- 越狱/root 环境执行 `chflags nouchg`；
- 系统更新重写这些文件（不保证）。

## 常见错误

| 返回 | 原因 |
|---|---|
| `403 forbidden` | `Allow Edits` 没开，或漏了 `X-WQ-Edit: 1` |
| `404 not_found` | 路径不对，或当前逃逸路线到不了该目录（先用 `/api/stat` 验证） |
| `400 bad_flags` | `set=` / `clear=` 里有不认识的名称，或 `flags=` 不是数字 |
| `500 chflags_failed` + `EPERM` | 文件不属于 `mobile`、要求 `SF_*`、或沙盒未授权 |
| `500 chflags_failed` + `EROFS` | 只读文件系统（系统卷） |

## 安全提醒

`/api/flags` 能改系统文件的不可变/隐藏/只追加标志，属于高权限接口：

- 保持 Wi-Fi 服务密码，不要把 8080 暴露到公网；
- 不用时关掉 **Allow Edits**；
- `flags=0x0` 和 `clear=` 都可能让原本受保护的文件变得可写，操作前先 `/api/flags` 读一遍。
