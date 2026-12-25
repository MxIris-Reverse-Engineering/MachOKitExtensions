# 读取层：ReadingContext 与 Resolvable

> 提案：[把 MachOReading 与 MachOResolving 迁入本包](../Evolutions/0002-move-reading-and-resolving-modules.md)。这两个模块在 2.0.0 之前是 MachOSwiftSection 的 target，当时的演进记在它的提案里：0057 reading-context-migration（读取接口收成 `ReadingContext` 一份）、0075 wrapped-reader-recognition（看穿包装类型）、0088 machofile-performance（文件读取改用 MachOKit 的映射）。ABI 层与上层怎么用这一层，见 MachOSwiftSection 的 `Documentations/Internal/ReadingContextAbstraction.md`。

## 两个模块各管什么

- **MachOReading**：按偏移或地址读出类型化的值。
  - `Readable`：`MachOFile`、`MachOImage`、`UnsafeRawPointer` 都遵循，按偏移读元素、元素数组、带位置的 layout 包装（`LocatableLayoutWrapper`）与 C 字符串。
  - `ReadingContext`：把「读」与「地址怎么算」放在一起的协议。`MachOContext<MachO>` 以文件或镜像内的偏移为地址；`InProcessContext` 以本进程的指针为地址。另有三条带默认值的要求：`bindRebaseResolver`（谁能回答这个槽位是 bind 还是 rebase）、`runtimePointer(at:)`（能否给出本进程指针）、`cacheScope`（按什么范围缓存读出的结果）。
- **MachOResolving**：
  - `Resolvable`：按地址读出一个值。整数、浮点、`String`、`Optional` 与所有 `LocatableLayoutWrapper` 都有默认实现。
  - `SymbolOrElement`：槽位被 dyld 绑定到别的镜像时给出符号名（`Symbol`），否则读出元素。
  - `Symbol` / `Symbols`：符号的值类型。查找符号不在这里，由 MachOSwiftSection 的符号索引负责，`Symbols.init(offset:symbols:)` 因此是公开的。

依赖：MachOKit（至少 0.55.102，见下文「读文件」）、本包的 MachOKitExtensions 模块（`RuntimeProtocol`、`LocatableLayoutWrapper`、`MachOBindRebaseResolving`、`MachOTargetIdentifier`、`MachOReaderWrapper` 都在那里），以及 FileIO（越界读取抛它的 `FileIOError.offsetOutOfBounds`）。

## 设计来源

照 Swift runtime 的 `MemoryReader` 做：同一份读取逻辑，换一个「读取者」就能读文件，也能读本进程。

| Swift runtime（C++） | 这一层 |
|---|---|
| `MemoryReader` | `ReadingContext` |
| `InProcessMemoryReader` | `InProcessContext` |
| `CMemoryReader` | `MachOContext` |
| `RemoteAddress` | `Context.Address` |
| `RuntimeTarget<8>` / `InProcess` | `RuntimeTarget64` / `InProcess`（`RuntimeProtocol`） |

参考：`swift/include/swift/ABI/TargetLayout.h`、`swift/include/swift/Remote/MemoryReader.h`。

## 读文件：直接用 MachOKit 打开文件时做的映射

`MachOFile` 的每次读取都从 MachOKit 打开文件时映射好的字节里取（MachOKit fork 0.55.102 起的 `@_spi(Support) fileBytes`，同一次打开得到的所有实例共用一份），按偏移 `loadUnaligned`，数组一次拷进结果。这一层不再自己映射文件，也不占自己的文件描述符；映射在打开时就已建好，读取不会因为映射失败而失败。读到文件之外抛 `FileIOError.offsetOutOfBounds`，负偏移同样抛错而不是崩溃——dyld shared cache 里的文件也一样：负偏移落在 cache 起点之前，在转成无符号偏移之前就判掉（之前那一步会 trap，2026-12-04 代码库体检第 9 条）。

从 dyld cache 里读出的镜像（`isLoadedFromDyldCache`）先问偏移落在哪个 cache 文件里（MachOKitExtensions 模块的 `cacheAndFileOffset(fromStart:)`），独立文件不问：MachOKit 以前会把独立文件的路径当成 dyld cache 再打开一遍，读一个元素就映射一次整个文件。

