# 0010 - 节内 Chained Fixups、通用高半区掩码与跨段相对偏移解析（跨仓：MachOKit、MachOKitExtensions）

- **状态**: Implemented
- **作者**: JH
- **创建日期**: 2026-12-21
- **最后更新**: 2026-12-22
- **所属愿景**: 无
- **关联提案**: [0009](0009-kernelcache-and-non-rtti-cplusplus-classes.md)（前置基线：高位内核地址、按段 `fileoff` 解析 chained fixups 与 `seg_info_offset == 0` 跳过）
- **实现分支 / PR**: `feature/section-chained-fixups-and-cross-segment-relative-offsets`（已合入 `MachOKit` `0.55.105` 与 `MachOKitExtensions` `3.10.0`）
- **配套文档**: [ReadingContextAbstraction.md](../Internal/ReadingContextAbstraction.md)（已同批同步跨段 BSS 相对偏移规则）与 `MachOKit` DocC `RebasesBindsAndChainedFixups.md`
- **网页版**: `0010-section-chained-fixups-and-cross-segment-relative-offsets.html`

## 摘要

补齐三处标准 Mach-O 离线解析缺口：在 `MachOKit` 中支持从 `(__TEXT, __chain_fixups)` 节读取标准 `dyld_chained_fixups_header` 载荷，并泛化高半区内核地址规范掩码以覆盖任意前导 1 位宽（含 22-bit `0xfffffc0000000000`）；在 `MachOKitExtensions` 中修正 `MachOContext.advanceAddress(_:by:)` 在文件模式下跨越 zerofill BSS 空洞进入后续段时的偏移错位。全部改动属于通用 Mach-O 规范修复，纯源码新增/修正、不引入任何专有容器格式。

## 动机

在解析静态链接或固件类 arm64e Mach-O 二进制（如独立系统服务镜像、预加载微内核镜像）时，当前工具链在三处失效：

1. **节内 Chained Fixups 被忽略，导致间接引用大面积失败**：部分不经常规 dyld 加载的 Mach-O 可执行文件使用标准 `dyld_chained_fixups_header`（指针格式为常规 `DYLD_CHAINED_PTR_ARM64E_USERLAND24`），但链接器将其写入 `(__TEXT, __chain_fixups)` 节而非 `__LINKEDIT` 中的 `LC_DYLD_CHAINED_FIXUPS`。`MachOFile.dyldChainedFixups`（`MachOKit/Sources/MachOKit/MachOFile.swift:540-553`）仅查 `loadCommands.dyldChainedFixups`，返回 `nil` 后所有经 `__DATA` 指针槽的间接符号引用（`0x02`）读到未解 rebase 的 PAC（Pointer Authentication Code，指针认证码）编码值，触发大量 `DemanglingError` 与 `FileIOError`。
2. **文件模式跨 BSS 空洞的相对指针偏移错位**：部分二进制在含 zerofill BSS（`vmsize > filesize`）的 `__DATA` 段之后紧跟其他文件映射段（如 `__PDATA`，两者 `vmaddr - fileoff` 差值等于 BSS 空洞大小）。链接器在 Swift/ObjC 元数据里写入的 32 位相对偏移是虚拟内存差值，而 `MachOContext.advanceAddress(_:by:)`（`MachOKitExtensions/Sources/Reading/MachOReading/ReadingContext/MachOContext.swift:65-67`）直接执行 `offset + delta`，导致跨空洞引用越界或落入 `__LINKEDIT`。
3. **高半区 PAC 剥离掩码仅硬编码两种位宽**：`MachORepresentable.highHalfCanonicalMask`（`MachOKit` 分支 `Sources/MachOKit/Protocol/MachORepresentable.swift:1045-1058`）仅区分 17-bit（`0xFFFF_8000_0000_0000`）与 25-bit（`0xFFFF_FF80_0000_0000`）。面对 22-bit 高半区布局（`T1SZ = 22`，基址 `0xFFFF_FC00_0000_0000`）的预加载内核镜像，会被回退为 17-bit 掩码，无法完整还原 bits 42…46。

## 前期调研

### 现状代码怎么走的

- **`MachOKit`**（基线 `feature/kernelcache-and-non-rtti-cplusplus-classes` `5d5a71c`）：
  - `Sources/MachOKit/MachOFile.swift:540-553`：`dyldChainedFixups` 仅检查 `loadCommands.dyldChainedFixups`，并经 `_fileSliceForLinkEditData(offset:length:)` 切片（该方法在 `MachOFile.swift:796-808` 强制要求区间落在 `__LINKEDIT` 的 `fileRange` 内）。
  - `Sources/MachOKit/MachOImage.swift:652-667`：`MachOImage.dyldChainedFixups` 同样仅查 `loadCommands.dyldChainedFixups`。
  - `Sources/MachOKit/MachOFile+DyldChainedFixups.swift:72-81` 与 commit `fa758db`：已修妥 `seg_info_offset == 0` 跳过以及按段 `fileoff` 定位 chained fixup 槽位，可直接复用于节内载荷。
  - `Sources/MachOKit/Protocol/MachORepresentable.swift:1045-1076`：`highHalfCanonicalMask` 仅硬编码 `0xFFFF_FF80_0000_0000` 与 `0xFFFF_8000_0000_0000` 两个常量。
