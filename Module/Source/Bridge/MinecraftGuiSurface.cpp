// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftGuiSurface.h>

#ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
    #define NOMINMAX
#endif
#include <Windows.h>

#include <nlohmann/json.hpp>

#include <cstring>
#include <limits>
#include <stdexcept>
#include <utility>

namespace Kyber
{
namespace
{
using Json = nlohmann::json;
constexpr uint8_t Magic[] = { 'K', 'Y', 'M', 'C', 'G', 'U', 'I', '1' };
constexpr uint32_t ProtocolVersion = 1;
constexpr uint32_t PixelFormatBlackWhiteRgba = 3;
constexpr size_t JsonOffset = 64;
constexpr uint64_t MaximumIdentityLength = 256;
constexpr int MaximumScreenCoordinate = 32768;
constexpr int MaximumContainerId = 32767;

uint32_t Read32(const uint8_t* data, size_t offset)
{
    return static_cast<uint32_t>(data[offset]) |
        (static_cast<uint32_t>(data[offset + 1]) << 8) |
        (static_cast<uint32_t>(data[offset + 2]) << 16) |
        (static_cast<uint32_t>(data[offset + 3]) << 24);
}

uint64_t Read64(const uint8_t* data, size_t offset)
{
    return static_cast<uint64_t>(Read32(data, offset)) |
        (static_cast<uint64_t>(Read32(data, offset + 4)) << 32);
}

bool ValidUtf8(const std::string& value)
{
    const auto* bytes = reinterpret_cast<const uint8_t*>(value.data());
    size_t i = 0;
    while (i < value.size())
    {
        const uint8_t first = bytes[i++];
        if (first <= 0x7F) continue;
        uint32_t codepoint = 0;
        size_t continuationCount = 0;
        if (first >= 0xC2 && first <= 0xDF) { codepoint = first & 0x1F; continuationCount = 1; }
        else if (first >= 0xE0 && first <= 0xEF) { codepoint = first & 0x0F; continuationCount = 2; }
        else if (first >= 0xF0 && first <= 0xF4) { codepoint = first & 0x07; continuationCount = 3; }
        else return false;
        if (continuationCount > value.size() - i) return false;
        for (size_t n = 0; n < continuationCount; ++n)
        {
            const uint8_t next = bytes[i++];
            if ((next & 0xC0) != 0x80) return false;
            codepoint = (codepoint << 6) | (next & 0x3F);
        }
        if ((continuationCount == 1 && codepoint < 0x80) ||
            (continuationCount == 2 && codepoint < 0x800) ||
            (continuationCount == 3 && codepoint < 0x10000) ||
            codepoint > 0x10FFFF || (codepoint >= 0xD800 && codepoint <= 0xDFFF)) return false;
    }
    return true;
}

std::string RequiredString(const Json& object, const char* key, size_t maximum)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_string()) throw std::runtime_error("GUI field must be text");
    auto value = found->get<std::string>();
    if (value.empty() || value.size() > maximum || value.find('\0') != std::string::npos)
        throw std::runtime_error("GUI text is outside its limit");
    return value;
}

uint64_t RequiredUnsigned(const Json& object, const char* key)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_number_integer() || found->is_number_float())
        throw std::runtime_error("GUI field must be an integer");
    if (found->is_number_unsigned()) return found->get<uint64_t>();
    const auto value = found->get<int64_t>();
    if (value < 0) throw std::runtime_error("GUI integer is outside its limit");
    return static_cast<uint64_t>(value);
}

int RequiredBoundedInt(const Json& object, const char* key, int minimum, int maximum)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_number_integer() || found->is_number_float())
        throw std::runtime_error("GUI field must be an integer");
    int64_t value = 0;
    if (found->is_number_unsigned())
    {
        const auto unsignedValue = found->get<uint64_t>();
        if (unsignedValue > static_cast<uint64_t>(maximum)) throw std::runtime_error("GUI integer is outside its limit");
        value = static_cast<int64_t>(unsignedValue);
    }
    else value = found->get<int64_t>();
    if (value < minimum || value > maximum) throw std::runtime_error("GUI integer is outside its limit");
    return static_cast<int>(value);
}

bool RequiredBool(const Json& object, const char* key)
{
    const auto found = object.find(key);
    if (found == object.end() || !found->is_boolean()) throw std::runtime_error("GUI field must be boolean");
    return found->get<bool>();
}

