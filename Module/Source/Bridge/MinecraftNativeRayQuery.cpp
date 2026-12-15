// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftNativeRayQuery.h>

#include <SDK/SDK.h>

#include <MinHook.h>
#include <Windows.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <cwchar>
#include <limits>
#include <mutex>
#include <type_traits>
#include <unordered_set>
#include <vector>

namespace Kyber
{
namespace
{
constexpr uintptr_t GameBase = 0x140000000;
constexpr uintptr_t GameImageSize = 0x0E45C000;
constexpr uint32_t GameTimestamp = 0x614AF6B8;
constexpr uintptr_t NativeTypeInfoHead = 0x144742650;
constexpr uintptr_t DataContextCtorAddress = 0x1471DF800;
constexpr uintptr_t PropertyReaderSetAddress = 0x145442490;
constexpr uintptr_t PropertyReaderGetAddress = 0x14543AD40;
constexpr uintptr_t PropertyWriterInitAddress = 0x14543C580;
constexpr uintptr_t PropertyWriterGetAddress = 0x14543DC00;
constexpr uintptr_t PropertyWriterSetAddress = 0x14543E700;
constexpr uintptr_t FullEntityBusInternalFireEventAddress = 0x14114C290;
// Exact loaded entry bytes captured read-only from PID 135564, started
// 2026-10-08T12:08:12.9311061Z, D:\Games\STAR WARS Battlefront II\starwarsbattlefrontii.exe.
// PE identity: timestamp 0x614AF6B8, image size 0x0E45C000. Capture report:
// .toolchains/tmp/ray-native-loaded-capture-20261008-120825.json. The update
// hook target was already detoured in that process and is not used as a native
// function signature here.
constexpr std::array<uint8_t, 24> EventDispatcherEntrySignature{
    0x40, 0x55, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
    0x48, 0x8D, 0xAC, 0x24, 0xF0, 0xFE, 0xFF, 0xFF, 0x48, 0x81, 0xEC, 0x10
};
constexpr std::array<uint8_t, 16> DataContextCtorEntrySignature{
    0x40, 0x53, 0x48, 0x83, 0xEC, 0x20, 0x8B, 0x41, 0x3C, 0x48, 0x89, 0xD3, 0xC1, 0xE8, 0x1B, 0x49
};
constexpr std::array<uint8_t, 16> PropertyReaderSetEntrySignature{
    0x48, 0x89, 0x5C, 0x24, 0x08, 0x48, 0x89, 0x6C, 0x24, 0x10, 0x48, 0x89, 0x74, 0x24, 0x18, 0x57
};
constexpr std::array<uint8_t, 16> PropertyReaderGetEntrySignature{
    0x48, 0x8B, 0x11, 0x48, 0x85, 0xD2, 0x74, 0x30, 0xF6, 0x42, 0x48, 0x40, 0x74, 0x2A, 0x48, 0x8B
};
constexpr std::array<uint8_t, 16> PropertyWriterInitEntrySignature{
    0x48, 0x89, 0x5C, 0x24, 0x08, 0x48, 0x89, 0x6C, 0x24, 0x10, 0x48, 0x89, 0x74, 0x24, 0x18, 0x48
};
constexpr std::array<uint8_t, 16> PropertyWriterGetEntrySignature{
    0x48, 0x8B, 0x11, 0x48, 0x8B, 0x4A, 0x40, 0x48, 0x8B, 0x01, 0x44, 0x0F, 0xB7, 0x40, 0x08, 0xB8
};
// The captured writer-set helper is a short leaf thunk with no .pdata record.
// Its exact eight-byte prefix, including its relative branch, is the guard.
constexpr std::array<uint8_t, 8> PropertyWriterSetEntrySignature{ 0x48, 0x8B, 0x09, 0xE9, 0x68, 0x81, 0xD9, 0xFA };
constexpr uint32_t EventDispatcherFunctionBeginRva = 0x00114C290;
constexpr uint32_t EventDispatcherFunctionEndRva = 0x00114C6EA;
constexpr uint32_t DataContextCtorFunctionBeginRva = 0x0071DF800;
constexpr uint32_t DataContextCtorFunctionEndRva = 0x0071DF86E;
constexpr uint32_t PropertyReaderSetFunctionBeginRva = 0x005442490;
constexpr uint32_t PropertyReaderSetFunctionEndRva = 0x005442521;
constexpr uint32_t PropertyWriterInitFunctionBeginRva = 0x00543C580;
constexpr uint32_t PropertyWriterInitFunctionEndRva = 0x00543C68D;
constexpr uint64_t QueryTimeoutMs = 500;
constexpr size_t MaxOwners = 4096;
constexpr size_t MaxEntities = 65536;
constexpr size_t MaxOwnerEntities = 32768;
constexpr size_t MaxBusAncestors = 256;
constexpr size_t MaxTypeFields = 512;
constexpr size_t MaxNativeTypes = 40000;
constexpr size_t MaxTypeSize = 0x4000;
constexpr size_t MaxNameLength = 96;

const Guid CandidateRayGuid = [] {
    Guid guid{};
    guid.data1 = 0xa3a2cc15;
    guid.data2 = 0x7cb8;
    guid.data3 = 0x4b67;
    constexpr uint8_t tail[8]{ 0xa8, 0xf7, 0x34, 0xf7, 0x47, 0x82, 0x49, 0xb2 };
    std::memcpy(guid.data4, tail, sizeof(tail));
    return guid;
}();
constexpr EventId TriggerOnceEvent = 0x3cc36bda;
constexpr EventId CompletionEvent = 0x436eba5f;
constexpr uint32_t StartPropertyHash = 0x0dc0efa5;
constexpr uint32_t StopPropertyHash = 0x7c89bb7d;
constexpr uint32_t EnabledPropertyHash = 0x0028a000;
constexpr uint32_t ResultPropertyHash = 0xc44b5c4c;
constexpr uint32_t HasHitPropertyHash = 0xb65e2bca;
constexpr uint32_t HitPositionPropertyHash = 0xbaf87829;
constexpr uint32_t OutputPropertyHash = 0xac996e7a;

using Clock = std::chrono::steady_clock;
// Module/Source/SDK/SDK.cpp declares the loaded dispatcher ABI with a mutable
// EntityEvent*; retain that exact native parameter type in both hook and call.
using FireEventFn = void(__fastcall*)(EntityBus*, const DataContainer*, EntityEvent*);
using DataContextCtorFn = void(__fastcall*)(void*, void*);

struct NativeDataContext
{
    const void* bus = nullptr;
    const void* data = nullptr;
    const void* exposed = nullptr;
};

#pragma pack(push, 1)
struct NativeCacheData
{
    uint8_t prefix[0x38]{};
    void* value = nullptr;
    const TypeInfo* valueType = nullptr;
    uint32_t flags = 0;
};

struct NativePropertyReaderBase
{
    NativeCacheData* m_cache = nullptr;
    void* m_defaultValue = nullptr;
};

struct NativePropertyWriterBase
{
    NativeCacheData* m_cache = nullptr;
};
#pragma pack(pop)

static_assert(offsetof(NativeCacheData, value) == 0x38);
static_assert(offsetof(NativeCacheData, valueType) == 0x40);
static_assert(offsetof(NativeCacheData, flags) == 0x48);

using PropertyReaderSetFn = void(__fastcall*)(NativePropertyReaderBase*, const NativeDataContext*, const DataContainer*, int,
    const TypeInfo*, const void*);
using PropertyReaderGetFn = void*(__fastcall*)(const NativePropertyReaderBase*);
using PropertyWriterInitFn = void(__fastcall*)(NativePropertyWriterBase*, const NativeDataContext*, const DataContainer*, int,
    const TypeInfo*, const void*, bool);
using PropertyWriterGetFn = void*(__fastcall*)(const NativePropertyWriterBase*);
using PropertyWriterSetFn = void*(__fastcall*)(const NativePropertyWriterBase*, const void*, bool);

std::atomic<FireEventFn> s_eventTrampoline{ nullptr };
std::atomic<bool> s_eventHookReady{ false };
std::atomic<bool> s_hookInstallInProgress{ false };
std::atomic<uintptr_t> s_pendingBus{ 0 };
std::atomic<uintptr_t> s_pendingData{ 0 };
std::atomic<uint64_t> s_pendingToken{ 0 };
std::atomic<uint64_t> s_completedToken{ 0 };
std::mutex s_eventHookMutex;

struct NativeTypeCacheEntry
{
    const char* name;
    uint16_t basicType;
    uint16_t objectSize;
    const TypeInfo* type = nullptr;
};

// The supported PE's native TypeInfo registry is image-resident and immutable.
// Cache only these required names, and revalidate name/code/size on every hit.
// Calls occur from the serialized Client_PreFrame path, never the event hook.
std::array<NativeTypeCacheEntry, 5> s_nativeTypeCache{{
    { "RayCastEntityData", static_cast<uint16_t>(kTypeCode_Class), 112, nullptr },
    { "RaycastEntityResult", static_cast<uint16_t>(kTypeCode_ValueType), 64, nullptr },
    { "Vec3", static_cast<uint16_t>(kTypeCode_ValueType), 16, nullptr },
    { "Boolean", static_cast<uint16_t>(kTypeCode_Boolean), 1, nullptr },
    { "Float32", static_cast<uint16_t>(kTypeCode_Float32), 4, nullptr },
}};
constexpr uint64_t NativeTypeRegistryRescanBackoffMs = 1000;
uint64_t s_nativeTypeRegistryLastScanMs = 0;
bool s_nativeTypeRegistryScanAttempted = false;

bool Readable(uintptr_t address, size_t size) noexcept
{
    if (!address || !size || address > UINTPTR_MAX - size)
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)) || memory.State != MEM_COMMIT ||
        (memory.Protect & (PAGE_GUARD | PAGE_NOACCESS)))
        return false;
    const uintptr_t region = reinterpret_cast<uintptr_t>(memory.BaseAddress);
    return address >= region && address + size <= region + memory.RegionSize;
}

bool Executable(uintptr_t address, size_t size) noexcept
{
    if (!Readable(address, size))
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)))
        return false;
    const DWORD protection = memory.Protect & 0xff;
    return protection == PAGE_EXECUTE_READ || protection == PAGE_EXECUTE_READWRITE || protection == PAGE_EXECUTE_WRITECOPY;
}

