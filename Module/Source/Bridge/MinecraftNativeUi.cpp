// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftNativeUi.h>

#include <Windows.h>
#include <intrin.h>

#include <array>
#include <cstring>
#include <cwchar>
#include <limits>
#include <unordered_set>

namespace Kyber
{
namespace
{
constexpr uintptr_t GameBase = 0x140000000;
constexpr DWORD GameTimestamp = 0x614AF6B8;
constexpr DWORD GameImageSize = 0x0E45C000;
constexpr uintptr_t UiSettingsGlobal = 0x143AEBB80;
constexpr uintptr_t NativeTypeInfoHead = 0x144742650;
constexpr size_t MaximumMetadataString = 128;
constexpr uint16_t TypeCodeClass = 3;
constexpr uint16_t TypeCodeBoolean = 10;

struct FieldResolution
{
    uintptr_t typeInfo = 0;
    uint16_t objectSize = 0;
    uint16_t fieldOffset = 0;
};

bool Readable(uintptr_t address, size_t size)
{
    if (address < 0x10000 || address > 0x7FFFFFFFFFFFULL - size)
        return false;
    MEMORY_BASIC_INFORMATION region{};
    if (VirtualQuery(reinterpret_cast<void*>(address), &region, sizeof(region)) != sizeof(region) || region.State != MEM_COMMIT ||
        (region.Protect & (PAGE_GUARD | PAGE_NOACCESS)) != 0)
        return false;
    const DWORD protection = region.Protect & 0xFF;
    if (protection != PAGE_READONLY && protection != PAGE_READWRITE && protection != PAGE_WRITECOPY && protection != PAGE_EXECUTE_READ &&
        protection != PAGE_EXECUTE_READWRITE && protection != PAGE_EXECUTE_WRITECOPY)
        return false;
    const uintptr_t start = reinterpret_cast<uintptr_t>(region.BaseAddress);
    return address >= start && size <= region.RegionSize && address - start <= region.RegionSize - size;
}

bool Writable(uintptr_t address, size_t size)
{
    if (!Readable(address, size))
        return false;
    MEMORY_BASIC_INFORMATION region{};
    if (VirtualQuery(reinterpret_cast<void*>(address), &region, sizeof(region)) != sizeof(region))
        return false;
    const DWORD protection = region.Protect & 0xFF;
    return protection == PAGE_READWRITE || protection == PAGE_WRITECOPY || protection == PAGE_EXECUTE_READWRITE ||
           protection == PAGE_EXECUTE_WRITECOPY;
}

template<class T>
bool Read(uintptr_t address, T& value)
{
    SIZE_T copied = 0;
    return Readable(address, sizeof(T)) &&
           ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<void*>(address), &value, sizeof(T), &copied) && copied == sizeof(T);
}

bool ReadName(uintptr_t address, char (&name)[MaximumMetadataString])
{
    if (!address)
        return false;
    for (size_t index = 0; index < MaximumMetadataString; ++index)
    {
        if (!Read(address + index, name[index]))
            return false;
        if (name[index] == '\0')
            return index != 0;
        if (name[index] < 32 || name[index] > 126)
            return false;
    }
    return false;
}

bool SupportedImage()
{
    const uintptr_t module = reinterpret_cast<uintptr_t>(GetModuleHandleW(nullptr));
    wchar_t path[MAX_PATH]{};
    const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
    if (module != GameBase || length == 0 || length >= MAX_PATH || !Readable(module, 4096))
        return false;
    const wchar_t* name = std::wcsrchr(path, L'\\');
    if (_wcsicmp(name == nullptr ? path : name + 1, L"starwarsbattlefrontii.exe") != 0)
        return false;
    IMAGE_DOS_HEADER dos{};
    IMAGE_NT_HEADERS64 pe{};
    return Read(module, dos) && dos.e_magic == IMAGE_DOS_SIGNATURE && dos.e_lfanew >= 64 && dos.e_lfanew < 0x100000 &&
           Read(module + static_cast<uintptr_t>(dos.e_lfanew), pe) && pe.Signature == IMAGE_NT_SIGNATURE &&
           pe.FileHeader.Machine == IMAGE_FILE_MACHINE_AMD64 && pe.OptionalHeader.Magic == IMAGE_NT_OPTIONAL_HDR64_MAGIC &&
           pe.OptionalHeader.ImageBase == GameBase && pe.FileHeader.TimeDateStamp == GameTimestamp &&
           pe.OptionalHeader.SizeOfImage == GameImageSize;
}

bool ValidateType(uintptr_t typeInfo, FieldResolution& resolution)
{
    uintptr_t typeData = 0;
    if (!Read(typeInfo, typeData) || !Readable(typeData, 0x38))
        return false;
    uintptr_t nameAddress = 0;
    uint16_t flags = 0, objectSize = 0, fieldCount = 0;
    if (!Read(typeData, nameAddress) || !Read(typeData + 8, flags) || !Read(typeData + 10, objectSize) ||
        !Read(typeData + 0x22, fieldCount))
        return false;
    char typeName[MaximumMetadataString]{};
    if (!ReadName(nameAddress, typeName) || std::strcmp(typeName, "UISettings") != 0 || ((flags >> 5) & 31) != TypeCodeClass ||
        objectSize < 0x18 || objectSize > 0x1000 || fieldCount == 0 || fieldCount > 512)
        return false;

    uintptr_t fields = 0;
    if (!Read(typeData + 0x30, fields) || !Readable(fields, static_cast<size_t>(fieldCount) * 0x18))
        return false;
    unsigned matches = 0;
    uint16_t drawOffset = 0;
    for (uint16_t index = 0; index < fieldCount; ++index)
    {
        const uintptr_t field = fields + static_cast<uintptr_t>(index) * 0x18;
        uintptr_t fieldNameAddress = 0, fieldType = 0, fieldTypeData = 0, fieldTypeNameAddress = 0;
        uint16_t fieldOffset = 0, fieldTypeFlags = 0, fieldSize = 0;
        if (!Read(field, fieldNameAddress) || !Read(field + 0x0A, fieldOffset) || !Read(field + 0x10, fieldType) ||
            !Read(fieldType, fieldTypeData) || !Read(fieldTypeData, fieldTypeNameAddress) || !Read(fieldTypeData + 8, fieldTypeFlags) ||
            !Read(fieldTypeData + 10, fieldSize))
            return false;
        char fieldName[MaximumMetadataString]{}, fieldTypeName[MaximumMetadataString]{};
        if (!ReadName(fieldNameAddress, fieldName) || !ReadName(fieldTypeNameAddress, fieldTypeName))
            return false;
        if (std::strcmp(fieldName, "DrawEnable") == 0)
        {
            if (((fieldTypeFlags >> 5) & 31) != TypeCodeBoolean || std::strcmp(fieldTypeName, "Boolean") != 0 || fieldSize != 1 ||
                fieldOffset >= objectSize)
                return false;
            ++matches;
            drawOffset = fieldOffset;
        }
    }
    if (matches != 1)
        return false;
    resolution = { typeInfo, objectSize, drawOffset };
    return true;
}

bool ResolveUiField(FieldResolution& resolution)
{
    static uintptr_t cachedTypeInfo = 0;
    if (cachedTypeInfo && ValidateType(cachedTypeInfo, resolution))
        return true;
    cachedTypeInfo = 0;
    uintptr_t current = NativeTypeInfoHead;
    std::unordered_set<uintptr_t> seen;
    for (size_t budget = 0; current && budget < 40000; ++budget)
    {
        if (!seen.insert(current).second)
            return false;
        uintptr_t typeData = 0, next = 0, nameAddress = 0;
        if (!Readable(current, 0x10) || !Read(current, typeData) || !Readable(typeData, 0x28) ||
            !Read(current + 8, next) || !Read(typeData, nameAddress))
            return false;
        char typeName[MaximumMetadataString]{};
        if (!ReadName(nameAddress, typeName))
            return false;
        if (std::strcmp(typeName, "UISettings") == 0)
        {
            if (!ValidateType(current, resolution))
                return false;
            cachedTypeInfo = current;
            return true;
        }
        current = next;
    }
    return false;
}

bool ReadUiState(const FieldResolution& field, MinecraftNativeUiState& state)
{
    uintptr_t instance = 0;
    if (!Read(UiSettingsGlobal, instance) || !instance || instance > std::numeric_limits<uintptr_t>::max() - field.fieldOffset)
        return false;
    // The installed UISettings getter is a rel32 thunk to `mov rax,[rcx+8];
    // ret`. Validate both its code and the instance's own native metadata,
    // rather than treating any readable singleton with a boolean as UISettings.
    uintptr_t table = 0, getter = 0, instanceType = 0;
    if (!Read(instance, table) || !Read(table, getter))
        return false;
    std::array<uint8_t, 5> code{};
    for (unsigned jumps = 0; jumps < 3; ++jumps)
    {
        if (getter < GameBase || getter > GameBase + GameImageSize - code.size() || !Read(getter, code))
            return false;
        if (code[0] != 0xE9)
            break;
        int32_t relative = 0;
        std::memcpy(&relative, code.data() + 1, sizeof(relative));
        getter = static_cast<uintptr_t>(static_cast<int64_t>(getter + 5) + relative);
    }
    constexpr std::array<uint8_t, 5> getterCode{ 0x48, 0x8B, 0x41, 0x08, 0xC3 };
    FieldResolution instanceField;
    if (code != getterCode || !Read(instance + 8, instanceType) || !ValidateType(instanceType, instanceField) ||
        instanceField.fieldOffset != field.fieldOffset || instanceField.objectSize != field.objectSize ||
        !Readable(instance, instanceField.objectSize))
        return false;
    uint8_t enabled = 0;
    if (!Read(instance + field.fieldOffset, enabled) || enabled > 1)
        return false;
    state.settings = instance;
    state.drawEnabled = enabled != 0;
    return true;
}

class NativeBackend final : public MinecraftNativeUiBackend
{
public:
    bool Verify(std::string& reason) override
    {
        m_verified = false;
        if (!SupportedImage() || !ResolveUiField(m_field))
        {
            reason = "native_ui_pe_or_type_metadata_mismatch";
            return false;
        }
        uintptr_t instance = 0;
        if (!Read(UiSettingsGlobal, instance) || !instance || !Readable(instance, m_field.objectSize))
        {
            reason = "native_ui_settings_singleton_unavailable";
            return false;
        }
        m_verified = true;
        return true;
    }

