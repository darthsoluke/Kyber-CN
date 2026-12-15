// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Bridge/SharedMemoryBridge.h>

#ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
    #define NOMINMAX
#endif
#include <Windows.h>

#include <cstring>
#include <initializer_list>
#include <limits>
#include <utility>

namespace Kyber
{
namespace
{
constexpr size_t Magic = 64;
constexpr size_t MinecraftEpoch = 96;
constexpr size_t BattlefrontEpoch = 104;
constexpr size_t ActiveFlags = 112;
constexpr size_t MinecraftWrite = 120;
constexpr size_t BattlefrontWrite = 136;
constexpr size_t Generation = 152;
constexpr uint8_t MagicBytes[] = { 'K', 'Y', 'M', 'C', 'B', '0', '0', '1' };

uint32_t RoleByte(BridgeRole role)
{
    return role == BridgeRole::Minecraft ? 1 : 2;
}

uint32_t RoleBit(BridgeRole role)
{
    return role == BridgeRole::Minecraft ? 1 : 2;
}

size_t EpochOffset(BridgeRole role)
{
    return role == BridgeRole::Minecraft ? MinecraftEpoch : BattlefrontEpoch;
}

void UnlockByte(HANDLE file, uint32_t offset)
{
    OVERLAPPED overlapped = {};
    overlapped.Offset = offset;
    MemoryBarrier();
    UnlockFileEx(file, 0, 1, 0, &overlapped);
}

struct TransactionGuard
{
    explicit TransactionGuard(HANDLE file)
        : file(file)
    {}
    ~TransactionGuard()
    {
        UnlockByte(file, 0);
    }
    HANDLE file;
};

bool ValidUtf8(const std::string& payload)
{
    return !payload.empty() && payload.size() <= SharedMemoryBridge::PayloadBytes &&
           MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, payload.data(), static_cast<int>(payload.size()), nullptr, 0) > 0;
}
} // namespace

SharedMemoryBridge::~SharedMemoryBridge()
{
    Close();
}

BridgeStatus SharedMemoryBridge::Open(const std::wstring& path, BridgeRole role)
{
    if (m_file != nullptr)
    {
        return BridgeStatus::AlreadyConnected;
    }

    if (path.empty() || path.find(L'\0') != std::wstring::npos)
    {
        return BridgeStatus::IoError;
    }

    m_role = role;
    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE)
    {
        return BridgeStatus::IoError;
    }

    m_file = file;
    OVERLAPPED roleLock = {};
    roleLock.Offset = RoleByte(m_role);
    if (!LockFileEx(file, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &roleLock))
    {
        const BridgeStatus status = GetLastError() == ERROR_LOCK_VIOLATION ? BridgeStatus::AlreadyConnected : BridgeStatus::IoError;
        Close();
        return status;
    }

    m_roleLocked = true;
    const BridgeStatus locked = LockTransaction();
    if (locked != BridgeStatus::Ok)
    {
        Close();
        return locked;
    }

    BridgeStatus status;
    {
        TransactionGuard transaction(file);
        status = [this, file]() {
            LARGE_INTEGER size = {};
            if (!GetFileSizeEx(file, &size))
            {
                return BridgeStatus::IoError;
            }

            if (size.QuadPart == 0)
            {
                LARGE_INTEGER wanted = {};
                wanted.QuadPart = FileBytes;
                if (!SetFilePointerEx(file, wanted, nullptr, FILE_BEGIN) || !SetEndOfFile(file))
                {
                    return BridgeStatus::IoError;
                }
            }
            else if (size.QuadPart != FileBytes)
            {
                return BridgeStatus::Incompatible;
            }

            m_mapping = CreateFileMappingW(file, nullptr, PAGE_READWRITE, 0, FileBytes, nullptr);
            if (m_mapping == nullptr)
            {
                return BridgeStatus::IoError;
            }

            m_bytes = static_cast<uint8_t*>(MapViewOfFile(m_mapping, FILE_MAP_ALL_ACCESS, 0, 0, FileBytes));
            if (m_bytes == nullptr)
            {
                return BridgeStatus::IoError;
            }

            bool zeroHeader = true;
            for (size_t i = Magic; i < HeaderBytes; ++i)
            {
                zeroHeader = zeroHeader && m_bytes[i] == 0;
            }

            if (zeroHeader)
            {
                std::memset(m_bytes, 0, FileBytes);
                std::memcpy(m_bytes + Magic, MagicBytes, sizeof(MagicBytes));
                Write32(72, ProtocolVersion);
                Write32(76, HeaderBytes);
                Write32(80, FileBytes);
                Write32(84, Capacity);
                Write32(88, SlotBytes);
            }

            const BridgeStatus validation = Validate();
            if (validation != BridgeStatus::Ok)
            {
                return validation;
            }

            const uint64_t epoch = Read64(EpochOffset(m_role));
            const uint64_t generation = Read64(Generation);
            if (epoch == std::numeric_limits<uint64_t>::max() || generation == std::numeric_limits<uint64_t>::max())
            {
                return BridgeStatus::Corrupt;
            }

            m_epoch = epoch + 1;
            m_generation = generation + 1;
            Write64(EpochOffset(m_role), m_epoch);
            Write64(Generation, m_generation);
            Write32(ActiveFlags, Read32(ActiveFlags) | RoleBit(m_role));
            std::memset(m_bytes + MinecraftWrite, 0, 32);
            std::memset(m_bytes + HeaderBytes, 0, FileBytes - HeaderBytes);
            return BridgeStatus::Ok;
        }();
    }

    if (status != BridgeStatus::Ok)
    {
        Close();
    }

    return status;
}

