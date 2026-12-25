// The C interface of `include/CPlusPlusDemangling.h`: parses a name with the
// vendored Itanium demangler, then walks its AST the way LLVM's
// `ItaniumPartialDemangler` does (llvm/lib/Demangle/ItaniumDemangle.cpp),
// splitting the name into the parts a classification needs.

// First, so that `DemangleConfig.h` sets up its abort hook before any
// standard header defines one.
#include "ItaniumDemangle/ItaniumDemangle.h"

#include "CPlusPlusDemangling.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <new>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

using namespace itanium_demangle;

// ===== Copied from libc++abi =====
//
// `parse_discriminator` and the allocator below are copied from libc++abi,
// src/cxa_demangle.cpp (lines 31-58 and 290-366 at llvm-project
// 903b9faaae5c): `ItaniumDemangle.h` declares the one and expects a client to
// bring the other. Part of the LLVM Project, under the Apache License v2.0
// with LLVM Exceptions; see ItaniumDemangle/LICENSE.TXT.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

// <discriminator> := _ <non-negative number>      # when number < 10
//                 := __ <non-negative number> _   # when number >= 10
//  extension      := decimal-digit+               # at the end of string
const char *itanium_demangle::parse_discriminator(const char *first,
                                                  const char *last) {
  // parse but ignore discriminator
  if (first != last) {
    if (*first == '_') {
      const char *t1 = first + 1;
      if (t1 != last) {
        if (std::isdigit(*t1))
          first = t1 + 1;
        else if (*t1 == '_') {
          for (++t1; t1 != last && std::isdigit(*t1); ++t1)
            ;
          if (t1 != last && *t1 == '_')
            first = t1 + 1;
        }
      }
    } else if (std::isdigit(*first)) {
      const char *t1 = first + 1;
      for (; t1 != last && std::isdigit(*t1); ++t1)
        ;
      if (t1 == last)
        first = last;
    }
  }
  return first;
}

namespace {

class BumpPointerAllocator {
  struct BlockMeta {
    BlockMeta* Next;
    size_t Current;
  };

  static constexpr size_t AllocSize = 4096;
  static constexpr size_t UsableAllocSize = AllocSize - sizeof(BlockMeta);

  alignas(long double) char InitialBuffer[AllocSize];
  BlockMeta* BlockList = nullptr;

  void grow() {
    char* NewMeta = static_cast<char *>(std::malloc(AllocSize));
    if (NewMeta == nullptr)
      std::terminate();
    BlockList = new (NewMeta) BlockMeta{BlockList, 0};
  }

  void* allocateMassive(size_t NBytes) {
    NBytes += sizeof(BlockMeta);
    BlockMeta* NewMeta = reinterpret_cast<BlockMeta*>(std::malloc(NBytes));
    if (NewMeta == nullptr)
      std::terminate();
    BlockList->Next = new (NewMeta) BlockMeta{BlockList->Next, 0};
    return static_cast<void*>(NewMeta + 1);
  }

public:
  BumpPointerAllocator()
      : BlockList(new (InitialBuffer) BlockMeta{nullptr, 0}) {}

  void* allocate(size_t N) {
    N = (N + 15u) & ~15u;
    if (N + BlockList->Current >= UsableAllocSize) {
      if (N > UsableAllocSize)
        return allocateMassive(N);
      grow();
    }
    BlockList->Current += N;
    return static_cast<void*>(reinterpret_cast<char*>(BlockList + 1) +
                              BlockList->Current - N);
  }

  void reset() {
    while (BlockList) {
      BlockMeta* Tmp = BlockList;
      BlockList = BlockList->Next;
      if (reinterpret_cast<char*>(Tmp) != InitialBuffer)
        std::free(Tmp);
    }
    BlockList = new (InitialBuffer) BlockMeta{nullptr, 0};
  }

  ~BumpPointerAllocator() { reset(); }
};

class DefaultAllocator {
  BumpPointerAllocator Alloc;

public:
  void reset() { Alloc.reset(); }

  template<typename T, typename ...Args> T *makeNode(Args &&...args) {
    return new (Alloc.allocate(sizeof(T)))
        T(std::forward<Args>(args)...);
  }

  void *allocateNodeArray(size_t sz) {
    return Alloc.allocate(sizeof(Node *) * sz);
  }
};

// ===== End of the code copied from libc++abi =====

// ===== Limits =====
//
// A symbol table is binary-supplied input, and a name of a few hundred bytes
// within the grammar can take unbounded stack, time or memory to take apart.
// A name past one of these limits is turned away as unparsable, as one the
// grammar rejects is. Names compilers write stay far below them.

/// How deep the parser may nest. It recurses once per pointer, template
/// argument, expression and the like, before there is a tree to measure:
/// seven thousand `P`s ran a 512 KB stack out, the stack of the threads that
/// Swift concurrency runs tasks on. At this depth the costliest production
/// takes some 250 KB in a debug build and 90 KB in a release build. A
/// template argument takes three levels, so templates nest 128 deep.
constexpr size_t maximumParseDepth = 384;

/// The deepest a walk over types goes; real names stay far shallower. A
/// forward template reference can make the AST cyclic, and the walk cuts a
/// cycle where it closes (`forEachNamedType`); this limit is the backstop.
constexpr int maximumTypeDepth = 64;

/// The tallest a name's tree may be for this file to take it apart. The
/// parser reads a nested name in a loop, but printing a name and taking its
/// scope path apart recurse once per level, so a crafted name a few hundred
/// kilobytes long — a hundred thousand nested scopes — ran out of stack. A
/// level is a scope, a template argument list, a pointer, and the like.
constexpr size_t maximumTreeHeight = 512;

/// About how many characters a name may spell out, by its own length. A
/// substitution stands for a whole type in three characters, so types that
/// take the one before twice double with every layer: three hundred bytes
/// spelled out gigabytes. In proportion to the name, so that the work a
/// symbol table asks for stays in proportion to the table.
size_t maximumPrintedSize(size_t nameLength) {
    constexpr size_t allowance = size_t(1) << 16;
    constexpr size_t charactersPerNameByte = 256;
    constexpr size_t ceiling = size_t(1) << 24;
    if (nameLength >= (ceiling - allowance) / charactersPerNameByte) {
        return ceiling;
    }
    return allowance + nameLength * charactersPerNameByte;
}

/// What a node adds to `maximumPrintedSize` besides the text it holds.
constexpr size_t printedSizeOfNode = 8;

/// How many times `maximumPrintedSize` the named types of a signature may add
/// up to. Each is spelled out on its own when a scope tree is built, and a
/// type inside another's template arguments is part of both texts.
constexpr size_t referencedTypeSizeFactor = 4;

/// The vendored parser, turned back at `maximumParseDepth`. Every production
/// that can contain itself comes through one of these, which the parser calls
/// through `getDerived()`, but for the few it calls directly: those are
/// counted in the text before parsing and taken off the depth
/// (`countOfProductionsWithoutHook`).
class DepthLimitedParser : public AbstractManglingParser<DepthLimitedParser, DefaultAllocator> {
    using Base = AbstractManglingParser<DepthLimitedParser, DefaultAllocator>;

