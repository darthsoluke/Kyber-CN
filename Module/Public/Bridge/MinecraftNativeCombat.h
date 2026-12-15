// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstdint>
#include <string>

namespace Kyber
{
struct MinecraftNativeCombatStatus
{
    bool requestActive = false;
    bool clientIdentityVerified = false;
    bool serverContextVerified = false;
    bool serverPlayerResolved = false;
    bool channelBindingsVerified = false;
    bool serverSetterVerified = false;
    bool bodyResolved = false;
    bool combatSuppressionApplied = false;
    bool restorePending = false;
    bool aiConsumerVerified = false;
    uint64_t requests = 0;
    uint64_t serverUpdates = 0;
    uint64_t playersVisited = 0;
    uint64_t bodiesResolved = 0;
    uint64_t disabledActions = 0;
    uint64_t restoredActions = 0;
    uint64_t abandonedIdentities = 0;
    uint64_t externalChanges = 0;
    std::string reason = "waiting_for_fresh_minecraft_ack";
};

enum class MinecraftNativeCombatAction
{
    Wait,
    Maintain,
    Restore,
    Release,
    Abandon,
    ExternalChange,
    KeepPending,
};

enum class MinecraftNativeCombatContextAction
{
    Skip,
    Suppress,
    Restore,
    Retain,
    Rebind,
    Abandon,
};

// Pure action decisions used by the server callback and focused regression
// tests. Combat channels start enabled; only a verified disable is owned.
class MinecraftNativeCombatOwnershipPolicy
{
public:
    // Input-mask ownership belongs to the validated ServerPlayer identity.
    // Body transitions only select whether to suppress, restore or wait; they
    // never discard that player's owned/pending mask bits.
    static MinecraftNativeCombatContextAction ReconcilePlayerContext(bool samePlayerIdentityPresent, bool spectator,
        bool requestedActive, bool bodyResolved, bool bodyChanged, bool hasRecord, bool hasOwnedOrPending)
    {
        if (!samePlayerIdentityPresent)
            return MinecraftNativeCombatContextAction::Abandon;
        if (spectator || !requestedActive)
            return hasOwnedOrPending ? MinecraftNativeCombatContextAction::Restore : MinecraftNativeCombatContextAction::Skip;
        if (!bodyResolved)
            return hasRecord ? MinecraftNativeCombatContextAction::Retain : MinecraftNativeCombatContextAction::Skip;
        return bodyChanged ? MinecraftNativeCombatContextAction::Rebind : MinecraftNativeCombatContextAction::Suppress;
    }

    static MinecraftNativeCombatAction AfterDisableAttempt(bool setterReturned, bool stateObservable, bool disabled)
    {
        return setterReturned && stateObservable && disabled ? MinecraftNativeCombatAction::Maintain
                                                              : MinecraftNativeCombatAction::KeepPending;
    }

    static MinecraftNativeCombatAction Reconcile(bool requestedActive, bool samePlayerIdentity, bool stateObservable,
        bool currentlyEnabled, bool ownsDisabled, bool restorePending)
    {
        if (!samePlayerIdentity)
            return MinecraftNativeCombatAction::Abandon;
        if (!stateObservable)
            return ownsDisabled || restorePending ? MinecraftNativeCombatAction::KeepPending : MinecraftNativeCombatAction::Wait;
        if (restorePending)
            return currentlyEnabled ? MinecraftNativeCombatAction::Release : MinecraftNativeCombatAction::Restore;
        if (ownsDisabled)
        {
            if (currentlyEnabled)
                return MinecraftNativeCombatAction::ExternalChange;
            return requestedActive ? MinecraftNativeCombatAction::Maintain : MinecraftNativeCombatAction::Restore;
        }
        return MinecraftNativeCombatAction::Release;
    }
};

// Publish the existing runtime's anchored/foreground/fresh-ack gate plus the
// sampled local client identity from the client update thread each frame.
void RequestMinecraftNativeCombat(bool active, uintptr_t clientPlayerIdentity, uintptr_t clientSoldierIdentity) noexcept;

// Mutations are confined to the server pre-frame callback after its original.
void TickMinecraftNativeCombatServer() noexcept;

// Queue release; the server callback keeps reconciling verified identities.
void ReleaseMinecraftNativeCombat() noexcept;

MinecraftNativeCombatStatus GetMinecraftNativeCombatStatus();
} // namespace Kyber
