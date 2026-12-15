// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftNativeInputAdapter.h>
#include <SDK/SDK.h>

#include <cmath>
#include <cstring>
#include <cwchar>

namespace Kyber
{
namespace
{
// Read-only audit of supported PE timestamp 614AF6B8/image size E45C000.
// This is the common Player method, not ServerPlayer's replication wrapper.
constexpr uintptr_t Setter = 0x146A19AD0;
constexpr uintptr_t ChannelCounts = 0x143FDF664;
constexpr uintptr_t BindingTable = 0x143FDF758;
constexpr unsigned char SetterSignature[] = { 0x48, 0x83, 0xEC, 0x18, 0x44, 0x8B, 0x15, 0x85, 0x5C, 0x5C, 0xFD, 0x49, 0x89, 0xCB, 0x4C,
    0x63, 0xCA, 0x31, 0xD2, 0x4C, 0x89, 0xC8, 0x49, 0xF7, 0xF2, 0x89, 0xD0, 0x48, 0x8B, 0x15, 0x66, 0x5C, 0x5C, 0xFD, 0x48, 0x8D, 0x0C,
    0xC2, 0x48, 0x8B, 0x04, 0xC2, 0x48, 0x85, 0xC0, 0x74, 0x0F, 0x90, 0x44, 0x3B, 0x08, 0x74, 0x11, 0x48, 0x8B, 0x40, 0x08, 0x48, 0x85,
    0xC0, 0x75, 0xF2, 0x4A, 0x8B, 0x04, 0xD2, 0x4A, 0x8D, 0x0C, 0xD2, 0x48, 0x89, 0x04, 0x24, 0x48, 0x8D, 0x04, 0x24, 0x48, 0x89, 0x4C,
    0x24, 0x08, 0x48, 0x8B, 0x00, 0x4A, 0x3B, 0x04, 0xD2, 0x74, 0x4E, 0x8B, 0x48, 0x04, 0x83, 0xF9, 0x7F, 0x74, 0x46, 0x3B, 0x0D, 0x2A,
    0x5B, 0x5C, 0xFD, 0xBA, 0x01, 0x00, 0x00, 0x00, 0x73, 0x1A, 0xD3, 0xE2, 0x41, 0x0F, 0xB6, 0xC0, 0x0F, 0xAF, 0xC2, 0xF7, 0xD2, 0x41,
    0x23, 0x53, 0x3C, 0x09, 0xD0, 0x41, 0x89, 0x43, 0x3C, 0x48, 0x83, 0xC4, 0x18, 0xC3, 0x2B, 0x0D, 0x07, 0x5B, 0x5C, 0xFD, 0x48, 0xD3,
    0xE2, 0x41, 0x0F, 0xB6, 0xC0, 0x48, 0x0F, 0xAF, 0xC2, 0x48, 0xF7, 0xD2, 0x49, 0x23, 0x53, 0x40, 0x48, 0x09, 0xD0, 0x49, 0x89, 0x43,
    0x40, 0x48, 0x83, 0xC4, 0x18, 0xC3 };
static_assert(sizeof(SetterSignature) == 175);
static_assert(offsetof(ClientPlayer, m_analogInputEnableMask) == 0x3C);
static_assert(offsetof(ClientPlayer, m_digitalInputEnableMask) == 0x40);

bool Readable(uintptr_t address, size_t size)
{
    if (address < 0x10000 || address > 0x7FFFFFFFFFFFULL - size)
        return false;
    MEMORY_BASIC_INFORMATION region = {};
    if (VirtualQuery(reinterpret_cast<void*>(address), &region, sizeof(region)) != sizeof(region) || region.State != MEM_COMMIT ||
        (region.Protect & (PAGE_GUARD | PAGE_NOACCESS)) != 0)
        return false;
    const DWORD protection = region.Protect & 0xFF;
    if (protection != PAGE_READONLY && protection != PAGE_READWRITE && protection != PAGE_WRITECOPY && protection != PAGE_EXECUTE_READ &&
        protection != PAGE_EXECUTE_READWRITE && protection != PAGE_EXECUTE_WRITECOPY)
        return false;
    const auto start = reinterpret_cast<uintptr_t>(region.BaseAddress);
    return address >= start && size <= region.RegionSize && address - start <= region.RegionSize - size;
}

bool SupportedImage()
{
    __try
    {
        const auto module = reinterpret_cast<uintptr_t>(GetModuleHandleW(nullptr));
        wchar_t path[MAX_PATH] = {};
        const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
        if (module != 0x140000000 || length == 0 || length >= MAX_PATH || !Readable(module, 4096))
            return false;
        const wchar_t* name = std::wcsrchr(path, L'\\');
        if (_wcsicmp(name == nullptr ? path : name + 1, L"starwarsbattlefrontii.exe") != 0)
            return false;
        const auto dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(module);
        if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew < 64 || dos->e_lfanew > 4096 - sizeof(IMAGE_NT_HEADERS64))
            return false;
        const auto pe = reinterpret_cast<const IMAGE_NT_HEADERS64*>(module + dos->e_lfanew);
        return pe->Signature == IMAGE_NT_SIGNATURE && pe->FileHeader.Machine == IMAGE_FILE_MACHINE_AMD64 &&
               pe->FileHeader.TimeDateStamp == 0x614AF6B8 && pe->OptionalHeader.SizeOfImage == 0x0E45C000;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool Executable(uintptr_t address)
{
    MEMORY_BASIC_INFORMATION region = {};
    if (VirtualQuery(reinterpret_cast<void*>(address), &region, sizeof(region)) != sizeof(region))
        return false;
    const DWORD protection = region.Protect & 0xFF;
    return region.State == MEM_COMMIT && (region.Protect & (PAGE_GUARD | PAGE_NOACCESS)) == 0 &&
           (protection == PAGE_EXECUTE_READ || protection == PAGE_EXECUTE_READWRITE || protection == PAGE_EXECUTE_WRITECOPY);
}

bool BindingsVerified()
{
    __try
    {
        if (!SupportedImage() || !Readable(Setter, sizeof(SetterSignature)) || !Executable(Setter) ||
            std::memcmp(reinterpret_cast<const void*>(Setter), SetterSignature, sizeof(SetterSignature)) != 0 ||
            !Readable(ChannelCounts, 8) || !Readable(BindingTable, 12))
            return false;
        if (*reinterpret_cast<const uint32_t*>(ChannelCounts) != 10 || *reinterpret_cast<const uint32_t*>(ChannelCounts + 4) != 10)
            return false;
        const auto table = *reinterpret_cast<const uintptr_t*>(BindingTable);
        const auto count = *reinterpret_cast<const uint32_t*>(BindingTable + 8);
        if (count != 71 || !Readable(table, (count + 1) * sizeof(uintptr_t)))
            return false;
        for (const auto& action : MinecraftNativeActions)
        {
            // Match the actual setter's movsxd + unsigned div, including signed
            // action hashes, rather than an assumed uint32 modulo operation.
            const auto key = static_cast<uint64_t>(static_cast<int64_t>(action.hash));
            auto node = reinterpret_cast<const uintptr_t*>(table)[key % count];
            bool found = false;
            for (unsigned budget = 0; node != 0 && budget < 16; ++budget)
            {
                if (!Readable(node, 16))
                    return false;
                if (*reinterpret_cast<const int32_t*>(node) == action.hash)
                {
                    found = *reinterpret_cast<const int32_t*>(node + 4) == action.index;
                    break;
                }
                const auto next = *reinterpret_cast<const uintptr_t*>(node + 8);
                if (next == node)
                    return false;
                node = next;
            }
            if (!found)
                return false;
        }
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool ReadCurrentPlayer(MinecraftNativeMaskContext& result)
{
    __try
    {
        ClientGameContext* context = ClientGameContext::Get();
        if (context == nullptr || context->playerManager == nullptr)
            return false;
        auto& local = context->playerManager->m_localPlayers;
        if (local.size() == 0 || local.size() > 4)
            return false;
        ClientPlayer* player = nullptr;
        for (size_t index = 0; index < local.size(); ++index)
        {
            if (local[index] != nullptr && local[index]->m_localPlayerId == LocalPlayerId_0)
            {
                if (player != nullptr)
                    return false;
                player = local[index];
            }
        }
        if (player == nullptr)
            return false;
        result.player = reinterpret_cast<uintptr_t>(player);
        result.masks = { player->m_analogInputEnableMask, player->m_digitalInputEnableMask };
        ClientSoldierEntity* soldier = player->controlledControllable;
        result.soldier = 0;
        result.alive = false;
        if (soldier != nullptr && typeInfo_WSClientSoldierEntity != nullptr && soldier->getType() == typeInfo_WSClientSoldierEntity)
        {
            result.soldier = reinterpret_cast<uintptr_t>(soldier);
            result.alive = soldier->clientSoldierHealthComponent != nullptr &&
                           std::isfinite(soldier->clientSoldierHealthComponent->m_health) &&
                           soldier->clientSoldierHealthComponent->m_health > 0;
        }
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool WriteCurrentPlayer(uintptr_t identity, MinecraftNativeMasks expected, MinecraftNativeMasks next)
{
    __try
    {
        if (!BindingsVerified())
            return false;
        MinecraftNativeMaskContext current;
        if (!ReadCurrentPlayer(current) || current.player != identity || !(current.masks == expected))
            return false;
        const auto setter = reinterpret_cast<void (*)(void*, int32_t, bool)>(Setter);
        for (const auto& action : MinecraftNativeActions)
        {
            const auto bit = uint64_t(1) << (action.index < 10 ? action.index : action.index - 10);
            const bool before = ((action.index < 10 ? expected.analog : expected.digital) & bit) != 0;
            const bool enabled = ((action.index < 10 ? next.analog : next.digital) & bit) != 0;
            if (before != enabled)
            {
                // Freshly resolve the local player for each action; never send a
                // saved object pointer to the engine after player replacement.
                if (!ReadCurrentPlayer(current) || current.player != identity)
                    return false;
                setter(reinterpret_cast<void*>(identity), action.hash, enabled);
            }
        }
        return ReadCurrentPlayer(current) && current.player == identity && current.masks == next;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

class NativeBackend final : public MinecraftNativeInputBackend
{
public:
    bool Verify(std::string& reason) override
    {
        const bool valid = BindingsVerified();
        if (!valid)
            reason = "native_pe_setter_or_bindings_mismatch";
        return valid;
    }
    bool ReadCurrent(MinecraftNativeMaskContext& current) override
    {
        return ReadCurrentPlayer(current);
    }
    bool Write(uintptr_t player, MinecraftNativeMasks expected, MinecraftNativeMasks next) override
    {
        return WriteCurrentPlayer(player, expected, next);
    }
};
} // namespace
std::unique_ptr<MinecraftNativeInputBackend> CreateMinecraftNativeInputBackend()
{
    return std::make_unique<NativeBackend>();
}
} // namespace Kyber
