// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <cstddef>
#include <cstdint>
#define _WINSOCKAPI_
#include <Core/Console.h>
#include <Core/RoomControl.h>

#include <Hook/HookManager.h>
#include <Base/Log.h>
#include <Utilities/StringUtils.h>
#include <SDK/TypeInfo.h>
#include <Core/Program.h>
#include <Utilities/MemoryUtils.h>
#include <Utilities/PlatformUtils.h>
#include <SDK/Funcs.h>
#include <Bridge/MinecraftBridgeRuntime.h>

#include <EASTL/fixed_map.h>

#include <iostream>

using namespace fastdelegate;

namespace Kyber
{
// https://stackoverflow.com/a/13842612
#define SINGLE_ARG(...) __VA_ARGS__

TL_DECLARE_FUNC(0x145478280, void*, AllocatingBuffer_writeEx, void* inst, const void* source, uint64_t size);
TL_DECLARE_FUNC(0x1401B4EB0, void, ConsoleRegistry_registerConsoleMethods, const char* groupName, ConsoleMethod* methods, int count);
TL_DECLARE_FUNC(0x1453ECF10, SINGLE_ARG(eastl::fixed_vector<InstanceMethod, 128>&), ConsoleRegistry_getInstanceMethods);
void ConsoleContext::pushOutput(const std::string& out)
{
    AllocatingBuffer_writeEx(this, out.c_str(), out.size());
}

void ConsoleRegistry_registerInstanceMethod(FastDelegate1<ConsoleContext&, void>& method, const char* name, const char* groupName)
{
    for (InstanceMethod& m : ConsoleRegistry_getInstanceMethods())
    {
        if (m.name && m.groupName && strcmp(m.groupName, groupName) == 0 && strcmp(m.name, name) == 0)
        {
            m.func = method;
            return;
        }
    }

    auto& methods = ConsoleRegistry_getInstanceMethods();
    if (methods.size() >= 128) return;
    InstanceMethod& m = methods.push_back();
    m.description = "";
    m.func = method;
    m.groupName = StringUtils::CopyWithArena(groupName);
    m.name = StringUtils::CopyWithArena(name);
}

static void QueueRoomCommand(ConsoleContext& cc, const char* name)
{
    const std::string command = std::string("Kyber.") + name + " " + (cc.rawArguments ? cc.rawArguments : "");
    if (SubmitRoomCommand(command) != RoomResult::Accepted)
        cc << "Invalid arguments or room not ready";
}

void RestartCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "Restart"); }
void LoadLevelCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "LoadLevel"); }
void AddLevelCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "AddLevel"); }
void LocalModeratorCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "LocalModerator"); }
void KickPlayerByIdCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "KickPlayerById"); }
void BanPlayerByIdCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "BanPlayerById"); }
void BroadcastCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "Broadcast"); }

void MinecraftBridgeStatusCommand(ConsoleContext& cc)
{
    cc << MinecraftBridgeStatusJson();
}

eastl::string ConsoleRegistryExecuteConsoleCommandHk(const char* cmdString, bool force)
{
    static auto trampoline = HookManager::Call(ConsoleRegistryExecuteConsoleCommandHk);

    if (strcmp(cmdString, "ingame|clear") == 0)
    {
        return "clear";
    }

    return trampoline(cmdString, force);
}

void SetTeamCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "SetTeam"); }
void SetTeamByIndexCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "SetTeamByIndex"); }
void SetTeamByIdCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "SetTeamById"); }
void FullTeamSwapCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "FullTeamSwap"); }
void ShuffleTeamsCommand(ConsoleContext& cc) { QueueRoomCommand(cc, "ShuffleTeams"); }

// straight from ChatGPT. std::stof() can raise exceptions if given an invalid input and
// we really want to avoid that.
float StrToFloatOrDefault(std::string_view s, float default_value = 0.0f)
{
    float value;
    auto [ptr, ec] = std::from_chars(s.data(), s.data() + s.size(), value);

    // Must consume entire string and succeed
    if (ec != std::errc{} || ptr != s.data() + s.size())
        return default_value;

    return value;
}

