// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Core/Server.h>
#include <Core/LocalModeration.h>
#include "RoomControlInternal.h"
#include <atomic>

#include <Core/Program.h>
#include <Hook/HookManager.h>
#include <Base/Log.h>
#include <Utilities/MemoryUtils.h>
#include <SDK/TypeInfo.h>
#include <SDK/SDK.h>
#include <SDK/Funcs.h>
#include <Utilities/PlatformUtils.h>
#include <Utilities/StringUtils.h>
#include <Entity/KyberSettings.h>
#include <Bridge/MinecraftNativeCombat.h>
#include <Bridge/MinecraftNativeVisual.h>

#include <ws2tcpip.h>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <cstdio>
#include <thread>
#include <RPC/Interface/Common.h>
#include <cstring>

#define OFFSET_SERVER_CONSTRUCTOR HOOK_OFFSET(0x140BC6370)
#define OFFSET_SERVER_START HOOK_OFFSET(0x140BD17E0)
#define OFFSET_SERVER_UPDATEPASSPREFRAME HOOK_OFFSET(0x146860470)
#define OFFSET_SERVERLEVEL_UPDATELOAD HOOK_OFFSET(0x140BD3360)

#define OFFSET_SERVERPLAYER_SETTEAMID HOOK_OFFSET(0x140BE9C10)
#define OFFSET_SERVERPLAYER_LEAVEINGAME HOOK_OFFSET(0x146876310)
#define OFFSET_SERVERPLAYER_DISCONNECT HOOK_OFFSET(0x140BDDBE0)

#define OFFSET_SERVERPEER_DELETECONNECTION HOOK_OFFSET(0x146C3A900)

#define OFFSET_SERVERCONNECTION_DISCONNECT HOOK_OFFSET(0x140BF01D0)
#define OFFSET_SERVERCONNECTION_KICKPLAYER HOOK_OFFSET(0x14688DB50)
#define OFFSET_SERVERCONNECTION_ONCREATEPLAYERMESSAGE HOOK_OFFSET(0x140BF33B0)

#define OFFSET_SERVERPLAYERMANAGER_DELETEPLAYER HOOK_OFFSET(0x140BDD950)

#define OFFSET_APPLY_SETTINGS HOOK_OFFSET(0x1401B31B0)

#define OFFSET_SERVER_PATCH 0x140A92F71

namespace Kyber
{
static RoomControl roomControl;

RoomResult SubmitRoomCommand(std::string_view text)
{
    return roomControl.Submit(text);
}

void SetRoomReady(bool ready)
{
    roomControl.SetReady(ready);
}

constexpr uint32_t kDefaultServerPort = 25200;
constexpr uint32_t kDefaultMaxSpectatorCount = 4;

static uint32_t NormalizeServerPort(uint32_t port, bool onlineMode)
{
    if (onlineMode)
    {
        return kDefaultServerPort;
    }

    if (port == 0 || port > 65535)
    {
        return kDefaultServerPort;
    }

    return port;
}

static bool IsLanServerId(const std::string& id)
{
    return id.rfind("lan:", 0) == 0;
}

static bool IsOnlineMode()
{
    const char* onlineMode = std::getenv("KYBER_ONLINE_MODE");
    if (onlineMode != nullptr)
    {
        return std::string(onlineMode) == "1";
    }

    return true;
}

static bool ShouldUseLocalNetworkPresence()
{
    if (g_program == nullptr || g_program->m_server == nullptr || g_program->m_client == nullptr)
    {
        return false;
    }

    if (g_program->m_server->m_onlineMode)
    {
        return false;
    }

    if (g_program->m_server->m_runningHosted || g_program->m_server->m_creationInfo.has_value())
    {
        return true;
    }

    if (!g_program->m_client->m_currentServerId.empty())
    {
        return IsLanServerId(g_program->m_client->m_currentServerId);
    }

    return !g_program->m_client->m_serverIp.empty();
}

void ServerLoadLevelMessagePostHk(LevelSetup* levelSetup, bool fadeOut, bool forceReloadResources)
{
    static const auto trampoline = HookManager::Call(ServerLoadLevelMessagePostHk);

    std::string initialStartPoint = levelSetup->InitialStartPoint ? levelSetup->InitialStartPoint : "";
    std::string initialSubLevel = levelSetup->InitialDSubLevel ? levelSetup->InitialDSubLevel : "";

    if (g_program->m_server != nullptr)
    {
        if (!g_program->m_server->m_levelLoaded)
        {
            MutexGuard<LoadLevelRequest> requestGuard = g_program->m_server->m_latestLoadLevelRequest.Lock();

            requestGuard->level = levelSetup->Name;
            requestGuard->mode = levelSetup->GetInclusionOption("GameMode");

            KYBER_LOG(Debug, "[Server] Put level setup in queue: " << requestGuard->level << " " << requestGuard->mode);
            return;
        }

        SetRoomReady(false);
        g_program->m_server->m_levelLoaded = false;
        CommonInterfaceService::ClearDedicatedState();
    }

    KYBER_LOG(Info, "[Server] Loading level " << levelSetup->Name << " [InitialStartPoint: " << initialStartPoint << ", InitialDSubLevel: "
                                              << initialSubLevel << ", LevelSetup: " << std::hex << levelSetup << "]");

    trampoline(levelSetup, fadeOut, forceReloadResources);
}

void InitLevelSetup(LevelSetup* levelSetup, const char* level, const char* mode, const char* startPoint, const char* initialSubLevel)
{
    KYBER_LOG(Info, "[Server] Loading level '" << level << "'"
                                               << " with mode '" << (mode != nullptr ? mode : "none") << "'");

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->GetEventManager().Fire("Level:Loaded", level, mode);
    }

    g_program->m_server->m_currentLevel = level;
    g_program->m_server->m_currentMode = mode != nullptr ? mode : "";

    levelSetup->Init(0, 0, 0);
    levelSetup->Name = StringUtils::CopyWithArena(level);

    if (mode != nullptr)
    {
        levelSetup->SetInclusionOption("GameMode", mode);
    }
    else
    {
        return;
    }

    // Below is campaign map testing, breaks dedicated server start points
    if (strcmp(mode, "Campaign") != 0)
    {
        return;
    }

    if (strlen(initialSubLevel) != 0)
    {
        levelSetup->InitialStartPoint = StringUtils::CopyWithArena(startPoint);
    }

    levelSetup->InitialDSubLevel = StringUtils::CopyWithArena(initialSubLevel);
}

