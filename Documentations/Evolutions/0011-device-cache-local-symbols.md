# 0011 - 读出真机 dyld shared cache 的本地符号名（跨仓：MachOKit、MachOKitExtensions、swift-disassembler、MachOSwiftSection、RuntimeViewer）

- **状态**: In Progress
- **作者**: JH
- **创建日期**: 2026-12-22
- **最后更新**: 2026-12-23
- **所属愿景**: 无
- **关联提案**: [0003](0003-move-macho-infrastructure-modules.md)（符号采集 `SymbolSweep` 的来历）、[0004](0004-split-symbol-language.md)（C/C++ 索引与「边界」表）、swift-disassembler [0001](https://github.com/MxIris-Reverse-Engineering/swift-disassembler/blob/main/Documentations/Evolutions/0001-move-disassembly-from-open-source-packages.md)（`ImageLinkEdit` 所在的交叉引用核心层搬去了那边）、RuntimeViewer [0061](https://github.com/MxIris-Reverse-Engineering/RuntimeViewer/blob/next/Documentations/Evolutions/0061-derived-data.md)（派生数据的键）
- **实现分支 / PR**: 各仓 `feature/device-cache-local-symbols`
- **配套文档**: [SymbolIndex.md](../Internal/SymbolIndex.md)（落地时更新）
- **网页版**: 同目录同名的 `.html`

## 摘要

iOS、watchOS 等真机的 dyld shared cache 把本地符号（不导出的函数和变量）的名字全抹成 `<redacted>`，真名放在缓存旁边的 `.symbols` 文件里；iOS 14 及更早则放在主缓存文件末尾。我们的工具从不读这份真名，所以真机缓存里大量函数显示为无名。

本提案让读缓存文件的每一条路都用上真名：swift-disassembler 的函数清单、反汇编与引用查询，swift-section 与 RuntimeViewer 的 C++、Swift 索引。macOS 缓存、普通文件与进程内镜像的结果不变。

## 动机

同一个框架，在 macOS 缓存里几乎每个函数都有名字，在 iOS 缓存里大半没有。用 `swift-disassembler functions --in-image` 实测（2026-12-22）：

| 镜像 | 函数 | 无名 | 无名函数里 `.symbols` 有真名的 |
|---|---|---|---|
| iOS 26.0 QuartzCore | 11,587 | 7,715 | 7,715（全部） |
| iOS 26.0 CoreBluetooth | 4,216 | 984 | 984（全部） |
| macOS 27.2 QuartzCore（对照） | — | 70 | 缓存没有 `.symbols` |

现在能叫出名字的，靠的是导出符号与 ObjC 方法表，C++ 与 C 的内部函数、Swift 的非公开函数都落在无名里。例如 `swift-disassembler symbolicate 0x183a45d18` 只答 `__TEXT,__text  0x183a45d18`，而 `.symbols` 里它叫 `CA::Render::Updater::prepare_sublayer0(…)`。

RuntimeViewer 与 swift-section 建 C++、Swift 索引时走的是另一处代码，同样只读被抹过的那张表：C++ 区只剩导出的类与成员，Swift 的非公开成员没有符号可对。这一条由读代码得出（见前期调研），没有在 RuntimeViewer 里实跑。

## 前期调研

**现状代码怎么走的**

- 读符号表的入口只有两个，都只读镜像自己的 `LC_SYMTAB`：
  - `MachOKitExtensions` 的 `SymbolSweep`（`Sources/Symbols/MachOSymbols/SymbolSweep.swift`）。C/C++ 的 `SymbolIndexStore`、`CPlusPlusSymbolIndexStore` 与 MachOSwiftSection 的 `SwiftSymbolIndexStore` 都建在它上面。
  - swift-disassembler 的 `ImageLinkEdit`（`Sources/CrossReferenceCore/Images/CodeImage.swift`）。函数表、最近符号、Swift 类型与 ObjC 类的符号查找，共 9 处循环直接遍历它的 `symbols`；另有 `ReceiverClassInference` 只看外部符号，不受影响。
- 另有一处直接读 `machO.symbols64`：MachOSwiftSection 的 `MachOThunkEnvironment.ownRuntimeSymbolNamesByAddress`（`Sources/Analysis/SwiftThunkAnalysis/Resolution/MachOThunkEnvironment.swift:223`）。
- `<redacted>` 只有函数表识别（`ImageFunctionTable.swift:196`，当作无名）。`SymbolSweep` 把它当成一个叫 `<redacted>` 的 C 符号收进索引，`closestSymbols` 因此可能答出 `<redacted>`。
- 各仓库里出现的 `_ = try? cache.symbolCache` 只是为了在共享之前把这个惰性属性填好，没有人读它的内容。

**上游已具备的能力**

- MachOKit 已能打开 `.symbols`（`DyldCache.symbolCache`、`FullDyldCache.symbolCache`）、解析条目与符号（`DyldCacheLocalSymbolsInfo` 的 `entries(in:)`、`symbols(in:)`、`entry(for:in:)`）。
- `entry(for:in:)` 每次从头线性查找。整个缓存有四千多个镜像，逐个查一遍是千万次比较，所以本提案另建一份按偏移排序的目录。
- MachOKit 打开 `.symbols` 时不核对 UUID，读符号名时也不查名字下标是否越界。
- **MachOKit 有一个 bug**：`is64BitEntryFormat(in:)` 对 64 位架构一律答「16 字节条目」，而 iOS 14 及更早的 arm64 缓存用的是 12 字节条目，按 16 字节读会把别的镜像的符号当成这个镜像的。

**格式，在真实缓存上核对过**（`/Volumes/DyldSharedCaches`）

| 缓存 | 主文件头 `mappingOffset` | 真名在哪 | 条目 |
|---|---|---|---|
| iOS 10.0.1 armv7s | 0x98 | 主文件内 | 12 字节 |
| iOS 13.0、14.0 arm64e | 0x138、0x140 | 主文件内 | 12 字节 |
| iOS 15.0、15.4、16.0、26.0 arm64e | 0x1C8–0x228 | `.symbols` | 16 字节 |
| watchOS 8.8.1 armv7k、26.6 arm64_32 | 0x1C8、0x228 | `.symbols` | 16 字节 |

- 判断「条目首尾相接、总数等于符号总数」：上表每一份都只有一种条目大小成立。
- 分界与 dyld 一致：`mappingOffset >= offsetof(dyld_cache_header, symbolFileUUID)`（0x190）就用 `.symbols`（dyld `common/ProcessAtlas.cpp:1034`）。12 字节条目的 `dylibOffset` 是文件偏移，16 字节的是距缓存基址的偏移（dyld `framework/LegacyAPIShims.mm:412`）。
- iOS 15.0、16.0、17.0、26.0 与 watchOS 8.8.1、27.2 的 `.symbols` 文件头 UUID 都等于主文件头的 `symbolFileUUID`，可以拿来核对配对。
- macOS 与模拟器的缓存没有 `.symbols`，名字留在 `LC_SYMTAB` 里；其中 macOS 有些框架的本地符号被真正剥掉，没有任何地方存着，本提案帮不上。

**真名那张表与抹过的表是什么关系**（iOS 26.0 与 15.4 的 UIKitCore、QuartzCore、SwiftUI、libobjc）

- 每个 `<redacted>` 条目的地址（连同 `n_sect`）都在真名表里，无一遗漏。
- `LC_SYMTAB` 里没被抹的条目（导出的）没有一个出现在真名表里，两边不重叠。
- 真名表比抹过的多：iOS 26.0 的 UIKitCore 是 281,831 条对 139,047 个地址。
- 真名表只有 `N_SECT` 条目（`n_type` 为 0x0E 或 0x1E），没有调试条目与导入，`n_sect` 与 `LC_SYMTAB` 同义。

**别人怎么做的**：dyld 自己的 `dyld_image_local_nlist_content_4Symbolication` 与开源的 [doronz88/apple-symbols](https://github.com/doronz88/apple-symbols)（MIT，Python）都是按 `dylibOffset` 找到镜像那一段直接用。后者只读 iOS 15 起的 `.symbols`。

## 提议方案

**一处查找，各处共用。** `MachOKitExtensions` 新增一个入口：给一个从缓存文件读出的镜像，答出它的本地符号真名表。规则：

1. 主文件头写着 `symbolFileUUID` 且不为零时，读旁边的 `.symbols`；文件不在或 UUID 对不上，当作没有。
2. 否则主文件自带本地符号时，读主文件里的那份。
3. 都没有就是空表。普通文件、macOS 与模拟器缓存、进程内镜像走到这里，行为与现在相同。
4. 每份缓存第一次被问到时，把全部条目读成一份按偏移排序的目录（四千多条，几十 KB），之后二分查找。目录只存数字，在进程内保留。
5. 文件是不可信输入：偏移、条数与名字下标先查越界，坏的条目当作没有，不 trap。

**抹掉的条目不再当名字。** 所有遍历符号表的地方改为：跳过名为 `<redacted>` 的条目，再接着遍历真名表。没有真名表时，被抹的地址只说明「这里有个没名字的东西」：

- 函数表照旧拿它当函数起点；
- C/C++ 索引把它记进「边界」表，`closestSymbols` 落在这种地址后面时答 `nil`，不再答 `<redacted>`，也不会答成前面一个不相干的导出函数。

**`LC_SYMTAB` 的下标不变。** 间接符号表按下标引用 `LC_SYMTAB`，所以真名表单独成表，不并进 `ImageLinkEdit.symbols`。

**名字优先级不变。** 函数表现有的规则是外部符号排前、其余按表里的顺序，真名按本地符号参加排序。ObjC 方法表推出的名字仍只用于没有符号的函数。

**RuntimeViewer 的派生数据要分开存。** 同一份缓存有没有 `.symbols`，打印出来的接口不同，而派生数据目录目前只按平台、版本与缓存 UUID 命名。先在没有 `.symbols` 时打开、后来补上文件，会读到旧结果，所以目录名要区分这两种情况。

### 非目标

- **真机进程内的镜像**：`.symbols` 不映射进进程，App 沙盒里能不能读到这个文件没有核实。
- **被真正剥掉的符号**：macOS 的 AppKit 等框架在任何文件里都没有这些名字。
- **iOS kernelcache 的签名匹配**：名字是推测的，做法与代价都不同，另行决定。
- **MachOKitExtensions 里旧的 `MachOCodeReferences`**：交叉引用已搬到 swift-disassembler，旧模块等着删除，不再加功能。

## 改动地图

| 文件 / 类型 | 动作 | 改什么 | 为什么 | 步骤 |
|---|---|---|---|---|
| **MachOKit** `Model/DyldCache/DyldCacheLocalSymbolsInfo.swift` · `is64BitEntryFormat(in:)` | 修改 | 按主文件头 `mappingOffset` 是否到达 `symbolFileUUID` 判断，不再看架构 | iOS 14 及更早的 64 位缓存用 12 字节条目 | 1 |
| **MachOKit** `DyldCache.swift` · `init(url:)` | 修改 | 文件短得放不下文件头时抛错，不再中止进程 | 下载或复制中断会在缓存旁留下这样的 `.symbols` | 1 |
| **MachOKit** `Tests/MachOKitTests/DyldCacheLocalSymbolsEntryFormatTests.swift` | 新增 | 新旧各架构缓存的条目首尾相接、总数对得上 | 钉住格式判断 | 1 |
| **MachOKitExtensions** `Sources/Core/MachOKitExtensions/UnmappedLocalSymbols/UnmappedLocalSymbolDirectory.swift` · `UnmappedLocalSymbolDirectory` | 新增 | 一份缓存的条目目录：解析、排序、二分、越界检查，按缓存 UUID 与路径保留 | 避免每个镜像线性查找 | 2 |
| **MachOKitExtensions** `…/UnmappedLocalSymbols/UnmappedLocalSymbols.swift` · `UnmappedLocalSymbols` | 新增 | 一个镜像的真名表：公开的集合，加上给同族库的原始条目与名字指针（SPI）；持有所在文件；判断抹名的函数 | 32 位与 64 位缓存、建索引与直接读内存共用一个类型 | 2 |
| **MachOKitExtensions** `…/UnmappedLocalSymbols/MachOFile+UnmappedLocalSymbols.swift` | 新增 | `MachOFile.unmappedLocalSymbols`：选文件，打开前核对 UUID 与各张表在不在文件内；`DyldCache.hasUnmappedLocalSymbols`：这份缓存的真名读不读得到 | 公开入口；后者给宿主区分同一份缓存的两种副本，也代替各处直接读 `symbolCache` 的提前打开 | 2 |
| **MachOKitExtensions** `SharedDyldCacheOpenings.swift`、`FullDyldCache+Cached.swift`，**RuntimeViewer** `RuntimeDriverKitSharedCache.swift`、`RuntimeExclaveKit.swift` | 修改 | 提前打开改问 `hasUnmappedLocalSymbols` | 直接读 `symbolCache` 遇到被截断的文件会中止进程 | 2、6 |
| **MachOKitExtensions** `Sources/TestSupport/MachOFixtureSupport/LinkedDyldSharedCache.swift` | 新增 | 用符号链接拼出「缺 `.symbols`」「配错 `.symbols`」「`.symbols` 被截断」的缓存 | 测试夹具，公开给 swift-disassembler 的测试用 | 2、4 |
| **MachOKitExtensions** `Sources/Symbols/MachOSymbols/SymbolSweep.swift` · `SymbolSweep` | 修改 | 两条采集腿都跳过 `<redacted>`、把它的偏移交给无名表；文件那条腿接着采真名表 | C++ 与 Swift 索引由此得到真名 | 3 |
| **MachOKitExtensions** `Sources/Symbols/MachOSymbols/SymbolTableRouting.swift` · `SymbolTableRouting` | 修改 | 新增 `tableForUnnamedSymbols`，默认 `nil` | 让 store 决定无名地址进哪张表 | 3 |
| **MachOKitExtensions** `Sources/Symbols/MachOSymbols/SymbolIndexStore.swift` · `CAndCPlusPlusSymbolTableRouting` | 修改 | 无名地址进 `.boundaries` | `closestSymbols` 不再答错 | 3 |
| **MachOKitExtensions** `Tests/MachOKitExtensionsTests/UnmappedLocalSymbolTests.swift`、`Tests/MachOSymbolsTests/RedactedSymbolSweepTests.swift`、`Tests/CPlusPlusSymbolsTests/DeviceCacheScopeTests.swift`、`Tests/MachODependenciesTests/IncompleteSymbolFileOpeningTests.swift` | 新增 | 见落地步骤的行为 | — | 2、3 |
| **MachOKitExtensions** `Documentations/Internal/SymbolIndex.md` | 修改 | 采集规则加上抹名条目与真名表 | 实现说明随代码走 | 3 |
| **swift-disassembler** `Sources/CrossReferenceCore/Images/CodeImage.swift` · `CodeImage`、`ImageLinkEdit` | 修改 | `CodeImage` 从文件建时取好真名表；`ImageLinkEdit` 新增 `forEachDefinedSymbol` 与按次序取名 | 9 处循环共用一种遍历 | 4 |
| **swift-disassembler** `Sources/CrossReferenceCore/Scanning/ImageFunctionTable.swift` | 修改 | 起点与名字取自两张表，抹名条目仍算起点 | 函数清单与反汇编有真名 | 4 |
| **swift-disassembler** `Sources/CrossReferenceCore/Symbolication/NearestSymbolIndex.swift`、`Images/CodeImageSet.swift`、`Images/CodeImageSet+SymbolLookup.swift` | 修改 | 改用 `forEachDefinedSymbol`；最近的符号没有名字时答 `nil` | `symbolicate`、运行时辅助函数的识别、按符号名找地址 | 4 |
| **swift-disassembler** `Sources/CrossReferenceObjC/ObjCCodeReferenceRecognizer+Prefiltering.swift`、`ObjCInstanceVariableNames.swift`，`Sources/CrossReferenceSwift/SwiftMetadataNames.swift`、`SwiftTypeIndex.swift`，`Sources/CrossReferenceAnalysis/CrossReferenceAnalyzer+SwiftTypes.swift` | 修改 | 改用 `forEachDefinedSymbol` | 按符号名查类型、类与 ivar | 4 |
| **swift-disassembler** `Tests/SwiftDisassemblerKitTests/DeviceCacheLocalSymbolTests.swift`、`Tests/CrossReferenceCoreTests/DefinedSymbolIterationTests.swift` | 新增 | 见落地步骤的行为 | — | 4 |
| **swift-disassembler** `README.md`、`Documentations/Internal/Modules/CrossReferenceCore.md`、`AgentPlugins/` 的 skill | 修改 | 说明真机缓存要把 `.symbols` 放在旁边 | 少了这个文件就没有真名，用户要知道 | 4 |
| **MachOSwiftSection** `Sources/Analysis/SwiftThunkAnalysis/Resolution/MachOThunkEnvironment.swift` · `ownRuntimeSymbolNamesByAddress` | 修改 | 接着遍历 `unmappedLocalSymbols` | 唯一绕过 `SymbolSweep` 的读取 | 5 |
| **MachOSwiftSection** `Sources/Output/SwiftDiffing/ABISnapshotDocument.swift` · `currentFormatVersion` 与实现说明 | 修改 | 13 → 14 | 旧基线会把真机镜像的每个私有类型报成一删一增 | 5 |
| **MachOSwiftSection** `Tests/SwiftSymbolsTests/DeviceCacheLocalSymbolTests.swift`（新增）、`ArchivedIOSCacheThunkTests.swift`，`README.md` 与插件 skill | 新增 / 修改 | 非公开成员进索引、镜像自己的运行时辅助函数有名字；说明 `.symbols` 要放在旁边 | 见落地步骤的行为 | 5 |
| **MachOSwiftSection** `Package.swift`、受影响的测试期望 | 修改 | 抬 MachOKitExtensions 下限；iOS 缓存的期望输出按新结果更新，逐条确认是多了真名 | 输出会变 | 5 |
| **RuntimeViewer** `RuntimeViewerCore/Package.swift` 与三份工作区锁文件 | 修改 | 抬下限与 pin | — | 6 |
| **RuntimeViewer** `RuntimeViewerCore/…/DerivedDataStorage/RuntimeDerivedDataSystemIdentity.swift` · `fileCache`，`…/File/RuntimeDyldSharedCacheSummary.swift` | 修改 | 目录名在读到真名时加 `-Symbols`；摘要记下读没读到 | 见提议方案 | 6 |
| **RuntimeViewer** `RuntimeViewerCore/Tests/…/DeviceCacheFileModeTests.swift`、`FileDerivedDataIdentityTests.swift` | 新增 / 修改 | 见落地步骤的行为 | — | 6 |
| **RuntimeViewer** `Documentations/Wiki/Opening-Files.md`、`Documentations/Guides/FileMode.md`、`Documentations/DerivedData.md` | 修改 | 说明 `.symbols` 的作用与目录名 | 用户手册与实现说明同批更新 | 6 |

各仓库的提案索引各加一行，指向本提案（cross-repository）。

## 架构图

改动后的读取关系：

```text
MachOKit
  DyldCache / FullDyldCache
    symbolCache ------------------> <cache>.symbols        (iOS 15+)
    localSymbolsInfo -------------> tail of the main file  (iOS 14-)
~   DyldCacheLocalSymbolsInfo.is64BitEntryFormat(in:)

MachOKitExtensions
+ MachOFile.unmappedLocalSymbols    picks the file, checks its UUID
+   UnmappedLocalSymbolDirectory    one per cache: sorted entries
+   UnmappedLocalSymbols            one per image: names, raw entries
~ SymbolSweep
    LC_SYMTAB   (skips <redacted>, files its offset as unnamed)
+   unmappedLocalSymbols
      |-> SymbolIndexStore            C / C++   (+ unnamed -> boundaries)
      |-> CPlusPlusSymbolIndexStore   C++ classes and scopes
      '-> SwiftSymbolIndexStore       in MachOSwiftSection

swift-disassembler
~ CodeImage                         holds UnmappedLocalSymbols
~   ImageLinkEdit
      symbols                       LC_SYMTAB, indices unchanged
+     forEachDefinedSymbol(_:)      LC_SYMTAB minus <redacted>, then the table
        |-> ImageFunctionTable      functions, disassemble, refs
        |-> NearestSymbolIndex      symbolicate, data names
        '-> Swift type / ObjC class / ivar symbol lookups

RuntimeViewer
  file engine -> SwiftSymbolIndexStore, CPlusPlusSymbolIndexStore
~   derived data directory          File-<platform>-<version>-<UUID>[-Symbols]
```

给一个地址起名的流程（iOS 26.0 QuartzCore，`0x183a45d18`）：

```text
before
  LC_SYMTAB[i] = { value: 0x183a45d18, name: "<redacted>" }  -> unnamed

after
  image offset = QuartzCore's __TEXT address - cache base
    -> UnmappedLocalSymbolDirectory.symbolRange(of:)     binary search
    -> nlist_64[start ..< start + count] in <cache>.symbols
    -> { value: 0x183a45d18, name: "__ZN2CA6Render7Updater17prepare_sublayer0..." }
```

## 界面原型图

无。不增改任何界面，只是已有列表与文本里多出名字。

## 详细设计

### MachOKit：条目格式

```swift
public func is64BitEntryFormat(in cache: any DyldCacheRepresentable) -> Bool {
    cache.mainCacheHeader.hasProperty(\.symbolFileUUID)
}
```

`hasProperty` 比较的就是 `mappingOffset` 与字段的结束位置。要用主文件头判断，`.symbols` 自己的文件头不作数；`mainCacheHeader` 已是 `DyldCacheRepresentable` 的要求。

### MachOKitExtensions：公开入口

```swift
extension MachOFile {
    /// The symbols a device's dyld shared cache keeps out of the memory it
    /// maps, for this image: the local symbols its own symbol table lists as
    /// `<redacted>`, under their real names.
    ///
    /// They come from the `.symbols` file beside the cache or, before iOS 15,
    /// from the end of the cache file itself. Empty for a file not read from a
    /// cache, for a cache that keeps its local symbols in each image (macOS,
    /// the simulators), and when the `.symbols` file is missing or belongs to
    /// another cache.
    public var unmappedLocalSymbols: UnmappedLocalSymbols { get }
}

extension DyldCache {
    /// Whether the names of the local symbols this cache keeps out of its
    /// images can be read.
    public var hasUnmappedLocalSymbols: Bool { get }
}

extension FullDyldCache {
    /// `DyldCache.hasUnmappedLocalSymbols`. Ask this before sharing the cache
    /// between threads, instead of reading `symbolCache`.
    public var hasUnmappedLocalSymbols: Bool { get }
}

public struct UnmappedLocalSymbols: RandomAccessCollection, @unchecked Sendable {
    public struct Element: Hashable, Sendable {
        public let name: String
        public let address: UInt64      // unslid
        public let sectionNumber: Int   // from 1
    }

    /// The symbol table entry at `position`, a 32-bit cache's widened.
    @_spi(Internals) public func entry(at position: Int) -> nlist_64

    /// The name where the file holds it; `nil` when its index lies outside.
    @_spi(Internals) public func name(ofSymbolAt position: Int) -> UnsafePointer<CChar>?
}

@_spi(Internals) public func isRedactedSymbolName(_ name: UnsafePointer<CChar>) -> Bool
```

- `unmapped` 沿用 dyld 与 MachOKit 对这份符号的叫法。
- 不返回 MachOKit 的 `MachOFile.Symbol`：它读名字不查越界，构造器也不公开。
- 值里持有所在的缓存文件，指针在值活着时有效。
- 打开 `.symbols` 之前先映射它、核对文件头的 UUID，以及映射表与本地符号头在不在文件内。不用 `FileHandle` 会抛错的读法：它要 macOS 10.15.4，高于本包的最低版本。

### MachOKitExtensions：目录

```swift
struct UnmappedLocalSymbolDirectory: Sendable {
    init?(cacheFile: DyldCache, mainHeader: DyldCacheHeader)
    func symbolRange(of machOFile: MachOFile, sharedRegionStart: UInt64) -> Range<Int>?
    static func directory(ofCache mainCache: DyldCache, cacheFile: (_ mainCache: DyldCache) -> DyldCache?) -> UnmappedLocalSymbolDirectory?
}
```

- 直接解析文件字节，每一步先查越界，不经 MachOKit 遇到坏数据会 trap 的读取。条目格式的判断与步骤 1 是同一条规则，所以本库不必等 MachOKit 发版。
- 键：16 字节条目用 `__TEXT` 地址减 `sharedRegionStart`，12 字节条目用镜像头在缓存文件里的偏移。
- 按「主文件头的 UUID 加主文件路径」在进程内保留。带路径，是因为同一份缓存的两个副本可能一个有 `.symbols`、一个没有。没有真名表的缓存也记下 `nil`，不反复查文件系统。
- `.symbols` 每份缓存只打开一次：有 `FullDyldCache` 就用它记住的 `symbolCache`，否则用主缓存对象的。

### MachOKitExtensions：采集

```swift
public protocol SymbolTableRouting: Sendable {
    // existing requirements unchanged

    /// The table that keeps where a symbol sits whose name the image does not
    /// give, or `nil` to keep nothing. Asked for a dyld shared cache's
    /// `<redacted>` entries; the table must be a `sortedOffsetsOnly` one.
    var tableForUnnamedSymbols: Table? { get }
}

extension SymbolTableRouting {
    public var tableForUnnamedSymbols: Table? { nil }
}
```

真名表里的条目走文件那条腿现有的代码：`isLocal` 为真，所以 `SweptSymbolTable.hasLocalSymbols` 在 iOS 缓存上由假变真，依赖它判断「这个镜像剥没剥本地符号」的代码随之得到正确答案。

### swift-disassembler：统一遍历

```swift
extension ImageLinkEdit {
    /// Calls `body` for each symbol the image defines in a section: those of
    /// `symbols`, then the local ones its dyld shared cache keeps apart.
    /// `name` is `nil` for a symbol listed as `<redacted>` when the cache's
    /// names cannot be read. `order` counts through both tables.
    @_spi(Internals) public func forEachDefinedSymbol(
        _ body: (_ entry: nlist_64, _ name: UnsafePointer<CChar>?, _ order: UInt32) -> Void
    )

    @_spi(Internals) public func name(ofSymbolAtOrder order: UInt32) -> UnsafePointer<CChar>?
}
```

- 有真名表时跳过 `<redacted>`，每个符号只给一次；没有时照给、名字为 `nil`，函数表靠它得到函数起点。
- `order` 小于 `symbols.count` 时指 `LC_SYMTAB`，其余减去它之后指真名表。
- 真名表由 `CodeImage` 持有：函数表存的是指进 `.symbols` 映射的名字指针，镜像活着映射就在。

## 影响

### 源码兼容性（source compatibility）

纯新增。`SymbolTableRouting` 新增的要求有默认实现，MachOSwiftSection 现有的 routing 不用改。MachOKit 的 `is64BitEntryFormat(in:)` 签名不变，只改了 iOS 14 及更早 64 位缓存的答案。

### 下游影响

- 发布顺序：MachOKitExtensions（次版本）→ swift-disassembler、MachOSwiftSection → RuntimeViewer。MachOKit 的修复是独立的补丁版本，不挡别的库。
- **`.symbols` 不完整**：MachOKit 已发布的版本打开它会中止进程，本库在打开前自己核对，不靠 MachOKit 的修复。
- **输出会变**：真机缓存上，`swift-disassembler` 的函数清单、反汇编与引用多出名字；`swift-section` 的接口、`dump` 多出非公开成员与各种访问器，iOS 26.0 的 SwiftUI 接口由 64,834 行变为 113,178 行。ABI 基线的格式版本由 13 抬到 14，旧基线一律拒收、要重新生成：私有类型多了区分标记，旧基线与新版比同一个二进制会报成「破坏 ABI」。
- **内存与耗时**：真机缓存镜像的索引与 macOS 的一样大了，数字见实测结果。

### 文档与示例

各库 release note 写一句：读 iOS、watchOS 等真机缓存时，本地符号显示真名，前提是 `.symbols` 文件与缓存放在一起。

## 落地步骤

1. **MachOKit 按文件头判断条目格式**（已完成）—— 改动地图里 MachOKit 的两行
   - 依赖：无
   - 行为：
     - iOS 13、14 的 arm64e 缓存按 12 字节条目解析
     - iOS 15 起的 arm64e 与 watchOS 的 armv7k、arm64_32 缓存按 16 字节条目解析
     - 每份缓存的条目首尾相接，条数之和等于符号总数
     - `entry(for:in:)` 对 iOS 14.0 的 UIKitCore 答出的区间，其地址都落在 UIKitCore 的段里
     - 放不下文件头的文件打不开、抛错，不中止进程
   - 验收：先跑新测试看它在 iOS 14.0 上失败，修完 `swift test --filter DyldCacheLocalSymbolsEntryFormatTests` 退出码 0；没有挂载缓存卷的机器上测试跳过并说明原因
   - 证据：修前 5 个测试 10 处失败（iOS 13.0、14.0 与合成的 12 字节缓存），修后同一命令退出码 0、6 个全过。
     其余测试 86 个里 3 个失败，都是 `ArchiveFileTests` 找不到本机 Xcode 没有的 `libclang_rt.osx.a`，与改动无关
2. **MachOKitExtensions 新增目录、真名表与公开入口**（已完成）—— `UnmappedLocalSymbols/` 三个文件与测试夹具
   - 依赖：无
   - 行为：
     - iOS 26.0 QuartzCore 的 `unmappedLocalSymbols` 有 17,498 条，含 `0x183a45d18` 处的 `prepare_sublayer0`
     - 每个 `<redacted>` 地址都能在真名表里找到名字
     - iOS 14.0 从主文件读出真名
     - `.symbols` 不在、UUID 不符时答空集合
     - 普通文件、macOS 缓存的镜像答空集合，不触碰文件系统里的 `.symbols`
     - 条目的起点、条数或名字下标越界时跳过，不 trap
     - `.symbols` 被截断（0 字节、只剩文件头、只剩条目表）时答空集合，`hasUnmappedLocalSymbols` 为假
     - 别的文件拿这份缓存查依赖时，被截断的 `.symbols` 不影响打开
     - 遍历整个缓存的镜像，`.symbols` 只打开一次
   - 验收：`swift test --filter UnmappedLocalSymbolTests` 退出码 0，其中越界与 UUID 不符用合成文件，其余用真实缓存
   - 证据：`swift test --filter UnmappedLocalSymbolTests` 退出码 0，11 个测试全过；iOS 13.0、14.0、15.0、26.0 与 watchOS 26.6（32 位）的 libobjc 每个抹名地址都有真名
3. **`SymbolSweep` 用上真名**（已完成）—— `SymbolSweep`、`SymbolTableRouting`、`SymbolIndexStore` 与实现说明
   - 依赖：步骤 2
   - 行为：
     - iOS 26.0 QuartzCore 的 C++ 索引含非导出的 `CA::Render::Updater` 成员
     - 索引里没有名为 `<redacted>` 的符号
     - `.symbols` 缺席时，`closestSymbols` 在被抹的函数里答 `nil`
     - iOS 缓存镜像的 `hasLocalSymbols` 为真
     - macOS 27.2 的 AppKit 索引，行数、偏移与名字和改动前逐项相同
   - 验收：`swift test --filter 'RedactedSymbolSweepTests|DeviceCacheScopeTests|SymbolSweepTests|SymbolIndexStoreTests'` 退出码 0；用一次性的普查测试对 iOS 26.0 UIKitCore、macOS 27.2 AppKit 与 QuartzCore 改动前后各跑一次，记下行数、内存、耗时与内容摘要
   - 证据：上述测试修前 8 处失败，修后退出码 0。UIKitCore 由 3,922 行、6.0 MB、0.09 秒变为 252,657 行、30.2 MB、0.32 秒；
     AppKit、QuartzCore 的摘要前后相同（`b5b1ba74f8d17e2a`、`cb90d0268a8322e3`）。
     全套只有 `cacheSlotsMatchTheProcessForEveryDataPointerOfJavaScriptCore` 失败，`main` 上单跑同样失败
4. **swift-disassembler 用上真名**（已完成）—— 改动地图里 swift-disassembler 的各行
   - 依赖：步骤 2
   - 行为：
     - `functions` 在 iOS 26.0 的 QuartzCore 与 CoreBluetooth 上不再有「`.symbols` 里有名字却显示无名」的函数
     - `symbolicate 0x183a45d18` 答出 `prepare_sublayer0` 的真名（C++ 名照旧印修饰过的写法）
     - `disassemble --name` 能按非导出函数的名字找到它
     - 没有 `.symbols` 的同一份缓存，`functions` 的输出逐字节不变
     - 经间接符号表解析的桩，名字与改动前相同
     - macOS 27.2 缓存上 `functions` 与 `symbolicate` 的输出逐字节不变
   - 验收：改动前后各存一份 `functions --json`（iOS 26.0 两个镜像、macOS 27.2 的 QuartzCore）比较 → iOS 的无名数由 7,715 与 984 降到 0，macOS 那份 `cmp` 无差异；测试 `DeviceCacheLocalSymbolTests|DefinedSymbolIterationTests` 退出码 0
   - 证据：iOS 26.0 的无名函数 7,715 → 0（QuartzCore）、984 → 0（CoreBluetooth）；macOS 27.2 的 QuartzCore、CoreBluetooth、SwiftUI
     三份 `functions --json` `cmp` 无差异；没有 `.symbols` 的同一份缓存输出不变。整份 macOS 缓存的 `refs --symbol` 前后都约 1.5 秒 CPU。
     全部测试 target 退出码 0（1,535 个测试）
5. **MachOSwiftSection 接上**（已完成）—— `MachOThunkEnvironment`、`Package.swift` 与受影响的期望
   - 依赖：步骤 3
   - 行为：
     - iOS 26.0 的 `ObservationRegistrar.State.cancel(_:)`（私有成员）进 Swift 索引，且知道它没有导出
     - 镜像的 `hasLocalSwiftSymbols` 为真
     - `ownRuntimeSymbolNamesByAddress` 在 iOS 缓存上找得到本地的运行时辅助函数
     - macOS 27.2 的 `swift-section interface` 输出逐字节不变
     - 旧格式的 ABI 基线被拒收，不会误报
   - 验收：`swift-section interface` 对 iOS 26.0 与 macOS 27.2 的 SwiftUI、WidgetKit、Observation 改动前后各出一份 → macOS 无差异，iOS 的差异逐类说明；全套测试退出码 0
   - 证据：macOS 27.2 的三份接口 `cmp` 无差异。iOS 26.0：SwiftUI 64,834 → 113,178 行，3,671 个空壳声明有了内容，属性写法变准，没有少任何类型；
     Observation 138 → 198 行，多出非公开成员；WidgetKit 6,962 → 6,965 行，两个同名私有类型分开了。
     `swift test --skip IntegrationTests` 退出码 0（2,705 个测试）；抬格式版本后重跑 SwiftDiffing、SwiftSectionKit、SwiftSectionCommand 三组，退出码 0

C1. **检查点：两个命令行工具对同一个地址说同一个名字** —— 依赖：步骤 4、5
   - 验收：在 iOS 26.0、15.4、14.0 与 watchOS 26.6 上，各挑一个 Swift 镜像的 20 个非导出函数，`swift-section` 打印的成员地址、`swift-disassembler symbolicate` 的名字都与独立解析的 `.symbols` 内容一致
   - 证据：iOS 三份取 SwiftUI，两个工具各 20/20 一致。watchOS 26.6 的 SwiftUI 被 Apple 剥空（条目在、条数为 0），改取 WorkoutUI，
     `swift-section` 20/20；swift-disassembler 只读 arm64，不支持 arm64_32，未比

6. **RuntimeViewer 接上**（已完成）—— 改动地图里 RuntimeViewer 的各行
   - 依赖：步骤 3、5
   - 行为：
     - 文件引擎打开 iOS 26.0 缓存，QuartzCore 的 C++ 对象包含非导出的类与命名空间
     - 有与没有 `.symbols` 的同一份缓存，派生数据写进不同目录
     - 本机与 DriverKit 的派生数据目录名不变
   - 验收：RuntimeViewerCore 新测试用 `.file` 引擎列出 QuartzCore 的 C++ 对象并核对，两种构建配置下退出码 0；Tuist 或 Xcode 构建通过。要你看：在 App 里打开 iOS 26.0 缓存，QuartzCore 的 C++ 列表是否正常、打开速度能否接受
   - 证据：`DeviceCacheFileModeTests`、`FileDerivedDataIdentityTests` 等新测试退出码 0。RuntimeViewerCore 全套在两种构建配置下各有一批等待超时
     （同机多个会话在编译，负载 50–100），这些 suite 单独重跑全部通过。App 构建见「实测结果」；界面与打开速度：要你看

## 实测结果

**函数名**（`swift-disassembler functions`，iOS 26.0）

| 镜像 | 函数 | 无名，改动前 | 改动后 |
|---|---|---|---|
| QuartzCore | 11,587 | 7,715 | 0 |
| CoreBluetooth | 4,216 | 984 | 0 |

**C 与 C++ 符号索引**（release，一个镜像）

| 镜像 | 行数 | 索引内存 | 建索引 |
|---|---|---|---|
| iOS 26.0 UIKitCore，改动前 | 3,922 | 6.0 MB | 0.09 秒 |
| iOS 26.0 UIKitCore，改动后 | 252,657 | 30.2 MB | 0.32 秒 |
| macOS 27.2 AppKit，前后相同 | 151,406 | 17.6 MB | 0.18 秒 |

- iOS 26.0 SwiftUI 的完整接口由 14 秒变为 39 秒，行数由 64,834 变为 113,178；测时机器上有别的构建，只作量级参考。
- `swift-disassembler symbolicate` 一个地址：iOS 0.54 → 0.52 秒，macOS 0.44 → 0.43 秒。
- RuntimeViewer App（Debug，官方配置）用合并后的三个库编译通过，新代码在服务插件里。
- 没做：RuntimeViewer 界面上的查看与打开速度，留给用户看；watchOS 只验了 `swift-section`。

## 后续项

- **缺 `.symbols` 时提醒用户**：缓存写着有这个文件而旁边没有时，工具目前会静默地少名字。各工具提示的位置不同，等用起来再定。
- **把 `is64BitEntryFormat` 的修复提给上游 `p-x9/MachOKit`**：不影响本次交付。
- **真机进程内的镜像**：先核实沙盒里能不能读到 `.symbols`。

## 决策日志

| 日期 | 变更 | 说明 |
|------|------|------|
| 2026-12-22 | Created as Draft | 评估 doronz88/apple-symbols 时，发现我们的工具读真机缓存从不用 `.symbols` 里的真名；用户决定先补上这一处 |
| 2026-12-22 | 可选工序 | 用了带验收；没用独立方案对比与小实验 |
| 2026-12-22 | 不直接采用 apple-symbols | 它是 Python 库，做的事 MachOKit 已能做，缺的只是接入 |
| 2026-12-22 | 提案放在 MachOKitExtensions | 共用的查找与主要的符号索引都在这里，其余仓库只加索引行 |
| 2026-12-22 | 真名表单独成表，不并进 `LC_SYMTAB` | 间接符号表按下标引用 `LC_SYMTAB`，并进去会错位 |
| 2026-12-22 | 否掉在 MachOKit 的 `MachOFile.symbols` 里直接替换 | 会悄悄改变所有调用方的下标与条数，也让「镜像自己的符号表」不再是原样 |
| 2026-12-22 | iOS 14 及更早一起支持 | 只差 MachOKit 的条目格式修复，格式已在真实缓存上核对 |
| 2026-12-22 | 用户批准，开始实现 | 状态改为 Accepted；用带验收，主会话自己实现，不逐步交给 subagent |
| 2026-12-22 | 真名表只用一个类型 | 原定公开集合与 SPI 原始表两个类型；实现发现一个集合加两个 SPI 方法就能同时服务建索引与直接读内存，32 位缓存也不用另写 |
| 2026-12-22 | 打开 `.symbols` 前先核对它是否完整 | 被截断的文件会让 MachOKit 中止进程；只剩条目表的文件曾被当成「读得到真名」，RuntimeViewer 会把缺名字的结果存进有名字的目录 |
| 2026-12-22 | 抬 ABI 基线的格式版本 | 实测旧版与新版的 WidgetKit 基线互比，同一个二进制报成破坏 ABI；拒收旧基线是本项目遇到同类变化的惯例 |
| 2026-12-22 | 索引的缓存键不区分有没有 `.symbols` | 要同一进程读两份相同的缓存才会碰到，而改公开枚举会让已发布的下游编不过；记入已裁决清单 A5 |
| 2026-12-22 | 同一地址上有名字的符号优先于被抹名的 | iOS 26.0 的 GroupActivities 把一个导出函数先列成 `<redacted>`、又列了一次真名 |
| 2026-12-22 | 不经 MachOKit 解析条目与名字 | 它遇到坏数据会 trap、读名字不查越界；自己解析后也不再依赖 MachOKit 发新版 |
| 2026-12-23 | 实现完成，待用户看过后收尾 | 不另写使用指南：用法一句话，已写进各仓 README、插件 skill 与 Wiki；没有新术语 |
| 2026-12-23 | 本库部分落地，编号 0011 | 随 MachOKitExtensions 3.11.0 发布；swift-disassembler 的部分改用 3.11.0。MachOSwiftSection、RuntimeViewer 的部分还在各自的功能分支上，等用户看过界面再落地，所以状态仍是 In Progress |