    size_t depth = 0;

    /// `levelCount` is what the production takes of the depth: two for the
    /// ones whose stack frames are about twice the size of the others'.
    template <typename Parse>
    Node *nested(size_t levelCount, Parse parse) {
        if (depth + levelCount > maximumParseDepth) {
            return nullptr;
        }
        depth += levelCount;
        Node *node = parse();
        depth -= levelCount;
        return node;
    }

public:
    using Base::Base;

    /// Starts over on `name`, with `levelCount` levels of the depth taken.
    void reset(std::string_view name, size_t levelCount) {
        Base::reset(name.data(), name.data() + name.size());
        depth = levelCount;
    }

    Node *parseUnnamedTypeName(NameState *state) {
        return nested(1, [this, state] { return Base::parseUnnamedTypeName(state); });
    }

    Node *parseTemplateParamDecl(TemplateParamList *parameters) {
        return nested(1, [this, parameters] { return Base::parseTemplateParamDecl(parameters); });
    }

    Node *parseType() {
        return nested(1, [this] { return Base::parseType(); });
    }

    Node *parseQualifiedType() {
        return nested(1, [this] { return Base::parseQualifiedType(); });
    }

    Node *parseTemplateArg() {
        return nested(1, [this] { return Base::parseTemplateArg(); });
    }

    Node *parseExpr() {
        return nested(2, [this] { return Base::parseExpr(); });
    }

    Node *parseBracedExpr() {
        return nested(1, [this] { return Base::parseBracedExpr(); });
    }

    Node *parseName(NameState *state = nullptr) {
        return nested(1, [this, state] { return Base::parseName(state); });
    }

    Node *parseEncoding(bool parsesParameters = true) {
        return nested(2, [this, parsesParameters] { return Base::parseEncoding(parsesParameters); });
    }
};

using Demangler = DepthLimitedParser;

/// How often `name` may hold a production the parser enters without a hook to
/// count at: a template template parameter or a parameter pack declaring
/// another parameter (`Tt`, `Tp`), and a vendor extended type with an
/// argument (`u`, a length, a name of that length, `I`). Identifiers spell
/// the same letters now and then, which costs the name a level.
size_t countOfProductionsWithoutHook(std::string_view name) {
    size_t productionCount = 0;
    for (size_t position = 0; position + 1 < name.size(); ++position) {
        const char next = name[position + 1];
        if (name[position] == 'T' && (next == 't' || next == 'p')) {
            ++productionCount;
        } else if (name[position] == 'u' && std::isdigit(static_cast<unsigned char>(next))) {
            size_t length = 0;
            size_t nameStart = position + 1;
            while (nameStart < name.size() && std::isdigit(static_cast<unsigned char>(name[nameStart])) && length < name.size()) {
                length = length * 10 + static_cast<size_t>(name[nameStart] - '0');
                ++nameStart;
            }
            if (length < name.size() - nameStart && name[nameStart + length] == 'I') {
                ++productionCount;
            }
        }
    }
    return productionCount;
}

/// An output buffer that owns its memory and stops taking nodes once it has
/// printed `maximumSize` characters, or visited as many nodes. A pack
/// expansion prints its pattern once per element, which no measure of the
/// tree shows.
class BoundedOutputBuffer : public OutputBuffer {
public:
    explicit BoundedOutputBuffer(size_t maximumSize = maximumPrintedSize(std::numeric_limits<size_t>::max())) : maximumSize(maximumSize) {}

    ~BoundedOutputBuffer() override {
        std::free(getBuffer());
    }

    bool isExceeded() const {
        return exceeded;
    }

    std::string text() {
        return std::string(getBuffer() == nullptr ? "" : getBuffer(), getCurrentPosition());
    }

    void printLeft(const Node &node) override {
        if (takesAnotherNode()) {
            OutputBuffer::printLeft(node);
        }
    }

    void printRight(const Node &node) override {
        if (takesAnotherNode()) {
            OutputBuffer::printRight(node);
        }
    }

private:
    bool takesAnotherNode() {
        if (exceeded || getCurrentPosition() > maximumSize || ++visitedNodeCount > maximumSize) {
            exceeded = true;
        }
        return !exceeded;
    }

    size_t maximumSize;
    size_t visitedNodeCount = 0;
    bool exceeded = false;
};

/// Prints `node` into `text`; `false`, leaving `text` alone, for one longer
/// than any name `canBeTakenApart` lets through.
bool printText(const Node *node, std::string &text) {
    BoundedOutputBuffer buffer;
    node->print(buffer);
    if (buffer.isExceeded()) {
        return false;
    }
    text = buffer.text();
    return true;
}

const Node *withoutAbiTags(const Node *node) {
    while (node->getKind() == Node::KAbiTagAttr) {
        node = static_cast<const AbiTagAttr *>(node)->Base;
    }
    return node;
}

void appendQualifiers(OutputBuffer &buffer, Qualifiers qualifiers, FunctionRefQual referenceQualifier) {
    if (qualifiers & QualConst) {
        buffer += " const";
    }
    if (qualifiers & QualVolatile) {
        buffer += " volatile";
    }
    if (qualifiers & QualRestrict) {
        buffer += " restrict";
    }
    if (referenceQualifier == FrefQualLValue) {
        buffer += " &";
    } else if (referenceQualifier == FrefQualRValue) {
        buffer += " &&";
    }
}

/// Text computed on first request and kept until the next parse.
struct CachedText {
    bool isComputed = false;
    bool isPresent = false;
    std::string value;

    void clear() {
        isComputed = false;
        isPresent = false;
        value.clear();
    }

    template <typename Compute>
    CPlusPlusDemanglerText get(Compute compute) {
        if (!isComputed) {
            isComputed = true;
            isPresent = compute(value);
        }
        if (!isPresent) {
            return CPlusPlusDemanglerText{nullptr, 0};
        }
        return CPlusPlusDemanglerText{value.data(), value.size()};
    }
};

/// One component of a scope path.
struct ScopeComponent {
    /// The component's unqualified name; `nullptr` when `fixedName` stands in.
    const Node *name = nullptr;
    const Node *templateArguments = nullptr;
    /// Set for the function a local entity sits in.
    const FunctionEncoding *function = nullptr;
    /// For a component a substitution spells (`std`, `allocator`).
    std::string_view fixedName;
    /// Whether the printed name drops a leading `std::` (an expanded
    /// substitution prints its namespace with it).
    bool dropsStandardPrefix = false;
    CPlusPlusDemanglerScopeHint hint = CPlusPlusDemanglerScopeHintNone;