int OptionalContainerId(const Json& object)
{
    const auto found = object.find("containerId");
    if (found == object.end() || found->is_null()) return -1;
    if (!found->is_number_integer() || found->is_number_float())
        throw std::runtime_error("GUI container id must be an integer");
    if (found->is_number_unsigned())
    {
        const auto value = found->get<uint64_t>();
        if (value > static_cast<uint64_t>(MaximumContainerId))
            throw std::runtime_error("GUI container id is outside its limit");
        return static_cast<int>(value);
    }
    const auto value = found->get<int64_t>();
    if (value < -1 || value > MaximumContainerId)
        throw std::runtime_error("GUI container id is outside its limit");
    return static_cast<int>(value);
}

std::string OptionalScreen(const Json& object)
{
    const auto found = object.find("screen");
    if (found == object.end() || !found->is_string()) throw std::runtime_error("GUI screen must be text");
    auto value = found->get<std::string>();
    if (value.size() > MaximumIdentityLength || value.find('\0') != std::string::npos)
        throw std::runtime_error("GUI screen is outside its limit");
    return value;
}

bool IsFresh(uint64_t createdMs, uint64_t nowMs)
{
    if (createdMs > nowMs) return createdMs - nowMs <= 100;
    return nowMs - createdMs <= 500;
}

void SetReason(std::string* reason, const char* value)
{
    if (reason != nullptr) *reason = value;
}

struct FileLock
{
    explicit FileLock(HANDLE file)
        : file(file)
    {
        overlapped.Offset = 0;
        acquired = LockFileEx(file, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &overlapped) != 0;
    }
    ~FileLock()
    {
        if (acquired) UnlockFileEx(file, 0, 1, 0, &overlapped);
    }
    HANDLE file;
    OVERLAPPED overlapped = {};
    bool acquired = false;
};

} // namespace

bool MinecraftGuiSurfaceIdentity::operator==(const MinecraftGuiSurfaceIdentity& other) const
{
    return world == other.world && session == other.session && controlSession == other.controlSession &&
        sceneSession == other.sceneSession && localPlayerId == other.localPlayerId;
}

