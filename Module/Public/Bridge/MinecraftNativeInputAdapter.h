// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstdint>
#include <memory>
#include <string>

namespace Kyber
{
struct MinecraftNativeMasks
{
    uint32_t analog = 0;
    uint64_t digital = 0;
    bool operator==(const MinecraftNativeMasks& other) const
    {
        return analog == other.analog && digital == other.digital;
    }
};
struct MinecraftNativeMaskContext
{
    uintptr_t player = 0, soldier = 0;
    bool alive = false;
    MinecraftNativeMasks masks;
};
struct MinecraftNativeMaskGate
{
    bool sceneActive = false, foreground = false, freshAcknowledgement = false, menuOpen = false;
    uintptr_t expectedSoldier = 0;
};
struct MinecraftNativeMaskStatus
{
    bool interfaceVerified = false, masksApplied = false, restorePending = false;
    uint64_t updates = 0, abandonedPlayers = 0, externalChanges = 0;
    MinecraftNativeMasks owned;
    std::string reason = "waiting_for_fresh_minecraft_ack";
};

// The engine setter accepts ActionIdentifier hashes, not the EBX entry index.
// These pairs come from stock head 489592, and the backend validates each against
// the actual runtime hash table before using the common Player setter.
struct MinecraftNativeAction
{
    int32_t hash, index;
    bool menuOnly;
};
inline constexpr MinecraftNativeAction MinecraftNativeActions[] = {
    { 1018135856, 2, false },  // fire, analog
    { 1018302687, 30, false }, // zoom
    { 622237156, 43, false },  // melee
    { 871087120, 42, false },  // left ability
    { 871087121, 41, false },  // upper ability
    { 871087126, 37, false },  // right ability
    { 1077554143, 0, true },   // move left/right
    { -442021152, 3, true },   // move forward/back
    { -754024050, 4, true },   // pitch
    { -1921408025, 7, true },  // yaw
    { 109864983, 8, true },    // mouse pitch
    { -1498592706, 9, true },  // mouse yaw
    { 1017734666, 31, true },  // jump
};
inline MinecraftNativeMasks MinecraftSuppressedMasks(bool menu)
{
    MinecraftNativeMasks result;
    for (const auto& action : MinecraftNativeActions)
    {
        if (action.menuOnly && !menu)
            continue;
        if (action.index < 10)
            result.analog |= uint32_t(1) << action.index;
        else
            result.digital |= uint64_t(1) << (action.index - 10);
    }
    return result;
}

class MinecraftNativeInputBackend
{
public:
    virtual ~MinecraftNativeInputBackend() = default;
    virtual bool Verify(std::string& reason) = 0;
    // Always resolves the current local player; never dereferences a saved one.
    virtual bool ReadCurrent(MinecraftNativeMaskContext& current) = 0;
    // Revalidates the current player, ABI, and expected masks before changing
    // individual actions. A failed operation may have changed a subset.
    virtual bool Write(uintptr_t player, MinecraftNativeMasks expected, MinecraftNativeMasks next) = 0;
};
std::unique_ptr<MinecraftNativeInputBackend> CreateMinecraftNativeInputBackend();

// Pure policy, exercised with a mock backend. Only bits which were enabled and
// actually cleared by this adapter are owned. Other owners' bits remain intact.
// An external request to disable an already-zero owned bit is not observable
// from masks alone; this limitation is reported rather than called exclusive
// ownership. The game's input consumer still requires live validation.
class MinecraftNativeInputAdapter
{
public:
    explicit MinecraftNativeInputAdapter(MinecraftNativeInputBackend& backend)
        : m_backend(backend)
    {}
    void Release()
    {
        Update({});
    }
    void Update(const MinecraftNativeMaskGate& gate)
    {
        m_status.masksApplied = false;
        std::string failure;
        m_status.interfaceVerified = m_backend.Verify(failure);
        if (!m_status.interfaceVerified)
        {
            // Binding globals may not be ready in the main menu. An initial
            // verification failure writes nothing and may be retried. Losing
            // the interface after we own bits latches apply off until restart.
            if (m_owned.analog || m_owned.digital)
                m_fault = true;
            m_status.reason = failure.empty() ? "native_interface_unverified" : failure;
            PublishOwned();
            return;
        }
        MinecraftNativeMaskContext current;
        if (!m_backend.ReadCurrent(current) || current.player == 0)
        {
            // A loading transition may temporarily hide the same still-living
            // Player. Keep ownership for a future fresh resolution, but never
            // dereference or write the saved pointer while it is unavailable.
            PublishOwned();
            m_status.reason = "current_local_player_unavailable";
            return;
        }
        if (m_player != 0 && m_player != current.player)
            ForgetPlayer();
        m_player = current.player;
        const bool eligible = !m_fault && gate.sceneActive && gate.foreground && gate.freshAcknowledgement && current.alive &&
                              gate.expectedSoldier != 0 && gate.expectedSoldier == current.soldier;
        const auto wanted = eligible ? MinecraftSuppressedMasks(gate.menuOpen) : MinecraftNativeMasks{};
        // Reenabled owned bits no longer belong to our previous write. If still
        // requested, a new clear below acquires just those observed enabled bits.
        if ((current.masks.analog & m_owned.analog) || (current.masks.digital & m_owned.digital))
            ++m_status.externalChanges;
        m_owned.analog &= ~current.masks.analog;
        m_owned.digital &= ~current.masks.digital;
        const MinecraftNativeMasks restore = { m_owned.analog & ~wanted.analog, m_owned.digital & ~wanted.digital };
        const MinecraftNativeMasks newlyOwned = { current.masks.analog & wanted.analog, current.masks.digital & wanted.digital };
        const MinecraftNativeMasks next = {
            (current.masks.analog | restore.analog) & ~wanted.analog,
            (current.masks.digital | restore.digital) & ~wanted.digital,
        };
        // Record prospective ownership before Write, so a partial failure can
        // still be restored on a subsequent verified read of this same player.
        m_owned.analog |= newlyOwned.analog;
        m_owned.digital |= newlyOwned.digital;
        if (!(next == current.masks) && !m_backend.Write(current.player, current.masks, next))
        {
            m_fault = true;
            m_status.reason = "native_mask_write_or_readback_failed";
            PublishOwned();
            return;
        }
        MinecraftNativeMaskContext after;
        if (!m_backend.ReadCurrent(after) || after.player != current.player || !(after.masks == next))
        {
            m_fault = true;
            m_status.reason = "native_mask_readback_changed";
            PublishOwned();
            return;
        }
        m_owned.analog &= wanted.analog;
        m_owned.digital &= wanted.digital;
        m_status.masksApplied = eligible;
        ++m_status.updates;
        m_status.reason = eligible  ? "masks_applied_consumer_unverified"
                          : m_fault ? "native_adapter_disabled_after_failure"
                                    : "waiting_for_fresh_minecraft_ack";
        PublishOwned();
    }
    const MinecraftNativeMaskStatus& Status() const
    {
        return m_status;
    }

private:
    void PublishOwned()
    {
        m_status.owned = m_owned;
        m_status.restorePending = m_owned.analog != 0 || m_owned.digital != 0;
    }
    void ForgetPlayer()
    {
        if (m_owned.analog || m_owned.digital)
            ++m_status.abandonedPlayers;
        m_player = 0;
        m_owned = {};
        PublishOwned();
    }
    MinecraftNativeInputBackend& m_backend;
    uintptr_t m_player = 0;
    MinecraftNativeMasks m_owned;
    bool m_fault = false;
    MinecraftNativeMaskStatus m_status;
};
} // namespace Kyber
