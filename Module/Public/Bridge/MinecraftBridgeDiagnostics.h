// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once
#include <nlohmann/json.hpp>
#include <array>
#include <cstdint>
#include <string>
namespace Kyber
{
// Bounded metadata only. Payload and producer-controlled kinds are never copied;
// peer identity values are redacted even if an exception contains them.
class MinecraftPacketDiagnostics
{
public:
    static constexpr std::array<const char*, 12> Kinds = { "actors", "mesh", "mesh_parts", "attack", "explosion", "control_status",
        "inventory", "owned_blocks", "owned_blocks_reset", "reset", "unknown", "invalid_json" };
    void Rejected(const nlohmann::json& packet, const char* reason, size_t payloadBytes)
    {
        const size_t index = Classify(packet);
        ++m_counts[index];
        m_lastKind = Kinds[index];
        m_lastBytes = payloadBytes;
        m_lastReason = Bounded(packet, reason);
    }
    void Ignored(const nlohmann::json& packet, const char* reason)
    {
        const size_t index = Classify(packet);
        ++m_ignored[index];
        m_lastIgnoredKind = Kinds[index];
        m_lastIgnoredReason = Bounded(packet, reason);
    }
    nlohmann::json Counts() const
    {
        return Counts(m_counts);
    }
    nlohmann::json IgnoredCounts() const
    {
        return Counts(m_ignored);
    }
    const std::string& LastKind() const
    {
        return m_lastKind;
    }
    const std::string& LastReason() const
    {
        return m_lastReason;
    }
    size_t LastBytes() const
    {
        return m_lastBytes;
    }
    const std::string& LastIgnoredKind() const
    {
        return m_lastIgnoredKind;
    }
    const std::string& LastIgnoredReason() const
    {
        return m_lastIgnoredReason;
    }

private:
    static size_t Classify(const nlohmann::json& packet)
    {
        size_t index = Kinds.size() - 2;
        if (packet.is_discarded())
            index = Kinds.size() - 1;
        else if (packet.is_object())
        {
            const auto kind = packet.find("kind");
            if (kind != packet.end() && kind->is_string())
            {
                const auto& value = kind->get_ref<const std::string&>();
                for (size_t candidate = 0; candidate + 2 < Kinds.size(); ++candidate)
                    if (value == Kinds[candidate])
                    {
                        index = candidate;
                        break;
                    }
            }
        }
        return index;
    }
    static std::string Bounded(const nlohmann::json& packet, const char* reason)
    {
        std::string result;
        // Inspect a little beyond the retained excerpt so a token crossing its
        // end cannot leak a prefix when we truncate the result below.
        for (size_t character = 0; reason != nullptr && reason[character] != 0 && character < 512; ++character)
        {
            const auto value = static_cast<unsigned char>(reason[character]);
            result.push_back(value >= 32 && value < 127 ? static_cast<char>(value) : ' ');
        }
        if (result.rfind("[json.exception.", 0) == 0)
        {
            const auto end = result.find(']');
            result = end == std::string::npos ? "json_validation_failed" : result.substr(0, end + 1);
        }
        else if (result.find('{') != std::string::npos || result.find('[') != std::string::npos)
            return "packet_validation_failed";
        if (packet.is_object())
        {
            for (const char* key : { "session", "controlSession", "sceneSession", "world", "owner", "actor", "id", "token" })
            {
                const auto value = packet.find(key);
                if (value == packet.end() || !value->is_string())
                    continue;
                const auto& secret = value->get_ref<const std::string&>();
                if (secret.size() > 128 || (!secret.empty() && result.find(secret) != std::string::npos))
                    return "packet_validation_failed_redacted";
            }
        }
        if (result.size() > 192)
        {
            result.resize(192);
        }
        return result;
    }
    static nlohmann::json Counts(const std::array<uint64_t, Kinds.size()>& values)
    {
        auto result = nlohmann::json::object();
        for (size_t index = 0; index < Kinds.size(); ++index)
            result[Kinds[index]] = values[index];
        return result;
    }
    std::array<uint64_t, Kinds.size()> m_counts{}, m_ignored{};
    std::string m_lastKind, m_lastReason, m_lastIgnoredKind, m_lastIgnoredReason;
    size_t m_lastBytes = 0;
};
} // namespace Kyber