namespace MinecraftGuiSurfaceProtocol
{
std::shared_ptr<MinecraftGuiSurfaceFrame> ValidateHeader(const uint8_t* header, size_t headerBytes,
    uint64_t actualFileBytes, const MinecraftGuiSurfaceIdentity& expectedIdentity, uint64_t nowMs,
    uint64_t previousSequence, bool allowSameSequence, std::string* reason)
{
    SetReason(reason, "invalid GUI header");
    if (header == nullptr || headerBytes != HeaderBytes || actualFileBytes != MaximumFileBytes)
    {
        SetReason(reason, "GUI file size is invalid");
        return nullptr;
    }
    if (std::memcmp(header, Magic, sizeof(Magic)) != 0 || Read32(header, 8) != ProtocolVersion ||
        Read32(header, 12) != HeaderBytes || Read32(header, 44) != PixelFormatBlackWhiteRgba)
    {
        SetReason(reason, "GUI header format is incompatible");
        return nullptr;
    }

    const uint64_t sequence = Read64(header, 16);
    const uint32_t width = Read32(header, 24);
    const uint32_t height = Read32(header, 28);
    const uint32_t stride = Read32(header, 32);
    const uint32_t pixelBytes = Read32(header, 36);
    const uint32_t jsonBytes = Read32(header, 40);
    if (sequence == 0 || sequence < previousSequence || (sequence == previousSequence && !allowSameSequence))
    {
        SetReason(reason, "GUI frame sequence was replayed");
        return nullptr;
    }
    if (width == 0 || height == 0 || width > MaximumWidth || height > MaximumHeight)
    {
        SetReason(reason, "GUI dimensions are invalid");
        return nullptr;
    }
    const uint64_t expectedStride = static_cast<uint64_t>(width) * 8;
    const uint64_t expectedPixelBytes = expectedStride * height;
    if (stride != expectedStride || pixelBytes != expectedPixelBytes)
    {
        SetReason(reason, "GUI pixel layout or file size is invalid");
        return nullptr;
    }
    if (jsonBytes == 0 || jsonBytes > MaximumJsonBytes || JsonOffset + jsonBytes > HeaderBytes)
    {
        SetReason(reason, "GUI metadata size is invalid");
        return nullptr;
    }
    const std::string payload(reinterpret_cast<const char*>(header + JsonOffset), jsonBytes);
    if (!ValidUtf8(payload))
    {
        SetReason(reason, "GUI metadata is not valid UTF-8");
        return nullptr;
    }

    try
    {
        const Json object = Json::parse(payload);
        if (!object.is_object() || RequiredUnsigned(object, "version") != ProtocolVersion ||
            RequiredString(object, "kind", 32) != "gui_surface")
            throw std::runtime_error("GUI metadata kind or version is invalid");

        auto frame = std::make_shared<MinecraftGuiSurfaceFrame>();
        frame->sequence = sequence;
        frame->width = static_cast<int>(width);
        frame->height = static_cast<int>(height);
        frame->identity.world = RequiredString(object, "world", MaximumIdentityLength);
        frame->identity.session = RequiredString(object, "session", MaximumIdentityLength);
        frame->identity.controlSession = RequiredString(object, "controlSession", MaximumIdentityLength);
        frame->identity.sceneSession = RequiredString(object, "sceneSession", MaximumIdentityLength);
        frame->identity.localPlayerId = RequiredString(object, "localPlayerId", MaximumIdentityLength);
        if (frame->identity != expectedIdentity)
            throw std::runtime_error("GUI identity does not match the active scene");

        frame->tick = RequiredUnsigned(object, "tick");
        if (RequiredUnsigned(object, "frame") != sequence)
            throw std::runtime_error("GUI frame sequence does not match its header");
        frame->createdMs = RequiredUnsigned(object, "createdMs");
        if (!IsFresh(frame->createdMs, nowMs))
            throw std::runtime_error("GUI frame is expired or from the future");
        frame->guiWidth = RequiredBoundedInt(object, "guiWidth", 1, MaximumWidth);
        frame->guiHeight = RequiredBoundedInt(object, "guiHeight", 1, MaximumHeight);
        frame->screen = OptionalScreen(object);
        frame->menuOpen = RequiredBool(object, "menuOpen");
        frame->creative = RequiredBool(object, "creative");
        frame->containerId = OptionalContainerId(object);
        frame->screenLeft = RequiredBoundedInt(object, "screenLeft", -MaximumScreenCoordinate, MaximumScreenCoordinate);
        frame->screenTop = RequiredBoundedInt(object, "screenTop", -MaximumScreenCoordinate, MaximumScreenCoordinate);
        frame->screenWidth = RequiredBoundedInt(object, "screenWidth", 0, MaximumScreenCoordinate);
        frame->screenHeight = RequiredBoundedInt(object, "screenHeight", 0, MaximumScreenCoordinate);
        if (frame->menuOpen && (frame->screen.empty() || frame->containerId < 0 ||
            frame->screenWidth <= 0 || frame->screenHeight <= 0))
            throw std::runtime_error("GUI container metadata is incomplete");
        SetReason(reason, "");
        return frame;
    }
    catch (const std::exception&)
    {
        if (reason != nullptr && reason->empty()) SetReason(reason, "GUI metadata validation failed");
        else if (reason != nullptr && *reason == "invalid GUI header") SetReason(reason, "GUI metadata validation failed");
        return nullptr;
    }
}

std::shared_ptr<const MinecraftGuiSurfaceFrame> Validate(const uint8_t* header, size_t headerBytes,
    uint64_t actualFileBytes, const uint8_t* pixelData, size_t pixelDataBytes,
    const MinecraftGuiSurfaceIdentity& expectedIdentity, uint64_t nowMs, uint64_t previousSequence,
    std::string* reason)
{
    if (header == nullptr || headerBytes != HeaderBytes || pixelData == nullptr)
    {
        SetReason(reason, "GUI pixel payload is missing");
        return nullptr;
    }
    auto frame = ValidateHeader(header, headerBytes, actualFileBytes, expectedIdentity, nowMs, previousSequence, false, reason);
    if (!frame) return nullptr;
    const size_t expectedPixelBytes = static_cast<size_t>(frame->width) * frame->height * 8;
    if (pixelDataBytes != expectedPixelBytes)
    {
        SetReason(reason, "GUI pixel payload is truncated");
        return nullptr;
    }
    frame->pixels.assign(pixelData, pixelData + pixelDataBytes);
    SetReason(reason, "");
    return frame;
}
} // namespace MinecraftGuiSurfaceProtocol

MinecraftGuiSurfaceReader::~MinecraftGuiSurfaceReader()
{
    Clear();
}