template<typename T>
bool Read(uintptr_t address, T& value) noexcept
{
    static_assert(std::is_trivially_copyable_v<T>);
    if (!Readable(address, sizeof(T)))
        return false;
    SIZE_T copied = 0;
    return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address), &value, sizeof(T), &copied) &&
           copied == sizeof(T);
}

template<typename T>
bool Read(const T* source, T& value) noexcept
{
    return Read(reinterpret_cast<uintptr_t>(source), value);
}

template<size_t Size>
bool NativeEntrySignatureMatches(uintptr_t address, const std::array<uint8_t, Size>& expected) noexcept
{
    if (Size == 0 || address < GameBase || address - GameBase > GameImageSize - Size || !Executable(address, Size))
        return false;
    std::array<uint8_t, Size> actual{};
    return Read(address, actual) && actual == expected;
}

bool RuntimeFunctionBoundsMatch(uintptr_t address, uint32_t expectedBeginRva, uint32_t expectedEndRva) noexcept
{
    if (address != GameBase + expectedBeginRva || expectedBeginRva >= expectedEndRva || expectedEndRva > GameImageSize)
        return false;
    DWORD64 imageBase = 0;
    const PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(address, &imageBase, nullptr);
    return function && imageBase == GameBase && function->BeginAddress == expectedBeginRva &&
           function->EndAddress == expectedEndRva;
}

bool HasNoRuntimeFunctionEntry(uintptr_t address) noexcept
{
    DWORD64 imageBase = 0;
    return RtlLookupFunctionEntry(address, &imageBase, nullptr) == nullptr;
}

bool VerifyEventDispatcherSignature(std::string& reason) noexcept
{
    if (!NativeEntrySignatureMatches(FullEntityBusInternalFireEventAddress, EventDispatcherEntrySignature))
    {
        reason = "entity_event_dispatcher_loaded_signature_mismatch";
        return false;
    }
    if (!RuntimeFunctionBoundsMatch(FullEntityBusInternalFireEventAddress, EventDispatcherFunctionBeginRva,
            EventDispatcherFunctionEndRva))
    {
        reason = "entity_event_dispatcher_runtime_function_boundary_mismatch";
        return false;
    }
    return true;
}

bool VerifyTypedNativeFunctionSignatures(std::string& reason) noexcept
{
    if (!NativeEntrySignatureMatches(DataContextCtorAddress, DataContextCtorEntrySignature) ||
        !RuntimeFunctionBoundsMatch(DataContextCtorAddress, DataContextCtorFunctionBeginRva, DataContextCtorFunctionEndRva))
    {
        reason = "native_data_context_ctor_signature_or_boundary_mismatch";
        return false;
    }
    if (!NativeEntrySignatureMatches(PropertyReaderSetAddress, PropertyReaderSetEntrySignature) ||
        !RuntimeFunctionBoundsMatch(PropertyReaderSetAddress, PropertyReaderSetFunctionBeginRva, PropertyReaderSetFunctionEndRva))
    {
        reason = "native_property_reader_set_signature_or_boundary_mismatch";
        return false;
    }
    // The live capture's pdata binary search found no record for these three
    // leaf helpers. RtlLookupFunctionEntry must likewise report no table entry;
    // their exact captured prefixes are still required before any calls.
    if (!NativeEntrySignatureMatches(PropertyReaderGetAddress, PropertyReaderGetEntrySignature) ||
        !HasNoRuntimeFunctionEntry(PropertyReaderGetAddress))
    {
        reason = "native_property_reader_get_leaf_signature_mismatch";
        return false;
    }
    if (!NativeEntrySignatureMatches(PropertyWriterInitAddress, PropertyWriterInitEntrySignature) ||
        !RuntimeFunctionBoundsMatch(PropertyWriterInitAddress, PropertyWriterInitFunctionBeginRva, PropertyWriterInitFunctionEndRva))
    {
        reason = "native_property_writer_init_signature_or_boundary_mismatch";
        return false;
    }
    if (!NativeEntrySignatureMatches(PropertyWriterGetAddress, PropertyWriterGetEntrySignature) ||
        !HasNoRuntimeFunctionEntry(PropertyWriterGetAddress))
    {
        reason = "native_property_writer_get_leaf_signature_mismatch";
        return false;
    }
    if (!NativeEntrySignatureMatches(PropertyWriterSetAddress, PropertyWriterSetEntrySignature) ||
        !HasNoRuntimeFunctionEntry(PropertyWriterSetAddress))
    {
        reason = "native_property_writer_set_leaf_signature_mismatch";
        return false;
    }
    return true;
}

bool VerifyNativeFunctionBindings(std::string& reason) noexcept
{
    if (!VerifyTypedNativeFunctionSignatures(reason))
        return false;
    if (s_eventHookReady.load(std::memory_order_acquire))
    {
        if (!s_eventTrampoline.load(std::memory_order_acquire) || !Executable(FullEntityBusInternalFireEventAddress, 1) ||
            !RuntimeFunctionBoundsMatch(FullEntityBusInternalFireEventAddress, EventDispatcherFunctionBeginRva,
                EventDispatcherFunctionEndRva))
        {
            reason = "installed_entity_event_hook_binding_or_boundary_lost";
            return false;
        }
        return true;
    }
    return VerifyEventDispatcherSignature(reason);
}

bool ReadName(uintptr_t address, char (&name)[MaxNameLength]) noexcept
{
    if (!address || address > UINTPTR_MAX - MaxNameLength)
        return false;
    for (size_t base = 0; base < MaxNameLength; base += 16)
    {
        std::array<char, 16> chunk{};
        const size_t count = std::min(chunk.size(), MaxNameLength - base);
        bool copiedChunk = Read(address + base, chunk);
        if (copiedChunk)
        {
            for (size_t index = 0; index < count; ++index)
            {
                name[base + index] = chunk[index];
                const unsigned char c = static_cast<unsigned char>(chunk[index]);
                if (chunk[index] == '\0')
                    return base + index != 0;
                if (c < 32 || c > 126)
                    return false;
            }
            continue;
        }

        // Names may end at a VirtualQuery region boundary. Fall back to
        // bounded one-byte reads only for this final partial chunk.
        for (size_t index = 0; index < count; ++index)
        {
            char value = 0;
            if (!Read(address + base + index, value))
                return false;
            name[base + index] = value;
            const unsigned char c = static_cast<unsigned char>(value);
            if (value == '\0')
                return base + index != 0;
            if (c < 32 || c > 126)
                return false;
        }
    }
    return false;
}

bool ReadTypeName(const TypeInfo* type, char (&name)[MaxNameLength], uint16_t* basicType = nullptr,
    uint16_t* objectSize = nullptr) noexcept
{
    uintptr_t typeAddress = reinterpret_cast<uintptr_t>(type);
    uintptr_t dataAddress = 0;
    if (!Read(typeAddress, dataAddress) || !dataAddress || !Readable(dataAddress, sizeof(TypeInfoData)))
        return false;
    uintptr_t nameAddress = 0;
    uint16_t flags = 0, size = 0;
    if (!Read(dataAddress, nameAddress) || !Read(dataAddress + 8, flags) || !Read(dataAddress + 0x0A, size) ||
        !ReadName(nameAddress, name))
        return false;
    if (basicType)
        *basicType = static_cast<uint16_t>((flags >> 5) & 31);
    if (objectSize)
        *objectSize = size;
    return true;
}

struct RuntimeField
{
    uint16_t offset = 0;
    uint16_t size = 0;
    const TypeInfo* type = nullptr;
};

struct NativeRayResultSchema
{
    const TypeInfo* ownerType = nullptr;
    uintptr_t ownerTypeData = 0;
    uintptr_t fieldArray = 0;
    uint16_t objectSize = 0;
    uint16_t fieldCount = 0;
    RuntimeField startPos, hitPos, normal, hasHit, isTerrainHit, distance, lambda;
    bool normalSupported = false;
    bool verified = false;
};

NativeRayResultSchema s_nativeRayResultSchema;

bool FindRuntimeField(const TypeInfo* ownerType, const char* expectedOwner, const char* fieldName, RuntimeField& output) noexcept
{
    uintptr_t typeAddress = reinterpret_cast<uintptr_t>(ownerType), dataAddress = 0;
    if (!Read(typeAddress, dataAddress) || !dataAddress || !Readable(dataAddress, sizeof(ClassInfoData)))
        return false;

    uintptr_t nameAddress = 0, fieldsAddress = 0;
    uint16_t flags = 0, totalSize = 0, fieldCount = 0;
    if (!Read(dataAddress, nameAddress) || !Read(dataAddress + 8, flags) || !Read(dataAddress + 0x0A, totalSize) ||
        !Read(dataAddress + 0x22, fieldCount) || !Read(dataAddress + 0x30, fieldsAddress))
        return false;
    char ownerName[MaxNameLength]{};
    if (!ReadName(nameAddress, ownerName) || std::strcmp(ownerName, expectedOwner) != 0 || ((flags >> 5) & 31) != kTypeCode_Class ||
        totalSize < sizeof(DataBusPeer) || totalSize > MaxTypeSize || fieldCount == 0 || fieldCount > MaxTypeFields ||
        !fieldsAddress || !Readable(fieldsAddress, static_cast<size_t>(fieldCount) * sizeof(FieldInfoData)))
        return false;

    unsigned found = 0;
    for (uint16_t index = 0; index < fieldCount; ++index)
    {
        FieldInfoData field{};
        if (!Read(fieldsAddress + static_cast<uintptr_t>(index) * sizeof(FieldInfoData), field))
            return false;
        char currentName[MaxNameLength]{};
        if (!ReadName(reinterpret_cast<uintptr_t>(field.name), currentName))
            return false;
        if (std::strcmp(currentName, fieldName) != 0)
            continue;
        if (++found != 1 || field.fieldTypePtr == nullptr || field.fieldOffset >= totalSize)
            return false;
        uint16_t ignoredBasicType = 0, fieldSize = 0;
        char ignoredName[MaxNameLength]{};
        if (!ReadTypeName(field.fieldTypePtr, ignoredName, &ignoredBasicType, &fieldSize) || fieldSize == 0 ||
            static_cast<size_t>(field.fieldOffset) + fieldSize > totalSize)
            return false;
        output = { field.fieldOffset, fieldSize, field.fieldTypePtr };
    }
    return found == 1;
}