    mutable CachedText printedName;
    mutable CachedText printedBaseName;

    CPlusPlusDemanglerText nameText() const {
        return printedName.get([this](std::string &text) {
            if (name == nullptr) {
                text.assign(fixedName);
                return true;
            }
            BoundedOutputBuffer buffer;
            name->print(buffer);
            if (templateArguments != nullptr) {
                templateArguments->print(buffer);
            }
            if (function != nullptr) {
                buffer += "(";
                function->getParams().printWithComma(buffer);
                buffer += ")";
                appendQualifiers(buffer, function->getCVQuals(), function->getRefQual());
            }
            if (buffer.isExceeded()) {
                return false;
            }
            text = buffer.text();
            if (dropsStandardPrefix && text.compare(0, 5, "std::") == 0) {
                text.erase(0, 5);
            }
            return true;
        });
    }

    CPlusPlusDemanglerText baseNameText() const {
        return printedBaseName.get([this](std::string &text) {
            if (name == nullptr) {
                text.assign(fixedName);
            } else if (dropsStandardPrefix) {
                text.assign(name->getBaseName());
            } else {
                return printText(withoutAbiTags(name), text);
            }
            return true;
        });
    }
};

using ScopePath = std::vector<ScopeComponent>;

/// A named type a part of a signature spells: where, in bytes of the part's
/// text, and the type's scope path.
struct SignatureType {
    size_t start = 0;
    size_t end = 0;
    ScopePath path;
};

/// The text of a part of a signature — the parameters, the return type —
/// and the named types it spells, printed together on first request so the
/// ranges always fit the text.
struct PrintedSignaturePart {
    bool isComputed = false;
    bool isPresent = false;
    std::string text;
    std::vector<SignatureType> types;

    void clear() {
        isComputed = false;
        isPresent = false;
        text.clear();
        types.clear();
    }

    CPlusPlusDemanglerText textValue() const {
        if (!isPresent) {
            return CPlusPlusDemanglerText{nullptr, 0};
        }
        return CPlusPlusDemanglerText{text.data(), text.size()};
    }
};

/// Prints through the demangler's printing hooks and records where the
/// output spells each node of `typeNodes`.
///
/// A node met while one of them prints its name is part of that name — a
/// qualifier that is a type elsewhere in the signature (`S0_` reuses the
/// node of `CA::Foo` in `CA::Foo::Bar`) — unless a template argument list
/// sits in between: an argument's types are types of their own.
class TypeRecordingOutputBuffer final : public BoundedOutputBuffer {
public:
    struct Record {
        size_t start;
        size_t end;
        const Node *node;
    };

    explicit TypeRecordingOutputBuffer(const std::unordered_set<const Node *> &typeNodes) : typeNodes(typeNodes) {}

    std::vector<Record> records;

    void printLeft(const Node &node) override {
        const bool wasInsideName = isInsideName;
        const bool isRecorded = !isInsideName && typeNodes.count(&node) != 0;
        if (isRecorded) {
            isInsideName = true;
        } else if (node.getKind() == Node::KTemplateArgs) {
            isInsideName = false;
        }
        const size_t start = getCurrentPosition();
        // `Node::printLeft` is private to `OutputBuffer` itself.
        BoundedOutputBuffer::printLeft(node);
        isInsideName = wasInsideName;
        if (isRecorded) {
            records.push_back(Record{start, getCurrentPosition(), &node});
        }
    }

    /// Text went in at `position`, before the end: whatever starts there or
    /// later moves, and a range around it grows.
    void notifyInsertion(size_t position, size_t count) override {
        for (Record &record : records) {
            if (record.start >= position) {
                record.start += count;
            }
            if (record.end > position) {
                record.end += count;
            }
        }
    }

    /// The output was cut back to `newPosition`: a range past it is gone.
    void notifyDeletion(size_t, size_t newPosition) override {
        // Recorded as they end, so in ascending order of their ends.
        while (!records.empty() && records.back().end > newPosition) {
            records.pop_back();
        }
    }

private:
    const std::unordered_set<const Node *> &typeNodes;
    bool isInsideName = false;
};

} // namespace

struct CPlusPlusDemangler {
    /// The measure of a subtree with every shared node counted wherever it is
    /// used, which is how printing meets it.
    struct TreeMeasure {
        size_t height = 1;
        size_t printedSize = 0;
    };

    std::string input;
    Demangler parser{nullptr, nullptr};

    const Node *root = nullptr;
    CPlusPlusDemanglerSymbolKind kind = CPlusPlusDemanglerSymbolKindFunction;
    ScopePath scope;
    /// The entity's own name, with its template arguments.
    ScopeComponent entity;
    /// Stands in for `entity` when the name is about something unnamed: a
    /// pointer's typeinfo, a template parameter object.
    const Node *unnamedEntity = nullptr;
    /// The function whose parameters, return type and qualifiers the name
    /// carries.
    const FunctionEncoding *function = nullptr;
    std::string_view suffix;
    bool hasSuffix = false;
    uint32_t qualifiers = 0;
    int32_t constructorOrDestructorVariant = -1;
    std::vector<ScopePath> referencedTypes;
    /// The nodes the walks over this name's types may still visit
    /// (`forEachNamedType`).
    size_t remainingWalkSteps = 0;
    /// What `canBeTakenApart` measured, and what the referenced types come to
    /// by it.
    std::unordered_map<const Node *, TreeMeasure> measureByNode;
    size_t referencedTypeSize = 0;
    bool hasForwardReferences = false;
    bool hasPackExpansion = false;

    CachedText demangledName;
    CachedText baseName;
    CachedText templateArguments;
    PrintedSignaturePart parameters;
    PrintedSignaturePart returnType;

    void clear() {
        root = nullptr;
        kind = CPlusPlusDemanglerSymbolKindFunction;
        scope.clear();
        entity = ScopeComponent();
        unnamedEntity = nullptr;
        function = nullptr;
        suffix = std::string_view();
        hasSuffix = false;
        qualifiers = 0;
        constructorOrDestructorVariant = -1;
        referencedTypes.clear();
        remainingWalkSteps = 0;
        clearMeasures();
        referencedTypeSize = 0;
        hasForwardReferences = false;
        hasPackExpansion = false;
        demangledName.clear();
        baseName.clear();
        templateArguments.clear();
        parameters.clear();
        returnType.clear();
    }