Server::Server()
    : m_socketManager()
    , m_natClient(nullptr)
    , m_lanDiscovery(std::make_unique<LanDiscoveryService>())
    , m_playerManager(nullptr)
    , m_persistenceManager(new PersistenceManager())
    , m_eventManager(new EventManager())
    , m_socketSpawnInfo(SocketSpawnInfo(false, "", "", ""))
    , m_serverInstance(nullptr)
    , m_onlineMode(IsOnlineMode())
    , m_runningHosted(false)
    , m_restarting(false)
    , m_hooksRemoved(false)
    , m_levelLoaded(false)
    , m_heartbeatTimer(0.f)
    , m_latestLoadLevelRequest(LoadLevelRequest())
{
    m_eventManager->RegisterListener<MainLoopInitStartServerEvent>(this);

    // Using the dirty sock socket manager makes KYBER servers compatible with non-kyber battlefront clients
    bool useDirtySockSocketManager = std::getenv("KYBER_USE_DIRTY_SOCK") != nullptr;
    if (useDirtySockSocketManager)
    {
        // Lazy loaded in InitDedicatedServer
        m_socketManager = nullptr;
    }
    else
    {
        m_socketManager = new SocketManager(ProtocolDirection::Clientbound, SocketSpawnInfo());
    }
}

Server::~Server()
{
    KYBER_LOG(Debug, "[Server] Destroying");
}

bool Server::IsRunning() const
{
    return m_runningHosted || g_program->m_isDedicatedServer;
}

void Server::Initialize()
{
    InitializeGameHooks();

    if (!g_program->m_isDedicatedServer)
    {
        DisableGameHooks();
    }

    InitializeGamePatches();

    m_persistenceManager->Initialize();
}

void Server::ApplyRuntimeSettings(const ServerCreationInfo& info)
{
    const uint32_t serverPort = NormalizeServerPort(info.port, m_onlineMode);
    KYBER_LOG(Info, "LAN_STAGE[server.runtime.apply] name=" << info.name << " onlineMode=" << m_onlineMode << " requestedPort=" << info.port
                                                            << " normalizedPort=" << serverPort << " maxPlayers=" << info.maxPlayers
                                                            << " level=" << info.level << " mode=" << info.mode
                                                            << " passwordPresent=" << !info.password.empty());

    if (NetworkSettings* networkSettings = Settings<NetworkSettings>("Network"))
    {
        networkSettings->MaxClientCount = info.maxPlayers;
        networkSettings->ServerPort = serverPort;

        KYBER_LOG(Info, "[Server] Protocol Version " << networkSettings->ProtocolVersion << " TitleId " << networkSettings->TitleId);
    }

    if (NetObjectSystemSettings* netObjectSettings = Settings<NetObjectSystemSettings>("NetObjectSystem"))
    {
        netObjectSettings->MaxServerConnectionCount = info.maxPlayers;
    }

    if (ClientSettings* clientSettings = Settings<ClientSettings>("Client"))
    {
        clientSettings->FastExit = true;
        clientSettings->ServerIp = StringUtils::CopyWithArena("");
    }

    if (GameSettings* gameSettings = Settings<GameSettings>("Game"))
    {
        gameSettings->Level = StringUtils::CopyWithArena(info.level);
        gameSettings->MaxSpectatorCount = kDefaultMaxSpectatorCount;
        gameSettings->DefaultLayerInclusion = StringUtils::CopyWithArena("GameMode=" + info.mode);
    }

    if (ServerSettings* serverSettings = Settings<ServerSettings>("Server"))
    {
        serverSettings->ServerName = StringUtils::CopyWithArena(info.name);
        serverSettings->ServerPassword = StringUtils::CopyWithArena(info.password);
    }
}

void Server::Start(const ServerCreationInfo& info, bool changeState)
{
    ServerCreationInfo normalizedInfo = info;
    normalizedInfo.port = NormalizeServerPort(info.port, m_onlineMode);
    KYBER_LOG(Info, "LAN_STAGE[server.start.request] onlineMode=" << m_onlineMode << " changeState=" << changeState << " requestedPort="
                                                                  << info.port << " normalizedPort=" << normalizedInfo.port
                                                                  << " level=" << normalizedInfo.level << " mode=" << normalizedInfo.mode);

    EnableGameHooks();

    ApplyRuntimeSettings(normalizedInfo);

    m_creationInfo = normalizedInfo;
    m_heartbeatTimer = 0.f;
    if (!m_onlineMode && m_lanDiscovery)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.discovery.start_decision] action=start reason=offline_lan");
        if (!m_lanDiscovery->Start())
        {
            KYBER_LOG(Error, "LAN_STAGE[server.start.failed] reason=discovery_bind_failed port="
                                 << LanDiscoveryProtocol::DiscoveryPort);
            m_creationInfo.reset();
            return;
        }
    }
    else if (m_onlineMode && m_lanDiscovery)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.discovery.start_decision] action=stop reason=online_mode");
        m_lanDiscovery->Stop();
    }

    if (!m_onlineMode)
    {
        if (!m_serverId.empty())
        {
            KYBER_LOG(Info, "[Server] Starting in offline/LAN mode, clearing previous online registration");
        }

        m_serverId.clear();
        g_program->GetAPI()->GetServerManagement()->Disconnect();
        KYBER_LOG(Info, "LAN_STAGE[server.registration.skip] reason=offline_lan");
    }

    if (m_onlineMode)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.registration.dispatch] onlineMode=" << m_onlineMode << " force=1");
        m_serverId.clear();
        g_program->m_server->Register(true);
    }

    if (m_onlineMode && m_serverId.empty())
    {
        KYBER_LOG(Error, "LAN_STAGE[server.registration.result] id_empty=1 action=abort_online_start");
        KYBER_LOG(Error, "[Server] Online registration failed; refusing to start an unauthenticated direct server");
        return;
    }
    else if (!m_serverId.empty())
    {
        KYBER_LOG(Info, "LAN_STAGE[server.registration.result] id=" << m_serverId);
    }
    else
    {
        KYBER_LOG(Info, "LAN_STAGE[server.registration.result] skipped_offline=1");
    }

    m_socketSpawnInfo = SocketSpawnInfo(false, "", m_serverId, "");
    KYBER_LOG(Info, "LAN_STAGE[server.socket_info] serverName=" << m_serverId << " onlineMode=" << m_onlineMode);

    if (m_runningHosted)
    {
        m_restarting = true;
        KYBER_LOG(Info, "LAN_STAGE[server.start.restart] restarting=1");
    }

    if (changeState)
    {
        // Force
        m_levelLoaded = true;
        LoadNextLevel(normalizedInfo.level.c_str(), normalizedInfo.mode.c_str());
        // g_program->ChangeClientState(ClientState_Startup);
    }

    m_hooksRemoved = false;
    m_runningHosted = true;
    KYBER_LOG(Info, "LAN_STAGE[server.start.running] runningHosted=1 onlineMode=" << m_onlineMode << " port=" << normalizedInfo.port);
}

