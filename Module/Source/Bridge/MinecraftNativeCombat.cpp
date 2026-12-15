// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftNativeCombat.h>

#include <Bridge/MinecraftNativeInputAdapter.h>
#include <Bridge/MinecraftNativeVisual.h>
#include <SDK/SDK.h>

#include <Windows.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <iterator>
#include <memory>
#include <mutex>
#include <utility>

namespace Kyber
{
namespace
{
constexpr uintptr_t ServerGameContextSlot = 0x143EC7238;
constexpr uintptr_t ServerSetInputEnabledAddress = 0x14686C3A0;
constexpr uintptr_t CommonPlayerSetInputEnabledAddress = 0x146A19AD0;
constexpr uintptr_t CommonPlayerSetInputEnabledThunk = 0x140CD4870;
constexpr uintptr_t ServerInputReplicationThunk = 0x140BE1E30;
constexpr uintptr_t ServerInputReplicationAddress = 0x146872EF0;
constexpr uintptr_t ServerInputReplicationCallbackThunk = 0x140D6F5C0;
constexpr uintptr_t ServerInputReplicationCallback = 0x146C500C0;
constexpr uintptr_t ExpectedImageBase = 0x140000000;
constexpr uintptr_t ExpectedImageSize = 0x0E45C000;
constexpr size_t ServerPlayerRosterLimit = 64;
constexpr size_t ServerPlayerSnapshotLimit = ServerPlayerRosterLimit * 2;
constexpr uint64_t RequestFreshnessMs = 250;

// Exact wrapper bytes from the supported 0x614AF6B8 / 0x0E45C000 image.
// This function calls the verified server-side input setter and tail-jumps to
// the shared implementation. It remains guarded independently of the client
// common-Player binding check.
constexpr uint8_t ServerSetterEntrySignature[] = { 0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x89, 0xcb,
    0xe8, 0xc2, 0x84, 0x46, 0xfa, 0x48, 0x89, 0xd9, 0x48, 0x83, 0xc4, 0x20, 0x5b, 0xe9, 0x75, 0x5a, 0x37, 0xfa };
constexpr uint8_t CommonSetterThunkSignature[] = { 0xe9, 0x5b, 0x52, 0xd4, 0x05 };
constexpr uint8_t ServerReplicationThunkSignature[] = { 0xe9, 0xbb, 0x10, 0xc9, 0x05 };
constexpr uint8_t ServerReplicationCallbackThunkSignature[] = { 0xe9, 0xfb, 0x0a, 0xee, 0x05 };
constexpr uint8_t CommonPlayerSetterSignature[] = { 0x48, 0x83, 0xec, 0x18, 0x44, 0x8b, 0x15, 0x85, 0x5c, 0x5c, 0xfd, 0x49,
    0x89, 0xcb, 0x4c, 0x63, 0xca, 0x31, 0xd2, 0x4c, 0x89, 0xc8, 0x49, 0xf7, 0xf2, 0x89, 0xd0, 0x48, 0x8b, 0x15, 0x66, 0x5c,
    0x5c, 0xfd, 0x48, 0x8d, 0x0c, 0xc2, 0x48, 0x8b, 0x04, 0xc2, 0x48, 0x85, 0xc0, 0x74, 0x0f, 0x90, 0x44, 0x3b, 0x08, 0x74,
    0x11, 0x48, 0x8b, 0x40, 0x08, 0x48, 0x85, 0xc0, 0x75, 0xf2, 0x4a, 0x8b, 0x04, 0xd2, 0x4a, 0x8d, 0x0c, 0xd2, 0x48, 0x89,
    0x04, 0x24, 0x48, 0x8d, 0x04, 0x24, 0x48, 0x89, 0x4c, 0x24, 0x08, 0x48, 0x8b, 0x00, 0x4a, 0x3b, 0x04, 0xd2, 0x74, 0x4e,
    0x8b, 0x48, 0x04, 0x83, 0xf9, 0x7f, 0x74, 0x46, 0x3b, 0x0d, 0x2a, 0x5b, 0x5c, 0xfd, 0xba, 0x01, 0x00, 0x00, 0x00, 0x73,
    0x1a, 0xd3, 0xe2, 0x41, 0x0f, 0xb6, 0xc0, 0x0f, 0xaf, 0xc2, 0xf7, 0xd2, 0x41, 0x23, 0x53, 0x3c, 0x09, 0xd0, 0x41, 0x89,
    0x43, 0x3c, 0x48, 0x83, 0xc4, 0x18, 0xc3, 0x2b, 0x0d, 0x07, 0x5b, 0x5c, 0xfd, 0x48, 0xd3, 0xe2, 0x41, 0x0f, 0xb6, 0xc0,
    0x48, 0x0f, 0xaf, 0xc2, 0x48, 0xf7, 0xd2, 0x49, 0x23, 0x53, 0x40, 0x48, 0x09, 0xd0, 0x49, 0x89, 0x43, 0x40, 0x48, 0x83,
    0xc4, 0x18, 0xc3 };
constexpr uint8_t ReplicationBodySignature[] = {
    0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x10, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48, 0x89, 0xcb, 0x48, 0x8d,
    0x35, 0xc7, 0x7c, 0x68, 0xfd, 0xb9, 0x20, 0x00, 0x00, 0x00, 0x2b, 0x0d, 0x4c, 0xc7, 0x76, 0xfd, 0x8b, 0x7b, 0x3c, 0xd3,
    0xe7, 0xd3, 0xef, 0x39, 0xbb, 0x14, 0x02, 0x00, 0x00, 0x74, 0x34, 0x8b, 0x93, 0x68, 0x01, 0x00, 0x00, 0x0f, 0xba, 0xe2,
    0x11, 0x72, 0x0f, 0x0f, 0xba, 0xe2, 0x12, 0x73, 0x1b, 0x83, 0xbb, 0x70, 0x01, 0x00, 0x00, 0x00, 0x75, 0x12, 0x89, 0xd1,
    0x48, 0xc1, 0xe9, 0x10, 0x83, 0xe1, 0x01, 0x48, 0x8b, 0x0c, 0xce, 0xe8, 0x70, 0xc6, 0x4f, 0xfa, 0x83, 0x8b, 0x70, 0x01,
    0x00, 0x00, 0x10, 0x89, 0xbb, 0x14, 0x02, 0x00, 0x00, 0x48, 0x8b, 0x7b, 0x40, 0x48, 0x39, 0xbb, 0x18, 0x02, 0x00, 0x00,
    0x74, 0x34, 0x8b, 0x93, 0x68, 0x01, 0x00, 0x00, 0x0f, 0xba, 0xe2, 0x11, 0x72, 0x0f, 0x0f, 0xba, 0xe2, 0x12, 0x73, 0x1b,
    0x83, 0xbb, 0x70, 0x01, 0x00, 0x00, 0x00, 0x75, 0x12, 0x89, 0xd1, 0x48, 0xc1, 0xe9, 0x10, 0x83, 0xe1, 0x01, 0x48, 0x8b,
    0x0c, 0xce, 0xe8, 0x29, 0xc6, 0x4f, 0xfa, 0x83, 0x8b, 0x70, 0x01, 0x00, 0x00, 0x10, 0x48, 0x8b, 0x74, 0x24, 0x38, 0x48,
    0x89, 0xbb, 0x18, 0x02, 0x00, 0x00, 0x48, 0x8b, 0x5c, 0x24, 0x30, 0x48, 0x83, 0xc4, 0x20, 0x5f, 0xc3,
};
constexpr uint8_t ReplicationCallbackLeafSignature[] = { 0x41, 0x89, 0xd1, 0x49, 0x89, 0xca, 0x41, 0xc1, 0xe9, 0x06, 0x41, 0xb8,
    0x01, 0x00, 0x00, 0x00, 0x41, 0x81, 0xe1, 0xff, 0x03, 0x00, 0x00, 0x44, 0x89, 0xc8, 0xc1, 0xe0, 0x06, 0x29, 0xc2, 0x49,
    0x8b, 0x42, 0x10, 0x0f, 0xb6, 0xca, 0x49, 0xd3, 0xe0, 0xf0, 0x4e, 0x09, 0x04, 0xc8, 0xc3 };
static_assert(sizeof(ServerSetterEntrySignature) == 0x1B);
static_assert(sizeof(CommonPlayerSetterSignature) == 0xAF);
static_assert(sizeof(ReplicationBodySignature) == 0xC5);
static_assert(sizeof(ReplicationCallbackLeafSignature) == 0x2F);
static_assert(offsetof(ServerPlayer, m_localPlayerId) == 0x38);
static_assert(offsetof(ServerPlayer, m_analogInputEnableMask) == 0x3C);
static_assert(offsetof(ServerPlayer, m_digitalInputEnableMask) == 0x40);
static_assert(offsetof(ServerPlayer, m_onlineId) == 0x60);
static_assert(offsetof(ServerPlayer, m_isSpectator) == 0xC0);

struct RequestState
{
    bool active = false;
    bool clientIdentityVerified = false;
    uintptr_t clientPlayer = 0;
    uintptr_t clientSoldier = 0;
    uint64_t onlineId = 0;
    uint64_t updatedAt = 0;
};

struct RequestAtomics
{
    std::atomic<uint64_t> sequence{ 0 };
    std::atomic<bool> active{ false };
    std::atomic<bool> clientIdentityVerified{ false };
    std::atomic<uintptr_t> clientPlayer{ 0 };
    std::atomic<uintptr_t> clientSoldier{ 0 };
    std::atomic<uint64_t> onlineId{ 0 };
    std::atomic<uint64_t> updatedAt{ 0 };
} g_request;

struct PlayerSnapshot
{
    uintptr_t player = 0;
    uint64_t onlineId = 0;
    uint8_t localPlayerId = 0xff;
    bool spectator = false;
};

struct OwnershipRecord
{
    bool used = false;
    uintptr_t player = 0;
    // Observation token only; masks remain owned by the ServerPlayer above.
    uintptr_t character = 0;
    uint64_t onlineId = 0;
    uint8_t localPlayerId = 0xff;
    uint32_t ownedAnalog = 0;
    uint64_t ownedDigital = 0;
    uint32_t pendingAnalog = 0;
    uint64_t pendingDigital = 0;
    uint32_t disarmedAnalog = 0;
    uint64_t disarmedDigital = 0;
};

std::array<OwnershipRecord, ServerPlayerRosterLimit> g_ownership{};
std::mutex g_publishLock;
std::mutex g_statusLock;
MinecraftNativeCombatStatus g_status;

bool Readable(uintptr_t address, size_t size) noexcept
{
    if (!address || !size || address > UINTPTR_MAX - size)
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)) || memory.State != MEM_COMMIT ||
        (memory.Protect & (PAGE_GUARD | PAGE_NOACCESS)))
        return false;
    const uintptr_t region = reinterpret_cast<uintptr_t>(memory.BaseAddress);
    return address >= region && size <= memory.RegionSize && address - region <= memory.RegionSize - size;
}