uint64_t NowMs() noexcept;

bool TypeIs(const TypeInfo* type, const char* expectedName, uint16_t expectedBasic, size_t expectedSize = 0) noexcept
{
    char name[MaxNameLength]{};
    uint16_t basic = 0, size = 0;
    if (!ReadTypeName(type, name, &basic, &size) || std::strcmp(name, expectedName) != 0 || basic != expectedBasic)
        return false;
    return expectedSize == 0 || size == expectedSize;
}

const TypeInfo* FindNativeType(const char* expectedName) noexcept
{
    if (!expectedName || !*expectedName)
        return nullptr;

    size_t requestedIndex = s_nativeTypeCache.size();
    for (size_t index = 0; index < s_nativeTypeCache.size(); ++index)
    {
        if (std::strcmp(expectedName, s_nativeTypeCache[index].name) == 0)
        {
            requestedIndex = index;
            break;
        }
    }
    if (requestedIndex == s_nativeTypeCache.size())
        return nullptr;

    const auto inSupportedImage = [](uintptr_t address, size_t size) noexcept {
        return size != 0 && size <= GameImageSize && address >= GameBase &&
               address <= GameBase + GameImageSize - size;
    };
    const auto cacheEntryMatches = [&](const NativeTypeCacheEntry& entry) noexcept {
        if (!entry.type)
            return false;
        const uintptr_t typeAddress = reinterpret_cast<uintptr_t>(entry.type);
        uintptr_t typeData = 0;
        if (!inSupportedImage(typeAddress, sizeof(TypeInfo)) || !Read(typeAddress, typeData) ||
            !inSupportedImage(typeData, sizeof(TypeInfoData)))
            return false;
        char actualName[MaxNameLength]{};
        uint16_t actualBasicType = 0, actualSize = 0;
        return ReadTypeName(entry.type, actualName, &actualBasicType, &actualSize) &&
               std::strcmp(actualName, entry.name) == 0 && actualBasicType == entry.basicType && actualSize == entry.objectSize;
    };

    NativeTypeCacheEntry& requested = s_nativeTypeCache[requestedIndex];
    if (requested.type)
    {
        if (cacheEntryMatches(requested))
            return requested.type;
        // A cache entry that no longer matches the exact PE's runtime metadata
        // is discarded immediately and cannot be used for native calls.
        requested.type = nullptr;
    }

    const uint64_t now = NowMs();
    if (s_nativeTypeRegistryScanAttempted && now - s_nativeTypeRegistryLastScanMs < NativeTypeRegistryRescanBackoffMs)
        return nullptr;
    s_nativeTypeRegistryScanAttempted = true;
    s_nativeTypeRegistryLastScanMs = now;

    uintptr_t current = NativeTypeInfoHead;
    std::unordered_set<uintptr_t> seen;
    std::array<unsigned, 5> matches{};
    std::array<bool, 5> ambiguous{};
    try
    {
        seen.reserve(4096);
        for (size_t budget = 0; current && budget < MaxNativeTypes; ++budget)
        {
            if (!inSupportedImage(current, sizeof(TypeInfo)) || !seen.insert(current).second)
                break;
            uintptr_t typeData = 0, next = 0;
            if (!Read(current, typeData) || !Read(current + sizeof(void*), next) ||
                !inSupportedImage(typeData, sizeof(TypeInfoData)))
                break;

            char name[MaxNameLength]{};
            uint16_t basicType = 0, objectSize = 0;
            const TypeInfo* type = reinterpret_cast<const TypeInfo*>(current);
            if (!ReadTypeName(type, name, &basicType, &objectSize))
                break;
            for (size_t index = 0; index < s_nativeTypeCache.size(); ++index)
            {
                NativeTypeCacheEntry& entry = s_nativeTypeCache[index];
                if (std::strcmp(name, entry.name) != 0)
                    continue;
                if (++matches[index] != 1)
                {
                    entry.type = nullptr;
                    ambiguous[index] = true;
                    continue;
                }
                if (basicType == entry.basicType && objectSize == entry.objectSize)
                    entry.type = type;
                else
                    entry.type = nullptr;
            }

            bool allFound = true;
            for (size_t index = 0; index < s_nativeTypeCache.size(); ++index)
            {
                if (matches[index] == 0)
                {
                    allFound = false;
                    break;
                }
            }
            if (allFound)
                break;
            current = next;
        }
    }
    catch (...)
    {
        // Any already discovered pointers remain individually validated on
        // use. The one-second retry bound limits rescans if allocation failed.
    }

    for (size_t index = 0; index < s_nativeTypeCache.size(); ++index)
    {
        if (ambiguous[index])
            s_nativeTypeCache[index].type = nullptr;
    }
    if (requested.type && cacheEntryMatches(requested))
        return requested.type;
    requested.type = nullptr;
    return nullptr;
}

bool EnsureNativeRayResultSchema(const TypeInfo* resultType, std::string& reason) noexcept
{
    reason.clear();
    const TypeInfo* vec3Type = FindNativeType("Vec3");
    const TypeInfo* boolType = FindNativeType("Boolean");
    const TypeInfo* floatType = FindNativeType("Float32");
    char resultName[MaxNameLength]{};
    uint16_t resultBasic = 0, resultSize = 0;
    uintptr_t typeAddress = reinterpret_cast<uintptr_t>(resultType), typeData = 0;
    uintptr_t fieldsAddress = 0;
    uint16_t fieldCount = 0;
    if (!resultType || !vec3Type || !boolType || !floatType ||
        !TypeIs(resultType, "RaycastEntityResult", kTypeCode_ValueType, 64) ||
        !ReadTypeName(resultType, resultName, &resultBasic, &resultSize) || resultBasic != kTypeCode_ValueType ||
        resultSize != 64 || !Read(typeAddress, typeData) || typeData < GameBase || typeData > GameBase + GameImageSize - 0x58 ||
        !Read(typeData + 0x50, fieldsAddress) || !Read(typeData + 0x22, fieldCount) || fieldCount == 0 ||
        fieldCount > MaxTypeFields || fieldsAddress < GameBase ||
        fieldsAddress > GameBase + GameImageSize - static_cast<uintptr_t>(fieldCount) * sizeof(FieldInfoData))
    {
        reason = "native_raycast_result_value_type_metadata_unavailable";
        s_nativeRayResultSchema = {};
        return false;
    }

    if (s_nativeRayResultSchema.verified && s_nativeRayResultSchema.ownerType == resultType &&
        s_nativeRayResultSchema.ownerTypeData == typeData && s_nativeRayResultSchema.objectSize == resultSize &&
        s_nativeRayResultSchema.fieldArray == fieldsAddress && s_nativeRayResultSchema.fieldCount == fieldCount)
        return true;

    // The TypeInfo head and field array live in the supported PE image. Parse
    // this schema once, then reuse only these verified native field locations;
    // each query still reads the actual 64-byte result value afresh.
    NativeRayResultSchema schema{};
    schema.ownerType = resultType;
    schema.ownerTypeData = typeData;
    schema.fieldArray = fieldsAddress;
    schema.objectSize = resultSize;
    schema.fieldCount = fieldCount;
    unsigned foundStart = 0, foundHit = 0, foundNormal = 0, foundHasHit = 0, foundTerrain = 0, foundDistance = 0, foundLambda = 0;
    for (uint16_t index = 0; index < fieldCount; ++index)
    {
        FieldInfoData field{};
        if (!Read(fieldsAddress + static_cast<uintptr_t>(index) * sizeof(FieldInfoData), field) || !field.fieldTypePtr)
        {
            reason = "native_raycast_result_field_metadata_unreadable";
            s_nativeRayResultSchema = {};
            return false;
        }
        char fieldName[MaxNameLength]{}, fieldTypeName[MaxNameLength]{};
        uint16_t fieldBasic = 0, fieldSize = 0;
        if (!ReadName(reinterpret_cast<uintptr_t>(field.name), fieldName) ||
            !ReadTypeName(field.fieldTypePtr, fieldTypeName, &fieldBasic, &fieldSize) || fieldSize == 0 ||
            static_cast<size_t>(field.fieldOffset) + fieldSize > resultSize)
        {
            reason = "native_raycast_result_field_type_or_bounds_invalid";
            s_nativeRayResultSchema = {};
            return false;
        }
        RuntimeField value{ field.fieldOffset, fieldSize, field.fieldTypePtr };
        if (std::strcmp(fieldName, "StartPos") == 0)
        {
            ++foundStart;
            schema.startPos = value;
            if (field.fieldTypePtr != vec3Type || fieldBasic != kTypeCode_ValueType ||
                std::strcmp(fieldTypeName, "Vec3") != 0 || fieldSize != sizeof(Vec3))
                reason = "native_raycast_result_startpos_type_mismatch";
        }
        else if (std::strcmp(fieldName, "HitPos") == 0)
        {
            ++foundHit;
            schema.hitPos = value;
            if (field.fieldTypePtr != vec3Type || fieldBasic != kTypeCode_ValueType ||
                std::strcmp(fieldTypeName, "Vec3") != 0 || fieldSize != sizeof(Vec3))
                reason = "native_raycast_result_hitpos_type_mismatch";
        }
        else if (std::strcmp(fieldName, "Normal") == 0)
        {
            ++foundNormal;
            schema.normal = value;
            if (field.fieldTypePtr != vec3Type || fieldBasic != kTypeCode_ValueType ||
                std::strcmp(fieldTypeName, "Vec3") != 0 || fieldSize != sizeof(Vec3))
                reason = "native_raycast_result_normal_type_mismatch";
        }
        else if (std::strcmp(fieldName, "HasHit") == 0)
        {
            ++foundHasHit;
            schema.hasHit = value;
            if (field.fieldTypePtr != boolType || fieldBasic != kTypeCode_Boolean ||
                std::strcmp(fieldTypeName, "Boolean") != 0 || fieldSize != sizeof(bool))
                reason = "native_raycast_result_hashit_type_mismatch";
        }
        else if (std::strcmp(fieldName, "IsTerrainHit") == 0)
        {
            ++foundTerrain;
            schema.isTerrainHit = value;
            if (field.fieldTypePtr != boolType || fieldBasic != kTypeCode_Boolean ||
                std::strcmp(fieldTypeName, "Boolean") != 0 || fieldSize != sizeof(bool))
                reason = "native_raycast_result_terrainhit_type_mismatch";
        }
        else if (std::strcmp(fieldName, "Distance") == 0)
        {
            ++foundDistance;
            schema.distance = value;
            if (field.fieldTypePtr != floatType || fieldBasic != kTypeCode_Float32 ||
                std::strcmp(fieldTypeName, "Float32") != 0 || fieldSize != sizeof(float))
                reason = "native_raycast_result_distance_type_mismatch";
        }
        else if (std::strcmp(fieldName, "Lambda") == 0)
        {
            ++foundLambda;
            schema.lambda = value;
            if (field.fieldTypePtr != floatType || fieldBasic != kTypeCode_Float32 ||
                std::strcmp(fieldTypeName, "Float32") != 0 || fieldSize != sizeof(float))
                reason = "native_raycast_result_lambda_type_mismatch";
        }
        if (!reason.empty())
        {
            s_nativeRayResultSchema = {};
            return false;
        }
    }
    if (foundStart != 1 || foundHit != 1 || foundNormal > 1 || foundHasHit != 1 || foundTerrain != 1 ||
        foundDistance != 1 || foundLambda != 1)
    {
        reason = "native_raycast_result_required_fields_missing_or_duplicated";
        s_nativeRayResultSchema = {};
        return false;
    }
    schema.normalSupported = foundNormal == 1;
    schema.verified = true;
    s_nativeRayResultSchema = schema;
    return true;
}

