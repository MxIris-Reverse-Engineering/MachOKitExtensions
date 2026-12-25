# 代码库体检账本

由 `audit-codebase` 维护。每轮体检先读它决定范围，跑完再更新。各轮报告与本文件同目录（`CodebaseAudit<YYYYMMDD>.md`），由下面的「运行记录」索引。

## 模块表

「未结的严重问题」数的是最近一轮报告里确认的严重 bug（按报告里的条数，一条跨几个模块的各计一次），括号里是待确认的。2026-12-04 那一轮的 16 条同日修完；2026-12-26 这一轮的第 1–10、12 条同日修完，第 11 条按裁决 A7 不在本包修。

| 模块 | 路径 | 源码行数 | 最近深审 | 深审时的提交 | 未结的严重问题 |
|------|------|---------|---------|-------------|---------------|
| CPlusPlusSymbols | `Sources/Symbols/CPlusPlusSymbols/` | 3,791 | 2026-12-26 | `03eeee8` | 0 |
| MachOCodeReferences（冻结） | `Sources/Analysis/MachOCodeReferences/` | 3,542 | 2026-12-26 | `03eeee8` | 1（A7，不修） |
| MachOKitExtensions | `Sources/Core/MachOKitExtensions/` | 2,838 | 2026-12-26 | `03eeee8` | 0 |
| MachOSymbols | `Sources/Symbols/MachOSymbols/` | 1,963 | 2026-12-26 | `03eeee8` | 0 |
| MachOFixtureSupport | `Sources/TestSupport/MachOFixtureSupport/` | 1,469 | 2026-12-04 | `5282f82` | 0 |
| MachOReading | `Sources/Reading/MachOReading/` | 1,418 | 2026-12-26 | `03eeee8` | 0 |
| CPlusPlusDemangling | `Sources/Symbols/CPlusPlusDemangling/`（不含 `ItaniumDemangle/`） | 1,357 | 2026-12-26 | `03eeee8` | 0 |
| MachODependencies | `Sources/Images/MachODependencies/` | 1,189 | 2026-12-26 | `03eeee8` | 0 |
| MachOAddressResolution | `Sources/Analysis/MachOAddressResolution/` | 767 | 2026-12-26 | `03eeee8` | 0 |
| MachOCaches | `Sources/Images/MachOCaches/` | 696 | 2026-12-26 | `03eeee8` | 0 |
| MachODisassembly（冻结） | `Sources/Analysis/MachODisassembly/` | 605 | 2026-12-26 | `03eeee8` | 1（A7，不修） |
| MachOPointers | `Sources/Reading/MachOPointers/` | 579 | 2026-12-26 | `03eeee8` | 0 |
| MachOTestingSupport | `Sources/TestSupport/MachOTestingSupport/` | 449 | 2026-12-04 | `5282f82` | 0 |
| ARM64InstructionDecoding | `Sources/Analysis/ARM64InstructionDecoding/` | 430 | 2026-12-26 | `03eeee8` | 0 |
| MachOResolving | `Sources/Reading/MachOResolving/` | 292 | 2026-12-26 | `03eeee8` | 0 |
| MachOBase | `Sources/Umbrellas/MachOBase/` | 10 | 2026-12-04 | `5282f82` | 0 |
| MachOFoundation | `Sources/Umbrellas/MachOFoundation/` | 7 | 2026-12-04 | `5282f82` | 0 |

2026-12-26 对 `CPlusPlusSymbols` 与 `MachOKitExtensions` 深审的是改动过的文件（各占约八成、六成行数）和少数相关文件，其余只读了片段。

**不审**：

- `Sources/Symbols/CPlusPlusDemangling/ItaniumDemangle/`：从 libc++abi 原样引入的 LLVM Itanium demangler（约 7,000 行），更新方法见 `Documentations/Internal/CPlusPlusSymbols.md`。
- `Tests/`（含 `Tests/CPlusPlusSymbolsFixture/`、`Tests/ClassIndexDemo/` 的 fixture 源码）：只作为核对发现的证据读，冗余角度会看测试是否绕开了 `Sources/TestSupport/`；不轮转深审。
- `Derived/`（`.git/info/exclude` 忽略的生成目录）、`.build/`、`.worktrees/`、`Documentations/`。
- 外部包（MachOKit、FrameworkToolbox，以及下游 MachOSwiftSection、MachOObjCSection、MachOKitUI、RuntimeViewer）：只作为核对证据读。读 MachOKit 按 `Package.swift` 要求的最低版本读（`git -C ../MachOKit show <标签>:<路径>`），同级目录的工作树与不进版本库的 `Package.resolved` 都可能落后；下游按 `next` 与 `main` 分支读（`git grep <模式> <分支>`），MachOSwiftSection 根检出里的 `Sources/MachO/` 是迁移前的旧副本，不算调用方。

## 规则检查式