void Server::KickPlayer(ServerPlayer* player, const char* reason)
{
    if (player == nullptr)
    {
        return;
    }

    auto* context = GetServerGameContext();
    if (!context || !context->serverPeer || !m_levelLoaded) return;
    const std::string playerName = player->m_name ? player->m_name : "";
    const uint64_t playerId = player->m_onlineId.m_nativeData;
    ServerConnection* serverConnection = context->serverPeer->GetConnectionForPlayer(player);
    if (serverConnection == nullptr)
    {
        KYBER_LOG(Error, "Failed to kick " << playerName << " (" << playerId << "): no server connection");
        return;
    }

    serverConnection->SafeDisconnect(reason, SecureReason_KickedByAdmin);

    SendConsoleMessage(
        "Kicked " + playerName + " (" + std::to_string(playerId) + ") from the server");
}

void Server::LoadNextLevel(
    const char* level, const char* mode, const char* startPoint, const char* initialSubLevel, bool updateServerBrowser)
{
    LevelSetup levelSetup;
    InitLevelSetup(&levelSetup, level, mode, startPoint, initialSubLevel);
    ServerLoadLevelMessage_post(&levelSetup, true, true);

    if (!updateServerBrowser || m_serverId.empty())
    {
        return;
    }

    g_program->GetAPI()->GetServerBrowser()->UpdateServerLevelSetup(m_serverId, level, mode);
}

void Server::OnLevelLoaded()
{
    m_levelLoaded = true;
    MutexGuard<LoadLevelRequest> requestGuard = m_latestLoadLevelRequest.Lock();

    if (!requestGuard->level.empty())
    {
        LoadNextLevel(requestGuard->level.c_str(), requestGuard->mode.c_str());

        requestGuard->level = "";
        requestGuard->mode = "";
    }

    if (!m_levelLoaded || !IsRunning()) return;
    SetRoomReady(true);
    if (m_creationInfo && !m_creationInfo->loadCommands.empty())
    {
        std::vector<std::string> commands;
        commands.swap(m_creationInfo->loadCommands);
        for (const auto& command : commands)
        {
            g_program->m_console->EnqueueCommand(command.c_str());
        }
    }
    KyberSettings* kyberSettings = Settings<KyberSettings>("Kyber");
    if (kyberSettings && kyberSettings->EnableShuffleTeams)
    {
        g_program->m_console->EnqueueCommand("Kyber.ShuffleTeams");
    }
}

const uint32_t kServerTeamAdminMarker = 19472;

bool ServerSendChatMessageHk(ChatChannel channel, const char* message, const ServerPlayer* player)
{
    static const auto trampoline = HookManager::Call(ServerSendChatMessageHk);
    if (message == nullptr || player == nullptr)
    {
        // uh oh?
        return false;
    }

    if (channel == ChatChannel_Admin && player->m_teamId != kServerTeamAdminMarker)
    {
        KYBER_LOG(Warning, "[Server] Player '" << player->m_name << "' (id: " << player->m_onlineId.m_nativeData
                                               << ") attempted to send admin chat message: " << message);
        return false;
    }

    auto* server = g_program->m_server;
    if (g_program->m_isDedicatedServer && !server->m_onlineMode && server->m_playerManager != nullptr &&
        channel != ChatChannel_Admin && message[0] == '!' && localModeration.IsModerator(player))
    {
        // Never forward player chat to the console. Only support these two operations.
        std::string command(message);
        const bool kick = command.rfind("!kick ", 0) == 0;
        if (kick || command.rfind("!swap ", 0) == 0)
        {
            const auto name = command.substr(6);
            ServerPlayer* target = nullptr;
            for (auto* candidate : server->m_playerManager->m_players)
            {
                if (candidate && !candidate->IsAIPlayer() && candidate->m_name && name == candidate->m_name)
                {
                    if (target != nullptr)
                    {
                        return false;
                    }
                    target = candidate;
                }
            }
            if (target && !localModeration.IsModerator(target))
            {
                if (kick)
                {
                    roomControl.commands.Submit({ "kyber.kickplayerbyid",
                        std::to_string(target->m_onlineId.m_nativeData) + " Kicked by room moderator", "", localModeration.Observe(target).id });
                }
                else
                {
                    roomControl.teams.Submit({ TeamAction::ById, target->m_onlineId.m_nativeData,
                        3 - target->m_teamId, localModeration.Observe(target).id });
                }
            }
            return false;
        }
    }

    if (g_program->m_scriptManager != nullptr && channel != ChatChannel_Admin)
    {
        g_program->m_scriptManager->GetEventManager().Fire("ServerPlayer:SendMessage", const_cast<ServerPlayer*>(player), message);
        if (g_program->m_scriptManager->GetEventManager().IsEventCancelled())
        {
            KYBER_LOG(Debug, "Lua event ServerPlayer:SendMessage cancelled");
            return false;
        }
    }

    return trampoline(channel, message, player);
}

void Server::BroadcastMessage(const std::string& message, const std::string& username, ChatChannel channel)
{
    char* dummyName = StringUtils::CopyWithArena(username, FB_SERVER_ARENA);

    ServerPlayer dummyPlayer{};
    dummyPlayer.m_name = dummyName;
    dummyPlayer.m_teamId = kServerTeamAdminMarker;
    Server_sendChatMessage(channel, message.c_str(), &dummyPlayer);

    FB_SERVER_ARENA->free(dummyName);
}

void Server::SetDedicatedCreationInfo(const ServerCreationInfo& info)
{
    if (!g_program->m_isDedicatedServer)
    {
        return;
    }

    ServerCreationInfo normalizedInfo = info;
    normalizedInfo.port = NormalizeServerPort(info.port, m_onlineMode);
    m_creationInfo = normalizedInfo;
    KYBER_LOG(Info, "LAN_STAGE[server.dedicated.creation_info] onlineMode=" << m_onlineMode << " requestedPort=" << info.port
                                                                            << " normalizedPort=" << normalizedInfo.port);
}