bool SupportedImage() noexcept
{
    __try
    {
        const uintptr_t module = reinterpret_cast<uintptr_t>(GetModuleHandleW(nullptr));
        if (module != ExpectedImageBase || !Readable(module, 4096))
            return false;
        const auto dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(module);
        if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew < 64 || dos->e_lfanew > 4096 - sizeof(IMAGE_NT_HEADERS64))
            return false;
        const auto pe = reinterpret_cast<const IMAGE_NT_HEADERS64*>(module + dos->e_lfanew);
        return pe->Signature == IMAGE_NT_SIGNATURE && pe->FileHeader.Machine == IMAGE_FILE_MACHINE_AMD64 &&
               pe->FileHeader.TimeDateStamp == 0x614AF6B8 && pe->OptionalHeader.SizeOfImage == ExpectedImageSize;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool Executable(uintptr_t address, size_t size) noexcept
{
    if (!Readable(address, size))
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)) ||
        memory.State != MEM_COMMIT || (memory.Protect & (PAGE_GUARD | PAGE_NOACCESS)))
        return false;
    const DWORD protection = memory.Protect & 0xff;
    return protection == PAGE_EXECUTE_READ || protection == PAGE_EXECUTE_READWRITE || protection == PAGE_EXECUTE_WRITECOPY;
}

