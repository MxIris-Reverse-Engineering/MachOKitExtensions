# MachOUnwindTables

读一个函数的 unwind 表：它的 language-specific data area（LSDA）在哪，以及 LSDA 列出的 call-site 记录——每段指令出异常时落到哪个 landing pad、那里做什么（catch 某个类型、catch all、cleanup、exception specification）。不认识任何一种语言：类型表项只给地址，名字由使用方补上。

- 来历：MachOSwiftSection 提案 `annotated-disassembly-exceptions-and-branch-sources`（注解反汇编标出异常范围、跳入来源与字符串结尾）第 1–3 步。对比 IDA 与 Hopper 时发现，只有 Hopper 标出了 try 范围，注解反汇编虽然解码了 landing pad，却说不出它从哪进来。
- 依赖：[MachOCodeReferences](MachOCodeReferences.md)（`CodeImageSet`、`CodeImage`、`CrossReferenceMemory`）与 MachOKit（节的列表）。不依赖 Capstone，只要异常表的使用方不必编它。
- 使用方：MachOSwiftSection 的 `AnnotatedDisassembly`（`CrossReferenceAnalyzer.disassembly(of:)` 把它转成公开的 `ExceptionRange`）。
- 接口都是 `@_spi(Internals) public`：`UnwindTableReader`、`LanguageSpecificDataAreaLocation`、`LanguageSpecificDataArea`、`CallSite`、`CallSiteAction`、`TypeTableEntry`、`UnwindTableError`。与 `MachOCodeReferences` 一样不承诺稳定。

## 查找：照 unwinder 的读法

`UnwindTableReader.languageSpecificDataAreaLocation(ofFunctionAt:inImageAt:)` 按函数起点找 LSDA，并说出自哪张表：

1. **镜像有 `__TEXT,__unwind_info`**（`CompactUnwindTable`）：先在 first-level index 与 second-level page（regular 或 compressed）里二分，找到起点所在范围的 compact encoding。
   - 编码是 DWARF 模式（`UNWIND_ARM64_MODE_DWARF`）：低 24 位是 `__eh_frame` 里 FDE 的偏移，LSDA 指针从 FDE 读（来源 `.frameDescriptionEntry`）。
   - 否则编码带 `UNWIND_HAS_LSDA` 时，在 LSDA index array 里按起点精确二分（来源 `.compactUnwind`）；不带这一位的不查——libunwind 的 `getInfoFromCompactEncodingSection` 就是这样。起点不是某个函数的开头就没有。
2. **镜像没有 `__unwind_info`**（`-Wl,-no_compact_unwind` 链接）：逐条走 `__eh_frame`，找范围起点等于函数起点的 FDE。

`__unwind_info` 里的函数偏移与 LSDA 偏移都从镜像的 Mach header 起算，cache 里的镜像也一样，换算用 `CodeImage.unslidAddress(atHeaderOffset:)`。节的字节经 `CrossReferenceMemory.bytes(at:length:)` 整节取出，先问 `isMapped`；每次调用都重新找节、在原地二分，不建按镜像的缓存。

**为什么 DWARF 模式的函数先看 FDE**：链接器会把 DWARF 模式、带 LSDA 的函数也列进 LSDA index（实测编码 `0x5300001c`，同时带 `UNWIND_HAS_LSDA`），但 libunwind 对 DWARF 模式的函数只读 FDE。Finder（macOS 27.2）里 594 个 FDE 有 416 个带 LSDA，可这 416 个函数都不是 DWARF 模式，LSDA index 也列着它们；真正 DWARF 模式的 178 个函数都挂在 `zR` 的 CIE 上，没有 LSDA。所以真实二进制里 FDE 这条路基本走不到，它的 LSDA 指针由 fixture 里两个汇编函数测。

## FDE 与 CIE（`FrameDescriptionEntryReader`）

FDE 指回它的 CIE，CIE 的 augmentation 字符串决定 FDE 的 augmentation data 里有什么：`z` 表示前面有长度，`P` 是 personality 指针（读过，不用），`L` 是 LSDA 指针的编码，`R` 是 FDE 自己地址的编码，`S`、`B`、`G` 不带数据；不认识的字母照 libunwind 的 `CFI_Parser::parseCIE` 当作不带数据、跳过。范围起点不等于函数起点的 FDE 不算这个函数的，答 `nil`。长度为 `0xffffffff` 时读 64 位长度。

## LSDA（`LanguageSpecificDataArea`）

Itanium C++ ABI 的 `.gcc_except_table` 格式：