__int64 ServerCtorHk(void* inst, ServerSpawnInfo& info, SocketManager* socketManager)
{
    static const auto trampoline = HookManager::Call(ServerCtorHk);

    if (g_program->m_server->m_hooksRemoved)
    {
        return trampoline(inst, info, socketManager);
    }

    // Hosted LAN/offline sessions should still bind to a network-reachable address.
    // isLocalHost affects the engine's socket binding behavior, not just presence.
    info.isLocalHost = false;
    KYBER_LOG(Info, "LAN_STAGE[server.ctor.bind_mode] isLocalHost=0 dedicated=" << g_program->m_isDedicatedServer
                                                                                << " onlineMode=" << g_program->m_server->m_onlineMode);

    if (g_program->m_isDedicatedServer)
    {
        ServerSettings* serverSettings = Settings<ServerSettings>("Server");
        serverSettings->ThreadingEnable = false;
        //  g_program->InitializeConsole();
    }

    SetRoomReady(false);
    localModeration.Clear();
    g_program->m_server->m_playerManager = info.playerManager;
    g_program->m_server->m_serverInstance = inst;
    KYBER_LOG(Info, "[Server] Constructing a " << info.tickFrequency << "hz server " << info.levelSetup.Name);
    KYBER_LOG(Info, "LAN_STAGE[server.ctor] tick=" << info.tickFrequency << " level=" << info.levelSetup.Name << " port=" << info.serverPort
                                                   << " hooked=" << !g_program->m_server->m_hooksRemoved);

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->GetEventManager().Fire("Server:Init");
    }

    return trampoline(inst, info, socketManager);
}

__int64 ServerStartHk(__int64 inst, ServerSpawnInfo& info, __int64 spawnOverrides, SocketManager* socketManager)
{
    static const auto trampoline = HookManager::Call(ServerStartHk);
    Server* server = g_program->m_server;

    KYBER_LOG(Info, "[Server] Starting server " << info.levelSetup.Name << " (Hooked: " << !server->m_hooksRemoved << ")");
    KYBER_LOG(Info, "LAN_STAGE[server.hook.start] level=" << info.levelSetup.Name << " requestedPort=" << info.serverPort << " onlineMode="
                                                          << server->m_onlineMode << " hooked=" << !server->m_hooksRemoved);

    if (server->m_hooksRemoved)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.hook.start.skip] reason=hooks_removed");
        return trampoline(inst, info, spawnOverrides, socketManager);
    }

    if (!g_program->m_isDedicatedServer && server->m_socketManager != nullptr)
    {
        socketManager = server->m_socketManager;
        socketManager->m_info = server->m_socketSpawnInfo;
        KYBER_LOG(Info, "[Server] Server is using custom socket manager");
        KYBER_LOG(Info, "LAN_STAGE[server.hook.socket_manager] custom=1 serverName=" << server->m_socketSpawnInfo.serverName
                                                                                     << " proxied=" << server->m_socketSpawnInfo.isProxied);
    }

    if (server->m_creationInfo)
    {
        info.serverPort = NormalizeServerPort(server->m_creationInfo->port, server->m_onlineMode);
        KYBER_LOG(Info, "LAN_STAGE[server.hook.port.apply] port=" << info.serverPort << " onlineMode=" << server->m_onlineMode);
    }

    __int64 result = trampoline(inst, info, spawnOverrides, socketManager);

    if (server->m_runningHosted && !server->m_hooksRemoved)
    {
        server->m_hooksRemoved = true;
        server->DisableGameHooks();
    }

    KYBER_LOG(Info, "[Server] Server started");
    KYBER_LOG(Info, "LAN_STAGE[server.hook.started] port=" << info.serverPort << " onlineMode=" << server->m_onlineMode);

    return result;
}

__int64 SettingsManagerApplyHk(__int64 inst, __int64* a2, char* script, BYTE* a4)
{
    static const auto trampoline = HookManager::Call(SettingsManagerApplyHk);
    __int64 result = trampoline(inst, a2, script, a4);

    Settings<MeshStreamingSettings>("MeshStreaming")->PoolSize = 999999;

    // Setting designed for bot balancer to ensure that AutoBalanceTeamsOnNeutral is never true.
    KyberSettings* kyberSettings = Settings<KyberSettings>("Kyber");
    if (kyberSettings != nullptr)
    {
        bool enableTeamBalancing = !kyberSettings->DisableTeamBalancing;
        Settings<WSGameSettings>("Whiteshark")->AutoBalanceTeamsOnNeutral = enableTeamBalancing;
    }

    GameRenderSettings* renderSettings = Settings<GameRenderSettings>("Render");
    renderSettings->Dx11Enable = true;
    renderSettings->DLISPEnable = false;
    renderSettings->Dx12UseProfileOptionEnable = false;
    renderSettings->Dx12Enable = false;
    renderSettings->DxrEnable = 0;
    renderSettings->DynamicResolutionScaleTargetTime = -1; // other dx12 stuff
    renderSettings->DynamicResolutionMaxStepCount = 0;
    renderSettings->HdrLiveGradingOverlayOpacity = 0.f;
    renderSettings->HdrOutputPreferCs = false;
    renderSettings->DrawHdrCalibrationScreen = false;

    GlobalPostProcessSettings* postProcessSettings = Settings<GlobalPostProcessSettings>("PostProcess");
    if (postProcessSettings)
    {
        postProcessSettings->ScreenSpaceRaytraceQuality = 4;
        postProcessSettings->ScreenSpaceRaytraceFullresEnable = true;
        postProcessSettings->SpriteDofHalfResolutionEnable = false;
    }

    BaseDisplaySettings* renderDeviceSettings = Settings<BaseDisplaySettings>("RenderDevice");
    if (renderDeviceSettings)
    {
        renderDeviceSettings->DisplayDynamicRange = 0; // DisplayDynamicRange_SDR
    }

    return result;
}

static std::atomic_bool playerListChanged{ false };

void ServerPlayerSetTeamIdHk(ServerPlayer* inst, int teamId)
{
    static const auto trampoline = HookManager::Call(ServerPlayerSetTeamIdHk);
    trampoline(inst, teamId);

    // During a switch the old player and the roster may already be invalid.
    playerListChanged.store(true, std::memory_order_relaxed);
}

void PresenceBackendManagerAddBackendHk(void* inst, TypeObject* backend)
{
    static const auto trampoline = HookManager::Call(PresenceBackendManagerAddBackendHk);
    if (backend == nullptr)
    {
        KYBER_LOG(Debug, "[Presence] Registering null backend");
        return;
    }

    KYBER_LOG(Debug, "[Presence] Registering backend " << backend->getType()->getName());
    KYBER_LOG(Debug, "LAN_STAGE[presence.backend.add] type=" << backend->getType()->getName());
    trampoline(inst, backend);
}

