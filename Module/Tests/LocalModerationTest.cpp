#include <Core/LocalModeration.h>
#include <cassert>

namespace Kyber
{
class ServerPlayer {};
}

int main()
{
    Kyber::LocalModeration roles;
    Kyber::ServerPlayer player, other;
    const auto session = roles.Observe(&player);
    assert(!session.moderator);
    assert(roles.SetModerator(session.id, true));
    assert(roles.Observe(&player).moderator);
    assert(!roles.IsModerator(&other));
    assert(roles.SetModerator(session.id, false));
    assert(!roles.IsModerator(&player));
    assert(roles.SetModerator(session.id, true));
    roles.Forget(&player);
    const auto next = roles.Observe(&player);
    assert(!next.moderator && next.id != session.id);
    assert(!roles.SetModerator(session.id, true));
    assert(roles.SetModerator(next.id, true));
    roles.Clear();
    assert(!roles.IsModerator(&player));
    assert(roles.Observe(&other).id != next.id);
}
