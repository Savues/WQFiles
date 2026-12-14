# 并发压测崩溃排查（2026-12-14/15）

## 现象

持续并发请求下 App（LC 内的 LiveProcess）崩溃，SIGSEGV，崩点漂移：

- `objc_release` ← `NSArray dealloc` ← `autoreleasePoolPop` ← `acceptConnections` block
- `_NSIsNSString` ← `_writeJSONValue` ← 字典枚举（JSON 序列化）

同一负载崩在不同位置 → 堆内存被写坏，不是单点逻辑错误。

## 已排除

| 假设 | 实验 | 结果 |
|---|---|---|
| JS / JavaScriptCore | 纯 ObjC 请求同样崩 | 排除 |
| JSON 体积 | `ls kind=zzz`（空结果）也崩 | 排除 |
| grant 淘汰 | `kMaxGrants=100000` 仍崩 | 排除 |
| 单个 stat | `/api/stat` ×500 通过 | 排除单点 |
| hotd0g | `route=2`（仅 worse_query）8×600 仍崩 | **排除** |
| 浅层并发 | depth=1 跨 403 容器 12×400 通过 | 只与「深递归 + 持续负载」相关 |

## 仍成立的事实

- 4 并发 ×200 多数通过，偶发崩溃；8 并发数百次必崩
- `lsmini`（每条目只放 name）8×200 通过；`ls kind=dir`（每条目 apiInfoFor）崩
- 但 `stat` 单独 500 次通过 → 需要「每条目 stat + 数组累积」的组合
- `wq_grant` 全程持有 `gGrantLock`，grant 已串行化

## 推测（标注：未验证）

内存损坏发生在 `apiInfoFor`/`wq_stat` 与自动释放池交互的路径上；`wq_stat` 在拒绝时调用 `wq_grant`，
其内部（MCM/hotd0g）可能在返回后仍引用已释放对象。

## 下一步（按性价比）

1. **在 Linux 上用 ASan 复现核心逻辑**：`wq_list_typed` + `wq_stat` + 递归遍历是纯 POSIX，可单独编译压测，ASan 会直接指出越界/双重释放
2. 或带 `MallocStackLogging=1` 的诊断包，崩溃后用 `malloc_history` 反查
3. 代码审查：`wq_stat` 的 grant 返回路径、`apiInfoFor` 字典构造、`@autoreleasepool` 嵌套

## 临时规避

- 服务端连接上限从 12 降到 4，客户端并发 ≤4；可显著降低（不消除）崩溃概率

## 2026-12-15 更新：根因定位与规避

### 决定性实验

| 配置 | 8×600 | 结论 |
|---|---|---|
| `route=2` + `nogrant=1`（stat 不触发授权） | ✅ 通过 | 崩溃路径 = `wq_stat` 被拒 → `wq_grant` |
| `route=2` + `nogrant=0` | ❌ 第 87 次崩 | 同上，且与 hotd0g 无关 |
| `ls … &stat=0`（遍历完全不 stat） | ✅ 8×600、12×600 通过 | 规避有效 |

### 结论

崩溃位于 **`wq_stat` 的 grant 回退路径**（worse_query 的 `container_query_*` / `sandbox_extension_consume`），
在持续高并发下破坏内存。与 hotd0g、JS、JSON、grant 淘汰均无关。

### 已采用的规避

- `/api/ls?depth>1&stat=0`：遍历只返回 name/kind/path，不 stat，不触发 grant
  - 8 并发 ×600、12 并发 ×600 均通过，且更快
- 默认仍返回完整信息（兼容），只有显式 `stat=0` 才裁剪
- `walk` / `find` 仍会 stat，重负载扫描建议控制并发 ≤4

### 未解决

`wq_stat → wq_grant` 本身的内存问题未修复；所有需要大量 stat 的功能仍受影响。