bool SameRuntimeType(const TypeInfo* actual, const TypeInfo* expected) noexcept
{
    char expectedName[MaxNameLength]{}, actualName[MaxNameLength]{};
    uint16_t expectedBasic = 0, actualBasic = 0, expectedSize = 0, actualSize = 0;
    return expected && actual && ReadTypeName(expected, expectedName, &expectedBasic, &expectedSize) &&
           ReadTypeName(actual, actualName, &actualBasic, &actualSize) && std::strcmp(expectedName, actualName) == 0 &&
           expectedBasic == actualBasic && expectedSize == actualSize;
}

bool IsFinite(const Vec3& value) noexcept
{
    return std::isfinite(value.x) && std::isfinite(value.y) && std::isfinite(value.z);
}

float Length(const Vec3& value) noexcept
{
    return std::sqrt(value.x * value.x + value.y * value.y + value.z * value.z);
}

bool Near(const Vec3& a, const Vec3& b, float tolerance) noexcept
{
    return std::abs(a.x - b.x) <= tolerance && std::abs(a.y - b.y) <= tolerance && std::abs(a.z - b.z) <= tolerance;
}

uint64_t NowMs() noexcept
{
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count());
}

uint32_t HashQuick(const char* text) noexcept
{
    if (!text)
        return 0;
    uint32_t hash = 5381;
    for (const auto* current = reinterpret_cast<const uint8_t*>(text); *current != 0; ++current)
        hash = hash * 33 ^ static_cast<uint32_t>(*current);
    return hash;
}

bool RayPortHashesMatch() noexcept
{
    return HashQuick("Start") == StartPropertyHash && HashQuick("Stop") == StopPropertyHash &&
           HashQuick("Enabled") == EnabledPropertyHash && HashQuick("Result") == ResultPropertyHash &&
           HashQuick("HasHit") == HasHitPropertyHash && HashQuick("HitPosition") == HitPositionPropertyHash &&
           HashQuick("Output") == OutputPropertyHash && HashQuick("TriggerOnce") == TriggerOnceEvent;
}

bool DataHasGuid(const DataContainer* data, const Guid& expected) noexcept
{
    uintptr_t address = reinterpret_cast<uintptr_t>(data);
    if (address < sizeof(Guid) || !Readable(address - sizeof(Guid), sizeof(Guid) + 0x10))
        return false;
    uint16_t flags = 0;
    Guid instance{};
    // DataContainer's runtime ABI places m_dcFlags after the type pointer and
    // refcount. The serialized EBX field offsets are unrelated to this value.
    constexpr uintptr_t DataContainerFlagsOffset = sizeof(void*) + sizeof(TypeInfo*) + sizeof(uint32_t);
    if (!Read(address + DataContainerFlagsOffset, flags) || (flags & DataContainer::HasGuid) == 0 ||
        !Read(address - sizeof(Guid), instance))
        return false;
    return instance.Equals(expected);
}

bool IsCandidateCompletion(EntityBus* bus, const DataContainer* data, EntityEvent* event) noexcept
{
    int eventId = 0;
    if (!event || !Read(reinterpret_cast<uintptr_t>(event) + sizeof(void*), eventId) || eventId != CompletionEvent)
        return false;
    const uint64_t pending = s_pendingToken.load(std::memory_order_acquire);
    if (pending == 0 || reinterpret_cast<uintptr_t>(bus) != s_pendingBus.load(std::memory_order_relaxed) ||
        reinterpret_cast<uintptr_t>(data) != s_pendingData.load(std::memory_order_relaxed))
        return false;
    return true;
}

void __fastcall FullEntityBusInternalFireEventHook(EntityBus* bus, const DataContainer* data, EntityEvent* event)
{
    while (s_hookInstallInProgress.load(std::memory_order_acquire))
        SwitchToThread();
    const FireEventFn trampoline = s_eventTrampoline.load(std::memory_order_acquire);
    if (trampoline)
        trampoline(bus, data, event);
    else
        return;

    if (!IsCandidateCompletion(bus, data, event))
        return;
    const uint64_t pending = s_pendingToken.load(std::memory_order_acquire);
    if (pending != 0)
        s_completedToken.store(pending, std::memory_order_release);
}

bool ReadProperty(EntityBus* bus, const DataContainer* data, const char* fieldName, const TypeInfo* expectedType,
    void* output, size_t outputSize, std::string& reason) noexcept
{
    if (!bus || !data || !expectedType || !output || outputSize == 0 || !VerifyTypedNativeFunctionSignatures(reason))
    {
        if (reason.empty())
            reason = "typed_property_context_unavailable";
        return false;
    }
    NativeDataContext context;
    reinterpret_cast<DataContextCtorFn>(DataContextCtorAddress)(bus, &context);
    NativePropertyReaderBase reader;
    reinterpret_cast<PropertyReaderSetFn>(PropertyReaderSetAddress)(
        &reader, &context, data, static_cast<int>(HashQuick(fieldName)), expectedType, nullptr);
    uint32_t cacheFlags = 0;
    if (!reader.m_cache || !Readable(reinterpret_cast<uintptr_t>(reader.m_cache), sizeof(NativeCacheData)) ||
        !Read(reinterpret_cast<uintptr_t>(reader.m_cache) + offsetof(NativeCacheData, flags), cacheFlags) || (cacheFlags & (1u << 6)) == 0)
    {
        reason = std::string("typed_property_not_connected:") + fieldName;
        return false;
    }
    const TypeInfo* cachedType = nullptr;
    if (!Read(reinterpret_cast<uintptr_t>(reader.m_cache) + offsetof(NativeCacheData, valueType), cachedType) ||
        cachedType != expectedType || !SameRuntimeType(cachedType, expectedType))
    {
        reason = std::string("typed_property_cache_type_mismatch:") + fieldName;
        return false;
    }
    const void* value = reinterpret_cast<PropertyReaderGetFn>(PropertyReaderGetAddress)(&reader);
    if (!value || !Readable(reinterpret_cast<uintptr_t>(value), outputSize))
    {
        reason = std::string("typed_property_value_unavailable:") + fieldName;
        return false;
    }
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), value, output, outputSize, &copied) || copied != outputSize)
    {
        reason = std::string("typed_property_read_failed:") + fieldName;
        return false;
    }
    return true;
}

bool WriteProperty(EntityBus* bus, const DataContainer* data, const char* fieldName, const TypeInfo* expectedType,
    void* value, size_t valueSize, std::string& reason) noexcept
{
    if (!bus || !data || !expectedType || !value || !VerifyTypedNativeFunctionSignatures(reason))
    {
        if (reason.empty())
            reason = "typed_writer_context_unavailable";
        return false;
    }
    char typeName[MaxNameLength]{};
    uint16_t ignoredBasic = 0, nativeSize = 0;
    if (!ReadTypeName(expectedType, typeName, &ignoredBasic, &nativeSize) || nativeSize != valueSize)
    {
        reason = std::string("typed_writer_size_mismatch:") + fieldName;
        return false;
    }
    NativeDataContext context;
    reinterpret_cast<DataContextCtorFn>(DataContextCtorAddress)(bus, &context);
    NativePropertyWriterBase writer;
    reinterpret_cast<PropertyWriterInitFn>(PropertyWriterInitAddress)(
        &writer, &context, data, static_cast<int>(HashQuick(fieldName)), expectedType, nullptr, false);
    const TypeInfo* cachedType = nullptr;
    if (!writer.m_cache || !Readable(reinterpret_cast<uintptr_t>(writer.m_cache), sizeof(NativeCacheData)) ||
        !Read(reinterpret_cast<uintptr_t>(writer.m_cache) + offsetof(NativeCacheData, valueType), cachedType) ||
        cachedType != expectedType || !SameRuntimeType(cachedType, expectedType) ||
        reinterpret_cast<PropertyWriterGetFn>(PropertyWriterGetAddress)(&writer) == nullptr)
    {
        reason = std::string("typed_writer_not_connected:") + fieldName;
        return false;
    }
    reinterpret_cast<PropertyWriterSetFn>(PropertyWriterSetAddress)(&writer, value, true);
    return true;
}

struct FoundCandidate
{
    NativeEntity* entity = nullptr;
    EntityBus* bus = nullptr;
    const GameObjectData* data = nullptr;
    Guid instanceGuid{};
};

