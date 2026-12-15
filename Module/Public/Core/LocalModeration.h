// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstdint>
#include <unordered_map>

namespace Kyber
{
class ServerPlayer;

// Simulation-thread state. Offline player IDs and names are not authenticated.
// Only the loopback console can grant a role to a current connection.
class LocalModeration
{
public:
    struct Session
    {
        uint32_t id;
        bool moderator;
    };

    Session Observe(const ServerPlayer* player)
    {
        auto [it, inserted] = m_sessions.try_emplace(player);
        if (inserted)
        {
            it->second = { ++m_sequence, false };
        }
        return it->second;
    }

    bool SetModerator(uint32_t id, bool enabled)
    {
        for (auto& [player, session] : m_sessions)
        {
            if (session.id == id)
            {
                session.moderator = enabled;
                return true;
            }
        }
        return false;
    }

    bool IsModerator(const ServerPlayer* player) const
    {
        auto it = m_sessions.find(player);
        return it != m_sessions.end() && it->second.moderator;
    }

    void Forget(const ServerPlayer* player) { m_sessions.erase(player); }
    void Clear() { m_sessions.clear(); }

private:
    std::unordered_map<const ServerPlayer*, Session> m_sessions;
    uint32_t m_sequence = 0;
};

inline LocalModeration localModeration;
} // namespace Kyber
