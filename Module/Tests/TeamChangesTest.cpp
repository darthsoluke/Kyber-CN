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
}