bool FindCandidateInRoot(SubLevel* root, FoundCandidate& candidate, uint64_t& visitedEntities, std::string& reason) noexcept
{
    if (!root)
    {
        reason = "client_root_sublevel_unavailable";
        return false;
    }
    std::vector<EntityOwner*> ownerQueue;
    std::unordered_set<uintptr_t> seenOwners, seenEntities;
    try
    {
        ownerQueue.push_back(root);
        seenOwners.insert(reinterpret_cast<uintptr_t>(root));
    }
    catch (...)
    {
        reason = "owner_scan_allocation_failed";
        return false;
    }

    // A level's child/sibling links are a separate tree from EntityOwner's
    // m_firstChild list. Walk both trees so a prefab installed in a nested
    // client SubLevel is still found from GameWorld::m_rootLevel.
    std::vector<SubLevel*> levelQueue;
    std::unordered_set<uintptr_t> seenLevels;
    try
    {
        levelQueue.push_back(root);
        seenLevels.insert(reinterpret_cast<uintptr_t>(root));
    }
    catch (...)
    {
        reason = "sublevel_scan_allocation_failed";
        return false;
    }
    for (size_t levelIndex = 0; levelIndex < levelQueue.size(); ++levelIndex)
    {
        if (levelQueue.size() > MaxOwners)
        {
            reason = "sublevel_scan_budget_exceeded";
            return false;
        }
        SubLevel* level = levelQueue[levelIndex];
        SubLevel* child = nullptr;
        // m_child is at the SDK-declared SubLevel field; use the typed field
        // address rather than a serialized EBX object offset.
        if (!Read(&level->m_child, child))
        {
            reason = "sublevel_child_pointer_unreadable";
            return false;
        }
        std::unordered_set<uintptr_t> siblingChain;
        size_t siblings = 0;
        while (child)
        {
            if (++siblings > MaxOwners)
            {
                reason = "sublevel_sibling_budget_exceeded";
                return false;
            }
            const uintptr_t childAddress = reinterpret_cast<uintptr_t>(child);
            if (!Readable(childAddress, sizeof(SubLevel)))
            {
                reason = "sublevel_child_unreadable";
                return false;
            }
            bool firstSiblingVisit = false;
            bool firstLevelVisit = false;
            try
            {
                firstSiblingVisit = siblingChain.insert(childAddress).second;
                firstLevelVisit = seenLevels.insert(childAddress).second;
            }
            catch (...)
            {
                reason = "sublevel_scan_allocation_failed";
                return false;
            }
            if (!firstSiblingVisit)
            {
                reason = "sublevel_sibling_cycle";
                return false;
            }
            if (firstLevelVisit)
            {
                try
                {
                    levelQueue.push_back(child);
                    if (seenOwners.insert(childAddress).second)
                        ownerQueue.push_back(child);
                }
                catch (...)
                {
                    reason = "sublevel_scan_allocation_failed";
                    return false;
                }
            }
            SubLevel* nextSibling = nullptr;
            if (!Read(&child->m_sibling, nextSibling))
            {
                reason = "sublevel_sibling_unreadable";
                return false;
            }
            child = nextSibling;
        }
    }

    size_t ownerIndex = 0;
    unsigned matches = 0;
    while (ownerIndex < ownerQueue.size())
    {
        if (ownerQueue.size() > MaxOwners)
        {
            reason = "owner_scan_budget_exceeded";
            return false;
        }
        EntityOwner* owner = ownerQueue[ownerIndex++];
        const uintptr_t ownerAddress = reinterpret_cast<uintptr_t>(owner);
        uintptr_t firstEntityNode = 0;
        EntityOwner* firstChild = nullptr;
        // SDK.cpp's EntityOwner::GetOwnedEntities documents this native list
        // head at +0x10 and the linked-node next pointer at node+sizeof(void*).
        // Read it directly here so the scanner can impose cycle and count bounds
        // instead of calling the SDK helper's unbounded allocating traversal.
        if (!Read(ownerAddress + 0x10, firstEntityNode) || !Read(&owner->m_firstChild, firstChild))
        {
            reason = "owner_tree_unreadable";
            return false;
        }

        EntityOwner* child = firstChild;
        size_t siblings = 0;
        while (child)
        {
            if (++siblings > MaxOwners)
            {
                reason = "owner_sibling_budget_exceeded";
                return false;
            }
            const uintptr_t childAddress = reinterpret_cast<uintptr_t>(child);
            if (!Readable(childAddress, sizeof(EntityOwner)))
            {
                reason = "owner_child_unreadable";
                return false;
            }
            bool firstVisit = false;
            try
            {
                firstVisit = seenOwners.insert(childAddress).second;
            }
            catch (...)
            {
                reason = "owner_scan_allocation_failed";
                return false;
            }
            if (firstVisit)
            {
                try
                {
                    ownerQueue.push_back(child);
                }
                catch (...)
                {
                    reason = "owner_scan_allocation_failed";
                    return false;
                }
            }
            EntityOwner* nextSibling = nullptr;
            if (!Read(&child->m_nextSibling, nextSibling))
            {
                reason = "owner_sibling_unreadable";
                return false;
            }
            child = nextSibling;
        }

        size_t ownerEntityCount = 0;
        uintptr_t node = firstEntityNode;
        while (node)
        {
            if (++ownerEntityCount > MaxOwnerEntities || ++visitedEntities > MaxEntities || node < sizeof(void*))
            {
                reason = "entity_scan_budget_exceeded";
                return false;
            }
            const uintptr_t entityAddress = node - sizeof(void*);
            uintptr_t nextNode = 0;
            if (!Readable(entityAddress, sizeof(NativeEntity)) || !Read(node + sizeof(void*), nextNode))
            {
                reason = "entity_list_unreadable";
                return false;
            }
            bool firstEntityVisit = false;
            try
            {
                firstEntityVisit = seenEntities.insert(entityAddress).second;
            }
            catch (...)
            {
                reason = "entity_scan_allocation_failed";
                return false;
            }
            if (!firstEntityVisit)
            {
                reason = "entity_list_cycle_or_duplicate";
                return false;
            }
            auto* entity = reinterpret_cast<NativeEntity*>(entityAddress);
            const GameObjectData* data = nullptr;
            EntityBus* bus = nullptr;
            if (!Read(&entity->m_data, data) || !Read(&entity->m_entityBus, bus))
            {
                reason = "entity_identity_unreadable";
                return false;
            }
            if (data && DataHasGuid(data, CandidateRayGuid))
            {
                if (++matches != 1)
                {
                    reason = "duplicate_ray_candidate_guid";
                    return false;
                }
                candidate.entity = entity;
                candidate.bus = bus;
                candidate.data = data;
                candidate.instanceGuid = CandidateRayGuid;
            }
            node = nextNode;
        }
    }
    if (matches != 1)
    {
        reason = matches == 0 ? "ray_candidate_guid_not_in_client_root" : "ray_candidate_ambiguous";
        return false;
    }
    return true;
}

} // namespace

MinecraftNativeRayQuery::~MinecraftNativeRayQuery()
{
    Reset();
}

void MinecraftNativeRayQuery::SetEnabled(bool enabled) noexcept
{
    std::lock_guard<std::mutex> lock(m_mutex);
    m_enabled = enabled;
    m_status.enabled = enabled;
    if (!enabled)
    {
        m_queued.reset();
        m_result.reset();
        if (m_pendingRequestId != 0)
            CancelPending(true, "disabled_with_query_in_flight");
        else
            SetReason(MinecraftNativeRayQueryState::Disabled, "ray_query_disabled_by_configuration");
    }
    else if (!m_disarmed)
    {
        SetReason(MinecraftNativeRayQueryState::WaitingForWorld, "waiting_for_verified_client_candidate");
    }
}

bool MinecraftNativeRayQuery::Queue(const MinecraftNativeRayQueryRequest& request) noexcept
{
    if (request.requestId == 0 || !IsFinite(request.start) || !IsFinite(request.stop) ||
        Length(request.stop - request.start) < 0.001f || Length(request.stop - request.start) > 10000.0f)
        return false;
    std::lock_guard<std::mutex> lock(m_mutex);
    if (!m_enabled || m_disarmed || m_queued.has_value() || m_pendingRequestId != 0 || m_result.has_value() ||
        m_discardPendingResult)
        return false;
    m_queued = request;
    return true;
}

