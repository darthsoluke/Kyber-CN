// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftGameplay.h>

#include <nlohmann/json.hpp>

#include <cmath>
#include <limits>
#include <regex>
#include <stdexcept>
#include <utility>

namespace Kyber
{
namespace
{
using Json = nlohmann::json;
constexpr size_t MaxEffectCount = 12;
constexpr size_t MaxCooldownCount = 8;
constexpr size_t MaxIdentifierLength = 96;
constexpr uint64_t MaxJsonInteger = 9007199254740991ULL;

std::string RequiredText(const Json& object, const char* key, size_t maximum)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_string())
    {
        throw std::runtime_error("Gameplay field must be text");
    }
    const auto value = found->get<std::string>();
    if (value.empty() || value.size() > maximum || value.find('\0') != std::string::npos)
    {
        throw std::runtime_error("Gameplay text is outside its limit");
    }
    return value;
}

std::string OptionalText(const Json& object, const char* key, size_t maximum)
{
    const auto found = object.find(key);
    if (found == object.end()) return {};
    if (!found->is_string()) throw std::runtime_error("Gameplay field must be text");
    const auto value = found->get<std::string>();
    if (value.size() > maximum || value.find('\0') != std::string::npos)
        throw std::runtime_error("Gameplay text is outside its limit");
    return value;
}

bool Identifier(const std::string& value)
{
    static const std::regex pattern("[a-z0-9_.-]{1,64}:[a-z0-9_./-]{1,64}");
    return value.size() <= MaxIdentifierLength && std::regex_match(value, pattern);
}

std::string RequiredIdentifier(const Json& object, const char* key)
{
    auto value = RequiredText(object, key, MaxIdentifierLength);
    if (!Identifier(value))
    {
        throw std::runtime_error("Gameplay identifier is invalid");
    }
    return value;
}

uint64_t RequiredUnsigned(const Json& object, const char* key, uint64_t maximum)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_number_integer() || found->is_number_float())
    {
        throw std::runtime_error("Gameplay field must be an integer");
    }
    if (found->is_number_unsigned())
    {
        const auto value = found->get<uint64_t>();
        if (value > maximum) throw std::runtime_error("Gameplay integer is outside its limit");
        return value;
    }
    const auto value = found->get<int64_t>();
    if (value < 0 || static_cast<uint64_t>(value) > maximum)
    {
        throw std::runtime_error("Gameplay integer is outside its limit");
    }
    return static_cast<uint64_t>(value);
}

int RequiredInt(const Json& object, const char* key, int minimum, int maximum)
{
    const auto value = RequiredUnsigned(object, key, static_cast<uint64_t>(maximum));
    if (value < static_cast<uint64_t>(minimum))
    {
        throw std::runtime_error("Gameplay integer is outside its limit");
    }
    return static_cast<int>(value);
}

int RequiredEffectDuration(const Json& object)
{
    const auto found = object.find("durationTicks");
    if (found == object.end() || !found->is_number_integer() || found->is_number_float())
    {
        throw std::runtime_error("Effect duration must be an integer");
    }
    if (found->is_number_unsigned())
    {
        const auto value = found->get<uint64_t>();
        if (value > static_cast<uint64_t>(std::numeric_limits<int>::max()))
            throw std::runtime_error("Effect duration is outside its limit");
        return static_cast<int>(value);
    }
    const auto value = found->get<int64_t>();
    if (value < -1 || value > std::numeric_limits<int>::max())
        throw std::runtime_error("Effect duration is outside its limit");
    return static_cast<int>(value);
}

float RequiredFloat(const Json& object, const char* key, float minimum, float maximum)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_number())
    {
        throw std::runtime_error("Gameplay field must be numeric");
    }
    const auto value = found->get<double>();
    if (!std::isfinite(value) || value < minimum || value > maximum)
    {
        throw std::runtime_error("Gameplay number is outside its limit");
    }
    return static_cast<float>(value);
}

bool RequiredBool(const Json& object, const char* key)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_boolean())
    {
        throw std::runtime_error("Gameplay field must be boolean");
    }
    return found->get<bool>();
}

void ValidateToken(const std::string& value, size_t maximum)
{
    if (value.empty() || value.size() > maximum ||
        value.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != std::string::npos)
    {
        throw std::runtime_error("Gameplay identity token is invalid");
    }
}