- **`MachOKitExtensions`**（本地 `main` `7d0de6b`）：
  - `Sources/Reading/MachOReading/ReadingContext/MachOContext.swift:65-67`：`advanceAddress(_ offset: Int, by delta: Int) -> Int` 恒返回 `offset + delta`。
  - `Sources/Reading/MachOPointers/Protocol/RelativePointerProtocol.swift:26-28`：`resolveDirectAddress(at:in:)` 统一走 `context.advanceAddress(address, by: .init(relativeOffset))`；`MachOSwiftSection` 的 `SymbolicDemangler.swift:465-516` 全部通过 `RelativeDirectPointer` 与 `RelativeIndirectSymbolOrElementPointer` 间接调用它，因此修正集中在 `MachOContext` 一处，无需修改 `MachOSwiftSection`。

### 验证过什么（含小实验）

- **小实验 1：将 `(__TEXT, __chain_fixups)` 接入 `LC_DYLD_CHAINED_FIXUPS` 的真实恢复率** —— 做法：在两个真实 arm64e 固件可执行文件副本（样本 A 含 1,232 个 Swift 类型、14,049 个 `__DATA` fixup 槽；样本 B 含 5,657 个 Swift 类型、67,104 个 `__DATA` 槽与 2,117 个 `__PDATA` 槽，且 `__DATA` 后存在 `0x28000` BSS 空洞）中把 `(__TEXT, __chain_fixups)` 载荷注入 `__LINKEDIT` 并补 `LC_DYLD_CHAINED_FIXUPS`，用 `swift-section dump` 做前后对比；结论：样本 A 报错从 **1,046 条降至 0 条（100% 归零）**、有效输出 6,196 → 16,377 行；样本 B 报错从 **4,005 条降至 45 条（消除 98.9%）**、输出 25,337 → 55,745 行；证据：`/tmp/spikes/exclave-validation-2` 内联探针 → `[roottask] lines=16377 errors=0`，`[sharedcache] lines=55745 errors=45`（只读实验，未建仓库分支）。
- **小实验 2：定位样本 B 残余 45 条报错的精确成因** —— 做法：解析样本 B 中报错类型的 `__swift5_types` 与 `0x02` indirect symbolic reference 原始字节并追踪其目标地址；结论：全部 45 条均指向 `__DATA` 后方的 `__PDATA`（`vmaddr = 0x9258000`、`fileoff = 0x1234000`，相对 `__TEXT` 偏移差 `0x28000`），因 `MachOContext.advanceAddress` 在文件偏移上直接加虚拟偏移而越界落入 `__LINKEDIT`；同时证实 `SymbolOrElementPointer` 消费 `resolveRebase(fileOffset:)` 返回的相对偏移时行为已正确（样本 A `vmaddr = 0xc0000000` 零报错）；证据：`/tmp/spikes/exclave-debug-cf` 内联探针 → `0x02 ref -> vm=0x925c698 (__PDATA foff=0x1238698) raw_ptr=0x802dae8601007e48 in_chain_fixups=True`（只读实验，未建仓库分支）。

## 提议方案

按两仓库职责各自收口，保持跨平台（Linux/Darwin）与零外部专有术语：

1. **`MachOKit` — 节内 Chained Fixups 回退**：
   - `MachOFile.dyldChainedFixups` 优先读取 `loadCommands.dyldChainedFixups`；若不存在，遍历 64 位与 32 位 `__TEXT` 段查找名为 `__chain_fixups` 且大小 ≥ `dyld_chained_fixups_header` 长度的节，按 `headerStartOffset + section.offset`（校验不越过 `fileHandle.size` 且无溢出）直接构造 `FileSlice` 返回 `DyldChainedFixups`。对来自 dyld shared cache 的镜像不触发该回退（共享缓存使用 slide info 而非 chained fixups）。
   - `MachOImage.dyldChainedFixups` 同步对齐：缺失 `LC_DYLD_CHAINED_FIXUPS` 时仅在非缓存、非 fileset 且 `textSegment.unsignedFileOffset == 0` 的镜像上查找 `(__TEXT, __chain_fixups)`，按 `UInt(bitPattern: ptr)` 叠加无符号段内偏移（`section.unsignedAddress - textSegment.unsignedVirtualMemoryAddress`，要求位于 `headerSize + header.layout.sizeofcmds` 之后且落在 `__TEXT` 文件映射虚拟区间内）构造 `DyldChainedFixups`，避开高半区 `vmaddrSlide` 强转 trap 与非零 `fileoff` 误指内存。