void MinecraftNativeRayQuery::Update(GameWorld* world, SubLevel* rootLevel) noexcept
{
    std::lock_guard<std::mutex> lock(m_mutex);
    if (m_preFrameThread == std::thread::id{})
        m_preFrameThread = std::this_thread::get_id();
    if (m_preFrameThread != std::this_thread::get_id())
    {
        m_disarmed = true;
        SetReason(MinecraftNativeRayQueryState::Faulted, "update_not_on_single_client_preframe_thread");
        return;
    }
    if (!m_enabled)
    {
        SetReason(MinecraftNativeRayQueryState::Disabled, "ray_query_disabled_by_configuration");
        return;
    }
    if (m_disarmed)
    {
        SetReason(MinecraftNativeRayQueryState::Faulted, "query_backend_disarmed_until_new_verified_instance");
        return;
    }

    std::string failure;
    if (!VerifyHost(failure))
    {
        SetReason(MinecraftNativeRayQueryState::Faulted, failure.c_str());
        return;
    }
    m_status.hostVerified = true;

    if (!world || !rootLevel || !Readable(reinterpret_cast<uintptr_t>(world), sizeof(GameWorld)) ||
        !Readable(reinterpret_cast<uintptr_t>(rootLevel), sizeof(SubLevel)) || world->m_rootLevel != rootLevel ||
        world->m_realm != Realm_Client)
    {
        if (m_pendingRequestId != 0)
            CancelPending(true, "client_world_changed_with_query_in_flight");
        m_candidate = {};
        m_worldIdentity = nullptr;
        m_rootIdentity = nullptr;
        SetReason(MinecraftNativeRayQueryState::WaitingForWorld, "client_world_or_root_not_ready");
        return;
    }
    if (world != m_worldIdentity || rootLevel != m_rootIdentity)
    {
        if (m_pendingRequestId != 0)
            CancelPending(true, "client_world_changed_with_query_in_flight");
        m_candidate = {};
        m_worldIdentity = world;
        m_rootIdentity = rootLevel;
        m_status.candidateFound = false;
        m_status.runtimeTypeVerified = false;
        m_status.typedInputsVerified = false;
        m_status.typedOutputsVerified = false;
        SetReason(MinecraftNativeRayQueryState::Scanning, "client_world_changed_scanning_candidate");
    }

    if (!m_candidate.entity)
    {
        if (m_status.state == MinecraftNativeRayQueryState::CandidateNotFound && NowMs() - m_lastScanMs < 1000)
            return;
        m_status.state = MinecraftNativeRayQueryState::Scanning;
        ++m_status.scans;
        m_lastScanMs = NowMs();
        if (!ResolveCandidate(world, rootLevel, failure))
        {
            return;
        }
    }
    if (!ValidateCandidate(m_candidate, failure))
    {
        m_candidate = {};
        m_status.candidateFound = false;
        m_status.state = MinecraftNativeRayQueryState::BindingMismatch;
        m_status.reason = failure;
        return;
    }
    m_status.runtimeTypeVerified = true;

    if (!InstallCompletionHook(failure))
    {
        m_status.state = MinecraftNativeRayQueryState::Faulted;
        m_status.reason = failure;
        return;
    }
    m_status.completionHookVerified = true;

    if (m_pendingRequestId != 0)
    {
        const uint64_t completed = s_completedToken.load(std::memory_order_acquire);
        if (completed == m_pendingRequestId)
        {
            MinecraftNativeRayQueryResult result;
            if (!ReadCompletedResult(m_pendingRequestId, result, failure))
            {
                CancelPending(true, failure.c_str());
                return;
            }
            s_pendingToken.store(0, std::memory_order_release);
            s_completedToken.store(0, std::memory_order_release);
            s_pendingBus.store(0, std::memory_order_relaxed);
            s_pendingData.store(0, std::memory_order_relaxed);
            ++m_status.requestsCompleted;
            m_status.completedRequestId = result.requestId;
            m_status.pendingRequestId = 0;
            m_pendingRequestId = 0;
            m_startedAtMs = 0;
            m_activeRequest = {};
            if (m_discardPendingResult)
            {
                m_discardPendingResult = false;
                m_result.reset();
                SetReason(MinecraftNativeRayQueryState::Ready, "matching_completion_drained_after_context_release");
            }
            else
            {
                m_result = result;
                m_status.state = MinecraftNativeRayQueryState::Completed;
                m_status.reason = result.hasHit ? (result.isTerrainHit ? "terrain_hit_result_verified" : "nonterrain_hit_result_verified")
                                               : "no_hit_result_verified";
                m_status.normalSupported = result.normalSupported;
            }
        }
        else if (NowMs() - m_startedAtMs >= QueryTimeoutMs)
        {
            ++m_status.timeouts;
            CancelPending(true, "completion_event_timeout_backend_disarmed");
            m_status.state = MinecraftNativeRayQueryState::TimedOut;
            return;
        }
        else
        {
            m_status.state = MinecraftNativeRayQueryState::InFlight;
            m_status.reason = "waiting_for_candidate_completion_event";
            return;
        }
    }

    if (m_pendingRequestId == 0 && !m_queued && !m_result)
    {
        m_status.state = MinecraftNativeRayQueryState::Ready;
        m_status.reason = "verified_candidate_ready_waiting_for_query";
        return;
    }

    if (!m_queued || m_pendingRequestId != 0 || m_result.has_value())
        return;
    const MinecraftNativeRayQueryRequest request = *m_queued;
    m_activeRequest = request;
    if (!ProcessQueuedRequest(request, failure))
    {
        m_queued.reset();
        m_disarmed = true;
        m_status.state = MinecraftNativeRayQueryState::Faulted;
        m_status.reason = failure;
        return;
    }
    m_pendingRequestId = request.requestId;
    m_queued.reset();
    m_startedAtMs = NowMs();
    m_status.pendingRequestId = m_pendingRequestId;
    ++m_status.requestsSubmitted;
    m_status.state = MinecraftNativeRayQueryState::InFlight;
    m_status.reason = "query_submitted_waiting_for_matching_completion";
}

bool MinecraftNativeRayQuery::TakeResult(MinecraftNativeRayQueryResult& result) noexcept
{
    std::lock_guard<std::mutex> lock(m_mutex);
    if (!m_result)
        return false;
    result = *m_result;
    m_result.reset();
    m_status.state = MinecraftNativeRayQueryState::Ready;
    m_status.reason = "ready_for_next_query";
    return true;
}

MinecraftNativeRayQueryStatus MinecraftNativeRayQuery::Status() const
{
    std::lock_guard<std::mutex> lock(m_mutex);
    return m_status;
}

void MinecraftNativeRayQuery::DiscardPending() noexcept
{
    std::lock_guard<std::mutex> lock(m_mutex);
    m_queued.reset();
    m_result.reset();
    if (m_pendingRequestId != 0)
    {
        // Keep the hook's exact bus/data/request token intact. Only Update()
        // may consume the matching completion and disable the prefab, and it
        // will drop the verified result instead of handing it to the caller.
        m_discardPendingResult = true;
        m_status.pendingRequestId = m_pendingRequestId;
        SetReason(MinecraftNativeRayQueryState::InFlight, "draining_completion_after_context_release");
        return;
    }

    m_discardPendingResult = false;
    m_activeRequest = {};
    if (m_disarmed)
        SetReason(MinecraftNativeRayQueryState::Faulted, "discarded_results_backend_disarmed");
    else if (!m_enabled)
        SetReason(MinecraftNativeRayQueryState::Disabled, "ray_query_disabled_by_configuration");
    else if (m_candidate.entity && m_status.runtimeTypeVerified && m_status.completionHookVerified)
        SetReason(MinecraftNativeRayQueryState::Ready, "request_context_discarded_adapter_ready");
}

void MinecraftNativeRayQuery::Reset() noexcept
{
    std::lock_guard<std::mutex> lock(m_mutex);
    const bool keepEnabled = m_enabled;
    if (m_pendingRequestId != 0)
        CancelPending(true, "reset_with_query_in_flight");
    else
    {
        s_pendingToken.store(0, std::memory_order_release);
        s_completedToken.store(0, std::memory_order_release);
        s_pendingBus.store(0, std::memory_order_relaxed);
        s_pendingData.store(0, std::memory_order_relaxed);
    }
    m_queued.reset();
    m_result.reset();
    m_candidate = {};
    m_activeRequest = {};
    m_worldIdentity = nullptr;
    m_rootIdentity = nullptr;
    m_preFrameThread = {};
    m_discardPendingResult = false;
    m_enabled = keepEnabled;
    m_status.enabled = keepEnabled;
    m_status.candidateFound = false;
    m_status.runtimeTypeVerified = false;
    m_status.typedInputsVerified = false;
    m_status.typedOutputsVerified = false;
    m_status.normalSupported = false;
    m_status.pendingRequestId = 0;
    m_status.completedRequestId = 0;
    if (m_disarmed)
        SetReason(MinecraftNativeRayQueryState::Faulted, "reset_cannot_rearm_after_unresolved_completion");
    else if (keepEnabled)
        SetReason(MinecraftNativeRayQueryState::WaitingForWorld, "reset_waiting_for_verified_client_candidate");
    else
        SetReason(MinecraftNativeRayQueryState::Disabled, "ray_query_disabled_by_configuration");
}

bool MinecraftNativeRayQuery::VerifyHost(std::string& reason) const noexcept
{
    const uintptr_t module = reinterpret_cast<uintptr_t>(GetModuleHandleW(nullptr));
    wchar_t path[MAX_PATH]{};
    const DWORD pathLength = GetModuleFileNameW(nullptr, path, MAX_PATH);
    if (module != GameBase || pathLength == 0 || pathLength >= MAX_PATH || !Readable(module, sizeof(IMAGE_DOS_HEADER)))
    {
        reason = "unsupported_host_module_identity";
        return false;
    }
    const wchar_t* name = std::wcsrchr(path, L'\\');
    if (_wcsicmp(name == nullptr ? path : name + 1, L"starwarsbattlefrontii.exe") != 0)
    {
        reason = "unsupported_host_executable_name";
        return false;
    }
    IMAGE_DOS_HEADER dos{};
    IMAGE_NT_HEADERS64 pe{};
    if (!Read(module, dos) || dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew < 64 || dos.e_lfanew > 0x100000 ||
        !Read(module + static_cast<uintptr_t>(dos.e_lfanew), pe) || pe.Signature != IMAGE_NT_SIGNATURE ||
        pe.FileHeader.Machine != IMAGE_FILE_MACHINE_AMD64 || pe.OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC ||
        pe.OptionalHeader.ImageBase != GameBase || pe.FileHeader.TimeDateStamp != GameTimestamp ||
        pe.OptionalHeader.SizeOfImage != GameImageSize)
    {
        reason = "unsupported_game_pe_timestamp_or_image_size";
        return false;
    }
    return VerifyNativeFunctionBindings(reason);
}

bool MinecraftNativeRayQuery::ResolveCandidate(GameWorld* world, SubLevel* rootLevel, std::string& reason) noexcept
{
    if (!world || !rootLevel || !Readable(reinterpret_cast<uintptr_t>(world), sizeof(GameWorld)) ||
        !Readable(reinterpret_cast<uintptr_t>(rootLevel), sizeof(SubLevel)) || world->m_rootLevel != rootLevel ||
        world->m_realm != Realm_Client)
    {
        reason = "client_world_root_or_realm_mismatch";
        m_status.state = MinecraftNativeRayQueryState::WaitingForWorld;
        m_status.reason = reason;
        return false;
    }
    FoundCandidate found;
    uint64_t visited = 0;
    if (!FindCandidateInRoot(rootLevel, found, visited, reason))
    {
        m_status.entitiesVisited += visited;
        m_status.candidateFound = false;
        m_status.state = reason.find("guid_not_in") != std::string::npos ? MinecraftNativeRayQueryState::CandidateNotFound
                                                                         : MinecraftNativeRayQueryState::BindingMismatch;
        m_status.reason = reason;
        return false;
    }
    m_candidate.entity = found.entity;
    m_candidate.bus = found.bus;
    m_candidate.data = found.data;
    m_candidate.instanceGuid = found.instanceGuid;
    m_status.entitiesVisited += visited;
    m_status.candidateFound = true;
    return true;
}