void TeleportCommand(ConsoleContext& cc)
{
    auto stream = cc.stream();
    std::string playerName;
    std::string otherPlayerOrX;
    float y, z = 0.f;
    stream >> playerName >> otherPlayerOrX >> y >> z;

    if (!g_program->m_server->IsRunning())
    {
        cc << "This is a server command, and you aren't running a server!";
        return;
    }

    ServerPlayer* player = g_program->m_server->GetServerGameContext()->serverPlayerManager->GetPlayer(playerName.c_str());
    if (player == nullptr)
    {
        cc << "Couldn't find player " << playerName;
        return;
    }

    LinearTransform transform;

    ServerPlayer* otherPlayer = g_program->m_server->GetServerGameContext()->serverPlayerManager->GetPlayer(otherPlayerOrX.c_str());
    if (otherPlayer != nullptr)
    {
        SpatialEntity* otherPlayerEntity;
        if ((otherPlayerEntity = (SpatialEntity*)otherPlayer->GetCharacterEntity()) ||
            (otherPlayerEntity = (SpatialEntity*)otherPlayer->GetVehicleEntity()))
        {
            otherPlayerEntity->GetTransform(transform);
            KYBER_LOG(Info, "Character entity debug: " << otherPlayerEntity->getType()->getName() << std::hex << otherPlayerEntity);
        }
    }
    else 
    {
        transform = LinearTransform(StrToFloatOrDefault(otherPlayerOrX), y, z);
    }

    bool success = player->Teleport(transform);
    if (!success)
    {
        cc << "Failed to teleport " << playerName << ", are they spawned in?";
        return;
    }

    cc << "Teleported " << playerName << " to " << transform.trans.x << "," << transform.trans.y << "," << transform.trans.z;
}

void SetBattlepointsCommand(ConsoleContext& cc)
{
    auto stream = cc.stream();
    std::string playerName;
    int amount;
    stream >> playerName >> amount;

    if (!g_program->m_server->IsRunning())
    {
        cc << "This is a server command, and you aren't running a server!";
        return;
    }

    ServerPlayer* player = g_program->m_server->m_playerManager->GetPlayer(playerName.c_str());
    if (player == nullptr)
    {
        cc << "Couldn't find player " << playerName;
        return;
    }

    player->GetServerPlayerExtent4()->SetBattlepoints(amount);
    cc << "Set " << playerName << "'s battlepoints to " << amount;
}

void GiveBattlepointsCommand(ConsoleContext& cc)
{
    auto stream = cc.stream();
    std::string playerName;
    int amount;
    stream >> playerName >> amount;

    if (!g_program->m_server->IsRunning())
    {
        cc << "This is a server command, and you aren't running a server!";
        return;
    }

    ServerPlayer* player = g_program->m_server->m_playerManager->GetPlayer(playerName.c_str());
    if (player == nullptr)
    {
        cc << "Couldn't find player " << playerName;
        return;
    }

    player->GetServerPlayerExtent4()->AddBattlepoints(amount);
    cc << "Gave " << playerName << " " << amount << " battlepoints, now has " << player->GetServerPlayerExtent4()->m_battlepoints << " total";
}

void HotReloadLuaCommand(ConsoleContext& cc)
{
    if (g_program->m_scriptManager == nullptr)
    {
        return;
    }

    auto stream = cc.stream();
    std::string realm;
    stream >> realm;

    PluginRealm pluginRealm;
    if (realm == "client")
    {
        pluginRealm = PluginRealm_Client;
    }
    else if (realm == "server")
    {
        pluginRealm = PluginRealm_Server;
    }
    else
    {
        cc << "Invalid realm. Options: client/server";
        return;
    }

    g_program->m_scriptManager->Reset();
    g_program->m_scriptManager->LoadScripts(pluginRealm);

    cc << "Hot reloaded scripts for realm [" << realm << "].";
}

void JoinServerCommand(ConsoleContext& cc)
{
    std::istringstream stream(cc.rawArguments ? cc.rawArguments : "");
    std::string ip;
    int port = 0;
    if (!(stream >> ip >> port) || port < 1 || port > 65535 || !g_program->m_client)
    {
        cc << "Expected host and port";
        return;
    }

    cc << "Connecting to " << ip << ":" << port << "...";
    g_program->m_client->JoinServer("", ip, port, "", false);
}

void FullEntityBusInternalFireEventHk2(void* inst, const DataContainer* data, const EntityEvent* entityEvent)
{
    static auto trampoline = HookManager::Call(FullEntityBusInternalFireEventHk2);
    if (data != nullptr && entityEvent != nullptr)
    {
        const Guid* guid = data->GetInstanceGuid();
        std::stringstream a;
        if (guid != nullptr)
        {
            a << " (exported: " << guid->ToString() << ")";
        }
        KYBER_LOG(Info, data->getType()->getName() << a.str() << " is calling event " << std::hex << entityEvent->eventId);
    }
    trampoline(inst, data, entityEvent);
}

void* EntityFactoryInternalCreateEntityHk(void* params, void* dc)
{
    static auto trampoline = HookManager::Call(EntityFactoryInternalCreateEntityHk);
    DataContainer* data = *(DataContainer**)((__int64)params + 0x110);
    const char* name = data->getType()->getName();

    if (g_program->m_entityManager != nullptr)
    {
        TypeObject* entityManagerEntity = g_program->m_entityManager->CreateEntity(params, data);
        if (entityManagerEntity != nullptr)
        {
            return entityManagerEntity;
        }
    }

    void* entity = trampoline(params, dc);

    if (entity != nullptr && g_program->m_entityManager != nullptr)
    {
        g_program->m_entityManager->OnEntityCreated(reinterpret_cast<NativeEntity*>(entity));
    }

    return entity;
}