bool ValidServerPlayer(uintptr_t identity) noexcept
{
    if (!identity || !Readable(identity, sizeof(ServerPlayer)))
        return false;
    uintptr_t vtable = 0, firstEntry = 0;
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(identity), &vtable, sizeof(vtable), &copied) ||
        copied != sizeof(vtable) || vtable < ExpectedImageBase || vtable >= ExpectedImageBase + ExpectedImageSize ||
        !Readable(vtable, sizeof(firstEntry)))
        return false;
    copied = 0;
    return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(vtable), &firstEntry, sizeof(firstEntry), &copied) &&
           copied == sizeof(firstEntry) && firstEntry >= ExpectedImageBase && firstEntry < ExpectedImageBase + ExpectedImageSize &&
           Executable(firstEntry, 1);
}

bool ExactFunction(uintptr_t address, const uint8_t* signature, size_t signatureSize, size_t expectedFunctionSize) noexcept
{
    if (!address || address < ExpectedImageBase || address - ExpectedImageBase >= ExpectedImageSize || !signature || signatureSize == 0 ||
        !Executable(address, signatureSize))
        return false;
    std::array<uint8_t, 256> bytes{};
    if (signatureSize > bytes.size())
        return false;
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address), bytes.data(), signatureSize, &copied) ||
        copied != signatureSize || !std::equal(bytes.begin(), bytes.begin() + signatureSize, signature))
        return false;
    DWORD64 imageBase = 0;
    const PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(address, &imageBase, nullptr);
    return function && imageBase == ExpectedImageBase && function->BeginAddress == address - ExpectedImageBase &&
           function->EndAddress - function->BeginAddress == expectedFunctionSize && signatureSize == expectedFunctionSize;
}