2. **`MachOKit` 与 `MachOKitExtensions` — 通用高半区规范掩码**：
   - 将 `MachORepresentable.highHalfCanonicalMask` 与 `MachORepresentableWithCache.highHalfCanonicalMask` 同步改为按最低高半区段（`vmaddr >= 0xFFFF_0000_0000_0000`）的前导 1 位宽 `leadingOneBitCount` 推导规范掩码：
     - `leadingOneBitCount >= 25`（iOS 内核 `0xFFFF_FFF0...` 与 x86_64 内核 `0xFFFF_FF80...`）→ `0xFFFF_FF80_0000_0000`（25-bit）；
     - `leadingOneBitCount == 23`（macOS `ARM_LARGE_MEMORY` 内核与 fileset kext `0xFFFF_FE00...`，`T1SZ_BOOT == 17`）→ `0xFFFF_8000_0000_0000`（17-bit）；
     - 其余 `16...24`（含 22-bit `0xFFFF_FC00...`、16-bit `0xFFFF_0000...`、24-bit `0xFFFF_FF00...`）→ `~UInt64(0) << (64 - max(leadingOneBitCount, 16))`。
   - 保持 `(minimumHighAddress | mask) == minimumHighAddress` 不变式，不破坏 macOS 17-bit 与 iOS 25-bit 内核行为，且消除 `MachORepresentableWithCache` 对 `MachOKit` 实现的遮蔽。
3. **`MachOKitExtensions` — `MachOContext` 跨段相对偏移换算**：
   - 仅当 `MachOContext` 包装的是离线文件（`machO.asMachOFile != nil` 且不在 dyld shared cache 中——共享缓存内部 `MachOContext` 使用的是缓存内虚拟偏移而非裸文件偏移，内存 `MachOImage` 天然按虚拟地址排布）时，`advanceAddress(_ offset: Int, by delta: Int)` 先通过镜像级缓存的段区间表检查 `offset` 所属段：
     - **同段快路径**：若 `offset + delta` 仍落在该段的文件范围内（覆盖 99%+ 常规相对指针，如 `__TEXT` 内部引用），直接返回 `offset + delta`，零额外查表。
     - **跨段虚拟换算路径**：若落出源段范围，计算 `sourceVMAddress = segment.vmaddr + (offset - segment.fileOffset)`、`targetVMAddress = sourceVMAddress + delta`，再在已缓存段表中查找包含 `targetVMAddress` 且落在其文件数据区间内的目标段，返回 `targetSegment.fileOffset + (targetVMAddress - targetSegment.vmaddr)`；若目标落在零填充 BSS 或未映射区，退回 `offset + delta` 让后续读取自然按原语义报错。
   - 段映射表以轻量的排序值数组缓存在 `MachOFile.cached` 存储中（随既有镜像缓存生命周期共享），单次查找 O(segments)（通常 3–6 个段，纳秒级）。

### 非目标

- **解析 `__TEXT,__thread_starts`（旧式 threaded rebase 节）**：本次实测目标二进制的 `__thread_starts` 大小均为 0，仅使用 `__chain_fixups`；如有旧格式需求另立提案。
- **放开 `MH_PRELOAD` 在 `_fileSliceForLinkEditData` 的无 `__LINKEDIT` 读取**：实测发布版 `MH_PRELOAD` 预加载微内核的 `LC_SYMTAB` 槽位全部为零且未随包分发符号表，盲目放行无实际收益且增加越界风险。
- **修改 `MachOSwiftSection` 或 `swift-demangling`**：小实验已证明两处通用修复即可让间接引用在既有 Swift 解析链路上正确解出，无需触动上层。

## 改动地图

