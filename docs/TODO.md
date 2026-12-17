# 待办

## 下一轮编译

- [x] **iPhone 上的服务行只保留一行**：compact 宽度下隐藏 `_serviceCount`（web.18 已实现）。

- [ ] **iPad 服务行恢复单行**：regular 宽度下把「IP:端口 · 容器数 · 开关」放回一行（空间足够）；compact 仍隐藏容器数。实现：把 `lines` 竖排 stack 拆回横向，或按 size class 切换 axis。

## 可选

- [ ] `find` 也支持 `format=ndjson`
- [ ] `walk`/`find` 的结果里默认省略 `version` 字段（需要时用 `fields=` 指定）
- [ ] `/api/help` 里按当前设备实际可达的根目录生成说明（26.x 不支持父目录）

## LC 内自更新（研究记录，2026-12-14）

直接替换 `Documents/Applications/<bundle>.app` 会被 LC 拒绝：启动时报「已使用最新的证书签名此 App，但其签名仍然无效」。

LC 的证书存放在 App Group 的 UserDefaults（`group.com.SideStore.SideStore.<TeamID>` 或 AltStore 同名组）：

```
LCCertificateData      p12
LCCertificatePassword
LCCertificateTeamId
```

可行的更新流程：

1. 从 App Group 读出 p12 与密码（仅本机临时使用）
2. WSL 上用 `rcodesign`（apple-codesign）给新 `.app` 重签
3. 替换 `Applications/<bundle>.app`，保留原 `LCAppInfo.plist`（含 LCDataUUID）
4. 启动验证；失败则用备份回滚

前提：重签必须使用 LC 当前那本证书，Team ID 一致。

## 下一轮（2026-12-14 锁定实测后）

- [ ] **默认允许写入**：服务启动时 `WQShareAllowEdits = YES`、`WQForceReadOnly = NO`（用户要求；当前需在 sheet 里手动打开）。
- [x] **/api/flags**（0.9.72-wqweb.45）：GET 读 `st_flags`，POST `set=` / `clear=` / `flags=0x…`；写需 `X-WQ-Edit`，实现用 `lchflags`，用于 `chflags nouchg` 解锁 Facet 锁定的提示音。
- [x] **过滤失效容器**（0.9.71-wqweb.43）：`WQAllContainerEntries` 改为「能 readdir 的根以目录为准」，缓存只用于列不出的根，并逐条 `access()` 剔除 ENOENT。实测 .42 的 2053 条里 209 条是 404 旧路径（扩展 170 / 应用数据 38 / 应用组 1），修复后应为 1844 条。
- [ ] 小红书 4 个 `splash_ad_*` 广告模板（`bizName=advert`）待用户确认后锁定。

## LC 原地更新：结论（2026-12-14）

**不可行**：直接替换 `Documents/Applications/<bundle>.app` 后，即使走 LC 自带的「Sign / 强制签名」（`patchExecAndSignIfNeed`），启动仍报「已使用最新的证书签名此 App，但其签名仍然无效」。

已试：
1. 保留 `LCAppInfo.plist` 原样替换 → 失败
2. 用 LC 的 p12（App Group 里的 `LCCertificateData`）在 Linux 用 zsign 重签 → zsign 需要 provisioning profile，LC 的 App 没有
3. LC 自己的签名动作 → 仍失败

结论：LC 对 guest app 的签名/校验有额外约束（可能与安装时的 patch、CMS、LCAppInfo 绑定），必须走它自己的安装流程。

**可行的自动化方向**：
- fork LiveContainer，在它的安装代码上暴露「从 URL/IPA 更新」入口（复用 `installAppFromIPA` + 签名）
- 或继续用 LC 的导入 UI（手动一步）
- 或换 SideStore/AltStore 的更新机制
