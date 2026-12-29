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
    bool spawned = false;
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
            m_deferred.clear();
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
        ProcessSafe(
            snapshot,
            [](const TeamMember&) {},
            apply,
            SIZE_MAX,
            0,
            0);
    }

    template<class Snapshot, class Despawn, class Apply>
    void ProcessSafe(
        Snapshot snapshot,
        Despawn despawn,
        Apply apply,
        size_t maxAppliesPerTick = 1,
        uint32_t maxWaitTicks = 300,
        uint32_t retryDespawnInterval = 60)
    {
        std::vector<TeamRequest> requests;
        std::vector<DeferredSwitch> deferred;
        uint64_t epoch;
        {
            std::lock_guard lock(m_mutex);
            if (m_pending.empty() && m_deferred.empty()) return;
            epoch = m_epoch;
            requests.swap(m_pending);
            deferred.swap(m_deferred);
        }

        const auto members = snapshot();
        auto hasUniqueId = [&](uint64_t id) {
            return id != 0 && std::count_if(members.begin(), members.end(), [&](const auto& m) { return m.id == id; }) == 1;
        };

        auto upsertDeferred = [&](const TeamMember& member, int targetTeam) {
            auto existing = std::find_if(deferred.begin(), deferred.end(), [&](const DeferredSwitch& item) {
                return item.id == member.id && item.session == member.session;
            });
            if (!targetTeam || member.team == targetTeam || (member.team != 1 && member.team != 2) || !hasUniqueId(member.id))
            {
                if (existing != deferred.end()) deferred.erase(existing);
                return;
            }
            if (existing != deferred.end())
            {
                existing->targetTeam = targetTeam;
                existing->waitedTicks = 0;
            }
            else if (deferred.size() < 64)
            {
                deferred.push_back({ member.id, member.session, targetTeam, 0, false });
            }
        };

        if (!requests.empty())
        {
            std::vector<int> targets(members.size(), 0);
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
                if (targets[i]) upsertDeferred(members[i], targets[i]);
            }
        }

        std::vector<DeferredSwitch> remaining;
        remaining.reserve(deferred.size());
        size_t applied = 0;

        for (auto& item : deferred)
        {
            const auto memberIt = std::find_if(members.begin(), members.end(), [&](const TeamMember& m) {
                return m.id == item.id && m.session == item.session;
            });
            if (memberIt == members.end()) continue;
            const auto& member = *memberIt;
            if (member.team == item.targetTeam || (member.team != 1 && member.team != 2) || !hasUniqueId(member.id)) continue;

            {
                std::lock_guard lock(m_mutex);
                if (epoch != m_epoch) return;
            }

            if (!member.spawned)
            {
                if (applied < maxAppliesPerTick)
                {
                    apply(member, item.targetTeam);
                    ++applied;
                }
                else
                {
                    remaining.push_back(item);
                }
                continue;
            }

            // Never call SetTeam while the player controls a live character or vehicle.
            if (maxWaitTicks == 0) continue;

            if (!item.despawnRequested ||
                (retryDespawnInterval > 0 && item.waitedTicks > 0 && item.waitedTicks % retryDespawnInterval == 0))
            {
                despawn(member);
                item.despawnRequested = true;
            }

            ++item.waitedTicks;
            if (item.waitedTicks < maxWaitTicks)
            {
                remaining.push_back(item);
            }
        }

        if (!remaining.empty())
        {
            std::lock_guard lock(m_mutex);
            if (epoch == m_epoch)
            {
                for (auto& item : remaining)
                {
                    auto duplicate = std::find_if(m_deferred.begin(), m_deferred.end(), [&](const DeferredSwitch& existing) {
                        return existing.id == item.id && existing.session == item.session;
                    });
                    if (duplicate == m_deferred.end() && m_deferred.size() < 64)
                    {
                        m_deferred.push_back(item);
                    }
                }
            }
        }
    }

private:
    struct DeferredSwitch
    {
        uint64_t id = 0;
        uint32_t session = 0;
        int targetTeam = 0;
        uint32_t waitedTicks = 0;
        bool despawnRequested = false;
    };

    std::mutex m_mutex;
    std::vector<TeamRequest> m_pending;
    std::vector<DeferredSwitch> m_deferred;
    uint64_t m_epoch = 0;
    bool m_ready = false;
};

} // namespace Kyber