| 文件 / 类型 | 动作 | 改什么 | 为什么 | 步骤 |
|---|---|---|---|---|
| `MachOKit/Sources/MachOKit/MachOFile.swift` · `MachOFile.dyldChainedFixups` | 修改 | 缺失 `LC_DYLD_CHAINED_FIXUPS` 时，在非缓存文件上回退读取 `(__TEXT, __chain_fixups)` 节 | 让不含 `LC_DYLD_CHAINED_FIXUPS` 的可执行文件暴露标准 chained fixups | 1 |
| `MachOKit/Sources/MachOKit/MachOImage.swift` · `MachOImage.dyldChainedFixups` | 修改 | 与 `MachOFile` 对齐，内存路径回退查找 `(__TEXT, __chain_fixups)` | 遵守 MachOKit 规则：保持文件与内存路径语义一致 | 1 |
| `MachOKit/Sources/MachOKit/Protocol/MachORepresentable.swift` · `highHalfCanonicalMask` | 修改 | 按高半区最小段地址动态推导规范前导 1 掩码，覆盖 22-bit 等任意 `T1SZ` | 修复 `0xFFFF_FC00_0000_0000` 等高半区镜像的 PAC 位还原不完整 | 2 |
| `MachOKit/Tests/MachOKitTests/SectionChainedFixupsTests.swift` | 新增 | 合成 Mach-O 单元测试：节内 `(__TEXT, __chain_fixups)`、`ARM64E_USERLAND24` 解码、无 `LC_DYLD_CHAINED_FIXUPS` 边界、22-bit 高半区掩码 | 按 MachOKit 验证策略用合成夹具锁定行为，不依赖本机系统路径 | 1–2 |
| `MachOKit/Sources/MachOKit/Documentation.docc/RebasesBindsAndChainedFixups.md` | 修改 | 补充无 `LC_DYLD_CHAINED_FIXUPS` 时对 `(__TEXT, __chain_fixups)` 节的回退说明 | 保持公开 DocC 与实现一致 | 1 |
| `MachOKitExtensions/Sources/Core/MachOKitExtensions/Cached/MachOCacheStorage.swift` · `MachOCacheStorage` | 修改 | 新增 `CacheSlot<[SegmentFileMapping]>` 缓存槽，随镜像生命周期线程安全复用 | 避免每次相对指针解析重扫 load commands | 3 |
| `MachOKitExtensions/Sources/Core/MachOKitExtensions/Cached/SegmentFileMapping.swift` · `SegmentFileMapping` & `MachOFile.advanceFileOffset(_:byVirtualDelta:)` | 新增 | 紧凑段 `(virtualAddressStart, virtualMemorySize, fileOffsetStart, fileOffsetEnd)` 映射表与 `package` 级溢出安全换算辅助 | 支持 64/32 位段、跳过 zerofill 段、正负偏移无符号溢出保护 | 3 |
| `MachOKitExtensions/Sources/Core/MachOKitExtensions/MachORepresentableWithCache+.swift` · `highHalfCanonicalMask` | 修改 | 与 `MachOKit` 对齐 `highHalfCanonicalMask` 推导规则（22-bit / 17-bit / 25-bit / 16...24-bit），避免在 `MachORepresentableWithCache` 上遮蔽 `MachOKit` 的 22-bit 掩码 | 防止上层经 `MachORepresentableWithCache` 调用 `stripPointerTags(of:)` 时回退为 17-bit | 3 |
| `MachOKitExtensions/Sources/Reading/MachOReading/ReadingContext/MachOContext.swift` · `MachOContext.advanceAddress(_:by:)` | 修改 | 文件模式非缓存镜像跨段相对偏移先经虚拟地址空间再映回目标段文件偏移 | 消除跨 `__DATA` BSS 空洞进入后续段时的相对指针错位 | 3 |
| `MachOKitExtensions/Tests/MachOReadingTests/CrossSegmentRelativePointerTests.swift` | 新增 | 合成含 `__TEXT` / `__DATA`(带 BSS 空洞) / `__PDATA` 三段 Mach-O 测试相对直接与间接指针解析、dyld cache/fileset 路径及 22-bit 高半区掩码 | 锁定跨 BSS 空洞语义、同段快路径与高半区掩码回归 | 3 |
| `MachOKitExtensions/Documentations/Internal/ReadingContextAbstraction.md` | 修改 | 补充文件模式下 `MachOContext.advanceAddress(_:by:)` 跨段 BSS 换算与缓存段映射说明 | 同步维护者内部实现说明 | 3 |

## 架构图

### 1. 两仓库改动点与调用链

```text
MachOSwiftSection / SymbolicDemangler (unchanged)
  │  RelativeIndirectSymbolOrElementPointer.resolve(at:in:)
  │
  ▼
MachOKitExtensions / MachOReading
  ├─ [~] MachOContext.advanceAddress(_:by:)
  │        ├─ same segment fast path: offset + delta
  │        └─ [+] cross-segment path (file-backed, non-cache):
  │               fileOffset -> sourceVM -> (+ delta) -> targetVM -> targetFileOffset
  └─ SymbolOrElementPointer.resolve(at:in:)
       └─ MachOFile.resolveRebase(fileOffset:)
            │
            ▼
MachOKit
  ├─ [~] MachOFile.dyldChainedFixups (+ MachOImage.dyldChainedFixups)
  │        ├─ primary:  loadCommands.dyldChainedFixups (in __LINKEDIT)
  │        └─ [+] fallback: (__TEXT, __chain_fixups) section slice
  └─ [~] MachORepresentable.highHalfCanonicalMask
           └─ [+] dynamic leading-ones mask from min high-half segment vmaddr
```

