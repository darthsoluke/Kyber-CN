// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Network/SocketManager.h>

#include <charconv>
#include <string>
#include <algorithm>

namespace Kyber
{
SocketManager::SocketManager(ProtocolDirection direction, SocketSpawnInfo info)
    : m_direction(direction)
    , m_info(info)
{
    KYBER_LOG(Debug, "Created new SocketManager");
}

SocketManager::~SocketManager() {}

void SocketManager::CloseSockets()
{
    for (UDPSocket* socket : m_sockets)
    {
        socket->Close();
    }
}

void SocketManager::BroadcastMessage(uint8_t* sendBuffer, int size)
{
    for (UDPSocket* socket : m_sockets)
    {
        socket->Send(sendBuffer, size);
    }
}

void SocketManager::Destroy()
{
    KYBER_LOG(Info, "[Network] Destroyed SocketManager [" << (int)m_direction << "]");
    CloseSockets();
    delete this;
}

void SocketManager::Close(UDPSocket* socket)
{
    if (!socket) return;
    const auto it = std::find(m_sockets.begin(), m_sockets.end(), socket);
    if (it == m_sockets.end()) return;
    m_sockets.erase(it);
    socket->Close();
}

UDPSocket* SocketManager::Listen(const char* name, bool blocking)
{
    if (!name) return nullptr;
    std::string addressAndPort = name;
    const auto separator = addressAndPort.find(':');
    if (separator == std::string::npos) return nullptr;
    std::string address = addressAndPort.substr(0, separator);
    if (address.empty())
    {
        address = "0.0.0.0";
    }

    const char* end = name + addressAndPort.size();
    uint16_t port = 0;
    auto parsed = std::from_chars(name + separator + 1, end, port);
    if (parsed.ec != std::errc{} || parsed.ptr != end)
    {
        KYBER_LOG(Error, "Invalid port number");
        return nullptr;
    }

    auto* socket = new UDPSocket(this, m_direction, m_info);
    if (!socket->Listen(SocketAddr(address.c_str(), port), blocking))
    {
        delete socket;
        KYBER_LOG(Error, "Listen failed " << address << ":" << port);
        return nullptr;
    }

    KYBER_LOG(Info, "[Network] Listening on " << address << ":" << port);

    m_sockets.push_back(socket);
    return socket;
}

UDPSocket* SocketManager::Connect(const char* address, bool blocking)
{
    return nullptr;
}

UDPSocket* SocketManager::CreateSocket()
{
    return nullptr;
}
} // namespace Kyber
