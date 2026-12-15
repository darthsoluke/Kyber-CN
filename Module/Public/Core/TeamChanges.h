// Licensed under GPLv3.
#pragma once

#include <algorithm>
#include <cstdint>
#include <mutex>
#include <random>
#include <string>
#include <vector>

namespace Kyber
{
enum class TeamAction { ById, ByName, ByIndex, Swap, Shuffle };

struct TeamRequest
{
    TeamAction action;
    uint64_t id = 0;
    int team = 0;
    uint32_t session = 0;
    std::string name;
};

struct TeamMember
{
    uint64_t id;
    int team;
    uint32_t session;
    size_t index;
    std::string name;
};

// The console, chat and the simulation can run in different callbacks. Never
// keep a Frostbite pointer in a request or hold the lock while calling SetTeam.
class TeamChanges
{
public:
    void SetReady(bool ready)
    {
        std::lock_guard lock(m_mutex);
        m_ready = ready;
        if (!ready)
        {
            ++m_epoch;
            m_pending.clear();
        }
    }

    bool Submit(TeamRequest request)
    {
        std::lock_guard lock(m_mutex);
        if (!m_ready || m_pending.size() >= 64) return false;
        if (request.action == TeamAction::Swap || request.action == TeamAction::Shuffle)
        {
            if (!m_pending.empty()) return false;
        }
        else
        {
            if (request.team != 1 && request.team != 2) return false;
            if (request.action == TeamAction::ById && request.id == 0) return false;
            if (request.action == TeamAction::ByName && request.name.empty()) return false;
            if (!m_pending.empty() && (m_pending.front().action == TeamAction::Swap ||
                m_pending.front().action == TeamAction::Shuffle)) return false;
        }
        m_pending.push_back(std::move(request));
        return true;
    }

    template<class Snapshot, class Apply>
    void Process(Snapshot snapshot, Apply apply)
    {
        std::vector<TeamRequest> requests;
        uint64_t epoch;
        {
            std::lock_guard lock(m_mutex);
            if (m_pending.empty()) return;
            epoch = m_epoch;
            requests.swap(m_pending);
        }

        const auto members = snapshot();
        std::vector<int> targets(members.size());
        for (const auto& request : requests)
        {
            if (request.action == TeamAction::Shuffle)
            {
                for (size_t i = 0; i < targets.size(); ++i) targets[i] = 1 + static_cast<int>(i % 2);
                static thread_local std::mt19937 random(std::random_device{}());
                std::shuffle(targets.begin(), targets.end(), random);
                continue;
            }
            for (size_t i = 0; i < members.size(); ++i)
            {
                const auto& member = members[i];
                if (request.action == TeamAction::Swap)
                    targets[i] = 3 - member.team;
                else if (request.action == TeamAction::ByIndex && member.index == request.id)
                    targets[i] = request.team;
                else if (request.action == TeamAction::ById && member.id == request.id &&
                         (!request.session || request.session == member.session))
                    targets[i] = request.team;
                else if (request.action == TeamAction::ByName && member.name == request.name &&
                         std::count_if(members.begin(), members.end(), [&](const auto& m) { return m.name == request.name; }) == 1)
                    targets[i] = request.team;
            }
        }

        for (size_t i = 0; i < members.size(); ++i)
        {
            const auto& member = members[i];
            if (!targets[i] || member.team == targets[i] || !member.id ||
                (member.team != 1 && member.team != 2)) continue;
            if (std::count_if(members.begin(), members.end(), [&](const auto& m) { return m.id == member.id; }) != 1) continue;
            {
                std::lock_guard lock(m_mutex);
                if (epoch != m_epoch) return;
            }
            apply(member, targets[i]);
        }
    }

private:
    std::mutex m_mutex;
    std::vector<TeamRequest> m_pending;
    uint64_t m_epoch = 0;
    bool m_ready = false;
};

} // namespace Kyber
