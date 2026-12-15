// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftNativeVisual.h>

#include <SDK/SDK.h>

#include <Windows.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <utility>

namespace Kyber
{
namespace
{
constexpr uintptr_t ServerGameContextSlot = 0x143EC7238;
constexpr uintptr_t ServerGamePlayerExtentRegistrationAddress = 0x143A8C2A0;
constexpr uintptr_t ServerGamePlayerExtentGetCharacterAddress = 0x14686AC80;
constexpr uintptr_t ServerCharacterForceInvisibleAddress = 0x147ECBEC0;
constexpr uintptr_t ExpectedImageBase = 0x140000000;
constexpr uintptr_t ExpectedImageSize = 0x0E45C000;
constexpr size_t ServerPlayerRosterLimit = 64;
constexpr uint64_t RequestFreshnessMs = 250;
constexpr uint8_t GetCharacterEntrySignature[] = { 0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x8b, 0x05,
    0x14, 0x16, 0x22, 0xfd, 0x48, 0x29, 0xc1, 0x48 };
constexpr uint8_t ForceInvisibleEntrySignature[] = { 0x48, 0x89, 0x5c, 0x24, 0x08, 0x57, 0x48, 0x83,
    0xec, 0x60, 0x0f, 0xb6, 0xfa, 0x48, 0x89, 0xcb };
constexpr size_t ServerPlayerSnapshotLimit = ServerPlayerRosterLimit * 2;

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

std::mutex g_publishLock;
std::mutex g_statusLock;
MinecraftNativeVisualStatus g_status;

struct PlayerSnapshot
{
    uintptr_t player = 0;
    uintptr_t character = 0;
    uint64_t onlineId = 0;
    uint8_t localPlayerId = 0xff;
    bool spectator = false;
    bool characterResolved = false;
};

struct OwnershipRecord
{
    bool used = false;
    bool ownsHidden = false;
    bool restorePending = false;
    bool relinquished = false;
    bool originalHidden = false;
    bool writtenHidden = true;
    uintptr_t player = 0;
    uintptr_t character = 0;
    uint64_t onlineId = 0;
    uint8_t localPlayerId = 0xff;
};

std::array<OwnershipRecord, ServerPlayerRosterLimit> g_ownership{};

bool Readable(uintptr_t address, size_t size)
{
    if (!address || !size || address > UINTPTR_MAX - size)
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)) || memory.State != MEM_COMMIT ||
        (memory.Protect & (PAGE_GUARD | PAGE_NOACCESS)))
    {
        return false;
    }
    const uintptr_t region = reinterpret_cast<uintptr_t>(memory.BaseAddress);
    return address >= region && address + size <= region + memory.RegionSize;
}

bool Executable(uintptr_t address, size_t size)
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

bool ValidServerPlayer(uintptr_t identity)
{
    if (!Readable(identity, sizeof(ServerPlayer)))
        return false;
    uintptr_t vtable = 0, firstEntry = 0;
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(identity), &vtable, sizeof(vtable), &copied) ||
        copied != sizeof(vtable) || vtable < ExpectedImageBase || vtable >= ExpectedImageBase + ExpectedImageSize)
        return false;
    copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(vtable), &firstEntry, sizeof(firstEntry), &copied) ||
        copied != sizeof(firstEntry) || firstEntry < ExpectedImageBase || firstEntry >= ExpectedImageBase + ExpectedImageSize)
        return false;
    return Executable(firstEntry, 1);
}

bool KnownFunctionEntry(uintptr_t address, const uint8_t* signature, size_t signatureSize) noexcept
{
    if (address < ExpectedImageBase || address - ExpectedImageBase >= ExpectedImageSize || !signature || signatureSize == 0)
        return false;
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address), &memory, sizeof(memory)) || memory.State != MEM_COMMIT ||
        (memory.Protect & (PAGE_GUARD | PAGE_NOACCESS)))
    {
        return false;
    }
    const DWORD protection = memory.Protect & 0xff;
    if (protection != PAGE_EXECUTE_READ && protection != PAGE_EXECUTE_READWRITE && protection != PAGE_EXECUTE_WRITECOPY)
        return false;

    std::array<uint8_t, 16> bytes{};
    if (signatureSize != bytes.size())
        return false;
    SIZE_T read = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address), bytes.data(), bytes.size(), &read) ||
        read != bytes.size() || !std::equal(bytes.begin(), bytes.end(), signature))
    {
        return false;
    }

    DWORD64 imageBase = 0;
    const PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(address, &imageBase, nullptr);
    return function && imageBase == ExpectedImageBase && function->BeginAddress == address - ExpectedImageBase &&
           function->EndAddress > function->BeginAddress && function->EndAddress < ExpectedImageSize;
}

