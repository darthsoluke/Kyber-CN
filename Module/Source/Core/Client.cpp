// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Core/Client.h>

#include <Core/Program.h>
#include <Hook/HookManager.h>
#include <Base/Log.h>
#include <Utilities/MemoryUtils.h>
#include <Utilities/PlatformUtils.h>
#include <SDK/TypeInfo.h>
#include <SDK/SDK.h>
#include <SDK/Funcs.h>

#include <optional>

namespace Kyber
{
namespace
{
// Keep proxy dispatch disabled until official and self-host proxy joins have E2E coverage.
constexpr bool kEnableProxiedConnect = false;
}

Client::Client()
    : m_joining(false)
    , m_spectator(false)
    , m_connected(false)
    , m_voipManager(nullptr)
    , m_socketManager(nullptr)
    , m_eventManager(new EventManager())
    , m_serverPort(25200)
    , m_hasPendingJoin(false)
    , m_pendingJoinSpectate(false)
    , m_pendingJoinProxied(false)
    , m_clientState(ClientState_None)
{
    m_eventManager->RegisterListener<MainLoopInitJoinServerEvent>(this);
}

Client::~Client()
{
    KYBER_LOG(Debug, "[Client] Destroying");
}

void Client::HandleClientServerJoin(NetworkCreatePlayerMessage* message)
{
    if (!m_joining && !m_connected && !g_program->m_server->m_runningHosted)
    {
        KYBER_LOG(Debug, "LAN_STAGE[client.auth.skip] reason=not_joining_or_hosted");
        return;
    }

    if (!g_program->m_server->m_onlineMode)
    {
        const auto name = PlatformUtils::GetEnv("KYBER_LAN_PLAYER_NAME", "");
        if (!name.empty() && name.size() < sizeof(OnlineId::m_id) && name.find_first_of("\r\n") == std::string::npos)
        {
            message->playerName = StringUtils::CopyWithArena(name);
        }
        message->isSpectator = m_spectator;
        KYBER_LOG(Info, "LAN_STAGE[client.auth.skip] reason=offline_lan_mode");
        return;
    }

    char* name = StringUtils::CopyWithArena("KyberAuthentication:" + m_joinToken);
    message->playerName = name;
    message->isSpectator = m_spectator;

    KYBER_LOG(Info, "[Client] Joining game with authentication");
    KYBER_LOG(Debug, "[Client] Joining game as '" << message->playerName << "'");

    AttemptJoinVoip();
}

void Client::AttemptJoinVoip()
{
    if (m_voipManager == nullptr || !m_voipManager->IsLoggedIn() ||
        g_program->m_server->m_socketSpawnInfo.serverName.empty() || m_voipManager->IsConnected())
    {
        return;
    }

    KYBER_LOG(Info, "[Client] Joining VoIP");
    g_program->GetAPI()->GetVoip()->JoinChannel(
        g_program->m_server->m_socketSpawnInfo.serverName, [&](std::optional<const VoipJoinChannelResponse*> response) {
            if (!response)
            {
                KYBER_LOG(Error, "[VoIP] Failed to retrieve vivox channel credentials. Proximity chat will not work!");
                return;
            }

            m_voipManager->AddSession((*response)->channel(), (*response)->accesstoken());
        });
}

static bool IsDirectServerId(const std::string& id)
{
    return id.rfind("lan:", 0) == 0 || id.rfind("direct:", 0) == 0;
}

void Client::QueueInitialJoin(
    const std::string& id,
    const std::string& ip,
    uint16_t port,
    const std::string& password,
    bool spectate,
    bool proxied)
{
    m_currentServerId = id;
    m_serverIp = ip;
    m_serverPort = port;
    m_serverPassword = password;
    m_pendingJoinSpectate = spectate;
    m_pendingJoinProxied = proxied;
    m_hasPendingJoin = true;
    KYBER_LOG(Info, "LAN_STAGE[client.initial_join.queued] id=" << id << " ip=" << ip << ":" << port
                                                                 << " passwordPresent=" << !password.empty()
                                                                 << " spectate=" << spectate << " proxied=" << proxied);
    KYBER_LOG(Info, "DIRECT_STAGE[client.initial_join.queued] id=" << id << " directId=" << IsDirectServerId(id)
                                                                    << " target=" << ip << ":" << port
                                                                    << " passwordPresent=" << !password.empty()
                                                                    << " spectate=" << spectate << " proxied=" << proxied);
}

void Client::ProcessPendingJoin()
{
    if (!m_hasPendingJoin)
    {
        KYBER_LOG(Debug, "LAN_STAGE[client.initial_join.none]");
        return;
    }

    m_hasPendingJoin = false;
    KYBER_LOG(Info, "LAN_STAGE[client.initial_join.process] id=" << m_currentServerId << " ip=" << m_serverIp << ":" << m_serverPort
                                                                  << " spectate=" << m_pendingJoinSpectate
                                                                  << " proxied=" << m_pendingJoinProxied);
    KYBER_LOG(Info, "DIRECT_STAGE[client.initial_join.process] id=" << m_currentServerId << " directId=" << IsDirectServerId(m_currentServerId)
                                                                     << " target=" << m_serverIp << ":" << m_serverPort
                                                                     << " passwordPresent=" << !m_serverPassword.empty()
                                                                     << " spectate=" << m_pendingJoinSpectate
                                                                     << " proxied=" << m_pendingJoinProxied);
    JoinServer(m_currentServerId, m_serverIp, m_serverPort, m_serverPassword, m_pendingJoinSpectate, m_pendingJoinProxied, false);
}

void Client::JoinServer(
    const std::string& id, std::string ip, uint16_t port, const std::string& password, bool spectate, bool proxied, bool changeState)
{
    const bool isDirectServerId = IsDirectServerId(id);
    KYBER_LOG(Info, "LAN_STAGE[client.join.classify] id=" << id << " isDirectId=" << isDirectServerId << " ip=" << ip << ":" << port
                                                           << " passwordPresent=" << !password.empty() << " spectate=" << spectate
                                                           << " proxied=" << proxied << " changeState=" << changeState);
    KYBER_LOG(Info, "DIRECT_STAGE[client.join.classify] id=" << id << " directId=" << isDirectServerId
                                                              << " initialTarget=" << ip << ":" << port
                                                              << " passwordPresent=" << !password.empty() << " spectate=" << spectate
                                                              << " proxied=" << proxied << " changeState=" << changeState);

    if (!id.empty() && !isDirectServerId)
    {
        KYBER_LOG(Info, "LAN_STAGE[client.join.official_lookup.start] id=" << id);
        KYBER_LOG(Info, "DIRECT_STAGE[client.join.official_lookup.start] id=" << id);
        auto server = g_program->GetAPI()->GetServerBrowser()->GetServer(id);
        if (!server)
        {
            KYBER_LOG(Error, "LAN_STAGE[client.join.official_lookup.failed] id=" << id);
            KYBER_LOG(Error, "DIRECT_STAGE[client.join.official_lookup.failed] id=" << id);
            return;
        }
        KYBER_LOG(Info, "LAN_STAGE[client.join.official_lookup.ok] id=" << id);
        KYBER_LOG(Info, "DIRECT_STAGE[client.join.official_lookup.ok] id=" << id);

        auto meta = server->meta();
        auto proxy_id_it = meta.find("pinned_proxy_id");
        if (proxy_id_it != meta.end())
        {
            auto proxies = g_program->GetAPI()->GetProxy()->GetList();
            for (const auto& proxy : proxies)
            {
                if (proxy.id() == proxy_id_it->second)
                {
                    ip = proxy.ip();
                    KYBER_LOG(Info, "LAN_STAGE[client.join.pinned_proxy] proxyId=" << proxy.id() << " ip=" << ip);
                    break;
                }
            }
        }
    }
    else
    {
        KYBER_LOG(Info, "LAN_STAGE[client.join.official_lookup.skip] reason=" << (isDirectServerId ? "direct_id" : "empty_id"));
        KYBER_LOG(Info, "DIRECT_STAGE[client.join.official_lookup.skip] reason=" << (isDirectServerId ? "direct_id" : "empty_id")
                                                                                  << " id=" << id);
    }

    ClientSettings* clientSettings = Settings<ClientSettings>("Client");
    clientSettings->ServerIp = StringUtils::CopyWithArena(ip);
    KYBER_LOG(Info, "LAN_STAGE[client.join.settings_applied] serverIp=" << ip << " serverPort=" << port);

    const std::string socketServerName = isDirectServerId ? "" : id;
    SocketSpawnInfo info(proxied, proxied ? ip : "", socketServerName, "");
    g_program->m_server->m_socketSpawnInfo = info;
    KYBER_LOG(Info, "LAN_STAGE[client.join.socket_info] serverName=" << socketServerName << " proxyAddress=" << (proxied ? ip : "")
                                                                      << " isProxied=" << proxied);
    m_currentServerId = id;
    m_serverIp = ip;
    m_serverPort = port;
    m_serverPassword = password;
    m_joining = true;
    m_spectator = spectate;

    KYBER_LOG(Info, "[Client] Joining server " << id << " at " << ip << ":" << port << " [Proxied: " << proxied
                                               << ", Spectate: " << spectate << ", ChangeState: " << changeState << "]");

    Settings<NetworkSettings>("Network")->ServerPort = port;
    KYBER_LOG(Info, "LAN_STAGE[client.join.final] id=" << id << " ip=" << ip << ":" << port << " isDirectId=" << isDirectServerId
                                                        << " onlineMode=" << g_program->m_server->m_onlineMode);
    KYBER_LOG(Info, "DIRECT_STAGE[client.join.final] id=" << id << " target=" << ip << ":" << port
                                                           << " directId=" << isDirectServerId
                                                           << " onlineMode=" << g_program->m_server->m_onlineMode
                                                           << " changeState=" << changeState);
    if (changeState)
    {
        KYBER_LOG(Info, "LAN_STAGE[client.join.change_state] target=Startup");
        ChangeClientState(ClientState_Startup);
    }
}

__int64 ClientCtorHk(__int64 inst, void* a2, __int64 a3)
{
    static const auto trampoline = HookManager::Call(ClientCtorHk);
    KYBER_LOG(Info, "[Client] Creating client");

    if (g_program->m_client->m_voipManager != nullptr)
    {
        g_program->m_client->m_voipManager->Init();
    }

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->LoadScripts(PluginRealm_Client);
    }