void LoadSomethingHk(void* a1, __int64 a2, __int64 a3, __int64 a4, __int64 a5, __int64 a6, void(__fastcall*** a7)(__int64), __int64 a8,
    __int64 a9, __int64 a10, char a11)
{
    static const auto trampoline = HookManager::Call(LoadSomethingHk);
    return trampoline(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, false);
}

void* CreatePresenceBackendHk(__int64* a1, __int64 a2, int backend, __int64 a4, __int64 a5)
{
    static const auto trampoline = HookManager::Call(CreatePresenceBackendHk);
    KYBER_LOG(Trace, "[Presence] Creating presence with backend 0x" << std::hex << backend);

    // The game crashes without this, presumably trying to use a
    // Blaze presence backend for dedicated servers or something
    // which has been cooked out
    if (g_program->m_isDedicatedServer || ShouldUseLocalNetworkPresence())
    {
        backend = 0xB8566ABC; // OnlineBackend_Local
        // backend = 0xDEBD4193; // OnlineBackend_Peer
        KYBER_LOG(Info, "LAN_STAGE[presence.backend.override] backend=OnlineBackend_Local dedicated="
                            << g_program->m_isDedicatedServer << " onlineMode=" << g_program->m_server->m_onlineMode << " runningHosted="
                            << g_program->m_server->m_runningHosted << " currentServerId=" << g_program->m_client->m_currentServerId
                            << " targetIp=" << g_program->m_client->m_serverIp);
    }

    // NetObjectSystemSettings* netObjectSettings = Settings<NetObjectSystemSettings>("NetObjectSystem");
    // netObjectSettings->DeltaCompressionSettings.IsEnabled = false;

    return trampoline(a1, a2, backend, a4, a5);
}

SocketManager* GetSocketManagerHk(void* inst)
{
    g_program->m_server->m_socketManager->m_info = g_program->m_server->m_socketSpawnInfo;
    return g_program->m_server->m_socketManager;
}

bool MessageStreamAddMessageHk(void* inst, TypeObject* message)
{
    static const auto trampoline = HookManager::Call(MessageStreamAddMessageHk);
    KYBER_LOG(Debug, "[Engine] Sending message: " << message->getType()->getName());
    return trampoline(inst, message);
}

static bool IsTeamPlayer(ServerPlayer* player)
{
    return player && !player->IsAIPlayer() && !player->IsSpectator() &&
           (player->m_teamId == 1 || player->m_teamId == 2);
}

static bool IsPlayerSpawned(ServerPlayer* player)
{
    if (!player) return false;
    ServerGamePlayerExtent* extent = player->GetServerGamePlayerExtent();
    if (!extent) return false;
    return extent->IsInVehicle() || extent->GetVehicle() != nullptr || extent->GetCharacter() != nullptr;
}

static void DespawnPlayerForTeamSwitch(ServerPlayer* player)
{
    if (!player) return;
    ServerGamePlayerExtent* extent = player->GetServerGamePlayerExtent();
    if (!extent) return;
    if (extent->IsInVehicle() || extent->GetVehicle() != nullptr)
    {
        extent->LeaveVehicle(true, false);
    }
    if (ServerCharacterEntity* character = player->GetCharacterEntity())
    {
        if (HealthComponent* health = character->GetHealthComponent())
        {
            if (health->GetHealth() > 0.0f)
            {
                health->SetHealth(0.0f);
            }
        }
    }
}

static void ProcessTeamChanges(Server* server)
{
    const auto ready = [server] {
        return server->IsRunning() && server->m_levelLoaded && server->m_serverInstance && server->m_playerManager;
    };
    if (!ready()) return;

    auto resolveTarget = [&](const TeamMember& member) -> ServerPlayer* {
        if (!ready()) return nullptr;
        ServerPlayer* target = nullptr;
        for (auto* player : server->m_playerManager->m_players)
        {
            if (!IsTeamPlayer(player) || player->m_onlineId.m_nativeData != member.id) continue;
            if (target || player->m_teamId != member.team || localModeration.Observe(player).id != member.session) return nullptr;
            target = player;
        }
        return target;
    };

    roomControl.teams.ProcessSafe([&] {
        std::vector<TeamMember> members;
        const auto& players = server->m_playerManager->m_players;
        for (size_t index = 0; index < players.size(); ++index)
        {
            auto* player = players[index];
            if (!IsTeamPlayer(player)) continue;
            members.push_back({ player->m_onlineId.m_nativeData, player->m_teamId,
                localModeration.Observe(player).id, index, player->m_name ? player->m_name : "",
                IsPlayerSpawned(player) });
        }
        return members;
    }, [&](const TeamMember& member) {
        ServerPlayer* target = resolveTarget(member);
        if (!target || !IsPlayerSpawned(target)) return;
        KYBER_LOG(Info, "[Teams] Despawning session " << member.session << " before switching from " << member.team);
        DespawnPlayerForTeamSwitch(target);
    }, [&](const TeamMember& member, int team) {
        // Resolve again after every switch: SetTeam can reorder or remove players.
        ServerPlayer* target = resolveTarget(member);
        if (!target || IsPlayerSpawned(target)) return;
        KYBER_LOG(Info, "[Teams] Switching session " << member.session << " from " << member.team << " to " << team);
        target->SetTeam(team);
    });
}