bool MinecraftNativeRayQuery::ValidateCandidate(const CandidateIdentity& candidate, std::string& reason) noexcept
{
    if (!candidate.entity || !candidate.bus || !candidate.data || !DataHasGuid(candidate.data, CandidateRayGuid))
    {
        reason = "candidate_identity_or_instance_guid_mismatch";
        return false;
    }
    if (!Readable(reinterpret_cast<uintptr_t>(candidate.entity), sizeof(NativeEntity)) ||
        !Readable(reinterpret_cast<uintptr_t>(candidate.bus), sizeof(EntityBus)) ||
        !Readable(reinterpret_cast<uintptr_t>(candidate.data), sizeof(DataContainer)))
    {
        reason = "candidate_native_objects_unreadable";
        return false;
    }
    const TypeInfo* runtimeEntityType = candidate.entity->getType();
    if (!TypeIs(runtimeEntityType, "ClientRaycastEntity", kTypeCode_Class))
    {
        reason = "candidate_runtime_entity_type_not_client_raycast_entity";
        return false;
    }
    uint64_t entityFlags = 0;
    uint32_t busRealmField = 0;
    if (!Read(&candidate.entity->m_flags, entityFlags) ||
        !Read(reinterpret_cast<uintptr_t>(&candidate.bus->realm), busRealmField))
    {
        reason = "candidate_realm_fields_unreadable";
        return false;
    }
    const Realm busRealm = static_cast<Realm>(((busRealmField & 0xF7FFFFFF) >> 0x1C) & 1);
    if ((entityFlags & 1) != Realm_Client || busRealm != Realm_Client)
    {
        reason = "candidate_not_in_client_realm";
        return false;
    }

    EntityBus* rootBus = nullptr;
    if (m_rootIdentity && Read(&m_rootIdentity->m_rootEntityBus, rootBus) == false)
    {
        reason = "client_root_entity_bus_unreadable";
        return false;
    }
    if (!rootBus || !Readable(reinterpret_cast<uintptr_t>(rootBus), sizeof(EntityBus)))
    {
        reason = "client_root_entity_bus_unavailable";
        return false;
    }
    EntityBus* currentBus = candidate.bus;
    std::unordered_set<uintptr_t> ancestors;
    bool belongsToRoot = false;
    try
    {
        for (size_t depth = 0; currentBus && depth < MaxBusAncestors; ++depth)
        {
            const uintptr_t address = reinterpret_cast<uintptr_t>(currentBus);
            if (!Readable(address, sizeof(EntityBus)) || !ancestors.insert(address).second)
                break;
            if (currentBus == rootBus)
            {
                belongsToRoot = true;
                break;
            }
            EntityBus* parent = nullptr;
            if (!Read(&currentBus->m_parentBus, parent))
                break;
            currentBus = parent;
        }
    }
    catch (...)
    {
        reason = "candidate_bus_chain_allocation_failed";
        return false;
    }
    if (!belongsToRoot)
    {
        reason = "candidate_bus_not_descended_from_client_root";
        return false;
    }

    if (!RayPortHashesMatch())
    {
        reason = "ray_native_property_or_event_hash_mismatch";
        return false;
    }
    const TypeInfo* rayType = FindNativeType("RayCastEntityData");
    TypeInfo* actualDataType = nullptr;
    if (!rayType || !Read(reinterpret_cast<uintptr_t>(candidate.data) + sizeof(void*), actualDataType) || actualDataType != rayType ||
        !TypeIs(rayType, "RayCastEntityData", kTypeCode_Class))
    {
        reason = "ray_typeinfo_name_or_identity_mismatch";
        return false;
    }

    const TypeInfo* vec3Type = FindNativeType("Vec3");
    const TypeInfo* booleanType = FindNativeType("Boolean");
    if (!vec3Type || !booleanType || !TypeIs(vec3Type, "Vec3", kTypeCode_ValueType, sizeof(Vec3)) ||
        !TypeIs(booleanType, "Boolean", kTypeCode_Boolean, sizeof(bool)))
    {
        reason = "native_vec3_or_boolean_typeinfo_mismatch";
        return false;
    }
    RuntimeField startField, stopField, enabledField;
    if (!FindRuntimeField(rayType, "RayCastEntityData", "Start", startField) || startField.type != vec3Type || startField.size != sizeof(Vec3) ||
        !FindRuntimeField(rayType, "RayCastEntityData", "Stop", stopField) || stopField.type != vec3Type || stopField.size != sizeof(Vec3) ||
        !FindRuntimeField(rayType, "RayCastEntityData", "Enabled", enabledField) || enabledField.type != booleanType ||
        enabledField.size != sizeof(bool))
    {
        reason = "ray_input_native_field_metadata_mismatch";
        return false;
    }

    // Output pin values must be represented by the native DataBus cache. Their
    // type is checked again after the matching completion event, never by a
    // serialized Frosty field offset.
    const TypeInfo* resultType = FindNativeType("RaycastEntityResult");
    if (!resultType || !TypeIs(resultType, "RaycastEntityResult", kTypeCode_ValueType))
    {
        reason = "native_raycast_result_value_type_missing";
        return false;
    }
    if (!EnsureNativeRayResultSchema(resultType, reason))
        return false;
    m_status.typedInputsVerified = true;
    return true;
}

bool MinecraftNativeRayQuery::InstallCompletionHook(std::string& reason) noexcept
{
    if (s_eventHookReady.load(std::memory_order_acquire) && s_eventTrampoline.load(std::memory_order_acquire) != nullptr)
    {
        m_hookInstalled = true;
        return true;
    }
    std::lock_guard<std::mutex> lock(s_eventHookMutex);
    if (s_eventHookReady.load(std::memory_order_acquire) && s_eventTrampoline.load(std::memory_order_acquire) != nullptr)
    {
        m_hookInstalled = true;
        return true;
    }
    if (!VerifyEventDispatcherSignature(reason))
        return false;

    const MH_STATUS initialized = MH_Initialize();
    if (initialized != MH_OK && initialized != MH_ERROR_ALREADY_INITIALIZED)
    {
        reason = "entity_event_hook_minhook_initialization_failed";
        return false;
    }

    s_hookInstallInProgress.store(true, std::memory_order_release);
    void* original = nullptr;
    const MH_STATUS created = MH_CreateHook(reinterpret_cast<void*>(FullEntityBusInternalFireEventAddress),
        reinterpret_cast<void*>(&FullEntityBusInternalFireEventHook), &original);
    if (created != MH_OK || !original || reinterpret_cast<uintptr_t>(original) == FullEntityBusInternalFireEventAddress)
    {
        s_hookInstallInProgress.store(false, std::memory_order_release);
        reason = "entity_event_completion_hook_create_failed";
        return false;
    }

    // MinHook creation leaves the entry disabled. Publish the trampoline
    // before activation so even the first native caller can pass through.
    s_eventTrampoline.store(reinterpret_cast<FireEventFn>(original), std::memory_order_release);
    const MH_STATUS enabled = MH_EnableHook(reinterpret_cast<void*>(FullEntityBusInternalFireEventAddress));
    if (enabled != MH_OK)
    {
        MH_RemoveHook(reinterpret_cast<void*>(FullEntityBusInternalFireEventAddress));
        s_eventTrampoline.store(nullptr, std::memory_order_release);
        s_hookInstallInProgress.store(false, std::memory_order_release);
        reason = "entity_event_completion_hook_enable_failed";
        return false;
    }
    s_hookInstallInProgress.store(false, std::memory_order_release);
    s_eventHookReady.store(true, std::memory_order_release);
    m_hookInstalled = true;
    return true;
}

bool MinecraftNativeRayQuery::ProcessQueuedRequest(const MinecraftNativeRayQueryRequest& request, std::string& reason) noexcept
{
    if (!m_candidate.entity || !m_candidate.bus || !m_candidate.data)
    {
        reason = "candidate_not_bound";
        return false;
    }
    if (!s_eventHookReady.load(std::memory_order_acquire) || !s_eventTrampoline.load(std::memory_order_acquire) ||
        !RuntimeFunctionBoundsMatch(FullEntityBusInternalFireEventAddress, EventDispatcherFunctionBeginRva,
            EventDispatcherFunctionEndRva))
    {
        reason = "verified_completion_hook_binding_unavailable";
        return false;
    }
    const TypeInfo* vec3Type = FindNativeType("Vec3");
    const TypeInfo* booleanType = FindNativeType("Boolean");
    Vec3 priorStart{}, priorStop{};
    bool enabled = true;
    if (!ReadProperty(m_candidate.bus, m_candidate.data, "Enabled", booleanType, &enabled, sizeof(enabled), reason) || enabled ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "Start", vec3Type, &priorStart, sizeof(priorStart), reason) ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "Stop", vec3Type, &priorStop, sizeof(priorStop), reason) ||
        !IsFinite(priorStart) || !IsFinite(priorStop))
    {
        if (reason.empty())
            reason = "candidate_not_disabled_or_input_readback_unavailable";
        return false;
    }

    Vec3 start = request.start;
    Vec3 stop = request.stop;
    if (!WriteProperty(m_candidate.bus, m_candidate.data, "Start", vec3Type, &start, sizeof(start), reason) ||
        !WriteProperty(m_candidate.bus, m_candidate.data, "Stop", vec3Type, &stop, sizeof(stop), reason))
        return false;

    Vec3 readStart{}, readStop{};
    if (!ReadProperty(m_candidate.bus, m_candidate.data, "Start", vec3Type, &readStart, sizeof(readStart), reason) ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "Stop", vec3Type, &readStop, sizeof(readStop), reason) ||
        !Near(readStart, request.start, 0.001f) || !Near(readStop, request.stop, 0.001f))
    {
        reason = "typed_start_stop_readback_mismatch";
        return false;
    }

    s_completedToken.store(0, std::memory_order_release);
    s_pendingBus.store(reinterpret_cast<uintptr_t>(m_candidate.bus), std::memory_order_relaxed);
    s_pendingData.store(reinterpret_cast<uintptr_t>(m_candidate.data), std::memory_order_relaxed);
    s_pendingToken.store(request.requestId, std::memory_order_release);

    const auto latchFailedEnable = [&](const char* cause) noexcept {
        s_pendingToken.store(0, std::memory_order_release);
        s_completedToken.store(0, std::memory_order_release);
        s_pendingBus.store(0, std::memory_order_relaxed);
        s_pendingData.store(0, std::memory_order_relaxed);
        bool disabled = false;
        bool disabledReadback = true;
        std::string disarmReason;
        const bool disabledByTypedWriter = WriteProperty(
            m_candidate.bus, m_candidate.data, "Enabled", booleanType, &disabled, sizeof(disabled), disarmReason);
        const bool disabledVerified = disabledByTypedWriter &&
            ReadProperty(m_candidate.bus, m_candidate.data, "Enabled", booleanType, &disabledReadback, sizeof(disabledReadback), disarmReason) &&
            !disabledReadback;
        reason = std::string(cause) + (disabledVerified ? "_candidate_disabled_backend_disarmed"
                                                        : "_candidate_disarm_unverified");
        return false;
    };

    bool enabledNow = true;
    if (!WriteProperty(m_candidate.bus, m_candidate.data, "Enabled", booleanType, &enabledNow, sizeof(enabledNow), reason))
        return latchFailedEnable("typed_enabled_write_failed");
    bool enabledReadback = false;
    if (!ReadProperty(m_candidate.bus, m_candidate.data, "Enabled", booleanType, &enabledReadback, sizeof(enabledReadback), reason) ||
        !enabledReadback)
        return latchFailedEnable("typed_enabled_readback_mismatch");

    EntityEvent trigger(TriggerOnceEvent);
    reinterpret_cast<FireEventFn>(FullEntityBusInternalFireEventAddress)(m_candidate.bus, m_candidate.data, &trigger);
    return true;
}