    return trampoline(inst, a2, a3);
}

__int64 ClientStateChangeHk(__int64 inst, ClientState currentClientState, ClientState lastClientState)
{
    static const auto trampoline = HookManager::Call(ClientStateChangeHk);
    g_program->m_client->m_clientState = currentClientState;
    KYBER_LOG(Info, "[Client] Client state changed to " << ClientStateToString(currentClientState));
    Server* server = g_program->m_server;
    if (!server)
    {
        return trampoline(inst, currentClientState, lastClientState);
    }

    if (currentClientState == ClientState_Startup)
    {
        static bool firstStartup = true;

        // g_program->m_console->UnregisterCommands();
        g_program->m_allowInteraction = false;

        if ((server->m_runningHosted || g_program->m_client->m_connected) && g_program->m_client->m_socketManager)
        {
            // g_program->m_clientSocketManager->CloseSockets();
            g_program->m_client->m_socketManager = nullptr;
        }

        if (g_program->m_client->m_connected)
        {
            KYBER_LOG(Info, "[Client] Leaving server");

            if (g_program->m_client->m_voipManager != nullptr)
            {
                g_program->m_client->m_voipManager->RemoveSession();
            }

            g_program->m_client->m_spectator = false;
        }

        g_program->m_client->m_connected = false;
        if (!g_program->m_client->m_joining)
        {
            g_program->m_client->m_currentServerId.clear();
            g_program->m_client->m_serverIp.clear();
            g_program->m_client->m_serverPort = 25200;
            g_program->m_client->m_serverPassword.clear();
        }

        if (server->m_runningHosted)
        {
            if (!server->m_restarting)
            {
                KYBER_LOG(Info, "[Server] Stopping server");
                server->Stop();

                if (g_program->m_client->m_voipManager != nullptr)
                {
                    g_program->m_client->m_voipManager->RemoveSession();
                }

                g_program->m_client->m_spectator = false;

                GameSettings* gameSettings = Settings<GameSettings>("Game");
                gameSettings->Level = const_cast<char*>(StringUtils::CopyWithArena("Levels/FrontEnd/FrontEnd"));
                gameSettings->DefaultLayerInclusion = const_cast<char*>(StringUtils::CopyWithArena(""));
            }
            else
            {
                server->m_restarting = false;
            }
        }
        else if (!g_program->m_client->m_joining && !firstStartup)
        {
            Settings<ClientSettings>("Client")->ServerIp = const_cast<char*>(StringUtils::CopyWithArena(""));
        }

        server->OnClientStartup();

        firstStartup = false;
    }
    else if (currentClientState == ClientState_ConnectToServer)
    {
        if (!g_program->m_client->m_serverIp.empty() && g_program->m_client->m_serverPort > 0)
        {
            if (ClientSettings* clientSettings = Settings<ClientSettings>("Client"))
            {
                clientSettings->ServerIp = StringUtils::CopyWithArena(g_program->m_client->m_serverIp);
            }

            if (NetworkSettings* networkSettings = Settings<NetworkSettings>("Network"))
            {
                networkSettings->ServerPort = g_program->m_client->m_serverPort;
            }

            KYBER_LOG(Info, "[Client] Re-applying join target " << g_program->m_client->m_serverIp << ":"
                                                                << g_program->m_client->m_serverPort);
            KYBER_LOG(Info, "LAN_STAGE[client.state.connect_target.reapply] ip=" << g_program->m_client->m_serverIp << ":"
                                                                                  << g_program->m_client->m_serverPort);
        }
    }
    else if (currentClientState == ClientState_Ingame)
    {
        if (server->m_runningHosted || g_program->m_client->m_connected)
        {
            g_program->GetAPI()->GetLauncherInterface()->OnServerJoined();
        }
        g_program->m_allowInteraction = true;
        if (server->m_runningHosted)
        {
            server->InitializeGameSettings();
        }
    }

    return trampoline(inst, currentClientState, lastClientState);
}