void ClearVisible(MinecraftGameplaySnapshot& snapshot)
{
    snapshot = {};
}
} // namespace

bool MinecraftGameplaySnapshot::IsFresh(std::chrono::steady_clock::time_point now, std::chrono::milliseconds maxAge) const
{
    return !world.empty() && receivedAt != std::chrono::steady_clock::time_point{} && maxAge.count() > 0 && now >= receivedAt &&
           now - receivedAt <= maxAge;
}

bool MinecraftGameplayState::Apply(const Json& packet, const std::string& expectedWorld, const std::string& expectedSession,
    const std::string& expectedControlSession, const std::string& expectedSceneSession, const std::string& expectedLocalPlayerId,
    std::chrono::steady_clock::time_point now)
{
    if (expectedWorld != m_tickWorld || expectedSession != m_tickSession || expectedControlSession != m_tickControlSession ||
        expectedSceneSession != m_tickSceneSession || expectedLocalPlayerId != m_tickPlayerId)
    {
        Clear();
    }
    MinecraftGameplaySnapshot next;
    try
    {
        ValidateToken(expectedSession, 64);
        ValidateToken(expectedControlSession, 64);
        ValidateToken(expectedSceneSession, 64);
        if (expectedWorld.empty() || expectedWorld.size() > 256 || expectedLocalPlayerId.empty() || expectedLocalPlayerId.size() > 64 ||
            now == std::chrono::steady_clock::time_point{})
        {
            throw std::runtime_error("Gameplay expected identity is incomplete");
        }
        if (!packet.is_object() || RequiredInt(packet, "version", 1, 1) != 1 || RequiredText(packet, "kind", 32) != "gameplay_state")
        {
            throw std::runtime_error("Unsupported gameplay packet");
        }
        next.world = RequiredText(packet, "world", 256);
        next.session = RequiredText(packet, "session", 64);
        next.controlSession = RequiredText(packet, "controlSession", 64);
        next.sceneSession = RequiredText(packet, "sceneSession", 64);
        next.localPlayerId = RequiredText(packet, "localPlayerId", 64);
        if (next.world != expectedWorld || next.session != expectedSession || next.controlSession != expectedControlSession ||
            next.sceneSession != expectedSceneSession || next.localPlayerId != expectedLocalPlayerId)
        {
            throw std::runtime_error("Gameplay identity does not match the active native scene");
        }
        next.tick = RequiredUnsigned(packet, "tick", MaxJsonInteger);
        if (m_hasTick && next.tick <= m_lastTick)
        {
            throw std::runtime_error("Gameplay tick replay or regression");
        }
        next.health = RequiredFloat(packet, "health", 0, 1000000);
        next.maxHealth = RequiredFloat(packet, "maxHealth", 0.01f, 1000000);
        next.armor = RequiredFloat(packet, "armor", 0, 1000000);
        next.absorption = RequiredFloat(packet, "absorption", 0, 1000000);
        next.food = RequiredFloat(packet, "food", 0, 20);
        next.attackCharge = RequiredFloat(packet, "attackCharge", 0, 1);

        const auto& effects = packet.at("effects");
        if (!effects.is_array() || effects.size() > MaxEffectCount)
        {
            throw std::runtime_error("Invalid gameplay effects list");
        }
        next.effects.reserve(effects.size());
        for (const auto& entry : effects)
        {
            MinecraftGameplayEffect effect;
            effect.id = RequiredIdentifier(entry, "id");
            effect.amplifier = RequiredInt(entry, "amplifier", 0, 255);
            effect.remainingTicks = RequiredEffectDuration(entry);
            effect.localizedName = OptionalText(entry, "name", 128);
            effect.iconFile = OptionalText(entry, "iconFile", 256);
            effect.durationText = OptionalText(entry, "durationText", 32);
            if (!effect.iconFile.empty() && (effect.iconFile.find("..") != std::string::npos || effect.iconFile.find(':') != std::string::npos ||
                effect.iconFile.find('\\') != std::string::npos || effect.iconFile.front() == '/' ||
                effect.iconFile.size() < 4 || effect.iconFile.substr(effect.iconFile.size() - 4) != ".png"))
            {
                throw std::runtime_error("Effect icon path is invalid");
            }
            effect.ambient = RequiredBool(entry, "ambient");
            next.effects.push_back(std::move(effect));
        }
        next.effectsTruncated = RequiredBool(packet, "effectsTruncated");
        const auto effectTotal = RequiredUnsigned(packet, "effectsTotal", 4096);
        const auto unsupportedEffects = RequiredUnsigned(packet, "unsupportedEffects", 4096);
        if (effectTotal < next.effects.size() || unsupportedEffects > effectTotal ||
            (effectTotal > next.effects.size() + unsupportedEffects && !next.effectsTruncated))
        {
            throw std::runtime_error("Inconsistent gameplay effect counts");
        }

        next.selectedItem = RequiredIdentifier(packet, "selectedItem");
        next.selectedCooldownActive = RequiredBool(packet, "selectedCooldownActive");
        next.selectedCooldownProgress = RequiredFloat(packet, "selectedCooldownProgress", 0, 1);
        if (next.selectedItem != "minecraft:air")
        {
            next.selectedCooldownGroup = RequiredIdentifier(packet, "selectedCooldownGroup");
        }
        else if (next.selectedCooldownActive || next.selectedCooldownProgress != 0)
        {
            throw std::runtime_error("Empty selected item has a cooldown");
        }

        const auto& cooldowns = packet.at("cooldowns");
        if (!cooldowns.is_array() || cooldowns.size() > MaxCooldownCount)
        {
            throw std::runtime_error("Invalid gameplay cooldown list");
        }
        next.cooldowns.reserve(cooldowns.size());
        for (const auto& entry : cooldowns)
        {
            MinecraftGameplayCooldown cooldown;
            cooldown.group = RequiredIdentifier(entry, "group");
            cooldown.remainingTicks = RequiredInt(entry, "remainingTicks", 1, std::numeric_limits<int>::max());
            cooldown.durationTicks = RequiredInt(entry, "durationTicks", cooldown.remainingTicks, std::numeric_limits<int>::max());
            next.cooldowns.push_back(std::move(cooldown));
        }
        next.cooldownsTruncated = RequiredBool(packet, "cooldownsTruncated");
        const auto cooldownTotal = RequiredUnsigned(packet, "cooldownsTotal", 4096);
        if (cooldownTotal < next.cooldowns.size() || (cooldownTotal > next.cooldowns.size() && !next.cooldownsTruncated))
        {
            throw std::runtime_error("Inconsistent gameplay cooldown counts");
        }

        next.usingItem = RequiredBool(packet, "usingItem");
        if (next.usingItem)
        {
            next.useItem = RequiredIdentifier(packet, "useItem");
            next.useRemainingTicks = RequiredInt(packet, "useRemainingTicks", 0, std::numeric_limits<int>::max());
            next.useDurationTicks = RequiredInt(packet, "useDurationTicks", next.useRemainingTicks, std::numeric_limits<int>::max());
        }
        next.receivedAt = now;
    }
    catch (const std::exception& error)
    {
        ClearVisible(m_snapshot);
        m_lastReason = error.what();
        if (m_lastReason.size() > 192) m_lastReason.resize(192);
        return false;
    }

    m_lastTick = next.tick;
    m_hasTick = true;
    m_tickWorld = next.world;
    m_tickSession = next.session;
    m_tickControlSession = next.controlSession;
    m_tickSceneSession = next.sceneSession;
    m_tickPlayerId = next.localPlayerId;
    m_lastReason.clear();
    m_snapshot = std::move(next);
    return true;
}

MinecraftGameplaySnapshot MinecraftGameplayState::Snapshot(std::chrono::steady_clock::time_point now) const
{
    if (!m_snapshot.IsFresh(now))
    {
        return {};
    }
    return m_snapshot;
}

const std::string& MinecraftGameplayState::LastReason() const
{
    return m_lastReason;
}

void MinecraftGameplayState::Clear()
{
    m_snapshot = {};
    m_lastTick = 0;
    m_hasTick = false;
    m_tickWorld.clear();
    m_tickSession.clear();
    m_tickControlSession.clear();
    m_tickSceneSession.clear();
    m_tickPlayerId.clear();
    m_lastReason.clear();
}
} // namespace Kyber