    /// Whether `text` points into the name being parsed — a source name,
    /// rather than a built-in type's spelling, which the demangler keeps as
    /// a string literal.
    bool isSourceText(std::string_view text) const {
        return text.data() >= input.data() && text.data() + text.size() <= input.data() + input.size();
    }

    // ===== Scope paths =====

    /// Appends the components of the qualified name `node` to `path`; the
    /// last one gets `trailingTemplateArguments`.
    void appendPath(const Node *node, const Node *trailingTemplateArguments, ScopePath &path) {
        switch (node->getKind()) {
        case Node::KNestedName: {
            const auto *nestedName = static_cast<const NestedName *>(node);
            appendPath(nestedName->Qual, nullptr, path);
            appendPath(nestedName->Name, trailingTemplateArguments, path);
            return;
        }
        case Node::KNameWithTemplateArgs: {
            const auto *nameWithTemplateArguments = static_cast<const NameWithTemplateArgs *>(node);
            appendPath(nameWithTemplateArguments->Name, nameWithTemplateArguments->TemplateArgs, path);
            return;
        }
        case Node::KLocalName: {
            const auto *localName = static_cast<const LocalName *>(node);
            appendEnclosingFunction(localName->Encoding, path);
            appendPath(localName->Entity, trailingTemplateArguments, path);
            return;
        }
        case Node::KModuleEntity:
            appendPath(static_cast<const ModuleEntity *>(node)->Name, trailingTemplateArguments, path);
            return;
        case Node::KGlobalQualifiedName:
            static_cast<const GlobalQualifiedName *>(node)->match([&](const Node *child) {
                appendPath(child, trailingTemplateArguments, path);
            });
            return;
        case Node::KSpecialSubstitution:
        case Node::KExpandedSpecialSubstitution: {
            ScopeComponent standardNamespace;
            standardNamespace.fixedName = "std";
            standardNamespace.hint = CPlusPlusDemanglerScopeHintNamespace;
            path.push_back(std::move(standardNamespace));
            ScopeComponent component;
            component.name = node;
            component.templateArguments = trailingTemplateArguments;
            component.dropsStandardPrefix = true;
            component.hint = CPlusPlusDemanglerScopeHintType;
            path.push_back(std::move(component));
            return;
        }
        default:
            break;
        }
        ScopeComponent component;
        component.name = node;
        component.templateArguments = trailingTemplateArguments;
        const Node *untagged = withoutAbiTags(node);
        switch (untagged->getKind()) {
        case Node::KNameType: {
            std::string_view text = static_cast<const NameType *>(untagged)->getName();
            if (text == "std" || text == "(anonymous namespace)") {
                component.hint = CPlusPlusDemanglerScopeHintNamespace;
            }
            break;
        }
        case Node::KClosureTypeName:
        case Node::KUnnamedTypeName:
            component.hint = CPlusPlusDemanglerScopeHintType;
            break;
        default:
            break;
        }
        path.push_back(std::move(component));
    }

    /// Appends the function a local entity sits in: the scopes of the
    /// function's own name, then the function as one component.
    void appendEnclosingFunction(const Node *encoding, ScopePath &path) {
        if (encoding->getKind() != Node::KFunctionEncoding) {
            // A bare name with no parameters: how clang spells an
            // Objective-C method (`Z 26-[CAMetalDrawable texture] E`). What
            // a local name encloses is a function all the same.
            const size_t componentCountBefore = path.size();
            appendPath(encoding, nullptr, path);
            if (path.size() > componentCountBefore) {
                path.back().hint = CPlusPlusDemanglerScopeHintFunction;
            }
            return;
        }
        const auto *enclosingFunction = static_cast<const FunctionEncoding *>(encoding);
        ScopePath functionPath;
        appendPath(enclosingFunction->getName(), nullptr, functionPath);
        if (functionPath.empty()) {
            return;
        }
        ScopeComponent functionComponent = std::move(functionPath.back());
        functionPath.pop_back();
        for (ScopeComponent &component : functionPath) {
            path.push_back(std::move(component));
        }
        functionComponent.function = enclosingFunction;
        functionComponent.hint = CPlusPlusDemanglerScopeHintFunction;
        path.push_back(std::move(functionComponent));
    }

    /// Splits the qualified name `node` into `scope` and `entity`.
    bool takeName(const Node *node) {
        ScopePath path;
        appendPath(node, nullptr, path);
        if (path.empty()) {
            return false;
        }
        entity = std::move(path.back());
        path.pop_back();
        scope = std::move(path);
        return true;
    }

    // ===== Referenced types =====

    /// Whether `node` is a type with a name this classification can file,
    /// rather than a built-in type, a pointer or a function type.
    bool isNamedType(const Node *node) const {
        switch (node->getKind()) {
        case Node::KNestedName:
        case Node::KNameWithTemplateArgs:
        case Node::KLocalName:
        case Node::KModuleEntity:
        case Node::KGlobalQualifiedName:
        case Node::KSpecialSubstitution:
        case Node::KExpandedSpecialSubstitution:
        case Node::KClosureTypeName:
        case Node::KUnnamedTypeName:
            return true;
        case Node::KAbiTagAttr:
            return isNamedType(static_cast<const AbiTagAttr *>(node)->Base);
        case Node::KNameType:
            return isSourceText(static_cast<const NameType *>(node)->getName());
        default:
            return false;
        }
    }

    /// Whether types inside `node` are used as types — a pointer's pointee,
    /// a function type's parameters, a template argument list — so the walk
    /// goes on into it. An expression stops the walk: a name inside it may
    /// be a variable or a function.
    static bool isTypeConstructor(const Node *node) {
        switch (node->getKind()) {
        case Node::KPointerType:
        case Node::KReferenceType:
        case Node::KQualType:
        case Node::KArrayType:
        case Node::KFunctionType:
        case Node::KPointerToMemberType:
        case Node::KTemplateArgs:
        case Node::KTemplateArgumentPack:
        case Node::KParameterPackExpansion:
        case Node::KParameterPack:
        case Node::KElaboratedTypeSpefType:
        case Node::KVendorExtQualType:
        case Node::KPostfixQualifiedType:
        case Node::KVectorType:
        case Node::KPixelVectorType:
        case Node::KTransformedType:
        case Node::KNodeArrayNode:
        case Node::KForwardTemplateReference:
            return true;
        default:
            return false;
        }
    }

