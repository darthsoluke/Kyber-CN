// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cstddef>
#include <algorithm>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace Kyber
{
struct MinecraftGuiSurfaceIdentity
{
    std::string world;
    std::string session;
    std::string controlSession;
    std::string sceneSession;
    std::string localPlayerId;

    bool operator==(const MinecraftGuiSurfaceIdentity& other) const;
    bool operator!=(const MinecraftGuiSurfaceIdentity& other) const { return !(*this == other); }
};

struct MinecraftGuiSurfaceFrame
{
    MinecraftGuiSurfaceIdentity identity;
    uint64_t sequence = 0;
    uint64_t tick = 0;
    uint64_t createdMs = 0;
    int width = 0;
    int height = 0;
    int guiWidth = 0;
    int guiHeight = 0;
    // RGBA bytes: first a complete black-alpha plane, then a white-alpha plane.
    std::vector<uint8_t> pixels;

    std::string screen;
    bool menuOpen = false;
    bool creative = false;
    int containerId = -1;
    int screenLeft = 0;
    int screenTop = 0;
    int screenWidth = 0;
    int screenHeight = 0;
};

struct MinecraftGuiSurfaceRect
{
    float left = 0, top = 0, width = 0, height = 0;
};

// The native GUI and its virtual pointer share this transform. Match the whole
// captured MC viewport rather than independently rescaling its inventory panel.
inline MinecraftGuiSurfaceRect MinecraftGuiSurfaceFitRect(
    const MinecraftGuiSurfaceFrame& frame, int viewportWidth, int viewportHeight)
{
    if (frame.width <= 0 || frame.height <= 0 || viewportWidth <= 0 || viewportHeight <= 0) return {};
    const float scale = (std::min)(static_cast<float>(viewportWidth) / frame.width,
        static_cast<float>(viewportHeight) / frame.height);
    const float width = frame.width * scale, height = frame.height * scale;
    return { (viewportWidth - width) * 0.5f, (viewportHeight - height) * 0.5f, width, height };
}

namespace MinecraftGuiSurfaceProtocol
{
constexpr size_t HeaderBytes = 4096;
constexpr uint32_t MaximumWidth = 4096;
constexpr uint32_t MaximumHeight = 4096;
constexpr size_t MaximumPixelBytes = static_cast<size_t>(MaximumWidth) * MaximumHeight * 8;
constexpr size_t MaximumFileBytes = HeaderBytes + MaximumPixelBytes;
constexpr size_t MaximumJsonBytes = 4000;

// Validates fixed header fields, bounded JSON metadata, identity, sequence and time.
// Header-only validation is used to serve a still-fresh cached frame without copying
// the large pixel planes on every poll.
std::shared_ptr<MinecraftGuiSurfaceFrame> ValidateHeader(const uint8_t* header, size_t headerBytes,
    uint64_t actualFileBytes, const MinecraftGuiSurfaceIdentity& expectedIdentity, uint64_t nowMs,
    uint64_t previousSequence, bool allowSameSequence, std::string* reason = nullptr);

// Validates both planes and copies their active bytes into the frame. actualFileBytes
// is checked against the protocol's fixed maximum file size.
std::shared_ptr<const MinecraftGuiSurfaceFrame> Validate(const uint8_t* header, size_t headerBytes,
    uint64_t actualFileBytes, const uint8_t* pixelData, size_t pixelDataBytes,
    const MinecraftGuiSurfaceIdentity& expectedIdentity, uint64_t nowMs, uint64_t previousSequence,
    std::string* reason = nullptr);
} // namespace MinecraftGuiSurfaceProtocol

class MinecraftGuiSurfaceReader
{
public:
    MinecraftGuiSurfaceReader() = default;
    ~MinecraftGuiSurfaceReader();
    MinecraftGuiSurfaceReader(const MinecraftGuiSurfaceReader&) = delete;
    MinecraftGuiSurfaceReader& operator=(const MinecraftGuiSurfaceReader&) = delete;

    bool Open(const std::wstring& bridgePath);
    std::shared_ptr<const MinecraftGuiSurfaceFrame> Poll(const MinecraftGuiSurfaceIdentity& expectedIdentity,
        uint64_t systemNowMs);
    void Clear();
    const std::string& LastReason() const;

private:
    void* m_file = nullptr;
    void* m_mapping = nullptr;
    const uint8_t* m_view = nullptr;
    std::wstring m_path;
    MinecraftGuiSurfaceIdentity m_identity;
    uint64_t m_sequence = 0;
    std::shared_ptr<const MinecraftGuiSurfaceFrame> m_cached;
    std::string m_lastReason;
};
} // namespace Kyber