独立文件的相对指针推进（`MachOContext.advanceAddress(_:by:)`）处理跨零填充 BSS 空洞的段边界：当 `__DATA` 等段因 `vmsize > filesize` 产生 BSS 空洞，后续段（如 `__PDATA`）的 `vmaddr - fileoff` 相对 `__TEXT` 增大该空洞宽度，链接器写入的相对偏移是虚拟内存差值，直接 `offset + delta` 会错位。`MachOFile.advanceFileOffset(_:byVirtualDelta:)` 借 `MachOFile.cached.segmentFileMappings`（按文件偏移排序的紧凑段映射表，跳过 `fileSize == 0` 的 `__PAGEZERO` 与纯 zerofill 段，同时覆盖 64 位与 32 位段）走两条路：目标仍落在源段文件区间时直接返回 `offset + delta`；越出源段时经源段转虚拟地址、加有符号偏移、再映回目标段文件区间（目标落在 zerofill BSS、未映射区或溢出时安全退回 `offset &+ delta`）。dyld shared cache 镜像（`isLoadedFromDyldCache`）、fileset 子镜像（`isLoadedFromFileset`）与进程内 `MachOImage` 维持直接 `offset + delta`；`MachOContext` 经 `asMachOFile` 穿透 `MachOReaderWrapper`。

`FileMappingTests` 钉住：同一个 cache 文件的各个读者共用一份映射、打开后被删除的文件照样读得到、越界读取抛错。在 256 个描述符的上限内读完 400 个 Swift 镜像的那个测试要经 MachOSwiftSection 读元数据，留在那边。`CrossSegmentRelativePointerTests` 钉住独立文件、fat slice、32 位、高半区地址与包装读取器下的跨 BSS 相对偏移换算，以及 dyld cache / fileset / `MachOImage` 的直接偏移语义与 `MachORepresentableWithCache.stripPointerTags(of:)` 的通用高半区掩码。

## 读本进程：地址掩码

`InProcessContext.addressMask` 是本进程地址里真正属于地址的那些位，去掉了指针认证与 tag 位：Mac 的用户地址在 47 位以内，iPhone 在 36 位以内，arm64e 的签名从它们上面开始。它在进程里只算一次（取自 `MachOImage.current().vmaddrMask`）；`UnsafeRawPointer.stripPointerTags()` 每次都要找当前镜像、遍历 load command。读本进程指针的代码一律用这个掩码，不写常量——MachOSwiftSection 的交叉引用扫描就靠它，所以它是公开的。

`InProcessContext` 只在 Darwin 上编译：掩码要用 `MachOImage.current()`，MachOKit 只在有 dyld 的平台上声明它，而 Linux 上的进程本来也没有 Mach-O 镜像可读。

只剩 tag 位的地址与空指针一样抛错（本包的 `init(nonZeroBitPattern:)`）。`advanceAddress` 也先剥 tag：带 tag 的基址加上偏移不是进程能用的地址。

## 指针与相对指针落在文件的哪里

段的「虚拟地址减镜像基址」与文件偏移只在前面没有零填充内存时相等。默认链接的二进制里 `__DATA` 后面只有 `__LINKEDIT`，看不出差别；用自定义段把带内容的段排在后面的可执行文件，以及 kernelcache，都不相等。

- **`resolveRebase(fileOffset:)` 答的是目标离镜像起点多远**（cache 镜像是离共享区起点），不是文件偏移。读指针的类型（`Pointer`、`SymbolOrElementPointer`）改问 `resolveRebasedPointer(fileOffset:)`：它加回镜像基址（fileset 子镜像用外层的），答出目标的未滑动地址，再由段表换成文件偏移。宿主自己遵循 `MachOBindRebaseResolving` 的包装类型不必转发它：默认实现会问包着的 `MachOFile`。以前直接把距离当文件偏移，指向后面那段的指针会读错位置（2026-12-26 代码库体检第 3 条，`LateSegmentPointerTests`）。
- **相对指针的直接偏移要带上读取器**：`resolvedDirectOffset(from:in:)` 与 `resolveDirectOffset(from:in:)` 经段表换算，和 `resolve(at:in:)` 落在同一处。只按数字相加的 `resolvedDirectOffset(from:)` 标为废弃（同上第 4 条）。

## 空指针

弱链接的符号在当前系统缺席时，dyld 把槽写成 0：协议一致性指向的协议、类型的父上下文都可能这样。相对间接指针自己不为空，为空的是它经过的那个槽。