void SharedMemoryBridge::Close()
{
    if (m_bytes != nullptr && m_epoch != 0 && LockTransaction() == BridgeStatus::Ok)
    {
        TransactionGuard transaction(static_cast<HANDLE>(m_file));
        if (Validate() == BridgeStatus::Ok)
        {
            Write32(ActiveFlags, Read32(ActiveFlags) & ~RoleBit(m_role));
        }
    }

    if (m_bytes != nullptr)
    {
        UnmapViewOfFile(m_bytes);
    }

    if (m_mapping != nullptr)
    {
        CloseHandle(m_mapping);
    }

    if (m_file != nullptr)
    {
        if (m_roleLocked)
        {
            UnlockByte(static_cast<HANDLE>(m_file), RoleByte(m_role));
        }

        CloseHandle(m_file);
    }

    m_bytes = nullptr;
    m_mapping = nullptr;
    m_file = nullptr;
    m_roleLocked = false;
    m_epoch = 0;
    m_generation = 0;
}

BridgeStatus SharedMemoryBridge::TrySend(const std::string& payload, uint64_t* sequence, uint64_t expectedGeneration)
{
    if (!IsOpen())
    {
        return BridgeStatus::NotOpen;
    }

    if (!ValidUtf8(payload))
    {
        return BridgeStatus::InvalidPayload;
    }

    const BridgeStatus locked = LockTransaction();
    if (locked != BridgeStatus::Ok)
    {
        return locked;
    }

    TransactionGuard transaction(static_cast<HANDLE>(m_file));
    const BridgeStatus validation = Validate();
    if (validation != BridgeStatus::Ok)
    {
        return validation;
    }

    if (expectedGeneration != 0 && expectedGeneration != m_generation)
    {
        return BridgeStatus::StaleMessage;
    }

    const size_t cursor = OutgoingWrite();
    const uint64_t written = Read64(cursor);
    const uint64_t read = Read64(cursor + 8);
    if (written - read == Capacity)
    {
        return BridgeStatus::Full;
    }

    if (written == std::numeric_limits<uint64_t>::max())
    {
        return BridgeStatus::Corrupt;
    }

    const size_t slot = OutgoingBase() + (written % Capacity) * SlotBytes;
    Write64(slot, written + 1);
    Write64(slot + 8, m_generation);
    Write32(slot + 16, static_cast<uint32_t>(payload.size()));
    Write32(slot + 20, 0);
    std::memcpy(m_bytes + slot + 24, payload.data(), payload.size());
    Write64(cursor, written + 1);
    if (sequence != nullptr)
    {
        *sequence = written + 1;
    }

    return BridgeStatus::Ok;
}

