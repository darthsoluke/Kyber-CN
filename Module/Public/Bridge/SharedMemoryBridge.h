// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace Kyber
{
enum class BridgeRole
{
    Minecraft,
    Battlefront,
};

enum class BridgeStatus
{
    Ok,
    Busy,
    Empty,
    Full,
    NotOpen,
    InvalidPayload,
    Incompatible,
    Corrupt,
    StaleMessage,
    IoError,
    AlreadyConnected,
};

struct SharedMemoryMessage
{
    uint64_t sequence = 0;
    uint64_t generation = 0;
    std::string payload;
};

// A file-backed, cooperating Windows/Java transport. This class is confined to
// one caller thread and deliberately has no dependency on Frostbite or the SDK.
// A received message remains queued until Ack succeeds. Transport acceptance
// does not imply that a game action has been applied.
class SharedMemoryBridge
{
public:
    static constexpr uint32_t ProtocolVersion = 1;
    static constexpr uint32_t HeaderBytes = 4096;
    static constexpr uint32_t Capacity = 64;
    static constexpr uint32_t SlotBytes = 8192;
    static constexpr uint32_t PayloadBytes = SlotBytes - 24;
    static constexpr uint32_t FileBytes = HeaderBytes + 2 * Capacity * SlotBytes;

    SharedMemoryBridge() = default;
    ~SharedMemoryBridge();
    SharedMemoryBridge(const SharedMemoryBridge&) = delete;
    SharedMemoryBridge& operator=(const SharedMemoryBridge&) = delete;

    BridgeStatus Open(const std::wstring& path, BridgeRole role);
    void Close();
    BridgeStatus TrySend(const std::string& payload, uint64_t* sequence = nullptr, uint64_t expectedGeneration = 0);
    BridgeStatus Peek(SharedMemoryMessage& message);
    BridgeStatus Ack(const SharedMemoryMessage& message);

    bool IsOpen() const;
    // The last generation observed by Open, TrySend, Peek, or Ack. A change
    // requires the adapter to discard old actor references and republish state.
    uint64_t GetGeneration() const;

private:
    BridgeStatus LockTransaction();
    BridgeStatus Validate();
    size_t OutgoingBase() const;
    size_t IncomingBase() const;
    size_t OutgoingWrite() const;
    size_t IncomingRead() const;
    uint64_t Read64(size_t offset) const;
    uint32_t Read32(size_t offset) const;
    void Write64(size_t offset, uint64_t value);
    void Write32(size_t offset, uint32_t value);

    void* m_file = nullptr;
    void* m_mapping = nullptr;
    uint8_t* m_bytes = nullptr;
    BridgeRole m_role = BridgeRole::Battlefront;
    uint64_t m_epoch = 0;
    uint64_t m_generation = 0;
    bool m_roleLocked = false;
};

const char* BridgeStatusName(BridgeStatus status);
} // namespace Kyber
