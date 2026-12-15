#include "../Source/Core/RoomControlInternal.h"
#include <cassert>
#include <iostream>
#include <thread>

using namespace Kyber;

int main()
{
    const char* accepted[] = {
        "Kyber.startgame", "Kyber.ToggleTimer", "Kyber.Restart", "Kyber.FullTeamSwap", "Kyber.ShuffleTeams",
        "Kyber.LoadLevel S5_1/Levels/MP/Geonosis_01/Geonosis_01 HeroesVersusVillains",
        "Kyber.AddLevel Levels/MP/Kamino_01/Kamino_01 HeroesVersusVillains",
        "Kyber.SetTeamById 18446744073709551615 2 1", "Kyber.SetTeamById 42 1", "Kyber.SetTeam Alice 2",
        "Kyber.SetTeamByIndex 0 1", "Kyber.LocalModerator 7 0", "Kyber.LocalModerator 7 1",
        "Kyber.KickPlayerById 11 check connection", "Kyber.BanPlayerById 13", "Kyber.Broadcast room test",
        "AutoPlayers.ForceFillGameplayBotsTeam1 0", "AutoPlayers.ForceFillGameplayBotsTeam2 32",
        "AutoPlayers.AimNoiseScale 12", "AutoPlayers.UpdateAI 1", "AutoPlayers.IgnoreHumanPlayers 0",
        "SyncedGame.EnableFriendlyFire 1", "SyncedGame.DisableRegenerateHealth 0", "Kyber.EnableShuffleTeams 1",
        "AutoPlayers.UpdateAI", "Kyber.EnableShuffleTeams"
    };
    const char* rejected[] = {
        "", " ", "Kyber.", "Kyber.CrashGame", "Kyber.TestSetActive", "Kyber.JoinServer 127.0.0.1 26143",
        "Kyber.LoadLevel", "Kyber.LoadLevel map", "Kyber.LoadLevel ../x A", "Kyber.AddLevel /folder/x A",
        "Kyber.LoadLevel map/x mode other", "Kyber.StartGame 0", "Kyber.ToggleTimer 1", "Kyber.FullTeamSwap x",
        "Kyber.SetTeamById 0 1", "Kyber.SetTeamById 18446744073709551616 2", "Kyber.SetTeamById 2 1 0",
        "Kyber.SetTeam Alice 0", "Kyber.SetTeamByIndex -1 1", "Kyber.SetTeamByIndex 64 1",
        "Kyber.LocalModerator 7 2", "Kyber.LocalModerator 4294967296 1", "Kyber.LocalModerator 0 0",
        "Kyber.KickPlayerById -1", "Kyber.BanPlayerById 123x", "Kyber.Broadcast", "Kyber.Broadcast t;Kyber.Restart",
        "Kyber.Broadcast t\nKyber.Restart", "Kyber.Broadcast t|Kyber.Restart", "AutoPlayers.ForceFillGameplayBotsTeam2 -1",
        "AutoPlayers.ForceFillGameplayBotsTeam1 33", "AutoPlayers.ForceFillGameplayBotsTeam3 2",
        "AutoPlayers.AimNoiseScale nan", "AutoPlayers.AimNoiseScale 13", "AutoPlayers.UpdateAI 2",
        "AutoPlayers.IgnoreHumanPlayers xyz", "SyncedGame.EnableFriendlyFire -1",
        "SyncedGame.DisableRegenerateHealth 1 1", "Kyber.EnableShuffleTeams 10"
    };
    RoomControl control;
    control.SetReady(true);
    const auto submit = [&](std::string text) { return control.Submit(text); };
    assert(submit("Kyber.SetTeamById 123456789 2 1") == RoomResult::Accepted);
    for (int i = 0; i < 8; ++i) assert(submit("Kyber.LocalModerator 1 1") == RoomResult::Accepted);
    int grants = 0;
    control.commands.Process([&](const RoomCommand& request) {
        assert(request.name == "kyber.localmoderator" && request.args == "1 1" && request.originalName == "Kyber.LocalModerator");
        assert(request.targetSession == 0);
        ++grants;
    });
    assert(grants == 8);
    int moved = 0;
    control.teams.Process([] { return std::vector<TeamMember>{{123456789, 1, 1, 0, "tester"}}; },
        [&](const TeamMember& member, int team) { assert(member.id == 123456789 && team == 2); ++moved; });
    assert(moved == 1);
    assert(submit("Kyber.LocalModerator 1 0") == RoomResult::Accepted);
    control.commands.Process([&](const RoomCommand& request) { assert(request.args == "1 0"); --grants; });
    assert(grants == 7);

    RoomCommand command;
    for (auto text : accepted) assert(command.Parse(text));
    for (auto text : rejected) assert(!command.Parse(text));
    assert(!command.Parse("Kyber.Broadcast " + std::string(128, 'a')));
    assert(!command.Parse(std::string("Kyber.Broadcast x") + '\0' + "invalid"));

    RoomCommandQueue queue;
    assert(command.Parse("Kyber.Broadcast Test message"));
    assert(command.args == "Test message");
    assert(!queue.Submit(command));
    queue.SetReady(true);
    for (int i = 0; i < 64; ++i) assert(queue.Submit(command));
    assert(!queue.Submit(command));
    int calls = 0;
    queue.Process([&](const RoomCommand&) { ++calls; queue.SetReady(false); queue.SetReady(true); });
    assert(calls == 1);
    std::vector<std::thread> producers;
    for (int i = 0; i < 4; ++i)
        producers.emplace_back([&] { for (int j = 0; j < 12; ++j) assert(queue.Submit(command)); });
    for (auto& producer : producers) producer.join();
    queue.Process([&](const RoomCommand& cmd) { assert(cmd.name == "kyber.broadcast"); ++calls; });
    assert(calls == 49);
    assert(command.Parse("Kyber.Restart"));
    assert(queue.Submit(command));
    assert(!queue.Submit(command));
    queue.SetReady(false);
    queue.SetReady(true);
    queue.Process([&](const RoomCommand&) { ++calls; });
    assert(calls == 49);
    std::cout << std::size(accepted) << " accepted, " << std::size(rejected) + 2 << " rejected, queue tests passed\n";
}