BridgeStatus SharedMemoryBridge::Peek(SharedMemoryMessage& message)
{
    if (!IsOpen())
    {
        return BridgeStatus::NotOpen;
    }

    const BridgeStatus locked = LockTransaction();
    if (locked != BridgeStatus::Ok)
    {
        return locked;
    }

    TransactionGuard transaction(static_cast<HANDLE>(m_file));
    const BridgeStatus validation = Validate();
    if (validation != BridgeStatus::Ok)
    {
        return validation;
    }

    const size_t cursor = IncomingRead();
    const uint64_t read = Read64(cursor);
    if (read == Read64(cursor - 8))
    {
        return BridgeStatus::Empty;
    }

    const size_t slot = IncomingBase() + (read % Capacity) * SlotBytes;
    const uint32_t length = Read32(slot + 16);
    if (Read64(slot) != read + 1 || Read64(slot + 8) != m_generation || Read32(slot + 20) != 0 || length == 0 || length > PayloadBytes)
    {
        return BridgeStatus::Corrupt;
    }

    std::string payload(reinterpret_cast<const char*>(m_bytes + slot + 24), length);
    if (!ValidUtf8(payload))
    {
        return BridgeStatus::Corrupt;
    }

    message.sequence = read + 1;
    message.generation = m_generation;
    message.payload = std::move(payload);
    return BridgeStatus::Ok;
}

BridgeStatus SharedMemoryBridge::Ack(const SharedMemoryMessage& message)
{
    if (!IsOpen())
    {
        return BridgeStatus::NotOpen;
    }

    const BridgeStatus locked = LockTransaction();
    if (locked != BridgeStatus::Ok)
    {
        return locked;
    }

    TransactionGuard transaction(static_cast<HANDLE>(m_file));
    const BridgeStatus validation = Validate();
    if (validation != BridgeStatus::Ok)
    {
        return validation;
    }

    const size_t cursor = IncomingRead();
    const uint64_t read = Read64(cursor);
    if (message.generation != m_generation || read == Read64(cursor - 8) || message.sequence != read + 1)
    {
        return BridgeStatus::StaleMessage;
    }

    const size_t slot = IncomingBase() + (read % Capacity) * SlotBytes;
    const uint32_t length = Read32(slot + 16);
    if (Read64(slot) != message.sequence || Read64(slot + 8) != m_generation || Read32(slot + 20) != 0 || length == 0 ||
        length > PayloadBytes)
    {
        return BridgeStatus::Corrupt;
    }

    Write64(cursor, read + 1);
    return BridgeStatus::Ok;
}

BridgeStatus SharedMemoryBridge::LockTransaction()
{
    if (m_file == nullptr)
    {
        return BridgeStatus::NotOpen;
    }

    OVERLAPPED overlapped = {};
    if (!LockFileEx(static_cast<HANDLE>(m_file), LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &overlapped))
    {
        return GetLastError() == ERROR_LOCK_VIOLATION ? BridgeStatus::Busy : BridgeStatus::IoError;
    }

    MemoryBarrier();
    return BridgeStatus::Ok;
}

