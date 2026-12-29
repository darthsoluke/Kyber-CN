#include <Core/TeamChanges.h>
#include <cassert>
#include <utility>

using namespace Kyber;

int main()
{
    TeamChanges queue;
    std::vector<TeamMember> roster{{10, 1, 11, 0, "first"}, {20, 2, 12, 1, "second"}};
    std::vector<std::pair<uint64_t, int>> moves;
    auto snapshot = [&] { return roster; };
    auto apply = [&](const TeamMember& m, int team) { moves.emplace_back(m.id, team); };

    assert(!queue.Submit({TeamAction::Swap}));
    queue.SetReady(true);
    assert(!queue.Submit({TeamAction::ById, 0, 2}));
    assert(!queue.Submit({TeamAction::ById, 10, 3}));
    assert(queue.Submit({TeamAction::ById, 10, 2, 17}));
    assert(queue.Submit({TeamAction::ById, 20, 2, 12}));
    queue.Process(snapshot, apply);
    assert(moves.empty());

    for (int i = 0; i < 10; ++i) assert(queue.Submit({TeamAction::ById, 10, 2, 11}));
    queue.Process(snapshot, apply);
    assert(moves.size() == 1 && moves.front().first == 10 && moves.front().second == 2);
    moves.clear();

    assert(queue.Submit({TeamAction::Swap}));
    assert(!queue.Submit({TeamAction::Swap}));
    queue.Process(snapshot, [&](const TeamMember& m, int team) {
        apply(m, team);
        roster.clear();
        queue.SetReady(false);
        queue.SetReady(true);
    });
    assert(moves.size() == 1);
    moves.clear();

    queue.Submit({TeamAction::Shuffle});
    queue.Process(snapshot, apply);
    assert(moves.empty());
    roster = {{10, 1, 13, 0, "same"}, {20, 1, 14, 1, "same"}, {30, 1, 15, 2, "other"}};
    queue.Submit({TeamAction::ByName, 0, 2, 0, "same"});
    queue.Submit({TeamAction::ById, 10, 2, 11});
    queue.Process(snapshot, apply);
    assert(moves.empty());
    queue.Submit({TeamAction::Swap});
    queue.SetReady(false);
    queue.SetReady(true);
    queue.Process(snapshot, apply);
    assert(moves.empty());
    queue.Submit({TeamAction::Shuffle});
    queue.Process(snapshot, apply);
    assert(moves.size() == 1 && moves.front().second == 2);
    moves.clear();
    queue.Submit({TeamAction::Swap});
    queue.Process(snapshot, apply);
    assert(moves.size() == 3);

    moves.clear();
    roster = {{10, 1, 17, 0, "a"}, {10, 1, 18, 1, "b"}, {30, 0, 19, 2, "pending"}};
    queue.Submit({TeamAction::Swap});
    queue.Process(snapshot, apply);
    assert(moves.empty());

    // Safe deferred switching: spawned players must despawn before SetTeam runs.
    moves.clear();
    std::vector<uint64_t> despawns;
    roster = {{10, 1, 21, 0, "alive", true}, {20, 2, 22, 1, "dead", false}};
    assert(queue.Submit({TeamAction::Swap}));
    queue.ProcessSafe(
        snapshot,
        [&](const TeamMember& m) { despawns.push_back(m.id); },
        [&](const TeamMember& m, int team) {
            moves.emplace_back(m.id, team);
            for (auto& r : roster) if (r.id == m.id && r.session == m.session) r.team = team;
        },
        1, 5, 2);
    // Tick 1: unspawned player 20 switches immediately; spawned player 10 is despawned only.
    assert(moves.size() == 1 && moves.front().first == 20 && moves.front().second == 1);
    assert(despawns.size() == 1 && despawns.front() == 10);

    // Tick 2: player 10 is still spawned -> no SetTeam yet, no duplicate despawn before retry interval.
    queue.ProcessSafe(
        snapshot,
        [&](const TeamMember& m) { despawns.push_back(m.id); },
        apply,
        1, 5, 2);
    assert(moves.size() == 1 && despawns.size() == 1);

    // Tick 3: player 10 finishes despawning -> SetTeam executes cleanly.
    roster[0].spawned = false;
    queue.ProcessSafe(
        snapshot,
        [&](const TeamMember& m) { despawns.push_back(m.id); },
        [&](const TeamMember& m, int team) {
            moves.emplace_back(m.id, team);
            roster[0].team = team;
        },
        1, 5, 2);
    assert(moves.size() == 2 && moves.back().first == 10 && moves.back().second == 2);

    // Level boundary clears any deferred switch so it never fires on the next map.
    moves.clear();
    despawns.clear();
    roster = {{10, 1, 30, 0, "alive", true}};
    assert(queue.Submit({TeamAction::ById, 10, 2, 30}));
    queue.ProcessSafe(snapshot, [&](const TeamMember& m) { despawns.push_back(m.id); }, apply, 1, 5, 2);
    assert(despawns.size() == 1 && moves.empty());
    queue.SetReady(false);
    queue.SetReady(true);
    roster[0].spawned = false;
    queue.ProcessSafe(snapshot, [&](const TeamMember& m) { despawns.push_back(m.id); }, apply, 1, 5, 2);
    assert(moves.empty());

    // A player stuck spawned past maxWaitTicks is dropped rather than unsafely switched.
    roster = {{10, 1, 31, 0, "stuck", true}};
    assert(queue.Submit({TeamAction::ById, 10, 2, 31}));
    for (int t = 0; t < 4; ++t)
    {
        queue.ProcessSafe(snapshot, [&](const TeamMember& m) { despawns.push_back(m.id); }, apply, 1, 3, 2);
    }
    assert(moves.empty());
    roster[0].spawned = false;
    queue.ProcessSafe(snapshot, [&](const TeamMember& m) { despawns.push_back(m.id); }, apply, 1, 3, 2);
    assert(moves.empty());
}