// TODO: Properly implement the EngineConnection type to not have this garbage
class EngineConnection2
{
public:
    char pad_0000[1544];   // 0x0000
    char* m_reasonText;    // 0x0608
    char pad_0610[24];     // 0x0610
    SecureReason m_reason; // 0x0628
};

void ClientConnectionOnDisconnectedHk(__int64 inst)
{
    static const auto trampoline = HookManager::Call(ClientConnectionOnDisconnectedHk);

    EngineConnection2* connBase = (EngineConnection2*)(inst - 0x10); // ClientConnection -> EngineConnection
    SecureReason reason = connBase->m_reason;
    char* reasonText = connBase->m_reasonText;

    if (reason == SecureReason_TimedOut)
    {
        reason = SecureReason_KickedViaFairFight;
        reasonText = StringUtils::CopyWithArena("Timed out.", FB_CLIENT_ARENA);
    }
    else if (reason == SecureReason_NoReply)
    {
        reason = SecureReason_KickedViaFairFight;
        reasonText = StringUtils::CopyWithArena("The server did not reply.", FB_CLIENT_ARENA);
    }
    else if (reason == SecureReason_KickedByAdmin)
    {
        reason = SecureReason_KickedViaFairFight;
        reasonText =
            StringUtils::CopyWithArena("You were kicked by a server admin.\n\nReason: " + std::string(reasonText), FB_CLIENT_ARENA);
    }

    KYBER_LOG(Info, "[Client] Disconnected from server: " << std::hex << reason << " " << reasonText);

    g_program->GetAPI()->GetLauncherInterface()->OnServerDisconnect();

    connBase->m_reason = reason;
    connBase->m_reasonText = reasonText;
    trampoline(inst);
}