BridgeStatus SharedMemoryBridge::Validate()
{
    if (std::memcmp(m_bytes + Magic, MagicBytes, sizeof(MagicBytes)) != 0 || Read32(72) != ProtocolVersion || Read32(76) != HeaderBytes ||
        Read32(80) != FileBytes || Read32(84) != Capacity || Read32(88) != SlotBytes || Read32(92) != 0)
    {
        return BridgeStatus::Incompatible;
    }

    if ((Read32(ActiveFlags) & ~3u) != 0 || Read32(116) != 0 || (m_epoch != 0 && Read64(EpochOffset(m_role)) != m_epoch))
    {
        return BridgeStatus::Corrupt;
    }

    for (size_t cursor : { MinecraftWrite, BattlefrontWrite })
    {
        const uint64_t written = Read64(cursor);
        const uint64_t read = Read64(cursor + 8);
        if (read > written || written - read > Capacity)
        {
            return BridgeStatus::Corrupt;
        }
    }

    m_generation = Read64(Generation);
    const uint64_t minecraftEpoch = Read64(MinecraftEpoch);
    const uint64_t battlefrontEpoch = Read64(BattlefrontEpoch);
    if (battlefrontEpoch > m_generation || minecraftEpoch != m_generation - battlefrontEpoch || (m_epoch != 0 && m_generation == 0) ||
        (m_generation == 0 && (Read32(ActiveFlags) != 0 || Read64(MinecraftWrite) != 0 || Read64(BattlefrontWrite) != 0)))
    {
        return BridgeStatus::Corrupt;
    }

    return BridgeStatus::Ok;
}

bool SharedMemoryBridge::IsOpen() const
{
    return m_bytes != nullptr && m_epoch != 0;
}
uint64_t SharedMemoryBridge::GetGeneration() const
{
    return m_generation;
}
size_t SharedMemoryBridge::OutgoingBase() const
{
    return HeaderBytes + (m_role == BridgeRole::Minecraft ? 0 : Capacity * SlotBytes);
}
size_t SharedMemoryBridge::IncomingBase() const
{
    return HeaderBytes + (m_role == BridgeRole::Minecraft ? Capacity * SlotBytes : 0);
}
size_t SharedMemoryBridge::OutgoingWrite() const
{
    return m_role == BridgeRole::Minecraft ? MinecraftWrite : BattlefrontWrite;
}
size_t SharedMemoryBridge::IncomingRead() const
{
    return (m_role == BridgeRole::Minecraft ? BattlefrontWrite : MinecraftWrite) + 8;
}

uint64_t SharedMemoryBridge::Read64(size_t offset) const
{
    uint64_t value = 0;
    for (size_t i = 0; i < 8; ++i)
    {
        value |= static_cast<uint64_t>(m_bytes[offset + i]) << (i * 8);
    }

    return value;
}

uint32_t SharedMemoryBridge::Read32(size_t offset) const
{
    uint32_t value = 0;
    for (size_t i = 0; i < 4; ++i)
    {
        value |= static_cast<uint32_t>(m_bytes[offset + i]) << (i * 8);
    }

    return value;
}

void SharedMemoryBridge::Write64(size_t offset, uint64_t value)
{
    for (size_t i = 0; i < 8; ++i)
    {
        m_bytes[offset + i] = static_cast<uint8_t>(value >> (i * 8));
    }
}

void SharedMemoryBridge::Write32(size_t offset, uint32_t value)
{
    for (size_t i = 0; i < 4; ++i)
    {
        m_bytes[offset + i] = static_cast<uint8_t>(value >> (i * 8));
    }
}

const char* BridgeStatusName(BridgeStatus status)
{
    switch (status)
    {
    case BridgeStatus::Ok:
        return "Ok";
    case BridgeStatus::Busy:
        return "Busy";
    case BridgeStatus::Empty:
        return "Empty";
    case BridgeStatus::Full:
        return "Full";
    case BridgeStatus::NotOpen:
        return "NotOpen";
    case BridgeStatus::InvalidPayload:
        return "InvalidPayload";
    case BridgeStatus::Incompatible:
        return "Incompatible";
    case BridgeStatus::Corrupt:
        return "Corrupt";
    case BridgeStatus::StaleMessage:
        return "StaleMessage";
    case BridgeStatus::IoError:
        return "IoError";
    case BridgeStatus::AlreadyConnected:
        return "AlreadyConnected";
    }

    return "Unknown";
}
} // namespace Kyber