### 2. 跨 BSS 空洞相对偏移解析流

```text
Virtual Memory Layout:
  __TEXT   [0x07FFC000 .. 0x090F0000)   file [0x00000000 .. 0x010F4000)   vm-file = 0x7FFC000
  __DATA   [0x090F0000 .. 0x09258000)   file [0x010F4000 .. 0x01234000)   BSS gap = 0x28000
  __PDATA  [0x09258000 .. 0x0926C000)   file [0x01234000 .. 0x01240000)   vm-file = 0x8024000 (+0x28000)

Relative Pointer in __TEXT (at fileoff F, signed delta D):
  sourceVM = 0x7FFC000 + F
  targetVM = sourceVM + D  ──▶ lands in __PDATA [0x09258000 .. 0x0926C000)
  old: F + D = 0x125C698 (overshoots by 0x28000 into __LINKEDIT!)
  new: targetFileOff = 0x01234000 + (targetVM - 0x09258000) = 0x01238698 ──▶ valid fixup slot
```

## 界面原型图

无：本提案仅涉及底层二进制解析库，无任何用户界面。

## 详细设计

### 1. `MachOKit`：`(__TEXT, __chain_fixups)` 节回退

```swift
// MachOKit/Sources/MachOKit/MachOFile.swift
extension MachOFile {
    public var dyldChainedFixups: DyldChainedFixups? {
        if let info = loadCommands.dyldChainedFixups {
            guard let fileSlice = _fileSliceForLinkEditData(
                offset: numericCast(info.dataoff),
                length: numericCast(info.datasize)
            ) else { return nil }
            return .init(fileSlice: fileSlice, isSwapped: isSwapped)
        }
        return _sectionChainedFixups()
    }

    private func _sectionChainedFixups() -> DyldChainedFixups? {
        guard !isLoadedFromDyldCache,
              !header.isInDyldCache,
              !isLoadedFromFileset,
              header.fileType != .fileset else {
            return nil
        }
        // Lookup (__TEXT, __chain_fixups) on text64 (64-bit) or text (32-bit), then validate:
        // - not a zerofill section (S_ZEROFILL / S_GB_ZEROFILL / S_THREAD_LOCAL_ZEROFILL)
        // - section.unsignedOffset >= UInt64(headerSize) + UInt64(header.layout.sizeofcmds)
        // - section.unsignedSize >= UInt64(DyldChainedFixupsHeader.layoutSize)
        // - [sectionOffset, sectionOffset + sectionSize) inside textSegment.fileRange (overflow-checked)
        // - headerStartOffset + sectionFileOffset + byteCount within fileHandle.size
    }
}
```

`MachOImage.dyldChainedFixups` 采用对称回退：缺失 `LC_DYLD_CHAINED_FIXUPS` 时，仅在 `!header.isInDyldCache`、`header.fileType != .fileset` 且 `textSegment.unsignedFileOffset == 0` 的镜像上查找 `(__TEXT, __chain_fixups)`，校验非 zerofill、尺寸不小于 `DyldChainedFixupsHeader.layoutSize`、虚拟区间落在 `textSegment.virtualMemoryRange` 与 `fileBackedVirtualMemoryRange` 内、段内无符号偏移 `>= UInt64(headerSize) + UInt64(header.layout.sizeofcmds)`，最终以 `UInt(bitPattern: ptr) + offsetInSegment`（含溢出检查）构造 `DyldChainedFixups`；当 `__TEXT.fileoff != 0` 时明确返回 `nil` 而不静默指向前置段内存。

### 2. `MachOKit` 与 `MachOKitExtensions`：泛化 `highHalfCanonicalMask`

```swift
// MachOKit/Sources/MachOKit/Protocol/MachORepresentable.swift
// & MachOKitExtensions/Sources/Core/MachOKitExtensions/MachORepresentableWithCache+.swift
private var highHalfCanonicalMask: UInt64? {
    guard is64Bit else { return nil }
    var minimumHighAddress: UInt64?
    for segment in segments64 {
        let vmaddr = segment.unsignedVirtualMemoryAddress
        guard vmaddr >= 0xFFFF_0000_0000_0000 else { continue }
        minimumHighAddress = min(minimumHighAddress ?? vmaddr, vmaddr)
    }
    guard let minimumHighAddress else {
        return header.fileType == .fileset ? 0xFFFF_8000_0000_0000 : nil
    }
    let leadingOneBitCount = (~minimumHighAddress).leadingZeroBitCount
    if leadingOneBitCount >= 25 {
        return 0xFFFF_FF80_0000_0000
    }
    if leadingOneBitCount == 23 {
        return 0xFFFF_8000_0000_0000
    }
    let prefixBitCount = max(leadingOneBitCount, 16)
    return ~UInt64(0) << (64 - prefixBitCount)
}
```

