#include <RPC/InterfaceService.h>

#include <Base/Log.h>

#include <memory>

#include <fmt/args.h>

namespace Kyber
{
InterfaceService::InterfaceService()
{
    grpc::ServerBuilder builder;

    const char* portOverride = std::getenv("KYBER_INTERFACE_PORT");
    int port = portOverride != nullptr ? atoi(portOverride) : 3005;

    std::string serverAddress = fmt::format("127.0.0.1:{}", port);
    int selectedPort = 0;
    builder.AddListeningPort(serverAddress, grpc::InsecureServerCredentials(), &selectedPort);

    m_clientState = std::make_unique<ClientInterfaceService>();
    builder.RegisterService(m_clientState.get());

    m_serverState = std::make_unique<ServerInterfaceService>();
    builder.RegisterService(m_serverState.get());

    m_common = std::make_unique<CommonInterfaceService>();
    builder.RegisterService(m_common.get());

    m_server = builder.BuildAndStart();
    if (m_server == nullptr || selectedPort == 0)
    {
        KYBER_LOG(Error, "[RPC] Failed to bind interface server to " << serverAddress
                                                                     << ". Ensure KYBER_INTERFACE_PORT is a valid, available local port.");
        return;
    }

    KYBER_LOG(Info, "[RPC] Started interface server on " << serverAddress);
}
} // namespace Kyber
