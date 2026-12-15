// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <nlohmann/json_fwd.hpp>

#include <chrono>
#include <cstdint>
#include <string>
#include <vector>

namespace Kyber
{
struct MinecraftGameplayEffect
{
    std::string id, localizedName, iconFile, durationText;
    int amplifier = 0;
    int remainingTicks = 0;
    bool ambient = false;
};

struct MinecraftGameplayCooldown
{
    std::string group;
    int remainingTicks = 0, durationTicks = 0;
};

struct MinecraftGameplaySnapshot
{
    std::string world, session, localPlayerId, controlSession, sceneSession;
    std::string selectedItem, selectedCooldownGroup, useItem;
    uint64_t tick = 0;
    float health = 20, maxHealth = 20, armor = 0, absorption = 0, food = 20, attackCharge = 1;
    float selectedCooldownProgress = 0;
    int useRemainingTicks = 0, useDurationTicks = 0;
    bool selectedCooldownActive = false, usingItem = false;
    bool effectsTruncated = false, cooldownsTruncated = false;
    std::vector<MinecraftGameplayEffect> effects;
    std::vector<MinecraftGameplayCooldown> cooldowns;
    std::chrono::steady_clock::time_point receivedAt{};

    bool IsFresh(std::chrono::steady_clock::time_point now, std::chrono::milliseconds maxAge = std::chrono::seconds(2)) const;
};

// Parses authoritative Minecraft facts only when they belong to the current
// world, process, controlled player, control lease, and native scene.
class MinecraftGameplayState
{
public:
    bool Apply(const nlohmann::json& packet, const std::string& expectedWorld, const std::string& expectedSession,
        const std::string& expectedControlSession, const std::string& expectedSceneSession,
        const std::string& expectedLocalPlayerId, std::chrono::steady_clock::time_point now);
    MinecraftGameplaySnapshot Snapshot(std::chrono::steady_clock::time_point now) const;
    const std::string& LastReason() const;
    void Clear();

private:
    MinecraftGameplaySnapshot m_snapshot;
    std::string m_tickWorld, m_tickSession, m_tickControlSession, m_tickSceneSession, m_tickPlayerId;
    std::string m_lastReason;
    uint64_t m_lastTick = 0;
    bool m_hasTick = false;
};
} // namespace Kyber