- 头：LPStart 编码（`0xff` 省略时 landing pad 以函数起点为基准）、TType 编码与到类型表末尾的偏移、call-site 编码与 call-site 表长度。
- call-site 表：每条是范围起点、长度、landing pad（都相对函数起点，按 call-site 编码读，不做 pcrel 之类的换算）与 action（uleb128；0 是没有 action，否则是 action 表里的偏移加 1）。landing pad 为 0 的记录照样保留，`landingPad == nil`。
- action 表：每条是 type filter 与「下一条」的偏移（都是 sleb128，偏移从这个字段自己算起，0 结束）。filter 为正是 catch 类型表的第 filter 项，为 0 是 cleanup，为负是 exception specification。链长超过 256 当成环，报错。
- 类型表：项从表末尾往前数，第 1 项紧挨末尾。按 TType 编码读：值为 0 是空指针，即 catch all；`0x9b`（indirect | pcrel | sdata4）这类间接编码给的是存着类型信息地址的 GOT 槽（`TypeTableEntry.indirect`），直接编码给类型信息本身。

表里拼出的每个位置与地址都带溢出检查（`ByteCursor.position(_:advancedBy:)`、`addingReportingOverflow`）：回绕的范围、超出地址空间的偏移、超出的 64 位长度都是 `UnwindTableError`，不会 trap。宿主（RuntimeViewer、`swift-section`）读到畸形的表只少了异常范围，进程照常。

## 指针编码（`PointerEncoding`）

`DW_EH_PE_*`：低 4 位是格式（absptr、uleb128、udata2/4/8、sleb128、sdata2/4/8），接着 3 位是相对什么（只认绝对、pcrel、funcrel），最高位是 indirect，`0xff` 是省略。值为 0 时任何编码都读成空指针，不再加基准。别的格式与相对方式抛 `unsupportedPointerEncoding`。

## 不认识任何一种语言

与 `MachOCodeReferences`、`MachODisassembly` 守同一套源码规则：`SourceScanTests` 把 `Sources/Analysis/MachOUnwindTables` 列进扫描的模块（至少 4 个文件），`theScansReadTheUnwindTables` 确认扫描读到了 `UnwindTableReader.swift` 与 `CompactUnwindTable.swift`。personality 例程不读，类型名（`_OBJC_EHTYPE_$_NSException`、`__ZTISt13runtime_error`）由使用方从地址符号化出来。

## 测试

`MachOUnwindTablesTests`：

- `UnwindTablesFixture`：clang++ `-O1` 编的 C++ 库（catch 一个类型、catch all、只有析构的 cleanup、两个 catch 的链、共用一个 landing pad 的两条记录、没有 LSDA 的函数），加两个汇编函数，各带一条 compact unwind 表达不了的 `.cfi_escape 0x2e, 0x00`，链接器因此给它们 DWARF 模式的编码。arm64 上 clang 不会主动写 `__eh_frame`，`-femit-dwarf-unwind=always` 也不行（2026-12-14 实测），所以只能这样造 DWARF 模式的函数。另一份同样的库用 `-Wl,-no_compact_unwind` 链接，测没有 `__unwind_info` 时的逐条查找。
- `CompactUnwindTests`、`FrameDescriptionEntryTests`、`LanguageSpecificDataAreaTests`：上面各种形状，以及手造的 LSDA 字节（pcrel 与 indirect 的类型表项、action 链的偏移、没有 action 或 landing pad 的记录、越界、不认识的编码、回绕的范围、超出地址空间的偏移与 type filter、9 字节的 SLEB128）；打补丁的副本（把 `zPLRS` 改成没人认识的 `zPLRX`、把第一个条目的长度改成超出地址空间）。`UnwindTablesFixture` 另有第三个汇编函数 `_dwarfDescribedSignalFrame`，带 `.cfi_signal_frame`，CIE 是 `zPLRS`。
- `UnwindTableAgreementTests`（本机 Finder 的 arm64e slice）：每个函数起点查到的 LSDA 与 `llvm-objdump --unwind-info` 的 17,774 条 LSDA descriptor 逐条相同、不多不少；594 个 FDE 里带 `LSDA Address` 的 416 个都查到同一地址，其余读 FDE 不出错。
- `ArchivedAppKitDataAreaTests`（有 `/Volumes/DyldSharedCaches/macOS/27.2/` 时跑）：`+[NSColor disabledControlTextColor]` 的七条 call-site 记录与手工解码、Hopper 的 try / catch 注释逐条相同；AppKit 全部带 LSDA 的函数都解析成功。