边界核对：
- `>= 0xFFFF_FF80_0000_0000`（含 iOS 内核 `0xFFFF_FFF0_...` 与 x86_64 内核）：`leadingOneBitCount >= 25` → `0xFFFF_FF80_0000_0000`（25-bit）；
- `0xFFFF_FE00_0000_0000 ..< 0xFFFF_FF00_0000_0000`（macOS `ARM_LARGE_MEMORY` 内核与 fileset kext，`T1SZ_BOOT == 17`）：`leadingOneBitCount == 23` → `0xFFFF_8000_0000_0000`（17-bit）；
- `0xFFFF_FC00_0000_0000`（`T1SZ == 22`）：`leadingOneBitCount == 22` → `0xFFFF_FC00_0000_0000`（22-bit）；
- `0xFFFF_0000_...` / `0xFFFF_FF00_...` 等其余高半区布局：`max(leadingOneBitCount, 16)` 守住 `(minimumHighAddress | mask) == minimumHighAddress` 不变式。

### 3. `MachOKitExtensions`：`MachOContext.advanceAddress(_:by:)` 跨段换算

```swift
// MachOKitExtensions/Sources/Core/MachOKitExtensions/Cached/SegmentFileMapping.swift
internal struct SegmentFileMapping: Sendable {
    let virtualAddressStart: UInt64
    let virtualMemorySize: UInt64
    let fileOffsetStart: Int
    let fileOffsetEnd: Int
}

extension MachOFile {
    // SegmentFileMapping.collectSegmentFileMappings skips fileSize == 0 / virtualMemorySize == 0
    // segments, clamps file range to min(fileSize, virtualMemorySize), guards UInt64.max wrap,
    // and sorts by fileOffsetStart.
    package func advanceFileOffset(_ fileOffset: Int, byVirtualDelta delta: Int) -> Int {
        guard !isLoadedFromDyldCache, !isLoadedFromFileset else {
            return fileOffset + delta
        }
        let mappings = cached.segmentFileMappings
        guard let source = mappings.first(where: { $0.contains(fileOffset: fileOffset) }) else {
            return fileOffset &+ delta
        }
        let (directTarget, directOverflow) = fileOffset.addingReportingOverflow(delta)
        if !directOverflow, source.contains(fileOffset: directTarget) {
            return directTarget
        }
        let sourceVirtualAddress = source.virtualAddressStart &+ UInt64(fileOffset - source.fileOffsetStart)
        let (targetVirtualAddress, virtualOverflow): (UInt64, Bool) = if delta >= 0 {
            sourceVirtualAddress.addingReportingOverflow(UInt64(delta))
        } else {
            sourceVirtualAddress.subtractingReportingOverflow(UInt64(delta.magnitude))
        }
        guard !virtualOverflow else {
            return directTarget
        }
        guard let target = mappings.first(where: { $0.contains(virtualAddress: targetVirtualAddress) }) else {
            return directTarget
        }
        let offsetInTarget = targetVirtualAddress - target.virtualAddressStart
        guard offsetInTarget < UInt64(target.fileOffsetEnd - target.fileOffsetStart) else {
            return directTarget
        }
        return target.fileOffsetStart + Int(offsetInTarget)
    }
}

// MachOKitExtensions/Sources/Reading/MachOReading/ReadingContext/MachOContext.swift
public func advanceAddress(_ offset: Int, by delta: Int) -> Int {
    if let machOFile = machO.asMachOFile {
        return machOFile.advanceFileOffset(offset, byVirtualDelta: delta)
    }
    return offset + delta
}
```

## 影响

### 源码兼容性（source compatibility）

纯新增与内部解析修正 —— 不破坏任何现有公开签名或调用点。

### 下游影响

- `MachOKit`：无破坏，所有消费 `MachOFile.dyldChainedFixups` 与 `stripPointerTags(of:)` 的调用方自动受益。
- `MachOKitExtensions`：`MachOReading` 的 `MachOContext` 修正直接惠及 `MachOSwiftSection`、`MachOObjCSection`、`swift-section`、`swift-disassembler` 与 `RuntimeViewer`。
- 发版协调：需等 `MachOKit` 的 `feature/kernelcache-and-non-rtti-cplusplus-classes` 合入 `next` 后叠加本提案并打 tag；`MachOKitExtensions` 随后跟进发下一个 patch/minor 版本。

## 落地步骤

