// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstdint>
#include <string>

namespace Kyber
{
// This adapter changes ordinary native BF2 server-character visibility while
// the Minecraft scene owns the foreground. Call Request from the client
// update thread and TickServer from the server pre-frame callback. It covers
// ordinary players (including AI), while spectator entries are read only so
// an existing same-body ownership can be restored after a roster transition.
// The bridge never stores a dereferenceable game pointer between callbacks;
// addresses in the controller are identity tokens only.
struct MinecraftNativeVisualStatus
{
    bool requestActive = false;
    bool clientIdentityVerified = false;
    bool serverContextVerified = false;
    bool serverPlayerResolved = false;
    bool characterResolved = false;
    bool hidden = false;
    bool ownsHiddenState = false;
    bool restorePending = false;
    uint64_t requests = 0;
    uint64_t serverUpdates = 0;
    uint64_t hideCalls = 0;
    uint64_t restoreCalls = 0;
    uint64_t abandonedIdentities = 0;
    uint64_t playersVisited = 0;
    uint64_t charactersResolved = 0;
    uint64_t currentlyHidden = 0;
    std::string reason = "waiting_for_fresh_minecraft_scene";
};

enum class MinecraftNativeVisualAction
{
    Wait,
    Hide,
    AlreadyHidden,
    Maintain,
    Restore,
    Release,
    Abandon,
    ExternalChange,
    KeepPending,
};

// Pure ownership decisions, shared by production and the focused lifecycle
// test. Production only acquires ownership after observing a visible body and
// only restores when the same server body still has the value it wrote.
class MinecraftNativeVisualOwnershipPolicy
{
public:
    static bool ShouldHide(bool requestedActive, bool spectator)
    {
        return requestedActive && !spectator;
    }

    static MinecraftNativeVisualAction Acquire(bool targetValid, bool currentlyHidden)
    {
        if (!targetValid)
            return MinecraftNativeVisualAction::Wait;
        return currentlyHidden ? MinecraftNativeVisualAction::AlreadyHidden : MinecraftNativeVisualAction::Hide;
    }

    static MinecraftNativeVisualAction Reconcile(
        bool requestedActive, bool sameBodyIdentity, bool stateObservable, bool currentlyHidden, bool restorePending,
        bool writtenHidden, bool originalHidden)
    {
        if (!sameBodyIdentity)
            return MinecraftNativeVisualAction::Abandon;
        if (!stateObservable)
            return restorePending ? MinecraftNativeVisualAction::KeepPending : MinecraftNativeVisualAction::Wait;
        if (restorePending)
            return currentlyHidden == writtenHidden && writtenHidden != originalHidden ? MinecraftNativeVisualAction::Restore
                                                                                       : MinecraftNativeVisualAction::Release;
        if (requestedActive)
        {
            return currentlyHidden == writtenHidden ? MinecraftNativeVisualAction::Maintain
                                                     : MinecraftNativeVisualAction::ExternalChange;
        }
        if (currentlyHidden == writtenHidden && writtenHidden != originalHidden)
            return MinecraftNativeVisualAction::Restore;
        return MinecraftNativeVisualAction::Release;
    }

    static MinecraftNativeVisualAction AfterHideAttempt(bool setterReturned, bool stateObservable, bool currentlyHidden)
    {
        return setterReturned && stateObservable && currentlyHidden ? MinecraftNativeVisualAction::Maintain
                                                                      : MinecraftNativeVisualAction::KeepPending;
    }

    static MinecraftNativeVisualAction OnCharacterResolveFailure(bool samePlayerIdentity, bool possibleWriteOwned)
    {
        if (!samePlayerIdentity)
            return MinecraftNativeVisualAction::Abandon;
        return possibleWriteOwned ? MinecraftNativeVisualAction::KeepPending : MinecraftNativeVisualAction::Wait;
    }
};

// Publish desired visibility from the client update thread. An active request
// is rejected unless the current local client player and soldier still match
// these sampled identities. No game state is modified by this function.
void RequestMinecraftNativeVisual(bool active, uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity) noexcept;

// Shared exact-identity helpers for server-thread native adapters. The first
// helper rechecks the current local client player; the second resolves a
// character only after the supplied ServerPlayer identity and scalar IDs are
// found exactly once in the fresh player-plus-spectator roster. Returned
// addresses are valid only for the caller's current server callback.
bool ValidateMinecraftNativeClientIdentity(uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity, uint64_t& onlineId) noexcept;
bool ResolveMinecraftNativeServerCharacter(uintptr_t serverPlayerIdentity, uint64_t onlineId, uint8_t localPlayerId,
    uintptr_t& characterIdentity) noexcept;

// Execute only from the supported server pre-frame callback. This is the sole
// function in this adapter that may call ServerCharacterEntity::ForceInvisible.
void TickMinecraftNativeVisualServer() noexcept;

// Queue restoration for the server callback. The caller must leave that
// callback available until restorePending becomes false or the game exits.
void ReleaseMinecraftNativeVisual() noexcept;

MinecraftNativeVisualStatus GetMinecraftNativeVisualStatus();
} // namespace Kyber
