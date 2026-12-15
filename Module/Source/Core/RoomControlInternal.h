// Licensed under GPLv3.
#pragma once

#include <Core/RoomControl.h>
#include <Core/RoomCommands.h>
#include <Core/TeamChanges.h>

namespace Kyber
{
class RoomControl
{
public:
    void SetReady(bool ready)
    {
        commands.SetReady(ready);
        teams.SetReady(ready);
    }

    RoomResult Submit(std::string_view text)
    {
        RoomCommand command;
        if (!command.Parse(text)) return RoomResult::Invalid;
        const auto& name = command.name;
        bool accepted;
        if (name == "kyber.fullteamswap" || name == "kyber.shuffleteams")
        {
            accepted = teams.Submit({ name == "kyber.fullteamswap" ? TeamAction::Swap : TeamAction::Shuffle });
        }
        else if (name == "kyber.setteambyid" || name == "kyber.setteam" || name == "kyber.setteambyindex")
        {
            std::string_view args = command.args;
            const auto first = RoomCommand::Token(args);
            const auto team = RoomCommand::Token(args);
            TeamRequest request{ TeamAction::ByName };
            request.team = team.front() - '0';
            if (name == "kyber.setteam")
                request.name = first;
            else
            {
                request.action = name == "kyber.setteambyid" ? TeamAction::ById : TeamAction::ByIndex;
                std::from_chars(first.data(), first.data() + first.size(), request.id);
                if (!args.empty()) std::from_chars(args.data(), args.data() + args.size(), request.session);
            }
            accepted = teams.Submit(std::move(request));
        }
        else
        {
            accepted = commands.Submit(std::move(command));
        }
        return accepted ? RoomResult::Accepted : RoomResult::NotReady;
    }

    RoomCommandQueue commands;
    TeamChanges teams;
};
} // namespace Kyber