bool NoRuntimeFunction(uintptr_t address) noexcept
{
    DWORD64 imageBase = 0;
    return RtlLookupFunctionEntry(address, &imageBase, nullptr) == nullptr;
}

bool ExactThunk(uintptr_t address, const uint8_t (&signature)[5], uintptr_t expectedTarget) noexcept
{
    if (address < ExpectedImageBase || address - ExpectedImageBase >= ExpectedImageSize || !Executable(address, sizeof(signature)))
        return false;
    std::array<uint8_t, sizeof(signature)> bytes{};
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address), bytes.data(), bytes.size(), &copied) ||
        copied != bytes.size() || !std::equal(bytes.begin(), bytes.end(), std::begin(signature)) || bytes[0] != 0xE9 ||
        !NoRuntimeFunction(address))
        return false;
    int32_t relative = 0;
    std::memcpy(&relative, bytes.data() + 1, sizeof(relative));
    const intptr_t target = static_cast<intptr_t>(address + sizeof(signature)) + relative;
    return target >= 0 && static_cast<uintptr_t>(target) == expectedTarget && Executable(expectedTarget, 1);
}

bool ExactLeaf(uintptr_t address, const uint8_t* signature, size_t signatureSize) noexcept
{
    if (!signature || !signatureSize || !Executable(address, signatureSize) || !NoRuntimeFunction(address))
        return false;
    std::array<uint8_t, 64> bytes{};
    if (signatureSize > bytes.size())
        return false;
    SIZE_T copied = 0;
    return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address), bytes.data(), signatureSize, &copied) &&
           copied == signatureSize && std::equal(bytes.begin(), bytes.begin() + signatureSize, signature);
}

bool ServerSetterVerified() noexcept
{
    if (!SupportedImage())
        return false;
    return ExactFunction(ServerSetInputEnabledAddress, ServerSetterEntrySignature, sizeof(ServerSetterEntrySignature), 0x1B) &&
           ExactThunk(CommonPlayerSetInputEnabledThunk, CommonSetterThunkSignature, CommonPlayerSetInputEnabledAddress) &&
           ExactFunction(CommonPlayerSetInputEnabledAddress, CommonPlayerSetterSignature, sizeof(CommonPlayerSetterSignature), 0xAF) &&
           ExactThunk(ServerInputReplicationThunk, ServerReplicationThunkSignature, ServerInputReplicationAddress) &&
           ExactFunction(ServerInputReplicationAddress, ReplicationBodySignature, sizeof(ReplicationBodySignature), 0xC5) &&
           ExactThunk(ServerInputReplicationCallbackThunk, ServerReplicationCallbackThunkSignature, ServerInputReplicationCallback) &&
           ExactLeaf(ServerInputReplicationCallback, ReplicationCallbackLeafSignature, sizeof(ReplicationCallbackLeafSignature));
}

bool ChannelBindingsVerified(std::string& reason)
{
    static std::unique_ptr<MinecraftNativeInputBackend> backend = CreateMinecraftNativeInputBackend();
    if (!backend)
    {
        reason = "native_action_binding_backend_unavailable";
        return false;
    }
    if (!backend->Verify(reason))
        return false;
    reason = "verified_native_six_action_bindings";
    return true;
}

bool ReadRoster(PlayerSnapshot* players, size_t& count) noexcept
{
    count = 0;
    __try
    {
        auto* context = *reinterpret_cast<ServerGameContext**>(ServerGameContextSlot);
        if (!context || !Readable(reinterpret_cast<uintptr_t>(context), sizeof(ServerGameContext)) || !context->serverPlayerManager ||
            !Readable(reinterpret_cast<uintptr_t>(context->serverPlayerManager), sizeof(ServerPlayerManager)))
            return false;
        auto appendRoster = [&](const auto& roster) {
            const size_t size = roster.size();
            if (size > ServerPlayerRosterLimit || count > ServerPlayerSnapshotLimit - size)
                return false;
            for (size_t index = 0; index < size; ++index)
            {
                ServerPlayer* player = roster[index];
                if (!player)
                    continue;
                const uintptr_t identity = reinterpret_cast<uintptr_t>(player);
                if (!Readable(identity, sizeof(ServerPlayer)))
                    return false;
                PlayerSnapshot& entry = players[count++];
                entry.player = identity;
                entry.onlineId = player->m_onlineId.m_nativeData;
                entry.localPlayerId = static_cast<uint8_t>(player->m_localPlayerId);
                entry.spectator = player->m_isSpectator;
            }
            return true;
        };
        auto* manager = context->serverPlayerManager;
        if (!appendRoster(manager->m_players) || !appendRoster(manager->m_spectators))
            return false;
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        count = 0;
        return false;
    }
}