static void ExecuteRoomCommand(Server* server, const RoomCommand& command)
{
    const auto& name = command.name;
    std::string_view args = command.args;
    const auto first = RoomCommand::Token(args);
    KYBER_LOG(Info, "[Room] Processing " << name);
    if (name == "kyber.localmoderator")
    {
        uint32_t session = 0;
        std::from_chars(first.data(), first.data() + first.size(), session);
        if (g_program->m_isDedicatedServer && !server->m_onlineMode)
            localModeration.SetModerator(session, args == "1");
    }
    else if (name == "kyber.kickplayerbyid" || name == "kyber.banplayerbyid")
    {
        uint64_t id = 0;
        std::from_chars(first.data(), first.data() + first.size(), id);
        auto* player = server->m_playerManager->GetPlayerOrSpectator(id);
        if (!player || (command.targetSession && (localModeration.Observe(player).id != command.targetSession ||
            localModeration.IsModerator(player)))) return;
        const std::string reason = args.empty() ? (name == "kyber.banplayerbyid" ? "Banned by host" : "Kicked by host") : std::string(args);
        server->KickPlayer(player, reason.c_str());
    }
    else if (name == "kyber.broadcast")
        server->BroadcastMessage(command.args, "ADMIN", ChatChannel_Admin);
    else if (name == "kyber.restart")
        Server_setCompleted();
    else if (name == "kyber.loadlevel")
        server->LoadNextLevel(std::string(first).c_str(), std::string(args).c_str());
    else if (name == "kyber.addlevel")
        server->m_mapRotation.AddEntry(std::string(first), std::string(args));
    else
    {
        // Native settings and level-provided triggers are owned by Frostbite.
        std::string text;
        if ((name == "autoplayers.forcefillgameplaybotsteam1" || name == "autoplayers.forcefillgameplaybotsteam2") && !first.empty())
        {
            uint64_t requested = 0;
            const auto parsed = std::from_chars(first.data(), first.data() + first.size(), requested);
            if (parsed.ec == std::errc{} && parsed.ptr == first.data() + first.size())
            {
                uint64_t maxPerTeam = 32;
                if (server->m_creationInfo && server->m_creationInfo->maxPlayers > 0)
                {
                    maxPerTeam = std::min<uint64_t>(32, static_cast<uint64_t>((server->m_creationInfo->maxPlayers + 1) / 2));
                }
                const uint64_t clamped = std::min(requested, maxPerTeam);
                if (clamped != requested)
                {
                    KYBER_LOG(Warning, "[Room] Clamping " << command.originalName << " from " << requested << " to " << clamped
                                                          << " for maxPlayers=" << (server->m_creationInfo ? server->m_creationInfo->maxPlayers : 0));
                }
                text = command.originalName + " " + std::to_string(clamped);
            }
        }
        if (text.empty())
        {
            text = command.args.empty() ? command.originalName : command.originalName + " " + command.args;
        }
        g_program->m_console->EnqueueCommand(text.c_str());
    }
}

void ServerUpdatePassPreFrameHk(void* inst, const UpdateParameters& params)
{
    static const auto trampoline = HookManager::Call(ServerUpdatePassPreFrameHk);

    if (g_program->m_entityManager != nullptr)
    {
        g_program->m_entityManager->UpdateEntities(Realm_Server, params);
    }

    auto* server = g_program->m_server;
    if (playerListChanged.exchange(false, std::memory_order_relaxed) && server->m_onlineMode && server->m_levelLoaded)
    {
        g_program->GetAPI()->GetServerManagement()->SendPlayerList();
    }
    if (server->IsRunning() && server->m_levelLoaded && server->m_serverInstance && server->m_playerManager)
        roomControl.commands.Process([server](const RoomCommand& command) { ExecuteRoomCommand(server, command); });
    if (g_program->m_isDedicatedServer)
    {
        CommonInterfaceService::PublishDedicatedState();
    }
    g_program->m_server->Heartbeat(params);
    g_threadExecutor->Process(GameThread_Server);
    g_program->m_server->m_eventManager->ProcessEventQueue();

    if (g_program->m_server->IsRunning())
    {
        g_program->GetAPI()->Update();
    }

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->GetEventManager().Fire("Server:UpdatePre", params.simulationDeltaTime.toSecondsAsFloat());
    }

    GenericUpdateManager::Get().Call(UpdateType_Server_PreFrame, params);
    trampoline(inst, params);
    if (g_program->m_server == server) ProcessTeamChanges(server);
    TickMinecraftNativeVisualServer();
    TickMinecraftNativeCombatServer();
}

// Only for in-proc servers.
__int64 ServerLevelUpdateLoadHk(void* inst, __int64 loadInfo)
{
    static const auto trampoline = HookManager::Call(ServerLevelUpdateLoadHk);
    __int64 result = trampoline(inst, loadInfo);

    uint32_t loadState = *reinterpret_cast<uint32_t*>(loadInfo + 0x6E8);
    if (loadState == 7 && g_program->m_server->m_creationInfo) // ServerLoadState_Done
    {
        if (g_program->m_server->m_runningHosted)
        {
            g_program->m_server->OnLevelLoaded();
        }
    }

    return result;
}

bool ServerConnectionOnCreatePlayerMessageHk(ServerConnection* inst, NetworkCreatePlayerMessage* message)
{
    static const auto trampoline = HookManager::Call(ServerConnectionOnCreatePlayerMessageHk);
    if (!g_program->m_server->m_runningHosted && !g_program->m_isDedicatedServer)
    {
        KYBER_LOG(Debug, "LAN_STAGE[server.player_join.pass_through] reason=not_hosted_or_dedicated");
        return trampoline(inst, message);
    }

    if (!inst || !message || !message->playerName) return false;
    if (!g_program->m_server->m_onlineMode)
    {
        KYBER_LOG(Info, "[Server] " << message->playerName << " joined (Spectator: " << message->isSpectator << ")");
        KYBER_LOG(Info, "LAN_STAGE[server.player_join.offline] name=" << message->playerName << " spectator=" << message->isSpectator);
        return trampoline(inst, message);
    }

    // TODO: Read KyberAuthentication join token's payload to print the userId of the player joining
    KYBER_LOG(Info, "[Server] Got player join request (Spectator: " << message->isSpectator << ")");
    KYBER_LOG(Info, "LAN_STAGE[server.player_join.online] tokenPrefixPresent="
                        << (std::string(message->playerName).rfind("KyberAuthentication:", 0) == 0) << " spectator=" << message->isSpectator
                        << " serverId=" << g_program->m_server->m_serverId);

    std::string playerName = message->playerName;
    std::string prefix = "KyberAuthentication:";

    if (playerName.rfind(prefix, 0) != 0)
    {
        KYBER_LOG(Info, "[Server] Kicking " << playerName.c_str() << " as they aren't authenticated");
        KYBER_LOG(Warning, "LAN_STAGE[server.player_join.reject] reason=missing_auth_prefix");
        inst->SafeDisconnect("KYBER failed to authenticate your connection.\n\nPlease visit discord.gg/kyber for support.");
        return false;
    }

    std::string authToken = playerName.substr(prefix.size());
    NetworkCreatePlayerMessage* copiedMessage = MemoryUtils::Copy(FB_SERVER_ARENA, message, 0x68);

    g_program->GetAPI()->GetClientServer()->ConsumeJoinToken(g_program->m_server->m_serverId, authToken,
        [inst, copiedMessage](std::optional<const ConsumeJoinTokenResponse*> response) {
            auto* server = g_program->m_server;
            auto* context = server ? server->GetServerGameContext() : nullptr;
            auto* peer = context ? context->serverPeer : nullptr;
            if (!peer || !server->m_playerManager ||
                eastl::find(peer->m_connections.begin(), peer->m_connections.end(), inst) == peer->m_connections.end())
            {
                FB_SERVER_ARENA->free(copiedMessage);
                return;
            }

            uint64_t userId = 0;
            const std::string id = response ? (*response)->id() : "";
            const auto parsed = std::from_chars(id.data(), id.data() + id.size(), userId);
            if (parsed.ec != std::errc{} || parsed.ptr != id.data() + id.size() || userId == 0)
            {
                FB_SERVER_ARENA->free(copiedMessage);
                KYBER_LOG(Warning, "LAN_STAGE[server.player_join.reject] reason=invalid_join_token");
                inst->SafeDisconnect("KYBER failed to authenticate your connection.\n\nPlease visit discord.gg/kyber for support.");
                return;
            }

            copiedMessage->playerName = (char*)StringUtils::CopyWithArena((*response)->name(), FB_SERVER_ARENA);
            KYBER_LOG(Info, "[Server] Join token processed, letting user join as '" << copiedMessage->playerName << "'");
            KYBER_LOG(Info, "LAN_STAGE[server.player_join.accept] userId=" << (*response)->id() << " name=" << copiedMessage->playerName);

            // we cant inherit this trampoline due to it being static so we have to make a new one
            static const auto trampoline = HookManager::Call(ServerConnectionOnCreatePlayerMessageHk);
            trampoline(inst, copiedMessage);

            ServerPlayer* player = g_program->m_server->m_playerManager->GetPlayerOrSpectator(copiedMessage->playerName);
            if (player != nullptr)
            {
                player->m_onlineId.m_nativeData = userId;
                strncpy_s(player->m_onlineId.m_id, copiedMessage->playerName, _TRUNCATE);

                if (g_program->m_scriptManager != nullptr)
                {
                    g_program->m_scriptManager->GetEventManager().Fire("ServerPlayer:Joined", player);
                }

                g_program->GetAPI()->GetServerManagement()->SendPlayerList();
                g_program->m_server->SendConsoleMessage(StringUtils::Format("%s (%llu) joined the server", player->m_name, userId));
            }

            FB_SERVER_ARENA->free(copiedMessage->playerName);
            FB_SERVER_ARENA->free(copiedMessage);
        });

    return true;
}

