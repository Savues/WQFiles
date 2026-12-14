# 待办

## 下一轮编译

- [ ] **iPhone 上的服务行只保留一行**：`<IP>:<端口>` + 开关，去掉第二行的容器数（用户在 iPhone 上确认：第二行会让行溢出/拥挤）。
      - 实现建议：按 `traitCollection.horizontalSizeClass == .compact` 隐藏 `_serviceCount`，行高回落到 40；iPad 保持两行。

## 可选

- [ ] `find` 也支持 `format=ndjson`
- [ ] `walk`/`find` 的结果里默认省略 `version` 字段（需要时用 `fields=` 指定）
- [ ] `/api/help` 里按当前设备实际可达的根目录生成说明（26.x 不支持父目录）