1. **[已完成] `MachOKit` 支持 `(__TEXT, __chain_fixups)` 节回退** —— 改动地图第 1、2、4、5 行
   - 依赖：前置分支 `feature/kernelcache-and-non-rtti-cplusplus-classes` 合入 `MachOKit` `next`
   - 行为：`MachOFile.dyldChainedFixups` 与 `MachOImage.dyldChainedFixups` 在无 `LC_DYLD_CHAINED_FIXUPS` 时返回 `(__TEXT, __chain_fixups)` 的 `DyldChainedFixups`，不越界且不干扰共享缓存或 `MH_FILESET` 镜像
   - 验收：`queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/<agent>/SwiftPM/MachOKit --filter SectionChainedFixupsTests` → 退出码 0，合成 `ARM64E_USERLAND24` 节内 fixup 解码用例全通过
   - 证据：Ultra 运行 `queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKit --filter SectionChainedFixupsTests` → 退出码 0，`Executed 8 tests, with 0 failures`（覆盖 `MachOFile`/`MachOImage` `ARM64E_USERLAND24`、fat slice、高半区、32-bit、优先主路径、load commands 区间与非零 `__TEXT.fileoff` 守卫及高半区掩码）。

2. **[已完成] `MachOKit` 泛化 `highHalfCanonicalMask`** —— 改动地图第 3、4 行
   - 依赖：步骤 1
   - 行为：`stripPointerTags(of:)` 对 `0xFFFF_FC00_0000_0000`（22-bit）高半区段还原 bits 42…63，同时保持 macOS 17-bit 与 iOS 25-bit 内核行为不变
   - 验收：`queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/<agent>/SwiftPM/MachOKit --filter 'FilesetMachOTests|SectionChainedFixupsTests'` → 退出码 0，原有 17/25-bit 与新增 22-bit 用例全部通过
   - 证据：Ultra 运行 `queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKit --filter 'FilesetMachOTests|SectionChainedFixupsTests'` → 退出码 0，`Executed 14 tests, with 1 test skipped and 0 failures`（`FilesetMachOTests` 6 项含 1 项 opt-in 跳过、`SectionChainedFixupsTests` 8 项全通过）。

3. **[已完成] `MachOKitExtensions` 修正 `MachOContext.advanceAddress` 跨段 BSS 偏移并同步 `highHalfCanonicalMask`** —— 改动地图第 6、7、8、9、10、11 行
   - 依赖：步骤 2
   - 行为：文件模式下跨 `__DATA` BSS 空洞进入后续段的相对直接/间接指针准确解析到目标文件偏移；同段指针与 dyld shared cache 镜像行为不变；`MachORepresentableWithCache.stripPointerTags(of:)` 同步支持 22-bit 高半区掩码不遮蔽 `MachOKit`
   - 验收：`queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/<agent>/SwiftPM/MachOKitExtensions --filter CrossSegmentRelativePointerTests` → 退出码 0，跨 BSS 空洞用例、同段快路径与 22-bit 掩码用例全通过
   - 证据：Ultra 对着 `MachOKit-SectionChainedFixups` 运行 `queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKitExtensions --filter 'CrossSegmentRelativePointerTests|ReaderKindCastScanTests|FileMappingTests'` → 退出码 0，`Test run with 19 tests in 3 suites passed`（其中 `CrossSegmentRelativePointerTests` 13/13 全绿，覆盖正负跨 BSS、fat slice、32-bit、高半区、wrapper 与 22-bit 掩码）。

C1. **[已完成] 检查点：真实固件双样本零报错端到端验证** —— 依赖：步骤 1、2、3
   - 验收：在本地依赖模式下对真实解包的 `roottask` 与 `sharedcache`（含 `(__TEXT, __chain_fixups)` 与 `__DATA` BSS → `__PDATA` 布局）运行 `MachOSwiftSection` 完整类型 dump → 两个样本的 `DemanglingError` 与 `FileIOError` 均为 **0**（对比基线 1,046 与 4,005），且 `MachOKitExtensions` 全套回归测试通过
   - 证据：Ultra 以新分支编辑依赖编译 `swift-section` 并 dump 真实未打补丁样本 → 退出码均 0：`t8150`（Type 3）`roottask` 16,377 行 / `sharedcache` 72,317 行、`t8140`（Type 4）`roottask` 17,880 行 / `sharedcache` 83,808 行，四样本 `DemanglingError = 0`、`FileIOError = 0`、`stderr = 0`；`MachOKitExtensions` 全量 11 个测试目标中 10 个全绿（`CPlusPlusSymbolsTests` 的 `ImagePointerSlotsTests` 23/35686 差异经 `7d0de6b` 基线对照证实为基线既有失败）。

## 实测结果

