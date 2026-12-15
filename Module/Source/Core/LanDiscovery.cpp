// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Core/LanDiscovery.h>

#include <Base/Log.h>
#include <Core/Program.h>
#include <Core/Server.h>
#include <Utilities/PlatformUtils.h>

#include <nlohmann/json.hpp>
#include <winsock.h>

namespace Kyber
{
namespace
{
static std::string ToIpv4String(const in_addr& address)
{
    char buffer[INET_ADDRSTRLEN] = {};
    if (inet_ntop(AF_INET, &address, buffer, sizeof(buffer)) == nullptr)
    {
        return "";
    }

    return buffer;
}

static std::string ResolveAdvertisedAddress(const sockaddr_in& remoteAddress)
{
    SOCKET probeSocket = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (probeSocket == INVALID_SOCKET)
    {
        return "";
    }

    sockaddr_in targetAddress = remoteAddress;
    targetAddress.sin_port = htons(LanDiscoveryProtocol::DiscoveryPort);

    std::string address;
    if (connect(probeSocket, reinterpret_cast<const sockaddr*>(&targetAddress), sizeof(targetAddress)) == 0)
    {
        sockaddr_in localAddress = {};
        int localAddressLength = sizeof(localAddress);
        if (getsockname(probeSocket, reinterpret_cast<sockaddr*>(&localAddress), &localAddressLength) == 0)
        {
            address = ToIpv4String(localAddress.sin_addr);
        }
    }

    closesocket(probeSocket);
    return address;
}

static std::string GetComputerNameString()
{
    char buffer[MAX_COMPUTERNAME_LENGTH + 1] = {};
    DWORD size = MAX_COMPUTERNAME_LENGTH + 1;
    if (GetComputerNameA(buffer, &size) == 0 || size == 0)
    {
        return "LAN Host";
    }

    return std::string(buffer, size);
}

static uint32_t GetPlayerCount(const Server& server)
{
    if (server.m_playerManager == nullptr)
    {
        return 0;
    }

    uint32_t playerCount = 0;
    for (ServerPlayer* player : server.m_playerManager->m_players)
    {
        if (player == nullptr || player->IsAIPlayer())
        {
            continue;
        }

        ++playerCount;
    }

    return playerCount;
}

static uint16_t GetServerPort()
{
    if (NetworkSettings* networkSettings = Settings<NetworkSettings>("Network"))
    {
        return static_cast<uint16_t>(networkSettings->ServerPort);
    }

    return LanDiscoveryProtocol::DefaultServerPort;
}

static nlohmann::json BuildModSyncResponse(const std::string& advertisedAddress)
{
    const bool enabled = PlatformUtils::GetEnv("KYBER_MOD_SYNC_ENABLED", "0") == "1";
    if (!enabled)
    {
        return {
            { "enabled", false },
        };
    }

    const std::string port = PlatformUtils::GetEnv("KYBER_MOD_SYNC_PORT", "26212");
    std::string baseUrl = PlatformUtils::GetEnv("KYBER_MOD_SYNC_PUBLIC_BASE_URL", "");
    if (baseUrl.empty() && !advertisedAddress.empty())
    {
        baseUrl = "http://" + advertisedAddress + ":" + port;
    }

    if (!baseUrl.empty() && baseUrl.back() == '/')
    {
        baseUrl.pop_back();
    }

    return {
        { "enabled", true },
        { "port", port },
        { "baseUrl", baseUrl },
        { "manifestUrl", baseUrl.empty() ? "" : baseUrl + "/manifest.json" },
        { "manifestSha256", PlatformUtils::GetEnv("KYBER_MOD_SYNC_MANIFEST_SHA256", "") },
    };
}

static nlohmann::json BuildLanServerResponse(
    const Server& server, const std::string& advertisedAddress, const std::string& probeNonce)
{
    const ServerCreationInfo* creationInfo = server.m_creationInfo ? &server.m_creationInfo.value() : nullptr;

    const std::string name = creationInfo != nullptr && !creationInfo->name.empty() ? creationInfo->name : "Kyber LAN Server";
    const std::string description = creationInfo != nullptr ? creationInfo->description : "";
    const std::string level = !server.m_currentLevel.empty() ? server.m_currentLevel : creationInfo != nullptr ? creationInfo->level : "";
    const std::string mode = !server.m_currentMode.empty() ? server.m_currentMode : creationInfo != nullptr ? creationInfo->mode : "";
    const uint32_t maxPlayers = creationInfo != nullptr ? static_cast<uint32_t>(creationInfo->maxPlayers) : 0;

    const bool onlineMode = server.m_onlineMode;
    const bool joinable = !onlineMode || !server.m_serverId.empty();
    const std::string authMode = !onlineMode ? "offline" : joinable ? "online" : "unavailable";

    nlohmann::json mods = nlohmann::json::array();
    for (const auto& mod : g_program->m_modData.serverMods)
    {
        mods.push_back({
            { "name", mod.name() },
            { "version", mod.version() },
            { "link", mod.link() },
            { "fileSize", mod.filesize() },
        });
    }

    nlohmann::json response = {
        { "protocol", LanDiscoveryProtocol::DiscoveryProtocol },
        { "name", name },
        { "description", description },
        { "creator", GetComputerNameString() },
        { "address", advertisedAddress },
        { "level", level },
        { "mode", mode },
        { "mapName", "" },
        { "modeName", "" },
        { "port", GetServerPort() },
        { "playerCount", GetPlayerCount(server) },
        { "maxPlayerCount", maxPlayers },
        { "requiresPassword", creationInfo != nullptr && !creationInfo->password.empty() },
        { "dedicated", g_program->m_isDedicatedServer },
        { "onlineMode", onlineMode },
        { "joinable", joinable },
        { "authMode", authMode },
        { "serverId", onlineMode ? server.m_serverId : "" },
        { "mods", mods },
        { "modSync", BuildModSyncResponse(advertisedAddress) },
    };

    if (!probeNonce.empty())
    {
        response["probeNonce"] = probeNonce;
    }

    return response;
}
} // namespace

LanDiscoveryService::LanDiscoveryService()
    : m_socket(INVALID_SOCKET)
{}

LanDiscoveryService::~LanDiscoveryService()
{
    Stop();
}

bool LanDiscoveryService::Start()
{
    if (IsSocketOpen())
    {
        KYBER_LOG(Info, "LAN_STAGE[discovery.module.start.skip] reason=already_open port=" << LanDiscoveryProtocol::DiscoveryPort);
        return true;
    }

    KYBER_LOG(Info, "LAN_STAGE[discovery.module.start] port=" << LanDiscoveryProtocol::DiscoveryPort);
    SOCKET socketHandle = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (socketHandle == INVALID_SOCKET)
    {
        KYBER_LOG(Warning, "[LAN] Failed to create discovery socket");
        KYBER_LOG(Warning, "LAN_STAGE[discovery.module.start.failed] reason=socket_create error=" << WSAGetLastError());
        return false;
    }

    sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    address.sin_port = htons(LanDiscoveryProtocol::DiscoveryPort);

    int exclusive = 1;
    if (setsockopt(socketHandle, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
            reinterpret_cast<const char*>(&exclusive), sizeof(exclusive)) == SOCKET_ERROR)
    {
        KYBER_LOG(Warning,
            "LAN_STAGE[discovery.module.start.failed] reason=exclusive_address error=" << WSAGetLastError());
        closesocket(socketHandle);
        return false;
    }

    u_long nonBlocking = 1;
    if (ioctlsocket(socketHandle, FIONBIO, &nonBlocking) == SOCKET_ERROR)
    {
        KYBER_LOG(Warning, "LAN_STAGE[discovery.module.start.failed] reason=nonblocking error=" << WSAGetLastError());
        closesocket(socketHandle);
        return false;
    }

    if (bind(socketHandle, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == SOCKET_ERROR)
    {
        KYBER_LOG(Warning, "[LAN] Failed to bind discovery socket on port " << LanDiscoveryProtocol::DiscoveryPort);
        KYBER_LOG(Warning, "LAN_STAGE[discovery.module.start.failed] reason=bind error=" << WSAGetLastError());
        closesocket(socketHandle);
        return false;
    }

    m_socket = static_cast<uintptr_t>(socketHandle);
    KYBER_LOG(Info, "[LAN] Listening for LAN discovery on UDP/" << LanDiscoveryProtocol::DiscoveryPort);
    KYBER_LOG(Info, "LAN_STAGE[discovery.module.start.ok] port=" << LanDiscoveryProtocol::DiscoveryPort);
    return true;
}

void LanDiscoveryService::Stop()
{
    if (!IsSocketOpen())
    {
        KYBER_LOG(Debug, "LAN_STAGE[discovery.module.stop.skip] reason=not_open");
        return;
    }

    closesocket(static_cast<SOCKET>(m_socket));
    m_socket = INVALID_SOCKET;
    KYBER_LOG(Info, "LAN_STAGE[discovery.module.stop.ok]");
}

void LanDiscoveryService::Poll(const Server& server)
{
    if (!IsSocketOpen() || !server.IsRunning() || !server.m_creationInfo)
    {
        return;
    }

    SOCKET socketHandle = static_cast<SOCKET>(m_socket);
    char buffer[8192] = {};

    while (true)
    {
        sockaddr_in remoteAddress = {};
        int remoteAddressLength = sizeof(remoteAddress);
        int received = recvfrom(socketHandle, buffer, sizeof(buffer), 0, reinterpret_cast<sockaddr*>(&remoteAddress), &remoteAddressLength);

        if (received == SOCKET_ERROR)
        {
            int error = WSAGetLastError();
            if (error == WSAEWOULDBLOCK)
            {
                break;
            }

            KYBER_LOG(Warning, "[LAN] Discovery receive failed with error " << error);
            break;
        }

        if (received <= 0)
        {
            break;
        }

        const std::string request(buffer, buffer + received);
        const std::string requestPrefix = std::string(LanDiscoveryProtocol::DiscoveryRequest) + ":";
        std::string probeNonce;
        if (request == LanDiscoveryProtocol::DiscoveryRequest)
        {
            // Legacy discovery remains available for servers without Mod sync.
        }
        else if (request.compare(0, requestPrefix.size(), requestPrefix) == 0)
        {
            probeNonce = request.substr(requestPrefix.size());
            bool validNonce = probeNonce.size() >= 16 && probeNonce.size() <= 64;
            for (const char character : probeNonce)
            {
                validNonce = validNonce && ((character >= 'a' && character <= 'z') ||
                    (character >= 'A' && character <= 'Z') || (character >= '0' && character <= '9') ||
                    character == '-' || character == '_');
            }
            if (!validNonce)
            {
                KYBER_LOG(Debug, "LAN_STAGE[discovery.module.request.ignored] reason=invalid_nonce");
                continue;
            }
        }
        else
        {
            KYBER_LOG(Debug, "LAN_STAGE[discovery.module.request.ignored] reason=payload_mismatch bytes=" << received);
            continue;
        }

        const std::string advertisedAddress = ResolveAdvertisedAddress(remoteAddress);
        const std::string requesterAddress = ToIpv4String(remoteAddress.sin_addr);
        KYBER_LOG(Info, "LAN_STAGE[discovery.module.request.received] requester="
                            << requesterAddress << ":" << ntohs(remoteAddress.sin_port) << " onlineMode=" << server.m_onlineMode
                            << " serverIdPresent=" << !server.m_serverId.empty());
        if (advertisedAddress.empty())
        {
            KYBER_LOG(
                Info, "[LAN] Discovery request from " << requesterAddress
                                                       << ", leaving address empty so the client uses the response source");
            KYBER_LOG(Info, "LAN_STAGE[discovery.module.advertise_address] mode=response_source");
        }
        else
        {
            KYBER_LOG(Info,
                "[LAN] Discovery request from " << requesterAddress << ", advertising " << advertisedAddress << ":" << GetServerPort());
            KYBER_LOG(Info,
                "LAN_STAGE[discovery.module.advertise_address] mode=resolved address=" << advertisedAddress << " port=" << GetServerPort());
        }

        const std::string response = BuildLanServerResponse(server, advertisedAddress, probeNonce).dump();
        if (response.size() > 60000)
        {
            KYBER_LOG(Warning, "LAN_STAGE[discovery.module.response.failed] requester=" << requesterAddress
                                                                                         << " reason=payload_too_large bytes="
                                                                                         << response.size());
            continue;
        }
        const int sent = sendto(socketHandle, response.c_str(), static_cast<int>(response.size()), 0,
            reinterpret_cast<const sockaddr*>(&remoteAddress), remoteAddressLength);
        if (sent == SOCKET_ERROR)
        {
            KYBER_LOG(
                Warning, "LAN_STAGE[discovery.module.response.failed] requester=" << requesterAddress << " error=" << WSAGetLastError());
        }
        else
        {
            KYBER_LOG(Info, "LAN_STAGE[discovery.module.response.sent] requester=" << requesterAddress << " bytes=" << sent
                                                                                   << " port=" << GetServerPort() << " authMode="
                                                                                   << (server.m_onlineMode ? "online" : "offline"));
        }
    }
}

bool LanDiscoveryService::IsSocketOpen() const
{
    return static_cast<SOCKET>(m_socket) != INVALID_SOCKET;
}
} // namespace Kyber
