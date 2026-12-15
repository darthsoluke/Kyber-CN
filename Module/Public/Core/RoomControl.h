// Licensed under GPLv3.
#pragma once

#include <string_view>

namespace Kyber
{
enum class RoomResult { Accepted, Invalid, NotReady };

// No queue-owned type crosses the RPC, console or simulation boundary.
RoomResult SubmitRoomCommand(std::string_view text);
void SetRoomReady(bool ready);
} // namespace Kyber