在仓库根目录运行，全部带 `-g '*.swift' -g '!**/ItaniumDemangle/**' Sources Tests`，用 `rg -nP`；R1–R7 排除注释行。计数只看趋势，每条命中算不算违规由各轮报告判断。

| 规则 | 来源 | 检查式 | 2026-12-04 | 2026-12-26 |
|------|------|--------|-----------|-----------|
| R1 单 / 双字母泛型参数 | 全局指令「编码风格」（不许缩写，含泛型参数） | 见下方 R1 | 26 | 26 |
| R2 单字母局部变量、循环变量、闭包参数 | 同上 | 见下方 R2 | 0 | 0 |
| R3 常见缩写的声明 | 同上 | 见下方 R3 | 5 | 5 |
| R4 以 `ID` / `Id` 结尾的声明 | 同上（`ID` 不算行业缩写，`UUID` 算） | 见下方 R4 | 1 | 1 |
| R5 `print` 与手写 `Logger` / `os_log` / `OSSignposter` | 全局指令「编码风格」（日志用 FrameworkToolbox 宏） | 见下方 R5 | 22 | 23 |
| R6 手写锁（`NSLock` 等） | 项目记忆 `prefer-ostoolbox-mutex-over-nslock` | 见下方 R6 | 0 | 0 |
| R7 `@unchecked Sendable` / `nonisolated(unsafe)` | 同上（尽量不写） | 见下方 R7 | 25 | 26 |
| R8 注释掉的代码（死代码信号，不是规则） | `audit-codebase` 第 1 步 | 见下方 R8 | 16 | 16 |

```text
R1  ^(?!\s*//).*\b(func|init|struct|class|enum|actor|typealias|subscript|protocol)\b[^\n(]*<\s*([A-Za-z]\w*\s*(:[^,>]*)?,\s*)*[A-Z][A-Z0-9]?\s*[:,>]
R2  ^(?!\s*//)(?!.*static\s+let\s+c\s*=).*(\b(let|var)\s+[a-z]\b|\bfor\s+(case\s+let\s+)?[a-z]\s+in\b|\bfor\s+\(\s*[a-z]\s*,|[{(]\s*[a-z]\s*(,\s*[a-z]\s*)*\s+in\b)
R3  ^(?!\s*//).*\b(let|var|func|case)\s+(\w*?(Ptr|Addr|Idx|Buf|Ctx|Cnt|Tmp|Str|Num|Len|Val|Msg|Pos|Src|Dst|Elem|Cmd|Sym)|ptr|addr|idx|buf|ctx|cnt|tmp|temp|str|num|len|val|msg|pos|src|dst|elem|cmd|sym|info|desc|impl|res|ret|err|obj|args?|params?|prev|cur|curr)\b
R4  ^(?!\s*//).*(\b(let|var|func|case)\s+\w*(?<!UU)(ID|Id)\b|\b(let|var)\s+id\b)
R5  ^(?!\s*//).*(?<!Swift\.)(\bprint\(|\bdebugPrint\(|\bNSLog\(|\bos_log\(|\bLogger\(|OSSignposter|import\s+os\.log)
R6  ^(?!\s*//).*(\bNSLock\b|NSRecursiveLock|os_unfair_lock|pthread_mutex|objc_sync_enter)
R7  ^(?!\s*//).*(@unchecked\s+Sendable|nonisolated\(unsafe\))
R8  ^\s*//(?!/)\s*(extension\s+\w+.*\{|((public|private|internal)\s+)?(func|var|let)\s+\w+.*[{=:]|\}\s*$|/\*@)
```

R2 排除了 `SymbolLanguage.c`（语言名，不是缩写）。R6 不含 `DispatchSemaphore`：测试里用它做线程会合，不是当锁用。`SharedCacheBuildPromise` 的 `NSCondition` 是为了等待（`Mutex` 做不到），不算违反。

只保留最近 6 轮的计数列。规则改了就新增一行；旧行保留到计数归零或规则作废，作废时在「规则」栏注明。

## 运行记录

| 日期 | 分支 | 提交 | 范围 | 严重 bug | 结构类 | 报告 |
|------|------|------|------|---------|--------|------|
| 2026-12-04 | `main` | `5282f82` | 首次体检：改动集（基线 `e32821b`，近 30 天）覆盖全部 16 个模块，不另轮转 | 16（另 2 待确认） | 18 | [CodebaseAudit20261204.md](CodebaseAudit20261204.md) |
| 2026-12-26 | `main` | `03eeee8` | 改动集 52 个源码文件（基线 `5282f82`）+ 轮转 `MachOCodeReferences`、`MachODependencies`、`MachOCaches`、`MachOReading`、`MachOPointers`、`MachOResolving` | 30 处，归成 11 条（另 1 待确认） | 26，另有上轮遗留的重复 4 条、死代码 5 行 | [CodebaseAudit20261226.md](CodebaseAudit20261226.md) |