bool FreshIdentity(const OwnershipRecord& record, bool allowSpectator) noexcept
{
    std::array<PlayerSnapshot, ServerPlayerSnapshotLimit> players{};
    size_t count = 0;
    if (!ReadRoster(players.data(), count))
        return false;
    size_t matches = 0;
    for (size_t index = 0; index < count; ++index)
    {
        const PlayerSnapshot& player = players[index];
        if (player.player == record.player && player.onlineId == record.onlineId &&
            player.localPlayerId == record.localPlayerId && (allowSpectator || !player.spectator))
            ++matches;
    }
    return matches == 1 && ValidServerPlayer(record.player);
}

bool ReadMasks(uintptr_t player, MinecraftNativeMasks& masks) noexcept
{
    if (!player || !Readable(player, sizeof(ServerPlayer)))
        return false;
    __try
    {
        const auto* serverPlayer = reinterpret_cast<const ServerPlayer*>(player);
        masks.analog = serverPlayer->m_analogInputEnableMask;
        masks.digital = serverPlayer->m_digitalInputEnableMask;
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool ReadFreshMasks(const OwnershipRecord& record, bool allowSpectator, MinecraftNativeMasks& masks) noexcept
{
    return FreshIdentity(record, allowSpectator) && ReadMasks(record.player, masks);
}

bool SetActionEnabled(const OwnershipRecord& record, int32_t actionHash, bool enabled, bool allowSpectator) noexcept
{
    // Every setter performs its own last-moment roster, vtable, scalar-ID,
    // spectator-policy and executable-signature checks.
    if (!FreshIdentity(record, allowSpectator) || !ServerSetterVerified())
        return false;
    __try
    {
        reinterpret_cast<void (*)(ServerPlayer*, int, bool)>(ServerSetInputEnabledAddress)(
            reinterpret_cast<ServerPlayer*>(record.player), actionHash, enabled);
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool ReadRequest(RequestState& output) noexcept
{
    for (int attempt = 0; attempt < 3; ++attempt)
    {
        const uint64_t before = g_request.sequence.load(std::memory_order_acquire);
        if (before & 1)
            continue;
        output.active = g_request.active.load(std::memory_order_relaxed);
        output.clientIdentityVerified = g_request.clientIdentityVerified.load(std::memory_order_relaxed);
        output.clientPlayer = g_request.clientPlayer.load(std::memory_order_relaxed);
        output.clientSoldier = g_request.clientSoldier.load(std::memory_order_relaxed);
        output.onlineId = g_request.onlineId.load(std::memory_order_relaxed);
        output.updatedAt = g_request.updatedAt.load(std::memory_order_relaxed);
        const uint64_t after = g_request.sequence.load(std::memory_order_acquire);
        if (before == after && !(after & 1))
            return true;
    }
    return false;
}

void PublishRequest(const RequestState& request) noexcept
{
    std::lock_guard<std::mutex> lock(g_publishLock);
    g_request.sequence.fetch_add(1, std::memory_order_acq_rel);
    g_request.active.store(request.active, std::memory_order_relaxed);
    g_request.clientIdentityVerified.store(request.clientIdentityVerified, std::memory_order_relaxed);
    g_request.clientPlayer.store(request.clientPlayer, std::memory_order_relaxed);
    g_request.clientSoldier.store(request.clientSoldier, std::memory_order_relaxed);
    g_request.onlineId.store(request.onlineId, std::memory_order_relaxed);
    g_request.updatedAt.store(request.updatedAt, std::memory_order_relaxed);
    g_request.sequence.fetch_add(1, std::memory_order_release);
}

bool SamePlayer(const OwnershipRecord& record, const PlayerSnapshot& player) noexcept
{
    return record.used && record.player == player.player && record.onlineId == player.onlineId &&
           record.localPlayerId == player.localPlayerId;
}

OwnershipRecord* FindRecord(const PlayerSnapshot& player) noexcept
{
    for (auto& record : g_ownership)
        if (SamePlayer(record, player))
            return &record;
    return nullptr;
}

OwnershipRecord* AllocateRecord() noexcept
{
    for (auto& record : g_ownership)
        if (!record.used)
            return &record;
    return nullptr;
}

bool HasPending(const OwnershipRecord& record) noexcept
{
    return record.pendingAnalog || record.pendingDigital;
}

bool HasOwned(const OwnershipRecord& record) noexcept
{
    return record.ownedAnalog || record.ownedDigital;
}

bool HasDisarmed(const OwnershipRecord& record) noexcept
{
    return record.disarmedAnalog || record.disarmedDigital;
}

void Abandon(OwnershipRecord& record, MinecraftNativeCombatStatus& status) noexcept
{
    record = {};
    ++status.abandonedIdentities;
}

bool GetEnabled(const MinecraftNativeMasks& masks, const MinecraftNativeAction& action) noexcept
{
    const uint64_t bit = uint64_t(1) << (action.index < 10 ? action.index : action.index - 10);
    return ((action.index < 10 ? masks.analog : masks.digital) & bit) != 0;
}

uint32_t AnalogBit(const MinecraftNativeAction& action) noexcept
{
    return action.index < 10 ? uint32_t(1) << action.index : 0;
}

uint64_t DigitalBit(const MinecraftNativeAction& action) noexcept
{
    return action.index >= 10 ? uint64_t(1) << (action.index - 10) : 0;
}

void ProcessAction(OwnershipRecord& record, const MinecraftNativeAction& action, bool active,
    MinecraftNativeCombatStatus& status) noexcept
{
    const uint32_t analogBit = AnalogBit(action);
    const uint64_t digitalBit = DigitalBit(action);
    const bool pending = analogBit ? (record.pendingAnalog & analogBit) != 0 : (record.pendingDigital & digitalBit) != 0;
    const bool owned = analogBit ? (record.ownedAnalog & analogBit) != 0 : (record.ownedDigital & digitalBit) != 0;
    const bool disarmed = analogBit ? (record.disarmedAnalog & analogBit) != 0 : (record.disarmedDigital & digitalBit) != 0;
    auto clearPending = [&]() {
        record.pendingAnalog &= ~analogBit;
        record.pendingDigital &= ~digitalBit;
    };
    auto clearOwned = [&]() {
        record.ownedAnalog &= ~analogBit;
        record.ownedDigital &= ~digitalBit;
    };
    auto setPending = [&]() {
        record.pendingAnalog |= analogBit;
        record.pendingDigital |= digitalBit;
    };
    auto setOwned = [&]() {
        record.ownedAnalog |= analogBit;
        record.ownedDigital |= digitalBit;
    };
    auto setDisarmed = [&]() {
        record.disarmedAnalog |= analogBit;
        record.disarmedDigital |= digitalBit;
    };

    // Do not dereference a pointer carried from an earlier tick. Verify that
    // the exact scalar identity still appears once in this fresh roster first.
    const bool allowSpectator = !active;
    MinecraftNativeMasks current{};
    if (!ReadFreshMasks(record, allowSpectator, current))
    {
        if (pending || (owned && !active))
            status.restorePending = true;
        return;
    }
    const bool enabled = GetEnabled(current, action);

    // A partial setter/readback attempt is never reacquired. If it left the
    // channel disabled, restore it on this fresh same-body observation.
    if (pending)
    {
        const auto decision = MinecraftNativeCombatOwnershipPolicy::Reconcile(
            active, true, true, enabled, false, true);
        if (decision == MinecraftNativeCombatAction::Release)
        {
            clearPending();
            clearOwned();
            setDisarmed();
            ++status.externalChanges;
            return;
        }
        setDisarmed();
        if (!FreshIdentity(record, allowSpectator))
            return;
        const bool returned = SetActionEnabled(record, action.hash, true, allowSpectator);
        MinecraftNativeMasks after{};
        if (returned && ReadFreshMasks(record, allowSpectator, after) && GetEnabled(after, action))
        {
            clearPending();
            clearOwned();
            ++status.restoredActions;
        }
        return;
    }

    if (owned)
    {
        const auto decision = MinecraftNativeCombatOwnershipPolicy::Reconcile(
            active, true, true, enabled, true, false);
        if (decision == MinecraftNativeCombatAction::ExternalChange)
        {
            clearOwned();
            setDisarmed();
            ++status.externalChanges;
            return;
        }
        if (decision == MinecraftNativeCombatAction::Maintain)
            return;
        setPending();
        clearOwned();
        setDisarmed();
        if (!FreshIdentity(record, allowSpectator))
            return;
        const bool returned = SetActionEnabled(record, action.hash, true, allowSpectator);
        MinecraftNativeMasks after{};
        if (returned && ReadFreshMasks(record, allowSpectator, after) && GetEnabled(after, action))
        {
            clearPending();
            ++status.restoredActions;
        }
        return;
    }

    if (!active || disarmed || !enabled)
        return;

    if (!FreshIdentity(record, allowSpectator))
        return;

    // The baseline was observable as enabled immediately before the setter.
    // Record provisional ownership before invoking it so partial changes can
    // still be restored without assuming that the call was atomic.
    setPending();
    setDisarmed();
    const bool returned = SetActionEnabled(record, action.hash, false, allowSpectator);
    MinecraftNativeMasks after{};
    const bool observed = ReadFreshMasks(record, allowSpectator, after);
    const bool disabled = observed && !GetEnabled(after, action);
    const auto decision = MinecraftNativeCombatOwnershipPolicy::AfterDisableAttempt(returned, observed, disabled);
    if (decision == MinecraftNativeCombatAction::Maintain)
    {
        clearPending();
        setOwned();
        ++status.disabledActions;
    }
}

void ProcessPlayer(const PlayerSnapshot& player, bool active, MinecraftNativeCombatStatus& status) noexcept
{
    OwnershipRecord* record = FindRecord(player);
    uintptr_t character = 0;
    const bool bodyResolved = !player.spectator &&
        ResolveMinecraftNativeServerCharacter(player.player, player.onlineId, player.localPlayerId, character);
    if (bodyResolved)
    {
        status.bodyResolved = true;
        ++status.bodiesResolved;
    }
    const bool hasOwnedOrPending = record && (HasOwned(*record) || HasPending(*record));
    const bool bodyChanged = record && bodyResolved && record->character != character;
    const auto context = MinecraftNativeCombatOwnershipPolicy::ReconcilePlayerContext(
        true, player.spectator, active, bodyResolved, bodyChanged, record != nullptr, hasOwnedOrPending);

    if (context == MinecraftNativeCombatContextAction::Skip)
    {
        if (record)
            *record = {};
        return;
    }
    if (context == MinecraftNativeCombatContextAction::Retain)
    {
        status.restorePending |= hasOwnedOrPending;
        return;
    }
    if (context == MinecraftNativeCombatContextAction::Abandon)
    {
        if (record)
            Abandon(*record, status);
        return;
    }

    const bool suppress = context == MinecraftNativeCombatContextAction::Suppress ||
                          context == MinecraftNativeCombatContextAction::Rebind;
    if (context == MinecraftNativeCombatContextAction::Rebind && record)
    {
        // The input masks belong to this still-current ServerPlayer. Updating
        // this diagnostic body token does not move or discard its ownership.
        record->character = character;
    }
    if (!record && suppress)
    {
        record = AllocateRecord();
        if (!record)
        {
            status.reason = "native_combat_ownership_capacity_exhausted";
            return;
        }
        *record = {};
        record->used = true;
        record->player = player.player;
        record->character = character;
        record->onlineId = player.onlineId;
        record->localPlayerId = player.localPlayerId;
    }
    if (!record)
        return;

    const bool shouldSuppress = context == MinecraftNativeCombatContextAction::Suppress ||
                                context == MinecraftNativeCombatContextAction::Rebind;
    for (const auto& action : MinecraftNativeActions)
    {
        if (action.menuOnly)
            continue;
        ProcessAction(*record, action, shouldSuppress, status);
    }
    if (!shouldSuppress && !HasOwned(*record) && !HasPending(*record))
        *record = {};
}

void ReconcileMissingPlayers(const PlayerSnapshot* players, size_t count, MinecraftNativeCombatStatus& status) noexcept
{
    for (auto& record : g_ownership)
    {
        if (!record.used)
            continue;
        bool sameIdentityPresent = false;
        for (size_t index = 0; index < count; ++index)
        {
            if (players[index].player == record.player && players[index].onlineId == record.onlineId &&
                players[index].localPlayerId == record.localPlayerId)
            {
                sameIdentityPresent = true;
                break;
            }
        }
        if (MinecraftNativeCombatOwnershipPolicy::ReconcilePlayerContext(
                sameIdentityPresent, false, false, false, false, record.used, HasOwned(record) || HasPending(record)) ==
            MinecraftNativeCombatContextAction::Abandon)
            Abandon(record, status);
    }
}

void PublishStatus(const MinecraftNativeCombatStatus& status)
{
    std::lock_guard<std::mutex> lock(g_statusLock);
    MinecraftNativeCombatStatus next = status;
    next.requests = std::max(next.requests, g_status.requests);
    next.serverUpdates = std::max(next.serverUpdates, g_status.serverUpdates);
    next.playersVisited = std::max(next.playersVisited, g_status.playersVisited);
    next.bodiesResolved = std::max(next.bodiesResolved, g_status.bodiesResolved);
    next.disabledActions = std::max(next.disabledActions, g_status.disabledActions);
    next.restoredActions = std::max(next.restoredActions, g_status.restoredActions);
    next.abandonedIdentities = std::max(next.abandonedIdentities, g_status.abandonedIdentities);
    next.externalChanges = std::max(next.externalChanges, g_status.externalChanges);
    g_status = std::move(next);
}
} // namespace

void RequestMinecraftNativeCombat(bool active, uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity) noexcept
{
    RequestState request{};
    request.active = active;
    request.clientPlayer = clientPlayerIdentity;
    request.clientSoldier = clientSoldierIdentity;
    request.updatedAt = GetTickCount64();
    if (active)
    {
        request.clientIdentityVerified = clientPlayerIdentity != 0 && clientSoldierIdentity != 0 &&
                                         ValidateMinecraftNativeClientIdentity(clientPlayerIdentity, clientSoldierIdentity,
                                             request.onlineId);
        request.active = request.clientIdentityVerified;
    }
    PublishRequest(request);
    std::lock_guard<std::mutex> lock(g_statusLock);
    ++g_status.requests;
    g_status.requestActive = request.active;
    g_status.clientIdentityVerified = request.clientIdentityVerified;
    g_status.aiConsumerVerified = false;
    if (!request.active)
        g_status.reason = active ? "native_combat_client_identity_unverified" : "native_combat_restore_queued";
    else
        g_status.reason = "native_combat_server_callback_pending_consumer_unverified";
}

void ReleaseMinecraftNativeCombat() noexcept
{
    RequestMinecraftNativeCombat(false, 0, 0);
}

void TickMinecraftNativeCombatServer() noexcept
{
    RequestState request{};
    if (!ReadRequest(request))
        return;
    const bool active = request.active && request.clientIdentityVerified && request.onlineId != 0 &&
                        GetTickCount64() - request.updatedAt <= RequestFreshnessMs;

    MinecraftNativeCombatStatus status{};
    status.requestActive = active;
    status.clientIdentityVerified = request.clientIdentityVerified;
    status.aiConsumerVerified = false;
    {
        std::lock_guard<std::mutex> lock(g_statusLock);
        status.requests = g_status.requests;
        status.serverUpdates = g_status.serverUpdates + 1;
        status.playersVisited = g_status.playersVisited;
        status.bodiesResolved = g_status.bodiesResolved;
        status.disabledActions = g_status.disabledActions;
        status.restoredActions = g_status.restoredActions;
        status.abandonedIdentities = g_status.abandonedIdentities;
        status.externalChanges = g_status.externalChanges;
    }

    std::string bindingReason;
    status.channelBindingsVerified = ChannelBindingsVerified(bindingReason);
    status.serverSetterVerified = ServerSetterVerified();
    if (!status.channelBindingsVerified || !status.serverSetterVerified)
    {
        if (status.channelBindingsVerified && !status.serverSetterVerified)
            bindingReason = "native_server_setter_signature_mismatch";
        status.reason = bindingReason.empty() ? "native_combat_interface_unverified" : bindingReason;
        for (const auto& record : g_ownership)
            status.restorePending |= record.used && (HasOwned(record) || HasPending(record));
        PublishStatus(status);
        return;
    }
    status.reason = "waiting_for_fresh_minecraft_ack";

    const bool anyRecord = std::any_of(g_ownership.begin(), g_ownership.end(), [](const OwnershipRecord& record) {
        return record.used;
    });
    if (!active && !anyRecord)
    {
        status.serverContextVerified = false;
        status.reason = "native_combat_released_consumer_unverified";
        PublishStatus(status);
        return;
    }

    std::array<PlayerSnapshot, ServerPlayerSnapshotLimit> players{};
    size_t count = 0;
    if (!ReadRoster(players.data(), count))
    {
        status.serverContextVerified = false;
        status.reason = "native_combat_server_roster_unavailable";
        for (const auto& record : g_ownership)
            status.restorePending |= record.used && (HasOwned(record) || HasPending(record));
        PublishStatus(status);
        return;
    }
    status.serverContextVerified = true;

    size_t localMatches = 0;
    if (active)
    {
        for (size_t index = 0; index < count; ++index)
            if (!players[index].spectator && players[index].onlineId == request.onlineId && players[index].localPlayerId == 0)
                ++localMatches;
    }
    status.serverPlayerResolved = active && localMatches == 1;
    const bool eligible = active && status.serverPlayerResolved && status.channelBindingsVerified && status.serverSetterVerified;
    if (active && !eligible)
        status.reason = "native_combat_server_local_player_mapping_unverified";

    for (size_t index = 0; index < count; ++index)
    {
        ++status.playersVisited;
        ProcessPlayer(players[index], eligible, status);
    }
    ReconcileMissingPlayers(players.data(), count, status);

    for (const auto& record : g_ownership)
    {
        if (record.used)
        {
            status.combatSuppressionApplied |= HasOwned(record);
            status.restorePending |= HasPending(record) || (!eligible && HasOwned(record));
        }
    }
    status.aiConsumerVerified = false;
    if (status.reason == "waiting_for_fresh_minecraft_ack")
        status.reason = status.restorePending ? "native_combat_restore_pending_consumer_unverified" :
                        eligible ? "native_six_action_masks_applied_consumer_unverified" :
                                   "native_combat_released_consumer_unverified";
    PublishStatus(status);
}

MinecraftNativeCombatStatus GetMinecraftNativeCombatStatus()
{
    std::lock_guard<std::mutex> lock(g_statusLock);
    return g_status;
}
} // namespace Kyber