bool IsServerSoldierCharacter(TypeObject* character) noexcept
{
    if (!character || !Readable(reinterpret_cast<uintptr_t>(character), 0xB88))
        return false;
    __try
    {
        auto* soldier = reinterpret_cast<ServerCharacterEntity*>(character);
        HealthComponent* health = soldier->GetHealthComponent();
        if (!health || !Readable(reinterpret_cast<uintptr_t>(health), sizeof(void*)))
            return false;
        TypeInfo* type = health->getType();
        const TypeInfo* expected = typeInfo_WSServerSoldierHealthComponent;
        if (!type || !expected)
            return false;
        for (size_t depth = 0; type && depth < 32; ++depth)
        {
            if (type == expected)
                return true;
            const uintptr_t typeAddress = reinterpret_cast<uintptr_t>(type);
            if (typeAddress > UINTPTR_MAX - 0x40 || !Readable(typeAddress + 0x38, sizeof(TypeInfo*)))
                return false;
            type = *reinterpret_cast<TypeInfo* const*>(typeAddress + 0x38);
        }
        return false;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool ReadClientIdentity(uintptr_t expectedPlayer, uintptr_t expectedSoldier, uint64_t& onlineId) noexcept
{
    __try
    {
        ClientGameContext* context = ClientGameContext::Get();
        if (!context || !context->playerManager)
            return false;

        auto& localPlayers = context->playerManager->m_localPlayers;
        const size_t count = localPlayers.size();
        if (count == 0 || count > 4)
            return false;

        ClientPlayer* local = nullptr;
        for (size_t index = 0; index < count; ++index)
        {
            ClientPlayer* candidate = localPlayers[index];
            if (candidate && candidate->m_localPlayerId == LocalPlayerId_0)
            {
                if (local)
                    return false;
                local = candidate;
            }
        }

        if (!local || reinterpret_cast<uintptr_t>(local) != expectedPlayer ||
            reinterpret_cast<uintptr_t>(local->controlledControllable) != expectedSoldier || expectedSoldier == 0)
        {
            return false;
        }
        ClientSoldierEntity* soldier = local->controlledControllable;
        if (!typeInfo_WSClientSoldierEntity || soldier->getType() != typeInfo_WSClientSoldierEntity ||
            !soldier->clientSoldierHealthComponent || !std::isfinite(soldier->clientSoldierHealthComponent->m_health) ||
            soldier->clientSoldierHealthComponent->m_health <= 0.0f)
        {
            return false;
        }
        onlineId = local->m_onlineId.m_nativeData;
        return onlineId != 0;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        onlineId = 0;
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

bool ReadServerRoster(PlayerSnapshot* players, size_t& count) noexcept
{
    count = 0;
    __try
    {
        ServerGameContext* context = *reinterpret_cast<ServerGameContext**>(ServerGameContextSlot);
        if (!context || !context->serverPlayerManager)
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
                if (!ValidServerPlayer(reinterpret_cast<uintptr_t>(player)))
                    return false;
                PlayerSnapshot& entry = players[count++];
                entry = {};
                entry.player = reinterpret_cast<uintptr_t>(player);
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

bool ResolveCharacter(const PlayerSnapshot& player, uintptr_t& character) noexcept
{
    character = 0;
    if (!player.player || !Readable(player.player, sizeof(ServerPlayer)))
        return false;

    __try
    {
        PlayerExtentRegistration registration{};
        if (!Readable(ServerGamePlayerExtentRegistrationAddress, sizeof(registration)))
            return false;
        registration = *reinterpret_cast<const PlayerExtentRegistration*>(ServerGamePlayerExtentRegistrationAddress);
        if (!registration.offset || registration.offset > 0x100000 || registration.size < sizeof(ServerGamePlayerExtent) ||
            registration.size > 0x10000 || registration.alignment < alignof(void*) ||
            (registration.alignment & (registration.alignment - 1)) != 0 || registration.offset % registration.alignment != 0 ||
            player.player > UINTPTR_MAX - registration.offset)
        {
            return false;
        }

        const uintptr_t extentAddress = player.player + registration.offset;
        if (!Readable(extentAddress, sizeof(ServerGamePlayerExtent)))
            return false;
        if (!KnownFunctionEntry(ServerGamePlayerExtentGetCharacterAddress, GetCharacterEntrySignature, sizeof(GetCharacterEntrySignature)))
            return false;
        auto* extent = reinterpret_cast<ServerGamePlayerExtent*>(extentAddress);
        TypeObject* result = extent->GetCharacter();
        if (!IsServerSoldierCharacter(result))
            return false;
        character = reinterpret_cast<uintptr_t>(result);
        return character <= UINTPTR_MAX - 0xB88 && Readable(character, 0xB88);
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        character = 0;
        return false;
    }
}

bool ResolveCurrentCharacter(const PlayerSnapshot& expected, bool allowSpectator, uintptr_t& character) noexcept
{
    std::array<PlayerSnapshot, ServerPlayerSnapshotLimit> players{};
    size_t count = 0;
    if (!ReadServerRoster(players.data(), count))
        return false;
    size_t matches = 0;
    PlayerSnapshot selected{};
    for (size_t index = 0; index < count; ++index)
    {
        const auto& candidate = players[index];
        if (candidate.player == expected.player && candidate.onlineId == expected.onlineId &&
            candidate.localPlayerId == expected.localPlayerId && (allowSpectator || !candidate.spectator))
        {
            selected = candidate;
            ++matches;
        }
    }
    return matches == 1 && ResolveCharacter(selected, character);
}

bool ReadHidden(uintptr_t character, bool& hidden) noexcept
{
    if (character > UINTPTR_MAX - 0x808)
        return false;
    if (!Readable(character, 0xB88))
        return false;
    __try
    {
        const uint8_t state = *reinterpret_cast<const uint8_t*>(character + 0x808);
        if (state > 1)
            return false;
        hidden = state != 0;
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool SetHidden(const PlayerSnapshot& player, uintptr_t expectedCharacter, bool hidden, bool allowSpectator) noexcept
{
    uintptr_t currentCharacter = 0;
    if (!ResolveCurrentCharacter(player, allowSpectator, currentCharacter) || currentCharacter != expectedCharacter ||
        currentCharacter > UINTPTR_MAX - 0xB88 || !KnownFunctionEntry(
            ServerCharacterForceInvisibleAddress, ForceInvisibleEntrySignature, sizeof(ForceInvisibleEntrySignature)))
        return false;
    if (!Readable(currentCharacter, 0xB88))
        return false;
    __try
    {
        reinterpret_cast<ServerCharacterEntity*>(currentCharacter)->ForceInvisible(hidden);
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        return false;
    }
}

bool SamePlayer(const OwnershipRecord& record, const PlayerSnapshot& player)
{
    return record.used && record.player == player.player && record.onlineId == player.onlineId &&
           record.localPlayerId == player.localPlayerId;
}

OwnershipRecord* FindRecord(const PlayerSnapshot& player)
{
    for (auto& record : g_ownership)
    {
        if (SamePlayer(record, player))
            return &record;
    }
    return nullptr;
}

OwnershipRecord* AllocateRecord()
{
    for (auto& record : g_ownership)
    {
        if (!record.used)
            return &record;
    }
    return nullptr;
}

void Abandon(OwnershipRecord& record, MinecraftNativeVisualStatus& status)
{
    record = {};
    ++status.abandonedIdentities;
}

void ProcessPlayer(PlayerSnapshot& player, bool active, MinecraftNativeVisualStatus& status)
{
    OwnershipRecord* record = FindRecord(player);
    uintptr_t character = 0;
    if (!ResolveCharacter(player, character))
    {
        const bool possibleWriteOwned = record && (record->ownsHidden || record->restorePending);
        const auto resolutionFailure = MinecraftNativeVisualOwnershipPolicy::OnCharacterResolveFailure(record != nullptr, possibleWriteOwned);
        if (resolutionFailure == MinecraftNativeVisualAction::Abandon)
        {
            Abandon(*record, status);
        }
        else if (resolutionFailure == MinecraftNativeVisualAction::KeepPending && !active && record->ownsHidden)
        {
            record->ownsHidden = false;
            record->restorePending = true;
        }
        return;
    }
    player.character = character;
    player.characterResolved = true;
    ++status.charactersResolved;

    if (record && record->character != character)
    {
        const auto replacement = MinecraftNativeVisualOwnershipPolicy::Reconcile(
            active, false, false, false, record->restorePending, record->writtenHidden, record->originalHidden);
        if (replacement == MinecraftNativeVisualAction::Abandon)
            Abandon(*record, status);
        record = nullptr;
    }

    bool hidden = false;
    if (!ReadHidden(character, hidden))
    {
        if (record)
        {
            const bool possibleWriteOwned = record->restorePending || (!active && record->ownsHidden);
            const auto observationFailure = MinecraftNativeVisualOwnershipPolicy::Reconcile(
                active, true, false, false, possibleWriteOwned, record->writtenHidden, record->originalHidden);
            if (observationFailure == MinecraftNativeVisualAction::KeepPending)
            {
                record->ownsHidden = false;
                record->restorePending = true;
            }
        }
        return;
    }

    if (record)
    {
        if (record->relinquished && !record->restorePending)
        {
            if (!active)
                *record = {};
            return;
        }

        const auto action = MinecraftNativeVisualOwnershipPolicy::Reconcile(
            active, true, true, hidden, record->restorePending, record->writtenHidden, record->originalHidden);
        if (action == MinecraftNativeVisualAction::Maintain)
            return;
        if (action == MinecraftNativeVisualAction::ExternalChange)
        {
            record->ownsHidden = false;
            record->restorePending = false;
            record->relinquished = true;
            return;
        }
        if (action == MinecraftNativeVisualAction::KeepPending)
            return;
        if (action == MinecraftNativeVisualAction::Restore)
        {
            const bool setterReturned = SetHidden(player, character, record->originalHidden, true);
            bool restored = false;
            const bool stateObservable = ReadHidden(character, restored);
            if (stateObservable && restored == record->originalHidden)
            {
                if (setterReturned)
                    ++status.restoreCalls;
                record->ownsHidden = false;
                record->restorePending = false;
                record->relinquished = active;
                if (!active)
                    *record = {};
            }
            else
            {
                record->ownsHidden = false;
                record->restorePending = true;
                record->relinquished = true;
            }
            return;
        }
        if (action == MinecraftNativeVisualAction::Release)
        {
            record->ownsHidden = false;
            record->restorePending = false;
            record->relinquished = active;
            if (!active)
                *record = {};
            return;
        }
        if (action == MinecraftNativeVisualAction::Abandon)
        {
            Abandon(*record, status);
            record = nullptr;
        }
        else
        {
            return;
        }
    }

    if (!active)
        return;

    OwnershipRecord* fresh = AllocateRecord();
    if (!fresh)
    {
        status.reason = "native_visual_roster_capacity_exceeded";
        return;
    }
    *fresh = {};
    fresh->used = true;
    fresh->player = player.player;
    fresh->onlineId = player.onlineId;
    fresh->localPlayerId = player.localPlayerId;
    fresh->character = character;
    fresh->originalHidden = hidden;
    fresh->writtenHidden = true;
    if (MinecraftNativeVisualOwnershipPolicy::Acquire(true, hidden) == MinecraftNativeVisualAction::AlreadyHidden)
    {
        fresh->relinquished = true;
        return;
    }

    // Claim provisional restoration ownership before entering the engine.
    // The setter can mutate and then fault or be followed by an unreadable
    // state, so a failed attempt must never be retried as a fresh acquisition.
    fresh->restorePending = true;
    const bool setterReturned = SetHidden(player, character, true, false);
    bool readBack = false;
    const bool stateObservable = ReadHidden(character, readBack);
    if (MinecraftNativeVisualOwnershipPolicy::AfterHideAttempt(setterReturned, stateObservable, readBack) ==
        MinecraftNativeVisualAction::Maintain)
    {
        fresh->ownsHidden = true;
        fresh->restorePending = false;
        ++status.hideCalls;
    }
    else
    {
        // Retain a relinquished identity so a failed setter is not retried
        // every frame and no unverified state can later be restored.
        fresh->relinquished = true;
    }
}

void ReconcileMissingPlayers(const PlayerSnapshot* players, size_t count, MinecraftNativeVisualStatus& status)
{
    for (auto& record : g_ownership)
    {
        if (!record.used)
            continue;
        bool present = false;
        for (size_t index = 0; index < count; ++index)
        {
            if (SamePlayer(record, players[index]))
            {
                present = true;
                break;
            }
        }
        if (!present)
        {
            const auto missing = MinecraftNativeVisualOwnershipPolicy::Reconcile(
                false, false, false, false, record.restorePending, record.writtenHidden, record.originalHidden);
            if (missing == MinecraftNativeVisualAction::Abandon)
                Abandon(record, status);
        }
    }
}

void PublishStatus(const MinecraftNativeVisualStatus& status)
{
    std::lock_guard<std::mutex> lock(g_statusLock);
    MinecraftNativeVisualStatus next = status;
    next.requests = std::max(next.requests, g_status.requests);
    next.serverUpdates = std::max(next.serverUpdates, g_status.serverUpdates);
    next.hideCalls = std::max(next.hideCalls, g_status.hideCalls);
    next.restoreCalls = std::max(next.restoreCalls, g_status.restoreCalls);
    next.abandonedIdentities = std::max(next.abandonedIdentities, g_status.abandonedIdentities);
    g_status = std::move(next);
}
} // namespace

void RequestMinecraftNativeVisual(bool active, uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity) noexcept
{
    RequestState request{};
    request.active = active;
    request.clientPlayer = clientPlayerIdentity;
    request.clientSoldier = clientSoldierIdentity;
    request.updatedAt = GetTickCount64();
    if (active)
    {
        request.clientIdentityVerified = clientPlayerIdentity != 0 && clientSoldierIdentity != 0 &&
                                         ValidateMinecraftNativeClientIdentity(clientPlayerIdentity, clientSoldierIdentity, request.onlineId);
        request.active = request.clientIdentityVerified;
    }
    PublishRequest(request);

    std::lock_guard<std::mutex> lock(g_statusLock);
    ++g_status.requests;
    g_status.requestActive = request.active;
    g_status.clientIdentityVerified = request.clientIdentityVerified;
    if (!request.active)
        g_status.reason = active ? "native_visual_client_identity_unverified" : "native_visual_restore_queued";
    else
        g_status.reason = "native_visual_server_callback_pending";
}

bool ValidateMinecraftNativeClientIdentity(
    uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity, uint64_t& onlineId) noexcept
{
    return clientPlayerIdentity != 0 && clientSoldierIdentity != 0 &&
           ReadClientIdentity(clientPlayerIdentity, clientSoldierIdentity, onlineId);
}

bool ResolveMinecraftNativeServerCharacter(
    uintptr_t serverPlayerIdentity, uint64_t onlineId, uint8_t localPlayerId, uintptr_t& characterIdentity) noexcept
{
    characterIdentity = 0;
    if (!serverPlayerIdentity)
        return false;
    std::array<PlayerSnapshot, ServerPlayerSnapshotLimit> players{};
    size_t count = 0;
    if (!ReadServerRoster(players.data(), count))
        return false;
    size_t matches = 0;
    PlayerSnapshot selected{};
    for (size_t index = 0; index < count; ++index)
    {
        if (players[index].player == serverPlayerIdentity && players[index].onlineId == onlineId &&
            players[index].localPlayerId == localPlayerId)
        {
            ++matches;
            selected = players[index];
        }
    }
    if (matches != 1)
        return false;
    return ResolveCharacter(selected, characterIdentity);
}

void ReleaseMinecraftNativeVisual() noexcept
{
    RequestState request{};
    request.updatedAt = GetTickCount64();
    PublishRequest(request);
    std::lock_guard<std::mutex> lock(g_statusLock);
    g_status.requestActive = false;
    g_status.restorePending = g_status.ownsHiddenState;
    g_status.reason = g_status.restorePending ? "native_visual_restore_queued" : "native_visual_released";
}

void TickMinecraftNativeVisualServer() noexcept
{
    RequestState request{};
    if (!ReadRequest(request))
        return;
    const bool active = request.active && request.clientIdentityVerified && request.onlineId != 0 &&
                        GetTickCount64() - request.updatedAt <= RequestFreshnessMs;

    MinecraftNativeVisualStatus status{};
    status.requestActive = active;
    status.clientIdentityVerified = request.clientIdentityVerified;
    status.serverContextVerified = true;
    {
        std::lock_guard<std::mutex> lock(g_statusLock);
        status.requests = g_status.requests;
        status.serverUpdates = g_status.serverUpdates + 1;
        status.hideCalls = g_status.hideCalls;
        status.restoreCalls = g_status.restoreCalls;
        status.abandonedIdentities = g_status.abandonedIdentities;
    }

    if (!active)
    {
        const bool hasOwnedState = std::any_of(g_ownership.begin(), g_ownership.end(), [](const OwnershipRecord& record) {
            return record.used && (record.ownsHidden || record.restorePending);
        });
        if (!hasOwnedState)
        {
            g_ownership = {};
            status.requestActive = false;
            status.serverContextVerified = false;
            status.ownsHiddenState = false;
            status.restorePending = false;
            status.hidden = false;
            status.currentlyHidden = 0;
            status.reason = "native_visual_released";
            PublishStatus(status);
            return;
        }
    }

    std::array<PlayerSnapshot, ServerPlayerSnapshotLimit> players{};
    size_t count = 0;
    if (!ReadServerRoster(players.data(), count))
    {
        status.serverContextVerified = false;
        status.reason = "native_visual_server_roster_unavailable";
        for (const auto& record : g_ownership)
            status.restorePending |= record.used && (record.ownsHidden || record.restorePending);
        status.ownsHiddenState = status.restorePending;
        PublishStatus(status);
        return;
    }

    size_t matchingClientPlayers = 0;
    for (size_t index = 0; index < count; ++index)
    {
        if (!players[index].spectator && players[index].onlineId == request.onlineId && players[index].localPlayerId == 0)
            ++matchingClientPlayers;
    }
    status.serverPlayerResolved = matchingClientPlayers == 1;
    const bool verifiedActive = active && status.serverPlayerResolved;
    status.requestActive = verifiedActive;
    if (active && !verifiedActive)
        status.reason = "native_visual_server_local_player_mapping_unverified";
    for (size_t index = 0; index < count; ++index)
    {
        ++status.playersVisited;
        ProcessPlayer(players[index], MinecraftNativeVisualOwnershipPolicy::ShouldHide(verifiedActive, players[index].spectator), status);
    }
    ReconcileMissingPlayers(players.data(), count, status);

    for (const auto& record : g_ownership)
    {
        status.ownsHiddenState |= record.used && (record.ownsHidden || record.restorePending);
        status.restorePending |= record.used && (record.restorePending || (!verifiedActive && record.ownsHidden));
        if (record.used && record.ownsHidden)
            ++status.currentlyHidden;
    }
    status.characterResolved = status.charactersResolved > 0;
    status.hidden = status.currentlyHidden > 0;
    status.reason = status.restorePending ? "native_visual_restore_pending" :
                    verifiedActive ? "native_visual_roster_reconciled" :
                    active ? "native_visual_server_local_player_mapping_unverified" : "native_visual_released";
    PublishStatus(status);
}

MinecraftNativeVisualStatus GetMinecraftNativeVisualStatus()
{
    std::lock_guard<std::mutex> lock(g_statusLock);
    return g_status;
}
} // namespace Kyber