    template <typename Field>
    static void appendChild(const Field &field, std::vector<const Node *> &children) {
        if constexpr (std::is_convertible_v<Field, const Node *>) {
            if (field != nullptr) {
                children.push_back(field);
            }
        } else if constexpr (std::is_same_v<Field, NodeArray>) {
            for (Node *child : field) {
                if (child != nullptr) {
                    children.push_back(child);
                }
            }
        }
    }

    template <typename NodeType>
    static void appendChildren(const NodeType *node, std::vector<const Node *> &children) {
        node->match([&](const auto &... fields) {
            (appendChild(fields, children), ...);
        });
    }

    static void appendChildren(const ForwardTemplateReference *node, std::vector<const Node *> &children) {
        if (node->Ref != nullptr) {
            children.push_back(node->Ref);
        }
    }

    template <typename Field>
    static void addTextSize(const Field &field, size_t &size) {
        if constexpr (std::is_same_v<Field, std::string_view>) {
            size += field.size();
        }
    }

    template <typename NodeType>
    static void addTextSizeOfNode(const NodeType *node, size_t &size) {
        node->match([&](const auto &... fields) {
            (addTextSize(fields, size), ...);
        });
    }

    static void addTextSizeOfNode(const ForwardTemplateReference *, size_t &) {}

    /// The length of the text `node` holds itself: a name, an ABI tag, a
    /// literal's digits.
    static size_t textSizeOf(const Node *node) {
        size_t size = 0;
        node->visit([&](const auto *concreteNode) {
            addTextSizeOfNode(concreteNode, size);
        });
        return size;
    }

    static std::vector<const Node *> childrenOf(const Node *node) {
        std::vector<const Node *> children;
        node->visit([&](const auto *concreteNode) {
            appendChildren(concreteNode, children);
        });
        return children;
    }

    static size_t saturatingSum(size_t first, size_t second) {
        size_t sum = 0;
        return __builtin_add_overflow(first, second, &sum) ? std::numeric_limits<size_t>::max() : sum;
    }

    /// Forgets the last name's measures. Clearing a hash table goes through
    /// all its buckets, and it never gives one up: after one name of a
    /// million nodes, every name parsed since would pay for them.
    void clearMeasures() {
        constexpr size_t keptBucketCount = 1024;
        if (measureByNode.bucket_count() > keptBucketCount) {
            measureByNode = {};
        } else {
            measureByNode.clear();
        }
    }

    /// Whether printing `node` prints what is under it once per element of a
    /// parameter pack. A fold expression and `sizeof...` make the expansion
    /// only while they print.
    static bool expandsPack(const Node *node) {
        switch (node->getKind()) {
        case Node::KParameterPackExpansion:
        case Node::KFoldExpr:
        case Node::KSizeofParamPackExpr:
            return true;
        default:
            return false;
        }
    }

    /// Whether the tree under `root` stays within `maximumTreeHeight` and
    /// `sizeLimit`, measured without recursing: the point is to turn a tree
    /// away before anything recursive walks it. A node the tree shares is
    /// measured once.
    ///
    /// Printing follows a forward template reference to its target, which may
    /// hold more of them, so each target is measured as a tree of its own,
    /// in which a reference is a leaf. That keeps the measure finite where a
    /// `Ref` closes a cycle. Printing enters a reference only once at a time,
    /// so it descends through each target at most once: the heights of the
    /// name's tree and of every reference's target add up to a bound on how
    /// deep it goes.
    ///
    /// The size a reference or a pack expansion adds shows only when the name
    /// is printed. A name with either is printed once here, which few names
    /// pay for.
    bool canBeTakenApart(const Node *root, size_t sizeLimit) {
        clearMeasures();
        std::unordered_set<const Node *> references;
        std::vector<const Node *> treeRoots{root};
        size_t totalHeight = 0;
        hasPackExpansion = false;
        // A node, and whether its children are measured already.
        std::vector<std::pair<const Node *, bool>> pending;
        while (!treeRoots.empty()) {
            const Node *treeRoot = treeRoots.back();
            treeRoots.pop_back();
            pending.emplace_back(treeRoot, false);
            while (!pending.empty()) {
                auto [node, childrenAreMeasured] = pending.back();
                pending.pop_back();
                if (measureByNode.count(node) != 0) {
                    continue;
                }
                std::vector<const Node *> children = childrenOf(node);
                if (node->getKind() == Node::KForwardTemplateReference) {
                    if (references.insert(node).second) {
                        treeRoots.insert(treeRoots.end(), children.begin(), children.end());
                    }
                    children.clear();
                }
                if (!childrenAreMeasured) {
                    pending.emplace_back(node, true);
                    for (const Node *child : children) {
                        if (measureByNode.count(child) == 0) {
                            pending.emplace_back(child, false);
                        }
                    }
                    continue;
                }
                TreeMeasure measure;
                measure.printedSize = printedSizeOfNode + textSizeOf(node);
                for (const Node *child : children) {
                    const TreeMeasure &childMeasure = measureByNode[child];
                    measure.height = std::max(measure.height, childMeasure.height + 1);
                    measure.printedSize = saturatingSum(measure.printedSize, childMeasure.printedSize);
                }
                if (measure.height > maximumTreeHeight || measure.printedSize > sizeLimit) {
                    return false;
                }
                hasPackExpansion = hasPackExpansion || expandsPack(node);
                measureByNode[node] = measure;
            }
            totalHeight += measureByNode[treeRoot].height;
            if (totalHeight > maximumTreeHeight) {
                return false;
            }
        }
        hasForwardReferences = !references.empty();
        if (!hasForwardReferences && !hasPackExpansion) {
            return true;
        }
        BoundedOutputBuffer buffer(sizeLimit);
        root->print(buffer);
        return !buffer.isExceeded();
    }

    /// Calls `body` with every named type `node` uses as a type and the
    /// type's scope path (never empty): a template before the types its
    /// argument lists use.
    template <typename Body>
    void forEachNamedType(const Node *node, int depth, Body &body) {
        std::unordered_set<const Node *> nodesOnPath;
        forEachNamedType(node, depth, body, nodesOnPath);
    }

    /// Takes `node` off the walk's current path when the walk leaves it.
    struct WalkPathEntry {
        std::unordered_set<const Node *> &nodesOnPath;
        const Node *node;

        ~WalkPathEntry() {
            nodesOnPath.erase(node);
        }
    };

