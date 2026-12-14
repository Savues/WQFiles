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
