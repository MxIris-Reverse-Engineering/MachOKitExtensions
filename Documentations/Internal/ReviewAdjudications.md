# 已裁决清单

代码审查与代码库体检里判为「不修」「误报」「有意设计」的发现，连同理由与重新判断的条件。每次审查与体检开始前先对照它：理由仍成立的直接跳过；新证据推翻了理由的，在条目里追记并重新裁决。

从 MachOSwiftSection 迁入的代码，迁入前的裁决记在 MachOSwiftSection 的 `Documentations/Internal/ReviewAdjudications.md`（`next` 分支），编号沿用那边的（如「MSS A4」），不在这里重抄；仍然适用的有 A4、A53、A63、A64、A65、A66、A68，A82 的情况见下面 A3。

---

## A1 — `ImageFunctionTable.init` 一个函数做五件事（2026-12-04 代码库体检，结构类）

- **裁决**：暂不修（2026-12-04，用户批准）。
- **发现**：`Sources/Analysis/MachOCodeReferences/Scanning/ImageFunctionTable.swift:76-232`，157 行，依次解码桩、收集段、收集 `__text` 符号、合并函数起点、收集 data-in-code，最深嵌套 5 层，局部变量十几个。
- **为什么不修**：纯结构重排，没有行为上的收益；同轮要修的「桩节大小不设上限」只是在这里加一个上限，不需要先拆。
- **复审条件**：要在这个初始化器里加第六步；或决定修 MSS A66 / A68 时。拆法：每一步写成返回值元组的私有静态函数。

---

## A2 — `ReferenceScanner` 的状态与指令分派混在一个大 struct 里（2026-12-04 代码库体检，结构类）

- **裁决**：暂不修（2026-12-04，用户批准）。
- **发现**：`Sources/Analysis/MachOCodeReferences/Scanning/ReferenceScanner.swift:21-130`、`:142-257`。约 24 个存储属性混着分支状态跟踪、四张缓存表与配置开关；`scanFunction` 115 行、二十多个 if / else-if 分支，`ScanSite(` 构造 11 次。
- **为什么不修**：这是扫描的热路径，拆分后要重新测性能；需要改分支跟踪的两个已知局限（MSS A66、A68）都裁为不修，眼下没有动它的计划。
- **复审条件**：决定修 MSS A66 或 A68 时一起拆：抽出 `BranchStateTracker`（`carry` / `enter` / `findLoopHeaders`），`ScanSite` 按种类由一个辅助函数生成。

---

## A3 — 单字母泛型参数的存量（2026-12-04 代码库体检，规则类）

- **裁决**：暂不清理（2026-12-04，用户批准）。
- **发现**：体检检查式 R1 命中 26 处：`Sources/Core/MachOKitExtensions` 15 处（`offset<T>`、`cast<T: BinaryInteger>`、`OptionalProtocol` 的 `map<E, U>` 等）、`Sources/Reading/MachOPointers` 11 处（`resolveAny<T: Resolvable>` 一类）。违反全局指令「泛型参数不得用单字母」。
- **为什么不修**：与 MSS A82 同样的理由：改名不改行为，但公开泛型 API 的参数名可能被下游的 extension 按名字用到，真要清理时要连同下游一起改。MachOPointers 那 11 处迁入前就在 MSS A82 的范围里。
- **复审条件**：用户安排清理时。这条只覆盖 2026-12-04 已有的 26 处；之后新加的单字母泛型参数照常算发现。

## A4 — 冻结时累积字典与平铺偏移表同时存在（2026-12-10 RuntimeViewer 提案 `0127-index-memory-slimming` 的自审，性能类）

- **裁决**：不修（2026-12-10）。
- **发现**：`Sources/Symbols/MachOSymbols/SymbolSweep.swift` 的 `TableAccumulator.freeze` 不是 consuming 的，`accumulators.mapValues` 在初始化器结束前留着所有累积字典；冻结期间字典和新的 `SymbolRowOffsetTable` 三个数组同时存在，扫描收尾的瞬时峰值比改前多出平铺表的大小（按提案估算，符号最多的 SwiftUI 约 3 MB）。
- **为什么不修**：提案要压的是索引的常驻量，平铺表冻结完字典就释放；多出的只在扫描收尾的一瞬间，且同一时刻 builder 的名字去重字典本来就更大。改成边冻结边交出字典要改累积器的所有权写法，收益是几 MB 的瞬时峰值。
- **复审条件**：扫描收尾的峰值成为内存瓶颈，或实测多出的远大于 3 MB。

## A5 — 索引的缓存键分不出同一份 cache 有没有 `.symbols`（2026-12-22 提案 `device-cache-local-symbols` 的自审，正确性类）

- **裁决**：不修（2026-12-22）。
- **发现**：`Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift` 的 `makeIdentifier()` 给 cache 镜像的键是镜像路径、镜像 UUID 与 cache UUID。同一进程先给缺 `.symbols` 的副本建索引、再查带 `.symbols` 的副本（或反过来），`SymbolIndexStore.shared` 等会把先建的那份交给后者，静默少名字或多名字。真名目录自己的键带路径，不受影响。
- **为什么不修**：要同一进程读两份 UUID 相同、只差这个文件的 cache 才会碰到；RuntimeViewer 每个文件一个进程，`swift-section diff` 比两份相同的 cache 没有意义。给公开枚举 `MachOTargetIdentifier.dyldCacheImage` 加关联值或加新 case 不可取：已发布的 MachOSwiftSection 0.29.0 会编不过，或把这类镜像当成不在 cache 里。要修时有兼容的做法：`makeIdentifier()` 给缺真名的副本的 `path` 加限定后缀，同一函数里的 `.filesetImage` 已经这样做，键的相等比较包含路径。
- **复审条件**：出现一个进程里要同时读两种副本的宿主。

## A6 — `.symbols` 的完整性在一个进程里只核对一次（2026-12-22 提案 `device-cache-local-symbols` 的自审，正确性类）

- **裁决**：不修（2026-12-22）。
- **发现**：`UnmappedLocalSymbolDirectory` 按「cache UUID + 路径」记住第一次的结果。同一进程核对过之后，`.symbols` 被截断或换成别的，再新开一个 `FullDyldCache` 会直接打开坏文件。
- **为什么不修**：cache 的每个文件都以映射方式读，读的途中被改写本来就没有保证，不只是这一个文件；每次重新核对要为四千多个镜像各多一次文件访问。
- **复审条件**：出现长期运行、又会在运行中替换 cache 文件的宿主。