    /// The walk itself. `nodesOnPath` holds the nodes between the root and
    /// `node`. A node met again on its own path is a cycle a forward template
    /// reference closed, and the walk turns back there: in an acyclic tree no
    /// node is its own ancestor. The depth limit alone let a name whose types
    /// loop back on themselves several ways at once branch on every turn
    /// until the limit, which for `__ZcvT_IPFS_S_S_EEv` is about 3^21 nodes.
    ///
    /// References that lead to one another through several others can still be
    /// followed in very many orders without any path repeating a node, so the
    /// walks of one name share `remainingWalkSteps`.
    template <typename Body>
    void forEachNamedType(const Node *node, int depth, Body &body, std::unordered_set<const Node *> &nodesOnPath) {
        if (node == nullptr || depth > maximumTypeDepth || remainingWalkSteps == 0 || !nodesOnPath.insert(node).second) {
            return;
        }
        --remainingWalkSteps;
        WalkPathEntry pathEntry{nodesOnPath, node};
        if (isNamedType(node)) {
            ScopePath path;
            appendPath(node, nullptr, path);
            if (path.empty()) {
                return;
            }
            std::vector<const Node *> argumentLists;
            for (const ScopeComponent &component : path) {
                argumentLists.push_back(component.templateArguments);
            }
            body(node, std::move(path));
            for (const Node *argumentList : argumentLists) {
                forEachNamedType(argumentList, depth + 1, body, nodesOnPath);
            }
            return;
        }
        if (!isTypeConstructor(node)) {
            return;
        }
        for (const Node *child : childrenOf(node)) {
            forEachNamedType(child, depth + 1, body, nodesOnPath);
        }
    }

    /// Records every named type `node` uses as a type.
    void collectTypes(const Node *node, int depth) {
        auto record = [this](const Node *type, ScopePath path) {
            const auto measure = measureByNode.find(type);
            if (measure != measureByNode.end()) {
                referencedTypeSize = saturatingSum(referencedTypeSize, measure->second.printedSize);
            }
            referencedTypes.push_back(std::move(path));
        };
        forEachNamedType(node, depth, record);
    }

    /// Whether the referenced types stay within `sizeLimit` spelled out. The
    /// measure of a type counts neither what a forward template reference in
    /// it leads to nor the repeats of a pack expansion, so with one in the
    /// name they are spelled out here.
    bool referencedTypesStayWithin(size_t sizeLimit) const {
        if (referencedTypeSize > sizeLimit) {
            return false;
        }
        if (!hasForwardReferences && !hasPackExpansion) {
            return true;
        }
        size_t printedSize = 0;
        for (const ScopePath &path : referencedTypes) {
            for (const ScopeComponent &component : path) {
                const CPlusPlusDemanglerText text = component.nameText();
                printedSize = saturatingSum(printedSize, text.length);
                if (text.bytes == nullptr || printedSize > sizeLimit) {
                    return false;
                }
            }
        }
        return true;
    }

    /// Prints a part of the signature into `part` with `print`, and records
    /// where it spells the named types `typeRoots` use as types.
    template <typename Print>
    void printSignaturePart(PrintedSignaturePart &part, const std::vector<const Node *> &typeRoots, Print print) {
        std::unordered_set<const Node *> typeNodes;
        auto insert = [&typeNodes](const Node *node, ScopePath) {
            typeNodes.insert(node);
        };
        for (const Node *typeRoot : typeRoots) {
            forEachNamedType(typeRoot, 0, insert);
        }
        TypeRecordingOutputBuffer buffer(typeNodes);
        print(buffer);
        if (buffer.isExceeded()) {
            part.isPresent = false;
            return;
        }
        part.text = buffer.text();
        std::vector<TypeRecordingOutputBuffer::Record> records = std::move(buffer.records);
        std::sort(records.begin(), records.end(), [](const auto &left, const auto &right) {
            return left.start != right.start ? left.start < right.start : left.end > right.end;
        });
        for (const TypeRecordingOutputBuffer::Record &record : records) {
            ScopePath path;
            appendPath(record.node, nullptr, path);
            part.types.push_back(SignatureType{record.start, record.end, std::move(path)});
        }
    }

    PrintedSignaturePart &parametersPart() {
        if (!parameters.isComputed) {
            parameters.isComputed = true;
            if (function != nullptr) {
                parameters.isPresent = true;
                const std::vector<const Node *> typeRoots(function->getParams().begin(), function->getParams().end());
                printSignaturePart(parameters, typeRoots, [this](OutputBuffer &buffer) {
                    buffer += "(";
                    function->getParams().printWithComma(buffer);
                    buffer += ")";
                });
            }
        }
        return parameters;
    }

    PrintedSignaturePart &returnTypePart() {
        if (!returnType.isComputed) {
            returnType.isComputed = true;
            if (function != nullptr && function->getReturnType() != nullptr) {
                returnType.isPresent = true;
                const Node *type = function->getReturnType();
                printSignaturePart(returnType, {type}, [type](OutputBuffer &buffer) {
                    type->print(buffer);
                });
            }
        }
        return returnType;
    }

    PrintedSignaturePart *signaturePart(CPlusPlusDemanglerSignaturePart part) {
        switch (part) {
        case CPlusPlusDemanglerSignaturePartParameters:
            return &parametersPart();
        case CPlusPlusDemanglerSignaturePartReturnType:
            return &returnTypePart();
        }
        return nullptr;
    }

    const SignatureType *signatureType(CPlusPlusDemanglerSignaturePart part, size_t typeIndex) {
        PrintedSignaturePart *printedPart = signaturePart(part);
        if (printedPart == nullptr || typeIndex >= printedPart->types.size()) {
            return nullptr;
        }
        return &printedPart->types[typeIndex];
    }

    void collectTemplateArgumentTypes(const ScopePath &path) {
        for (const ScopeComponent &component : path) {
            collectTypes(component.templateArguments, 0);
            if (component.function != nullptr) {
                collectFunctionSignatureTypes(component.function);
            }
        }
    }

    void collectFunctionSignatureTypes(const FunctionEncoding *encoding) {
        for (Node *parameter : encoding->getParams()) {
            collectTypes(parameter, 0);
        }
        collectTypes(encoding->getReturnType(), 0);
    }

    // ===== Analysis =====

