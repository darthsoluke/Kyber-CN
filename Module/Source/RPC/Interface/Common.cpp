// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#define _WINSOCKAPI_
// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <RPC/Interface/Common.h>

#include <Base/Log.h>
#include <Core/Program.h>
#include <Core/LocalModeration.h>
#include <Core/RoomControl.h>
#include <grpcpp/support/status.h>

#include <FastDelegate.h>
#include <mutex>
#include <chrono>

namespace Kyber
{
using grpc::Status;
using grpc::StatusCode;

using namespace kyber_interface;

namespace
{
std::mutex stateMutex;
kyber_interface::CommonState dedicatedState;

void ReadServerState(Server* programServer, kyber_interface::ServerState* server)
{
    server->set_id(programServer->m_serverId);
    if (programServer->m_creationInfo)
    {
        server->set_port(programServer->m_creationInfo->port);
    }

    server->mutable_levelsetup()->set_map(programServer->m_currentLevel);
    server->mutable_levelsetup()->set_mode(programServer->m_currentMode);

    server->set_maprotationindex(0);

    if (programServer->m_playerManager != nullptr)
    {
        for (ServerPlayer* player : programServer->m_playerManager->m_players)
        {
            if (player == nullptr || !player->m_name || player->IsAIPlayer())
            {
                continue;
            }

            kyber_common::ServerPlayer* protoPlayer = server->add_playerlist();
            protoPlayer->set_id(std::to_string(player->m_onlineId.m_nativeData));
            protoPlayer->set_name(player->m_name);
            protoPlayer->set_teamid(player->m_teamId);
            if (g_program->m_isDedicatedServer && !programServer->m_onlineMode)
            {
                const auto session = localModeration.Observe(player);
                protoPlayer->set_localsession(session.id);
                protoPlayer->set_localmoderator(session.moderator);
            }
        }
    }
}
}

void CommonInterfaceService::ClearDedicatedState()
{
    std::lock_guard<std::mutex> guard(stateMutex);
    dedicatedState.Clear();
}

// Only the simulation thread may dereference Frostbite player pointers.
void CommonInterfaceService::PublishDedicatedState()
{
    static auto next = std::chrono::steady_clock::time_point{};
    const auto now = std::chrono::steady_clock::now();
    auto* server = g_program->m_server;
    if (now < next || !server->m_levelLoaded || !server->m_serverInstance)
    {
        return;
    }
    next = now + std::chrono::milliseconds(500);
    kyber_interface::CommonState snapshot;
    ReadServerState(server, snapshot.mutable_server());
    std::lock_guard<std::mutex> guard(stateMutex);
    dedicatedState.Swap(&snapshot);
}

ServerUnaryReactor* CommonInterfaceService::GetInfo(
    CallbackServerContext* context, const kyber_common::Empty* request, kyber_interface::CommonState* response)
{
    ServerUnaryReactor* reactor = context->DefaultReactor();

    Program* program = g_program;
    if (program == nullptr)
    {
        reactor->Finish(Status(StatusCode::UNAVAILABLE, "Module initialization is still in progress"));
        return reactor;
    }

    const ModLoadingStatus modLoadingStatus = program->GetModLoadingStatus();
    if (modLoadingStatus.state == ModLoadingState::Initializing)
    {
        reactor->Finish(Status(StatusCode::UNAVAILABLE, "Mod loading is still in progress"));
        return reactor;
    }
    if (modLoadingStatus.state == ModLoadingState::Failed)
    {
        reactor->Finish(Status(StatusCode::FAILED_PRECONDITION, modLoadingStatus.error));
        return reactor;
    }

    if (program->m_isDedicatedServer)
    {
        {
            std::lock_guard<std::mutex> guard(stateMutex);
            response->CopyFrom(dedicatedState);
        }
        reactor->Finish(Status::OK);
        return reactor;
    }

    Server* programServer = program->m_server;
    Client* programClient = program->m_client;
    if (programServer != nullptr && programServer->IsRunning() && programServer->m_serverInstance != nullptr)
    {
        kyber_interface::ServerState* server = response->mutable_server();
        ReadServerState(programServer, server);
    }
    else if (programClient != nullptr && programClient->m_connected)
    {
        response->mutable_client()->set_serverid(programClient->m_currentServerId);
    }

    bool vivoxInitialized =
        programClient != nullptr && programClient->m_voipManager != nullptr && !programClient->m_voipManager->GetRenderDevices().empty();
    response->set_vivoxinitialized(vivoxInitialized);

    reactor->Finish(Status::OK);
    return reactor;
}

ServerUnaryReactor* CommonInterfaceService::RunCommand(
    CallbackServerContext* context, const kyber_interface::RunCommandRequest* request, kyber_common::Empty* response)
{
    ServerUnaryReactor* reactor = context->DefaultReactor();

    if (!g_program || !g_program->m_console)
    {
        reactor->Finish(Status(StatusCode::UNAVAILABLE, "Console not ready"));
        return reactor;
    }
    if (g_program->m_isDedicatedServer && !g_program->m_server->m_onlineMode)
    {
        const auto result = SubmitRoomCommand(request->command());
        if (result == RoomResult::Invalid)
        {
            reactor->Finish(Status(StatusCode::INVALID_ARGUMENT, "Unsupported room command or arguments"));
            return reactor;
        }
        if (result == RoomResult::NotReady)
        {
            reactor->Finish(Status(StatusCode::FAILED_PRECONDITION, "Room is not ready for commands"));
            return reactor;
        }
        reactor->Finish(Status::OK);
        return reactor;
    }

    auto delegate = fastdelegate::FastDelegate<void(const char*)>([](const char* result) {
        if (result == nullptr || *result == '\0')
        {
            return;
        }

        KYBER_LOG(Info, "[Console] Result: " << result);
    });
    Console_enqueueCommand(request->command().c_str(), delegate);

    reactor->Finish(Status::OK);
    return reactor;
}

} // namespace Kyber