void RegisterConsoleCommand(StaticConsoleMethodPtr_t func, const char* name, const char* description)
{
    ConsoleMethod* method = new ConsoleMethod{ func, name, 0, description };
    ConsoleRegistry_registerConsoleMethods("Kyber", method, 1);
}

Console::Console()
{
    KYBER_LOG(Info, "[Console] Initializing Console Commands");
    HookManager::CreateHook(HOOK_OFFSET(0x1474DA700), EntityFactoryInternalCreateEntityHk);
    //HookManager::CreateHook(HOOK_OFFSET(0x1473295D0), OnCreateHelperHk);
    HookManager::CreateHook(HOOK_OFFSET(0x1401A8980), ConsoleRegistryExecuteConsoleCommandHk);
    Hook::ApplyQueuedActions();

    // MemoryUtils::Nop(HOOK_OFFSET(0x14543CFB2), 4);

    BYTE ptch[] = { 0xEB };
    MemoryUtils::Patch(HOOK_OFFSET(0x1401D0D03), (void*)ptch, sizeof(ptch));
    MemoryUtils::Patch(HOOK_OFFSET(0x1401D0D5B), (void*)ptch, sizeof(ptch));
    MemoryUtils::Patch(HOOK_OFFSET(0x141BCE55C), (void*)ptch, sizeof(ptch)); // ServerPlayerExtent4::setActiveKit

    RegisterConsoleCommand(&RestartCommand, "Restart");
    RegisterConsoleCommand(&MinecraftBridgeStatusCommand, "MinecraftBridgeStatus");
    RegisterConsoleCommand(&LoadLevelCommand, "LoadLevel", "<level> <mode>");
    RegisterConsoleCommand(&AddLevelCommand, "AddLevel", "<level> <mode>");
    RegisterConsoleCommand(&SetTeamCommand, "SetTeam", "<player> <team>");
    RegisterConsoleCommand(&SetTeamByIndexCommand, "SetTeamByIndex", "<playerIndex> <team>");
    RegisterConsoleCommand(&SetTeamByIdCommand, "SetTeamById", "<playerId> <team> [session]");
    RegisterConsoleCommand(&LocalModeratorCommand, "LocalModerator", "<session> <enabled>");
    RegisterConsoleCommand(&KickPlayerByIdCommand, "KickPlayerById", "<playerId> <reason>");
    RegisterConsoleCommand(&BanPlayerByIdCommand, "BanPlayerById", "<playerId> <reason>");
    RegisterConsoleCommand(&FullTeamSwapCommand, "FullTeamSwap");
    RegisterConsoleCommand(&ShuffleTeamsCommand, "ShuffleTeams");
    RegisterConsoleCommand(&BroadcastCommand, "Broadcast", "<message>");
    if (!g_program->m_isDedicatedServer)
    {
        RegisterConsoleCommand(&JoinServerCommand, "JoinServer", "<ip> <port>");
    }
#ifdef _DEBUG
    RegisterConsoleCommand(&TeleportCommand, "Teleport", "<player> <x> <y> <z>");
    RegisterConsoleCommand(&SetBattlepointsCommand, "SetBattlepoints", "<player> <amount>");
    RegisterConsoleCommand(&GiveBattlepointsCommand, "GiveBattlepoints", "<player> <amount>");
    RegisterConsoleCommand(&HotReloadLuaCommand, "HotReloadLua");
#endif
}

void Console::UnregisterCommand(const char* name, const char* group, const FastDelegate1<ConsoleContext&, void>& owner)
{
    eastl::fixed_vector<InstanceMethod, 128>& methods = ConsoleRegistry_getInstanceMethods();
    for (eastl::fixed_vector<InstanceMethod, 128>::iterator it = methods.begin(); it != methods.end();)
    {
        if (!it->name || !it->groupName || strcmp(group, it->groupName) != 0 || strcmp(name, it->name) != 0 || it->func != owner)
        {
            ++it;
            continue;
        }

        it = methods.erase(it);
        return;
    }
}

void Console::EnqueueCommand(const char* cmd)
{
    auto delegate = fastdelegate::FastDelegate<void(const char*)>([](const char* result) {
        if (!result || !*result)
        {
            return;
        }

        KYBER_LOG(Info, "[Console] " << result);
    });

    KYBER_LOG(Info, "[Console] > " << cmd);
    Console_enqueueCommand(cmd, delegate);
}
} // namespace Kyber
