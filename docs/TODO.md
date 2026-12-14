# 待办

## 下一轮编译

- [x] **iPhone 上的服务行只保留一行**：compact 宽度下隐藏 `_serviceCount`（web.18 已实现）。

- [ ] **iPad 服务行恢复单行**：regular 宽度下把「IP:端口 · 容器数 · 开关」放回一行（空间足够）；compact 仍隐藏容器数。实现：把 `lines` 竖排 stack 拆回横向，或按 size class 切换 axis。

## 可选

- [ ] `find` 也支持 `format=ndjson`
- [ ] `walk`/`find` 的结果里默认省略 `version` 字段（需要时用 `fields=` 指定）
- [ ] `/api/help` 里按当前设备实际可达的根目录生成说明（26.x 不支持父目录）