- **`MachOKit`**（Ultra，`queued-build swift test --filter 'FilesetMachOTests|SectionChainedFixupsTests'`）：退出码 0，`Executed 14 tests, with 1 test skipped and 0 failures`（`SectionChainedFixupsTests` 8/8 通过、`FilesetMachOTests` 5/5 通过 + 1 项 opt-in fileset 跳过），零警告。
- **`MachOKitExtensions`**（Ultra，`queued-build swift test` 对着新 `MachOKit` 分支）：`CrossSegmentRelativePointerTests`（13/13）、`ReaderKindCastScanTests`（2/2）、`FileMappingTests`（4/4）等 10 个测试目标全绿；仅 `CPlusPlusSymbolsTests` 的 `ImagePointerSlotsTests.cacheSlotsMatchTheProcessForEveryDataPointerOfJavaScriptCore` 存在 23/35686 处既有基线差异（已在前置提交 `7d0de6b` 同机同条件复现出完全相同的 23 处差异）。
- **端到端真实固件 `MachOSwiftSection` `swift-section dump`**（Ultra，不打任何补丁直读解包隔室）：
  - iOS 26.5.2（Type 3 `t8150`）：`APP/roottask` 16,377 行、**0 错误**（基线 1,046）；`APP/sharedcache` 72,317 行、**0 错误**（基线 4,005）
  - macOS 27.0（Type 4 `t8140`）：`APP/roottask` 17,880 行、**0 错误**；`APP/sharedcache` 83,808 行、**0 错误**

## 决策日志

| 日期 | 变更 | 说明 |
|------|------|------|
| 2026-12-21 | Created as Draft | 起草跨 `MachOKit` 与 `MachOKitExtensions` 的通用 Mach-O 修复提案，为离线固件与安全隔区二进制解析清障。可选工序：用了带验收、独立方案对比、做小实验。 |
| 2026-12-21 | 独立方案对比 | 独立方案对比：差异 6 处，问用户 3 处、查证吸收 3 处、转小实验 0 处。吸收 `highHalfCanonicalMask` 泛化至 22-bit；否决独立方案猜测的 `SymbolOrElementPointer` 加 `preferredLoadAddress`（实测 `roottask` 0 错误已证伪）与 `MH_PRELOAD` 无 `__LINKEDIT` 符号读取（实测发布版符号表全零）。 |
| 2026-12-21 | 范围决策 | 经用户确认：通用 Mach-O 规范修复直接落在开源 `MachOKit` / `MachOKitExtensions` 主线，不包含任何专有容器格式与路径；提案沿用 kernelcache 先例归档在 `MachOKitExtensions`。 |
| 2026-12-21 | Accepted | 用户批准提案，待按依赖顺序实现。 |
| 2026-12-21 | 开始实现 | 用户批准开工；可选工序：用了每步交给 subagent、带验收；双仓功能分支叠在各自 `feature/kernelcache-and-non-rtti-cplusplus-classes` 之上。 |
| 2026-12-21 | 步骤 1 细节 | `MachOFile`/`MachOImage` 额外过滤 zerofill 节、`header.isInDyldCache`、`header.fileType == .fileset` 与落入 Mach-O 头部的越界节；`MachOImage` 用 `UInt(bitPattern: ptr)` 叠加无符号段内偏移以避开高半区 `vmaddrSlide` 强转 trap。 |
| 2026-12-21 | 步骤 2 细节与同类同步 | 对照 Apple OSS xnu 确认 macOS `ARM_LARGE_MEMORY` 段起于 `0xFFFF_FE00...`（`leadingOneBitCount == 23`）但 `T1SZ_BOOT == 17`，因此 `leadingOneBitCount == 23` 保留 17-bit 掩码、下限夹取至 16 位以守住 `(minAddr \| mask) == minAddr`；步骤 2 顺带查出 `MachOKitExtensions` 的 `MachORepresentableWithCache+.swift` 存在同名遮蔽副本，纳入步骤 3 同批对齐。 |
| 2026-12-21 | 步骤 3 细节 | `MachOFile.advanceFileOffset(_:byVirtualDelta:)` 定为 `package` 访问级别供 `MachOReading` 调用而不扩大公开 API 面；`SegmentFileMapping` 存 `virtualMemorySize` 与 `min(fileSize, virtualMemorySize)` 守卫段尾溢出与畸形段，并同步更新 `Documentations/Internal/ReadingContextAbstraction.md`。 |
| 2026-12-21 | 审查加固 | 审查后收紧 `MachOFile`/`MachOImage` 节回退下界至 `headerSize + header.layout.sizeofcmds` 并为 `MachOImage` 补 `textSegment.unsignedFileOffset == 0` 守卫，同步更新 `MachOKit` DocC 与提案正文/网页版。 |
| 2026-12-21 | 实现完成 | 实现与三轮独立审查全部通过，待用户看过后收尾（双仓分支叠在 `feature/kernelcache-and-non-rtti-cplusplus-classes` 上，暂保留在远端功能分支）。 |
| 2026-12-22 | Implemented | 落地编号 0010，发布 `MachOKit` `0.55.105` 与 `MachOKitExtensions` `3.10.0`；文档检查：已同步 `ReadingContextAbstraction.md` 与 `MachOKit` DocC，无需新增使用指南或术语表条目。 |