bool MinecraftNativeRayQuery::ReadCompletedResult(uint64_t requestId, MinecraftNativeRayQueryResult& result, std::string& reason) noexcept
{
    if (!m_candidate.bus || !m_candidate.data)
    {
        reason = "candidate_lost_before_result_read";
        return false;
    }
    if (!VerifyTypedNativeFunctionSignatures(reason))
        return false;
    const TypeInfo* boolType = FindNativeType("Boolean");
    const TypeInfo* vec3Type = FindNativeType("Vec3");
    const TypeInfo* resultType = FindNativeType("RaycastEntityResult");
    if (!boolType || !vec3Type || !resultType || !TypeIs(boolType, "Boolean", kTypeCode_Boolean, sizeof(bool)) ||
        !TypeIs(vec3Type, "Vec3", kTypeCode_ValueType, sizeof(Vec3)) ||
        !TypeIs(resultType, "RaycastEntityResult", kTypeCode_ValueType))
    {
        reason = "native_output_typeinfo_mismatch";
        return false;
    }

    bool enabled = false, hasHit = false, isTerrainHit = false;
    Vec3 startReadback{}, stopReadback{}, cachedHit{};
    if (!ReadProperty(m_candidate.bus, m_candidate.data, "Enabled", boolType, &enabled, sizeof(enabled), reason) || !enabled ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "Start", vec3Type, &startReadback, sizeof(startReadback), reason) ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "Stop", vec3Type, &stopReadback, sizeof(stopReadback), reason) ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "HasHit", boolType, &hasHit, sizeof(hasHit), reason) ||
        !ReadProperty(m_candidate.bus, m_candidate.data, "HitPosition", vec3Type, &cachedHit, sizeof(cachedHit), reason))
        return false;

    NativePropertyReaderBase resultReader;
    NativeDataContext context;
    reinterpret_cast<DataContextCtorFn>(DataContextCtorAddress)(m_candidate.bus, &context);
    reinterpret_cast<PropertyReaderSetFn>(PropertyReaderSetAddress)(
        &resultReader, &context, m_candidate.data, static_cast<int>(ResultPropertyHash), resultType, nullptr);
    uint32_t resultCacheFlags = 0;
    if (!resultReader.m_cache || !Readable(reinterpret_cast<uintptr_t>(resultReader.m_cache), sizeof(NativeCacheData)) ||
        !Read(reinterpret_cast<uintptr_t>(resultReader.m_cache) + offsetof(NativeCacheData, flags), resultCacheFlags) ||
        (resultCacheFlags & (1u << 6)) == 0)
    {
        reason = "compound_result_cache_unavailable";
        return false;
    }
    const TypeInfo* cachedType = nullptr;
    const void* cachedResult = nullptr;
    if (!Read(reinterpret_cast<uintptr_t>(resultReader.m_cache) + offsetof(NativeCacheData, valueType), cachedType) ||
        !Read(reinterpret_cast<uintptr_t>(resultReader.m_cache) + offsetof(NativeCacheData, value), cachedResult) ||
        cachedType != resultType || !SameRuntimeType(cachedType, resultType))
    {
        reason = "compound_result_cache_type_mismatch";
        return false;
    }
    const void* rawResult = reinterpret_cast<PropertyReaderGetFn>(PropertyReaderGetAddress)(&resultReader);
    if (!rawResult || rawResult != cachedResult)
    {
        reason = "compound_result_reader_value_mismatch";
        return false;
    }

    if (!EnsureNativeRayResultSchema(resultType, reason) ||
        !Readable(reinterpret_cast<uintptr_t>(rawResult), s_nativeRayResultSchema.objectSize))
    {
        if (reason.empty())
            reason = "compound_result_runtime_schema_unavailable";
        return false;
    }
    const NativeRayResultSchema& fields = s_nativeRayResultSchema;
    const uint16_t resultSize = fields.objectSize;
    const unsigned foundNormal = fields.normalSupported ? 1u : 0u;

    auto readResultField = [&](const RuntimeField& field, void* out, size_t size) noexcept {
        if (field.size != size || static_cast<size_t>(field.offset) + size > resultSize)
            return false;
        SIZE_T copied = 0;
        return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const uint8_t*>(rawResult) + field.offset, out, size, &copied) &&
               copied == size;
    };
    Vec3 resultStart{}, resultHit{}, normal{};
    bool resultHasHit = false;
    float distance = 0.0f, lambda = 0.0f;
    if (!readResultField(fields.startPos, &resultStart, sizeof(resultStart)) ||
        !readResultField(fields.hitPos, &resultHit, sizeof(resultHit)) ||
        (foundNormal == 1 && !readResultField(fields.normal, &normal, sizeof(normal))) ||
        !readResultField(fields.hasHit, &resultHasHit, sizeof(resultHasHit)) ||
        !readResultField(fields.isTerrainHit, &isTerrainHit, sizeof(isTerrainHit)) ||
        !readResultField(fields.distance, &distance, sizeof(distance)) || !readResultField(fields.lambda, &lambda, sizeof(lambda)))
    {
        reason = "compound_result_value_read_failed";
        return false;
    }

    if (!IsFinite(startReadback) || !IsFinite(stopReadback) || !IsFinite(cachedHit) || !IsFinite(resultStart) || !IsFinite(resultHit) ||
        (foundNormal == 1 && !IsFinite(normal)) || !std::isfinite(distance) || !std::isfinite(lambda))
    {
        reason = "result_contains_nonfinite_vector";
        return false;
    }

    const Vec3 expectedStart = m_activeRequest.start;
    const Vec3 expectedStop = m_activeRequest.stop;
    if (!Near(startReadback, expectedStart, 0.001f) || !Near(stopReadback, expectedStop, 0.001f) ||
        !Near(resultStart, expectedStart, 0.01f) || hasHit != resultHasHit)
    {
        reason = "result_start_or_hit_cache_consistency_mismatch";
        return false;
    }
    result.hasHit = hasHit;
    result.isTerrainHit = isTerrainHit;
    result.hitPosition = cachedHit;
    result.distance = distance;
    result.lambda = lambda;
    result.requestId = requestId;
    result.start = expectedStart;
    result.stop = expectedStop;
    result.normalSupported = foundNormal == 1;
    if (hasHit)
    {
        const float rayLength = Length(expectedStop - expectedStart);
        if (!Near(cachedHit, resultHit, 0.01f) || distance < -0.01f || distance > rayLength + 0.1f || lambda < -0.001f ||
            lambda > 1.001f)
        {
            reason = "compound_hit_contract_out_of_bounds";
            return false;
        }
        if (foundNormal == 1)
        {
            const float normalLength = Length(normal);
            if (!std::isfinite(normalLength) || normalLength < 0.75f || normalLength > 1.25f)
            {
                reason = "compound_hit_normal_not_finite_or_unit_length";
                return false;
            }
            result.hitNormal = Vec3(normal.x / normalLength, normal.y / normalLength, normal.z / normalLength);
        }
        else
        {
            // A native result type without Normal does not support normals.
            // Preserve that fact in the result instead of synthesizing one.
            result.hitNormal = Vec3();
        }
    }
    else
    {
        result.hitNormal = Vec3();
    }
    m_status.typedOutputsVerified = true;
    m_status.normalSupported = result.normalSupported;
    m_status.candidateAutoEnableBehaviorVerified = false;
    bool disabled = false;
    if (!WriteProperty(m_candidate.bus, m_candidate.data, "Enabled", boolType, &disabled, sizeof(disabled), reason))
        return false;
    bool disabledReadback = true;
    if (!ReadProperty(m_candidate.bus, m_candidate.data, "Enabled", boolType, &disabledReadback, sizeof(disabledReadback), reason) ||
        disabledReadback)
    {
        reason = "candidate_disable_after_query_not_verified";
        return false;
    }
    return true;
}

void MinecraftNativeRayQuery::CancelPending(bool latchFault, const char* reason) noexcept
{
    s_pendingToken.store(0, std::memory_order_release);
    s_completedToken.store(0, std::memory_order_release);
    s_pendingBus.store(0, std::memory_order_relaxed);
    s_pendingData.store(0, std::memory_order_relaxed);
    m_pendingRequestId = 0;
    m_startedAtMs = 0;
    m_discardPendingResult = false;
    m_activeRequest = {};
    m_status.pendingRequestId = 0;
    if (latchFault)
        m_disarmed = true;
    SetReason(latchFault ? MinecraftNativeRayQueryState::Faulted : MinecraftNativeRayQueryState::Ready, reason);
}

void MinecraftNativeRayQuery::SetReason(MinecraftNativeRayQueryState state, const char* reason) noexcept
{
    m_status.state = state;
    m_status.reason = reason == nullptr ? "unspecified" : reason;
}
} // namespace Kyber