void Server::Heartbeat(const UpdateParameters& params)
{
    if (!IsRunning())
    {
        m_heartbeatTimer = 0.f;
        return;
    }

    if (!m_onlineMode && m_lanDiscovery)
    {
        m_lanDiscovery->Poll(*this);
    }

    if (!m_onlineMode)
    {
        m_heartbeatTimer = 0.f;
        return;
    }

    // Time between heartbeats
    const float kIntervalSeconds = 10;

    float deltaTime = params.simulationDeltaTime.toSecondsAsFloat();
    m_heartbeatTimer += deltaTime;

    if (m_heartbeatTimer < kIntervalSeconds)
    {
        return;
    }

    m_heartbeatTimer = 0.f;

    // TODO: Remove and fix SendPlayerList on disconnect
    g_program->GetAPI()->GetServerManagement()->SendPlayerList();

    g_program->GetAPI()->GetServerManagement()->SendKeepAlive();
}

void Server::Register(bool force)
{
    if (!force && (!IsRunning() || !m_creationInfo))
    {
        KYBER_LOG(Debug, "LAN_STAGE[server.registration.skip] reason=not_running_or_missing_creation force="
                             << force << " running=" << IsRunning() << " hasCreation=" << m_creationInfo.has_value());
        return;
    }

    if (!m_onlineMode)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.registration.skip] reason=offline_lan");
        return;
    }

    KYBER_LOG(Info, "[Server] Attempting to register server");
    KYBER_LOG(Info, "LAN_STAGE[server.registration.start] force=" << force << " port=" << (m_creationInfo ? m_creationInfo->port : 0)
                                                                  << " name=" << (m_creationInfo ? m_creationInfo->name : ""));

    std::optional<std::string> response = g_program->GetAPI()->GetServerBrowser()->RegisterServer(m_creationInfo.value());
    if (!response)
    {
        KYBER_LOG(Error, "[Server] Failed to register server! Connecting to dummy for automatic reconnection.");
        KYBER_LOG(Error, "LAN_STAGE[server.registration.failed] action=connect_dummy");
        // Connect to server management with a dummy server id so automatic reconnection occurs.
        g_program->GetAPI()->GetServerManagement()->Connect("DUMMY");
        return;
    }

    m_onlineMode = true;

    m_serverId = response.value();
    KYBER_LOG(Info, "[Server] Registered server successfully, id: " << m_serverId);
    KYBER_LOG(Info, "LAN_STAGE[server.registration.ok] id=" << m_serverId);

    g_program->GetAPI()->GetServerManagement()->Connect(m_serverId);
    KYBER_LOG(Info, "LAN_STAGE[server.management.connect] id=" << m_serverId);
}

void Server::OnEvent(const Event& event)
{
    if (event.is<MainLoopInitStartServerEvent>())
    {
        const auto& e = event.as<MainLoopInitStartServerEvent>();
        m_creationInfo = e.info;
    }
}

void Server::OnSettingsRegistered() {}

HookTemplate clientServerHookOffsets[] = {
    { OFFSET_SERVER_CONSTRUCTOR, ServerCtorHk },
    { OFFSET_SERVER_START, ServerStartHk },
    { OFFSET_SERVERPLAYER_SETTEAMID, ServerPlayerSetTeamIdHk },
    { OFFSET_APPLY_SETTINGS, SettingsManagerApplyHk },
    { HOOK_OFFSET(0x1478F8440), PresenceBackendManagerAddBackendHk },
    { HOOK_OFFSET(0x1418D3380), CreatePresenceBackendHk },
    { HOOK_OFFSET(0x1418CA790), LoadSomethingHk },
    //{ HOOK_OFFSET(0x145FE09E0), ProtoHttpControlHk },
    //{ HOOK_OFFSET(0x145FE1920), ProtoHttpPostHk },
    //{ HOOK_OFFSET(0x145FE2990), ProtoHttpUpdateHk },
    //{ HOOK_OFFSET(0x145FEEA40), ProtoSSLUpdateRecvServerCertHk },
    { HOOK_OFFSET(0x140D4E1D0), MessageStreamAddMessageHk },
    { OFFSET_SERVERCONNECTION_ONCREATEPLAYERMESSAGE, ServerConnectionOnCreatePlayerMessageHk },
    { OFFSET_SERVER_UPDATEPASSPREFRAME, ServerUpdatePassPreFrameHk },
    { OFFSET_SERVERLEVEL_UPDATELOAD, ServerLevelUpdateLoadHk },
    { HOOK_OFFSET(0x140BCF350), ServerLoadLevelMessagePostHk },
    { HOOK_OFFSET(0x14193DA20), ServerSendChatMessageHk },
};