void ClientConnectionSendMessageHk(void* inst, Message* message)
{
    static const auto trampoline = HookManager::Call(ClientConnectionSendMessageHk);
    if (message != nullptr && message->Is("NetworkCreatePlayerMessage"))
    {
        NetworkCreatePlayerMessage* msg = static_cast<NetworkCreatePlayerMessage*>(message);
        g_program->m_client->HandleClientServerJoin(msg);
    }
    trampoline(inst, message);
}

bool ClientInitNetworkHk(__int64 inst, bool singleplayer, bool localhost, bool coop, bool hosted)
{
    static const auto trampoline = HookManager::Call(ClientInitNetworkHk);
    KYBER_LOG(Info, "[Client] Client is initializing network, singleplayer: " << singleplayer << ", localhost: " << localhost
                                                                               << ", hosted: " << hosted);
    KYBER_LOG(Info, "LAN_STAGE[client.network.init] singleplayer=" << singleplayer << " localhost=" << localhost
                                                                    << " hosted=" << hosted
                                                                    << " runningHosted=" << g_program->m_server->m_runningHosted
                                                                    << " targetIp=" << Settings<ClientSettings>("Client")->ServerIp);
    if (g_program->m_server->m_runningHosted || strlen(Settings<ClientSettings>("Client")->ServerIp) > 0)
    {
        *reinterpret_cast<void**>(inst + 0xA8) =
            reinterpret_cast<void*>(new SocketManagerCreator(&g_program->m_client->m_socketManager, g_program->m_server->m_socketSpawnInfo));
        KYBER_LOG(Info, "[Client] Using custom socket manager");
        KYBER_LOG(Info, "LAN_STAGE[client.network.socket_manager] custom=1");
    }
    return trampoline(inst, singleplayer, localhost, coop, hosted);
}