    bool ReadCurrent(MinecraftNativeUiState& state) override
    {
        return m_verified && SupportedImage() && ReadUiState(m_field, state);
    }

    bool Write(uintptr_t settings, bool expected, bool next) override
    {
        FieldResolution currentField;
        if (!m_verified || !SupportedImage() || !ValidateType(m_field.typeInfo, currentField) ||
            currentField.fieldOffset != m_field.fieldOffset || currentField.objectSize != m_field.objectSize ||
            settings > std::numeric_limits<uintptr_t>::max() - m_field.fieldOffset || !Writable(settings + m_field.fieldOffset, 1))
            return false;
        MinecraftNativeUiState before;
        if (!ReadUiState(m_field, before) || before.settings != settings || before.drawEnabled != expected)
            return false;
        if (expected != next)
        {
            uintptr_t instance = 0;
            if (!Read(UiSettingsGlobal, instance) || instance != settings)
                return false;
            const CHAR previous = _InterlockedCompareExchange8(reinterpret_cast<volatile CHAR*>(settings + m_field.fieldOffset),
                static_cast<CHAR>(next), static_cast<CHAR>(expected));
            if (previous != static_cast<CHAR>(expected))
                return false;
        }
        MinecraftNativeUiState after;
        return ReadUiState(m_field, after) && after.settings == settings && after.drawEnabled == next;
    }

private:
    FieldResolution m_field{};
    bool m_verified = false;
};
} // namespace

std::unique_ptr<MinecraftNativeUiBackend> CreateMinecraftNativeUiBackend()
{
    return std::make_unique<NativeBackend>();
}
} // namespace Kyber