HookTemplate dedicatedServerHookOffsets[] = {
    { OFFSET_SERVER_CONSTRUCTOR, ServerCtorHk },
    { OFFSET_SERVERPLAYER_SETTEAMID, ServerPlayerSetTeamIdHk },
    { HOOK_OFFSET(0x1484213F0), GetSocketManagerHk },
    { HOOK_OFFSET(0x1478F8440), PresenceBackendManagerAddBackendHk },
    { HOOK_OFFSET(0x1418CA790), LoadSomethingHk },
    //{ OFFSET_SERVERCONNECTION_KICKPLAYER, ServerConnectionKickPlayerHk },
    { HOOK_OFFSET(0x140D4E1D0), MessageStreamAddMessageHk },
    { HOOK_OFFSET(0x1418D3380), CreatePresenceBackendHk },
    //{ OFFSET_APPLY_SETTINGS, SettingsManagerApplyHk },
    { OFFSET_SERVERCONNECTION_ONCREATEPLAYERMESSAGE, ServerConnectionOnCreatePlayerMessageHk },
    { OFFSET_SERVER_UPDATEPASSPREFRAME, ServerUpdatePassPreFrameHk },
    { HOOK_OFFSET(0x140BCF350), ServerLoadLevelMessagePostHk },
    { HOOK_OFFSET(0x14193DA20), ServerSendChatMessageHk },
};

void Server::InitializeGameHooks()
{
    if (g_program->m_isDedicatedServer)
    {
        for (HookTemplate& hook : dedicatedServerHookOffsets)
        {
            HookManager::CreateHook(hook.offset, hook.hook);
        }
    }
    else
    {
        for (HookTemplate& hook : clientServerHookOffsets)
        {
            HookManager::CreateHook(hook.offset, hook.hook);
        }
    }

    Hook::ApplyQueuedActions();
    KYBER_LOG(Debug, "[Server] Initialized Server Hooks");
}

void Server::EnableGameHooks()
{
    m_hooksRemoved = false;
    return;

    HookManager::EnableHook(OFFSET_SERVER_CONSTRUCTOR);
    HookManager::EnableHook(OFFSET_SERVER_START);
    // HookManager::EnableHook(OFFSET_CLIENT_CONNECTTOADDRESS);
    // HookManager::EnableHook(OFFSET_APPLY_SETTINGS);
    Hook::ApplyQueuedActions();
}

void Server::DisableGameHooks()
{
    m_hooksRemoved = true;
    return;

    HookManager::DisableHook(OFFSET_SERVER_CONSTRUCTOR);
    HookManager::DisableHook(OFFSET_SERVER_START);
    // HookManager::DisableHook(OFFSET_CLIENT_CONNECTTOADDRESS);
    // HookManager::DisableHook(OFFSET_APPLY_SETTINGS);
    Hook::ApplyQueuedActions();
}

void Server::InitializeGamePatches()
{
    BYTE dataPatch[] = { 0xEB };
    MemoryUtils::Patch(HOOK_OFFSET(0x1454DCC9D), (void*)dataPatch, sizeof(dataPatch));

    if (g_program->m_isDedicatedServer)
    {
        MemoryUtils::Nop(HOOK_OFFSET(0x146860582), 3);
        MemoryUtils::Nop(HOOK_OFFSET(0x1418E3F3C), 16);
        MemoryUtils::Nop(HOOK_OFFSET(0x1453B2163), 3);

        BYTE ptch[] = { 0xE9, 0xEF, 0x00 };
        MemoryUtils::Patch(HOOK_OFFSET(0x14183D533), (void*)ptch, sizeof(ptch));
        MemoryUtils::Patch(HOOK_OFFSET(0x140249606), (void*)dataPatch, sizeof(dataPatch));
        return;
    }

    BYTE ptch[] = { 0xB9, 0x01, 0x00, 0x00, 0x00 };
    MemoryUtils::Patch((void*)OFFSET_SERVER_PATCH, (void*)ptch, sizeof(ptch));
    BYTE ptch2[] = { 0x90, 0x90 };
    MemoryUtils::Patch((void*)(OFFSET_SERVER_PATCH + 0x5), (void*)ptch2, sizeof(ptch2));
}

void Server::InitializeGameSettings()
{
    // WSGameSettings* wsSettings = Settings<WSGameSettings>("Whiteshark");
    // wsSettings->AutoBalanceTeamsOnNeutral = true;

    // AutoPlayerSettings* aiSettings = Settings<AutoPlayerSettings>("AutoPlayers");
    // aiSettings->AllowSuicide = false;
}

void Server::OnClientStartup()
{
    static bool firstStartup = true;
    if (!firstStartup)
    {
        return;
    }

    if (!m_creationInfo)
    {
        return;
    }

    firstStartup = false;
    Start(*m_creationInfo, false);
}

void Server::SendConsoleMessage(const std::string& message)
{
    if (!IsRunning() || !m_onlineMode) return;
    g_program->GetAPI()->GetServerManagement()->SendConsoleMessage(message);
}

void Server::Stop()
{
    KYBER_LOG(Info, "[Server] Stopping Kyber server...");
    KYBER_LOG(
        Info, "LAN_STAGE[server.stop] runningHosted=" << m_runningHosted << " onlineMode=" << m_onlineMode << " serverId=" << m_serverId);

    SetRoomReady(false);
    m_runningHosted = false;
    m_heartbeatTimer = 0.f;
    localModeration.Clear();
    m_playerManager = nullptr;
    m_serverInstance = nullptr;
    CommonInterfaceService::ClearDedicatedState();

    m_serverId.clear();
    g_program->GetAPI()->GetServerManagement()->Disconnect();
    m_onlineMode = IsOnlineMode();
    KYBER_LOG(Info, "LAN_STAGE[server.stop.reset_mode] onlineMode=" << m_onlineMode);
    if (m_lanDiscovery)
    {
        KYBER_LOG(Info, "LAN_STAGE[server.discovery.stop_decision] reason=server_stop");
        m_lanDiscovery->Stop();
    }

    if (m_socketManager == nullptr || m_socketManager->m_sockets.empty())
    {
        return;
    }

    UDPSocket* socket = m_socketManager->m_sockets.back();
    if (socket != nullptr && socket != m_natClient)
    {
        m_socketManager->Close(socket);
        socket->Close();
    }
}
} // namespace Kyber