void ClientConnectToAddressHk(__int64 inst, const char* ipAddress, const char* serverPassword)
{
    static const auto trampoline = HookManager::Call(ClientConnectToAddressHk);
    SocketSpawnInfo info = g_program->m_server->m_socketSpawnInfo;
    const char* connectPassword = serverPassword;
    const char* connectAddress = ipAddress;
    if (g_program->m_client->m_joining && !g_program->m_client->m_serverPassword.empty())
    {
        connectPassword = StringUtils::CopyWithArena(g_program->m_client->m_serverPassword);
        KYBER_LOG(Info, "LAN_STAGE[client.connect.password_override] passwordPresent=1");
    }

    std::string customConnectAddress;
    if (!g_program->m_client->m_serverIp.empty() && g_program->m_client->m_serverPort > 0)
    {
        customConnectAddress = g_program->m_client->m_serverIp + ":" + std::to_string(g_program->m_client->m_serverPort);
        connectAddress = customConnectAddress.c_str();
        KYBER_LOG(Info, "LAN_STAGE[client.connect.address_override] original=" << ipAddress << " target=" << connectAddress);
    }

    if (kEnableProxiedConnect && g_program->m_client->m_joining && info.isProxied)
    {
        KYBER_LOG(Info, "[Client] Connecting to server (proxied)");
        KYBER_LOG(Info, "LAN_STAGE[client.connect.dispatch] mode=proxied target=" << info.proxyAddress << ":25201");
        trampoline(inst, (std::string(info.proxyAddress) + ":25201").c_str(), connectPassword);
    }
    else
    {
        KYBER_LOG(Info, "[Client] Connecting to server " << connectAddress);
        KYBER_LOG(Info, "LAN_STAGE[client.connect.dispatch] mode=direct target=" << connectAddress
                                                                                 << " passwordPresent=" << (connectPassword != nullptr && strlen(connectPassword) > 0));
        trampoline(inst, connectAddress, connectPassword);
    }

    if (g_program->m_client->m_joining)
    {
        g_program->m_client->m_connected = true;
        g_program->m_client->m_joining = false;
        KYBER_LOG(Info, "LAN_STAGE[client.connect.state] joining=0 connected=1");
    }
}

void** OnlineManagerConnectHk(void* inst, const SocketAddr& address)
{
    static const auto trampoline = HookManager::Call(OnlineManagerConnectHk);

    StringBuilder builder;
    char buf[256];

    StringBuilder_ctor(&builder, buf, 256);
    networkAddressToString(&address, builder);

    KYBER_LOG(Info, "[Client] Connecting to server (2) " << buf);

    // std::ofstream fout;
    // fout.open("addr.bin", std::ios::binary | std::ios::out);

    // fout.write((char*)&address, sizeof(SocketAddr));
    // fout.close();

    return trampoline(inst, address);
}