    bool analyzeFunction(const FunctionEncoding *encoding) {
        if (!takeName(encoding->getName())) {
            return false;
        }
        function = encoding;
        kind = CPlusPlusDemanglerSymbolKindFunction;
        const Node *entityName = entity.name == nullptr ? nullptr : withoutAbiTags(entity.name);
        if (entityName != nullptr && entityName->getKind() == Node::KCtorDtorName) {
            static_cast<const CtorDtorName *>(entityName)->match([&](const Node *, bool isDestructor, int variant) {
                kind = isDestructor ? CPlusPlusDemanglerSymbolKindDestructor : CPlusPlusDemanglerSymbolKindConstructor;
                constructorOrDestructorVariant = variant;
            });
        }
        Qualifiers cvQualifiers = encoding->getCVQuals();
        if (cvQualifiers & QualConst) {
            qualifiers |= CPlusPlusDemanglerQualifierConst;
        }
        if (cvQualifiers & QualVolatile) {
            qualifiers |= CPlusPlusDemanglerQualifierVolatile;
        }
        if (cvQualifiers & QualRestrict) {
            qualifiers |= CPlusPlusDemanglerQualifierRestrict;
        }
        if (encoding->getRefQual() == FrefQualLValue) {
            qualifiers |= CPlusPlusDemanglerQualifierLValueReference;
        } else if (encoding->getRefQual() == FrefQualRValue) {
            qualifiers |= CPlusPlusDemanglerQualifierRValueReference;
        }
        collectFunctionSignatureTypes(encoding);
        collectTemplateArgumentTypes(scope);
        collectTypes(entity.templateArguments, 0);
        return true;
    }

    /// A function, or else a variable.
    bool analyzeEncoding(const Node *encoding) {
        if (encoding->getKind() == Node::KFunctionEncoding) {
            return analyzeFunction(static_cast<const FunctionEncoding *>(encoding));
        }
        if (!takeName(encoding)) {
            return false;
        }
        kind = CPlusPlusDemanglerSymbolKindVariable;
        collectTemplateArgumentTypes(scope);
        collectTypes(entity.templateArguments, 0);
        return true;
    }

    /// A name about a type: filed under the type when it has a name, at
    /// global scope otherwise.
    bool analyzeTypeTarget(const Node *type) {
        if (!isNamedType(type)) {
            unnamedEntity = type;
            collectTypes(type, 0);
            return true;
        }
        appendPath(type, nullptr, scope);
        if (scope.empty()) {
            return false;
        }
        entity = scope.back();
        entity.templateArguments = nullptr;
        entity.printedName.clear();
        entity.printedBaseName.clear();
        collectTemplateArgumentTypes(scope);
        return true;
    }

    bool analyzeSpecialName(std::string_view special, const Node *child) {
        struct SpecialKind {
            std::string_view prefix;
            CPlusPlusDemanglerSymbolKind kind;
        };
        static constexpr SpecialKind aboutAType[] = {
            {"vtable for ", CPlusPlusDemanglerSymbolKindVirtualTable},
            {"VTT for ", CPlusPlusDemanglerSymbolKindVirtualTableTable},
            {"typeinfo for ", CPlusPlusDemanglerSymbolKindTypeInfo},
            {"typeinfo name for ", CPlusPlusDemanglerSymbolKindTypeInfoName},
        };
        static constexpr SpecialKind aboutAFunction[] = {
            {"non-virtual thunk to ", CPlusPlusDemanglerSymbolKindNonVirtualThunk},
            {"virtual thunk to ", CPlusPlusDemanglerSymbolKindVirtualThunk},
            {"covariant return thunk to ", CPlusPlusDemanglerSymbolKindCovariantReturnThunk},
        };
        static constexpr SpecialKind aboutAVariable[] = {
            {"guard variable for ", CPlusPlusDemanglerSymbolKindGuardVariable},
            {"reference temporary for ", CPlusPlusDemanglerSymbolKindReferenceTemporary},
            {"thread-local wrapper routine for ", CPlusPlusDemanglerSymbolKindThreadLocalWrapper},
            {"thread-local initialization routine for ", CPlusPlusDemanglerSymbolKindThreadLocalInitializer},
        };
        static constexpr SpecialKind aboutSomethingUnnamed[] = {
            {"template parameter object for ", CPlusPlusDemanglerSymbolKindTemplateParameterObject},
            {"initializer for module ", CPlusPlusDemanglerSymbolKindModuleInitializer},
        };
        for (const SpecialKind &candidate : aboutAType) {
            if (special == candidate.prefix) {
                kind = candidate.kind;
                return analyzeTypeTarget(child);
            }
        }
        for (const SpecialKind &candidate : aboutAFunction) {
            if (special == candidate.prefix) {
                if (!analyzeEncoding(child)) {
                    return false;
                }
                kind = candidate.kind;
                return true;
            }
        }
        for (const SpecialKind &candidate : aboutAVariable) {
            if (special == candidate.prefix) {
                if (!analyzeEncoding(child)) {
                    return false;
                }
                kind = candidate.kind;
                function = nullptr;
                qualifiers = 0;
                constructorOrDestructorVariant = -1;
                return true;
            }
        }
        for (const SpecialKind &candidate : aboutSomethingUnnamed) {
            if (special == candidate.prefix) {
                kind = candidate.kind;
                unnamedEntity = child;
                return true;
            }
        }
        if (special == "invocation function for block in ") {
            // The block takes the scope and name of the function it sits in,
            // but none of that function's signature.
            if (!analyzeEncoding(child)) {
                return false;
            }
            kind = CPlusPlusDemanglerSymbolKindBlockInvocation;
            function = nullptr;
            qualifiers = 0;
            constructorOrDestructorVariant = -1;
            return true;
        }
        return false;
    }

    bool analyze() {
        const Node *node = root;
        if (node->getKind() == Node::KDotSuffix) {
            static_cast<const DotSuffix *>(node)->match([&](const Node *prefix, std::string_view dotSuffix) {
                node = prefix;
                suffix = dotSuffix;
                hasSuffix = true;
            });
        }
        switch (node->getKind()) {
        case Node::KFunctionEncoding:
            return analyzeFunction(static_cast<const FunctionEncoding *>(node));
        case Node::KSpecialName: {
            bool isAnalyzed = false;
            static_cast<const SpecialName *>(node)->match([&](std::string_view special, const Node *child) {
                isAnalyzed = analyzeSpecialName(special, child);
            });
            return isAnalyzed;
        }
        case Node::KCtorVtableSpecialName: {
            // "construction vtable for First-in-Second": filed under Second,
            // the complete class being constructed.
            bool isAnalyzed = false;
            static_cast<const CtorVtableSpecialName *>(node)->match([&](const Node *firstType, const Node *secondType) {
                kind = CPlusPlusDemanglerSymbolKindConstructionVirtualTable;
                isAnalyzed = analyzeTypeTarget(secondType);
                collectTypes(firstType, 0);
            });
            return isAnalyzed;
        }
        default:
            return analyzeEncoding(node);
        }
    }

    // ===== Texts =====

    CPlusPlusDemanglerText baseNameText() {
        if (unnamedEntity != nullptr) {
            return baseName.get([this](std::string &text) {
                return printText(unnamedEntity, text);
            });
        }
        return entity.baseNameText();
    }
};