bool MinecraftGuiSurfaceReader::Open(const std::wstring& bridgePath)
{
    if (bridgePath.empty() || bridgePath.find(L'\0') != std::wstring::npos)
    {
        m_lastReason = "GUI bridge path is invalid";
        return false;
    }
    const std::wstring path = bridgePath + L".gui";
    const bool samePath = m_path.size() == path.size() && path.size() <= static_cast<size_t>(std::numeric_limits<int>::max()) &&
        CompareStringOrdinal(m_path.c_str(), static_cast<int>(m_path.size()), path.c_str(), static_cast<int>(path.size()), TRUE) == CSTR_EQUAL;
    if (m_file != nullptr && m_mapping != nullptr && m_view != nullptr && samePath)
    {
        m_lastReason.clear();
        return true;
    }
    Clear();

    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
        nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE)
    {
        m_lastReason = "GUI bridge file could not be opened";
        return false;
    }

    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart != static_cast<LONGLONG>(MinecraftGuiSurfaceProtocol::MaximumFileBytes))
    {
        CloseHandle(file);
        m_lastReason = "GUI bridge file size is invalid";
        return false;
    }
    HANDLE mapping = CreateFileMappingW(file, nullptr, PAGE_READONLY, 0,
        static_cast<DWORD>(MinecraftGuiSurfaceProtocol::MaximumFileBytes), nullptr);
    if (mapping == nullptr)
    {
        CloseHandle(file);
        m_lastReason = "GUI bridge mapping could not be created";
        return false;
    }
    const uint8_t* view = static_cast<const uint8_t*>(MapViewOfFile(mapping, FILE_MAP_READ, 0, 0,
        MinecraftGuiSurfaceProtocol::MaximumFileBytes));
    if (view == nullptr)
    {
        CloseHandle(mapping);
        CloseHandle(file);
        m_lastReason = "GUI bridge mapping could not be viewed";
        return false;
    }

    m_file = file;
    m_mapping = mapping;
    m_view = view;
    m_path = path;
    m_lastReason.clear();
    return true;
}

std::shared_ptr<const MinecraftGuiSurfaceFrame> MinecraftGuiSurfaceReader::Poll(
    const MinecraftGuiSurfaceIdentity& expectedIdentity, uint64_t systemNowMs)
{
    if (m_file == nullptr || m_mapping == nullptr || m_view == nullptr)
    {
        m_lastReason = "GUI bridge is not open";
        return nullptr;
    }
    if (m_identity != expectedIdentity)
    {
        m_identity = expectedIdentity;
        m_sequence = 0;
        m_cached.reset();
    }

    HANDLE file = static_cast<HANDLE>(m_file);
    FileLock lock(file);
    if (!lock.acquired)
    {
        m_lastReason = GetLastError() == ERROR_LOCK_VIOLATION ? "GUI bridge is busy" : "GUI bridge lock failed";
        if (m_cached && m_cached->identity == expectedIdentity && IsFresh(m_cached->createdMs, systemNowMs)) return m_cached;
        return nullptr;
    }

    const uint8_t* header = m_view;
    std::string reason;
    auto metadata = MinecraftGuiSurfaceProtocol::ValidateHeader(header, MinecraftGuiSurfaceProtocol::HeaderBytes,
        MinecraftGuiSurfaceProtocol::MaximumFileBytes, expectedIdentity, systemNowMs, m_sequence, true, &reason);
    if (!metadata)
    {
        m_lastReason = std::move(reason);
        return nullptr;
    }
    if (metadata->sequence == m_sequence && m_cached)
    {
        m_lastReason.clear();
        return m_cached;
    }

    const size_t pixelBytes = static_cast<size_t>(Read32(header, 36));
    const uint8_t* pixelData = m_view + MinecraftGuiSurfaceProtocol::HeaderBytes;
    auto frame = MinecraftGuiSurfaceProtocol::Validate(header, MinecraftGuiSurfaceProtocol::HeaderBytes,
        MinecraftGuiSurfaceProtocol::MaximumFileBytes, pixelData, pixelBytes, expectedIdentity, systemNowMs,
        m_sequence, &reason);
    if (!frame)
    {
        m_lastReason = std::move(reason);
        return nullptr;
    }
    m_sequence = frame->sequence;
    m_cached = std::move(frame);
    m_lastReason.clear();
    return m_cached;
}

void MinecraftGuiSurfaceReader::Clear()
{
    if (m_view != nullptr)
    {
        UnmapViewOfFile(m_view);
        m_view = nullptr;
    }
    if (m_mapping != nullptr)
    {
        CloseHandle(static_cast<HANDLE>(m_mapping));
        m_mapping = nullptr;
    }
    if (m_file != nullptr)
    {
        CloseHandle(static_cast<HANDLE>(m_file));
        m_file = nullptr;
    }
    m_path.clear();
    m_identity = {};
    m_sequence = 0;
    m_cached.reset();
    m_lastReason.clear();
}

const std::string& MinecraftGuiSurfaceReader::LastReason() const
{
    return m_lastReason;
}
} // namespace Kyber