__int64 ClientUpdatePassPreFrameHk(void* inst, const UpdateParameters& params)
{
    static const auto trampoline = HookManager::Call(ClientUpdatePassPreFrameHk);
    __int64 result = trampoline(inst, params);

    if (g_program->m_entityManager != nullptr)
    {
        g_program->m_entityManager->UpdateEntities(Realm_Client, params);
    }

    for (const auto& listener : g_program->m_client->m_updatePassListeners)
    {
        listener->Call(ClientUpdatePass_PreFrame);
    }

    g_threadExecutor->Process(GameThread_Client);
    g_program->m_client->m_eventManager->ProcessEventQueue();

    if (!g_program->m_server->IsRunning())
    {
        g_program->GetAPI()->Update();
    }

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->GetEventManager().Fire("Client:UpdatePre", params.simulationDeltaTime.toSecondsAsFloat());
    }

    GenericUpdateManager::Get().Call(UpdateType_Client_PreFrame, params);
    return result;
}

__int64 ClientUpdatePassPostFrameHk(void* inst, const UpdateParameters& params)
{
    static const auto trampoline = HookManager::Call(ClientUpdatePassPostFrameHk);
    __int64 result = trampoline(inst, params);

    for (const auto& listener : g_program->m_client->m_updatePassListeners)
    {
        listener->Call(ClientUpdatePass_PostFrame);
    }

    if (g_program->m_scriptManager != nullptr)
    {
        g_program->m_scriptManager->GetEventManager().Fire("Client:UpdatePost", params.simulationDeltaTime.toSecondsAsFloat());
    }

    GenericUpdateManager::Get().Call(UpdateType_Client_PostFrame, params);
    return result;
}

__int64 ClientAuthHk(__int64 a1, OnlineId* a2, unsigned int a3)
{
    static const auto trampoline = HookManager::Call(ClientAuthHk);
    __int64 result = trampoline(a1, a2, a3);
    KYBER_LOG(Info, "[Client] Joining server authenticated as " << a2->m_nativeData << " " << a2->m_id << " " << a3);
    KYBER_LOG(Info, "LAN_STAGE[client.auth.engine] nativeId=" << a2->m_nativeData << " name=" << a2->m_id << " flags=" << a3);
    return result;
}

void Client::OnEvent(const Event& event)
{
    if (event.is<MainLoopInitJoinServerEvent>())
    {
        const auto& e = event.as<MainLoopInitJoinServerEvent>();
        QueueInitialJoin(e.id, e.ip, e.port, e.password, e.spectate, e.proxied);
    }
}

void Client::RegisterClientUpdatePassListener(ClientUpdatePassListener* listener)
{
    m_updatePassListeners.push_back(listener);
}

void Client::Initialize()
{
    InitializeHooks();
}

void Client::InitializeHooks()
{
    // clang-format off
    HookTemplate hookOffsets[] = {
        { HOOK_OFFSET(0x140A8C7A0), ClientStateChangeHk },
        { HOOK_OFFSET(0x140CB7800), ClientConnectionOnDisconnectedHk },
        { HOOK_OFFSET(0x140CBA480), ClientConnectionSendMessageHk },
        { HOOK_OFFSET(0x140A874C0), ClientCtorHk },
        { HOOK_OFFSET(0x1465D9FA0), ClientUpdatePassPreFrameHk },
        { HOOK_OFFSET(0x1465D9C30), ClientUpdatePassPostFrameHk },
        { HOOK_OFFSET(0x1418D92B0), ClientAuthHk },
        { HOOK_OFFSET(0x140A8DE80), ClientInitNetworkHk },
        { HOOK_OFFSET(0x140CB3990), ClientConnectToAddressHk },
        { HOOK_OFFSET(0x140CB3640), OnlineManagerConnectHk },
    };
    // clang-format on

    for (HookTemplate& hook : hookOffsets)
    {
        HookManager::CreateHook(hook.offset, hook.hook);
    }

    Hook::ApplyQueuedActions();
    KYBER_LOG(Debug, "[Client] Initialized Client Hooks");
}

} // namespace Kyber