namespace {

bool hasItaniumPrefix(const char *name, size_t length) {
    std::string_view text(name, length);
    return text.compare(0, 2, "_Z") == 0 || text.compare(0, 3, "__Z") == 0 || text.compare(0, 4, "___Z") == 0 || text.compare(0, 5, "____Z") == 0;
}

} // namespace

extern "C" {

CPlusPlusDemangler *CPlusPlusDemanglerCreate(void) {
    return new (std::nothrow) CPlusPlusDemangler();
}

void CPlusPlusDemanglerDestroy(CPlusPlusDemangler *demangler) {
    delete demangler;
}

bool CPlusPlusDemanglerParse(CPlusPlusDemangler *demangler, const char *mangledName, size_t length) {
    demangler->clear();
    if (mangledName == nullptr || !hasItaniumPrefix(mangledName, length)) {
        return false;
    }
    demangler->input.assign(mangledName, length);
    demangler->parser.reset(demangler->input, countOfProductionsWithoutHook(demangler->input));
    const size_t sizeLimit = maximumPrintedSize(length);
    const Node *root = demangler->parser.parse();
    if (root == nullptr || !demangler->canBeTakenApart(root, sizeLimit)) {
        demangler->clear();
        return false;
    }
    demangler->root = root;
    // Every node a walk visits adds this much to the printed size, unless a
    // reference leads there, so only names with references can run out.
    const size_t walkStepLimit = sizeLimit / printedSizeOfNode;
    demangler->remainingWalkSteps = walkStepLimit;
    if (!demangler->analyze() || demangler->remainingWalkSteps == 0
        || !demangler->referencedTypesStayWithin(sizeLimit * referencedTypeSizeFactor)) {
        demangler->clear();
        return false;
    }
    // For the walks printing the signature makes, which go over the same
    // types again.
    demangler->remainingWalkSteps = walkStepLimit;
    return true;
}

CPlusPlusDemanglerSymbolKind CPlusPlusDemanglerGetKind(const CPlusPlusDemangler *demangler) {
    return demangler->kind;
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetDemangledName(CPlusPlusDemangler *demangler) {
    return demangler->demangledName.get([demangler](std::string &text) {
        if (demangler->root == nullptr) {
            return false;
        }
        return printText(demangler->root, text);
    });
}

size_t CPlusPlusDemanglerGetScopeComponentCount(const CPlusPlusDemangler *demangler) {
    return demangler->scope.size();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetScopeComponentName(CPlusPlusDemangler *demangler, size_t componentIndex) {
    if (componentIndex >= demangler->scope.size()) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return demangler->scope[componentIndex].nameText();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetScopeComponentBaseName(CPlusPlusDemangler *demangler, size_t componentIndex) {
    if (componentIndex >= demangler->scope.size()) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return demangler->scope[componentIndex].baseNameText();
}

CPlusPlusDemanglerScopeHint CPlusPlusDemanglerGetScopeComponentHint(const CPlusPlusDemangler *demangler, size_t componentIndex) {
    if (componentIndex >= demangler->scope.size()) {
        return CPlusPlusDemanglerScopeHintNone;
    }
    return demangler->scope[componentIndex].hint;
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetBaseName(CPlusPlusDemangler *demangler) {
    if (demangler->root == nullptr) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return demangler->baseNameText();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetTemplateArguments(CPlusPlusDemangler *demangler) {
    return demangler->templateArguments.get([demangler](std::string &text) {
        if (demangler->unnamedEntity != nullptr || demangler->entity.templateArguments == nullptr) {
            return false;
        }
        return printText(demangler->entity.templateArguments, text);
    });
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetParameters(CPlusPlusDemangler *demangler) {
    return demangler->parametersPart().textValue();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetReturnType(CPlusPlusDemangler *demangler) {
    return demangler->returnTypePart().textValue();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetSuffix(CPlusPlusDemangler *demangler) {
    if (!demangler->hasSuffix) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return CPlusPlusDemanglerText{demangler->suffix.data(), demangler->suffix.size()};
}

uint32_t CPlusPlusDemanglerGetFunctionQualifiers(const CPlusPlusDemangler *demangler) {
    return demangler->qualifiers;
}

int32_t CPlusPlusDemanglerGetConstructorOrDestructorVariant(const CPlusPlusDemangler *demangler) {
    return demangler->constructorOrDestructorVariant;
}

size_t CPlusPlusDemanglerGetReferencedTypeCount(const CPlusPlusDemangler *demangler) {
    return demangler->referencedTypes.size();
}

size_t CPlusPlusDemanglerGetReferencedTypeComponentCount(const CPlusPlusDemangler *demangler, size_t typeIndex) {
    if (typeIndex >= demangler->referencedTypes.size()) {
        return 0;
    }
    return demangler->referencedTypes[typeIndex].size();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetReferencedTypeComponentName(CPlusPlusDemangler *demangler, size_t typeIndex, size_t componentIndex) {
    if (typeIndex >= demangler->referencedTypes.size() || componentIndex >= demangler->referencedTypes[typeIndex].size()) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return demangler->referencedTypes[typeIndex][componentIndex].nameText();
}

size_t CPlusPlusDemanglerGetSignatureTypeCount(CPlusPlusDemangler *demangler, CPlusPlusDemanglerSignaturePart part) {
    const PrintedSignaturePart *printedPart = demangler->signaturePart(part);
    return printedPart == nullptr ? 0 : printedPart->types.size();
}

CPlusPlusDemanglerByteRange CPlusPlusDemanglerGetSignatureTypeRange(CPlusPlusDemangler *demangler, CPlusPlusDemanglerSignaturePart part, size_t typeIndex) {
    const SignatureType *type = demangler->signatureType(part, typeIndex);
    if (type == nullptr) {
        return CPlusPlusDemanglerByteRange{0, 0};
    }
    return CPlusPlusDemanglerByteRange{type->start, type->end};
}

size_t CPlusPlusDemanglerGetSignatureTypeComponentCount(CPlusPlusDemangler *demangler, CPlusPlusDemanglerSignaturePart part, size_t typeIndex) {
    const SignatureType *type = demangler->signatureType(part, typeIndex);
    return type == nullptr ? 0 : type->path.size();
}

CPlusPlusDemanglerText CPlusPlusDemanglerGetSignatureTypeComponentName(CPlusPlusDemangler *demangler, CPlusPlusDemanglerSignaturePart part, size_t typeIndex, size_t componentIndex) {
    const SignatureType *type = demangler->signatureType(part, typeIndex);
    if (type == nullptr || componentIndex >= type->path.size()) {
        return CPlusPlusDemanglerText{nullptr, 0};
    }
    return type->path[componentIndex].nameText();
}

} // extern "C"