- **指向 Optional 的指针解析成 `nil`**，由 `Resolvable.valueOfNullPointer` 回答：Optional 答 `.some(nil)`，其余类型答 `nil`（没有能表示「没有」的值）。它是协议要求，所以泛型代码问得到。以前这个检查写在 `where Pointee: OptionalProtocol` 的扩展里，只有调用处知道具体类型时才选得中；经另一个指针解析时走的是协议的 witness，检查被绕过，在 `MachOImage` 上就去读地址 0，进程崩溃（2026-12-26 体检第 2 条，`NullPointerResolutionTests`）。
- **指向其他类型的空指针抛错**：没有 bind / rebase 解析器的 context 读的是 dyld 已经修正过的内存，那里的 0 就是空指针。文件里不判：rebase 到镜像第一个字节时答案也是 0。
- 判断前先剥 tag 位，用 `InProcessContext.addressMask`；`stripPointerTags(of:)` 每次都要找当前镜像、遍历 load command，放不进每次指针解析。

## 缓存范围（`cacheScope`）

上层有些只读的接口要按镜像缓存结果。`ReadingContext` 用一条带默认值的要求说出自己读的是哪个范围：`MachOContext` 答 `.image(identifier:)`，`InProcessContext` 答 `.process`，其余一律 `.uncached`。

- **同一个镜像只有一个键**：`.image` 带的就是读取器的 `MachOTargetIdentifier`，经读取器和经 context 存进去的是同一条缓存。
- **身份不装箱**：每次查缓存都要问一次 `cacheScope`。文件的 identifier 是路径加 UUID，放不进 existential 的内联缓冲，包成 `AnyHashable` 每次都要堆分配，所以载荷是具体类型 `MachOTargetIdentifier`。代价是 identifier 不是这个类型的读取器经 context 读时不缓存，只慢不错。
- **默认不缓存是安全边界**：进程范围那一层按地址做键，只有地址是绝对地址时两个镜像才不会撞。以文件偏移为地址的第三方 context 若落进去，会把 A 镜像的结果当成 B 镜像的返回。
- **只暴露缓存身份，不暴露读取器**：拿到 `.image` 的调用方做不了符号查询，也无从做类型转换。

## 包装类型读取器

宿主常把 `MachOFile` / `MachOImage` 包进自己的类型、转发全部读取（MachOKitUI 的 `MachOFileSource` / `MachOImageSource`）。这一层回答「这是哪种读取器」时，一律问 MachOKitExtensions 模块的三个取法：`asMachOImage`、`asMachOFile`、`underlyingReader`。宿主的类型声明 `MachOReaderWrapper` 之后，三者都问到它底下的读取器。

- `MachOContext.bindRebaseResolver` 先看读取器自己是否遵循 `MachOBindRebaseResolving`，没有就用 `underlyingReader` 的。
- `MachOContext.runtimePointer(at:)` 建在 `asMachOImage` 上：包装的是本进程镜像时给出指针，否则为 `nil`。
- 契约：包装类型在每个偏移读到的内容与底下的读取器相同，`identifier` 也相同，所以两者共用按镜像的缓存。

`ReaderKindCastScanTests` 扫描本包的 `Sources/Reading/MachOReading` 与 `Sources/Reading/MachOResolving`，禁止 `as? MachOImage` 一类写死读取器类型的判断。MachOKitExtensions 模块不在扫描范围内：三个取法本身就是做类型转换的地方。

## 与提案的差异

调研时读的是 MachOSwiftSection 的 0.24.0；搬的是它 `next` 上删去废弃写法之后的版本，那时 0088 已经改了读文件的方式。所以：

- 没有「锁换成 `NSLock`」这一步：带 `@Mutex` 的文件映射代码在 `next` 上已经删了。本包对 MachOKit 的下限因此提到 0.55.102（`fileBytes`）。
- 搬来的测试是 `FileMappingTests` 中只测读取层的三个，不是已不存在的 `ConcurrentFileMappingTests`。
- `InProcessContext.addressMask` 和 `Symbols.init` 一样从 `package` 提为公开：`next` 上 MachOSwiftSection 的交叉引用扫描用它。
- `FileHandle` 遵循 `MachONamespacing` 时去掉了 `@retroactive`：协议在本包声明。

## 已知局限

- 本包自 3.2.0 起不再支持 Linux：共享状态改用 FrameworkToolbox `OSToolbox` 的 `Mutex`，它基于 `os_unfair_lock`，只在 Apple 平台上有。此前承诺过 Linux，但从没有 Linux CI，也没在 Linux 上编译验证过。
- `ReadingContext` 只有 64 位的 `MachOContext`（`Runtime = RuntimeTarget64`）；32 位 Mach-O 没有对应的 context。

术语（context form / Mach-O form / pointer form、cache scope、reader wrapper）沿用 MachOSwiftSection 术语表里的定义。
