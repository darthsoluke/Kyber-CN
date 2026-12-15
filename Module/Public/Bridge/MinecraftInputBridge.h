// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <Bridge/MinecraftCoordinates.h>
#include <Bridge/SharedMemoryBridge.h>

#include <array>
#include <chrono>
#include <cstdint>
#include <string>

namespace Kyber
{
struct MinecraftHudSnapshot;
struct MinecraftMapRayFrame
{
    uint64_t queryId = 0;
    int64_t createdMs = 0;
    bool hit = false;
    MinecraftPoint position;
    MinecraftPoint normal;
};
enum MinecraftControlButton : uint32_t
{
    MinecraftAttack = 1,
    MinecraftUse = 2,
    MinecraftJump = 4,
    MinecraftSneak = 8,
    MinecraftSprint = 16,
    MinecraftForward = 32,
    MinecraftBack = 64,
    MinecraftLeft = 128,
    MinecraftRight = 256,
    MinecraftDrop = 512,
    MinecraftSwap = 1024,
    MinecraftInventory = 2048,
    MinecraftPick = 4096,
    MinecraftEscape = 8192,
};

enum class MinecraftNativeBodyReason
{
    NotSampled,
    UnsupportedHost,
    ContextUnavailable,
    PlayerManagerUnavailable,
    LocalPlayersUnavailable,
    LocalPlayerAmbiguous,
    ControllableUnavailable,
    TypeUnsupported,
    PredictionUnavailable,
    HealthUnavailable,
    HealthInvalid,
    NotAlive,
    RendererUnavailable,
    RenderViewUnavailable,
    CameraForwardInvalid,
    CameraProjectionInvalid,
    PositionInvalid,
    ReadFault,
    Ready,
};
const char* MinecraftNativeBodyReasonName(MinecraftNativeBodyReason reason);
// Pure camera/position validation used by the native sampler. Both sides of the
// camera must have opposite clip.w signs before a visible direction is chosen.
MinecraftNativeBodyReason MinecraftValidateNativePose(
    MinecraftPoint position, MinecraftPoint cameraForward, double positiveClipW, double negativeClipW, MinecraftPoint& visibleForward);

// The native body is read, never teleported or driven by the bridge. Forward is
// the actual visible camera direction, with its sign checked against clip.w.
struct MinecraftNativeInput
{
    bool foreground = false;
    bool soldierValid = false;
    bool f4Down = false;
    bool f4Pressed = false;
    uintptr_t soldierIdentity = 0;
    uintptr_t localPlayerIdentity = 0, bodyTypeIdentity = 0;
    MinecraftNativeBodyReason soldierReason = MinecraftNativeBodyReason::NotSampled;
    std::array<char, 64> bodyTypeName{};
    float nativeHealth = 0;
    uint32_t localPlayerCount = 0;
    MinecraftPoint position;
    MinecraftPoint forward;
    uint32_t buttons = 0;
    uint32_t pressed = 0;
    uint16_t hotbarDown = 0;
    int hotbar = -1;
    MinecraftPoint cursorNormalized = { 0.5, 0.5, 0 };
    bool cursorReady = false;
    int wheelDelta = 0; // Signed notches; positive selects the preceding slot.
    bool mouseLeftPressed = false;
    bool mouseRightPressed = false;
    bool shiftDown = false;
    uint32_t mouseReleased = 0;
    uint32_t mouseHeld = 0;
    struct ScreenEvent
    {
        enum class Kind : uint8_t { MouseDown, MouseUp, MouseWheel, MouseMove, MouseDrag, KeyDown, KeyUp, Character };
        Kind kind = Kind::MouseDown;
        int code = 0, modifiers = 0, value = 0;
        double deltaX = 0, deltaY = 0;
        double cursorX = 0.5, cursorY = 0.5;
        bool hasCursor = false;
        bool doubleClick = false;
    };
    std::array<ScreenEvent, 32> screenEvents{};
    uint8_t screenEventCount = 0;
};

class MinecraftVirtualCursor
{
public:
    void Reset();
    void MoveRelative(int dx, int dy, int viewportWidth, int viewportHeight);
    void SetNormalized(double x, double y);
    MinecraftPoint Position() const;

private:
    MinecraftPoint m_position = { 0.5, 0.5, 0 };
};

// Pure focus/edge handling, also used by the production sampler. Regaining
// focus never turns a key already held in another window into a game action.
class MinecraftInputGate
{
public:
    MinecraftNativeInput Update(MinecraftNativeInput raw);
    void Reset();

private:
    bool m_focused = false;
    bool m_f4Down = false;
    uint32_t m_previousButtons = 0;
    uint32_t m_suppressedButtons = 0;
    uint16_t m_previousHotbar = 0;
    uint16_t m_suppressedHotbar = 0;
};

// Confined to the runtime's game-update thread. Activation belongs to the
// scene's single F4 gate; this component sends bounded, expiring full input
// state and an immediate neutral release when that gate/focus/body is lost.
class MinecraftInputBridge
{
public:
    MinecraftInputBridge() = default;
    ~MinecraftInputBridge();
    MinecraftInputBridge(const MinecraftInputBridge&) = delete;
    MinecraftInputBridge& operator=(const MinecraftInputBridge&) = delete;
    MinecraftNativeInput Sample();
    void SetMenuOpen(bool open);
    // A configured map-ray mode never authorizes fallback to ordinary MC
    // terrain. An absent/stale result is sent as active mode with no hit.
    void SetMapRay(bool enabled, const MinecraftMapRayFrame& frame = {});
    void Shutdown();
    BridgeStatus Update(SharedMemoryBridge& bridge, const MinecraftNativeInput& input, const std::string& world, const std::string& session,
        const MinecraftCoordinateMapping& mapping, bool sceneActive,
        std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now(), const std::string& sceneSession = {});
    // A HUD hit test must use slots from the currently exported Minecraft menu.
    // A click shares the control sequence and never renews its input lease.
    BridgeStatus TryMenuClick(SharedMemoryBridge& bridge, int containerId, int slot, int button, bool shift,
        std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now());
    // Sends one vanilla screen event through the current, acknowledged control
    // lease. GUI coordinates are mapped from the native panel's actual draw
    // transform and the screen geometry exported by Minecraft.
    BridgeStatus TryScreenInput(SharedMemoryBridge& bridge, const MinecraftNativeInput& input,
        const MinecraftNativeInput::ScreenEvent& event, const MinecraftHudSnapshot& hud, int renderWidth, int renderHeight,
        const std::string& sceneSession, std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now());
    BridgeStatus UpdateMenuEvents(SharedMemoryBridge& bridge, const MinecraftNativeInput& input, const MinecraftHudSnapshot& hud,
        int renderWidth, int renderHeight, const std::string& sceneSession,
        std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now());
    void Reset();
    bool IsActive() const;
    uint64_t CommandsSent() const;
    const std::string& Session() const;
    // Matches an actual acknowledged active-control send, not the arrival time
    // of a possibly delayed/coalesced Minecraft status message. Menu clicks do
    // not extend this lease, even when they advance the shared sequence.
    bool HasFreshAcknowledgement(uint64_t sequence, std::chrono::steady_clock::time_point now) const;

private:
    MinecraftInputGate m_gate;
    bool m_active = false;
    bool m_lastSentActive = false;
    bool m_releasePending = false;
    uint32_t m_suppressedButtons = 0;
    uint32_t m_pendingPressed = 0;
    int m_pendingHotbar = -1;
    int m_pendingWheel = 0;
    int m_wheelRemainder = 0;
    uint64_t m_generation = 0;
    uint64_t m_sequence = 0;
    uint64_t m_commands = 0;
    std::chrono::steady_clock::time_point m_nextSend;
    std::chrono::steady_clock::time_point m_lastLease;
    struct ControlSend
    {
        uint64_t sequence = 0;
        std::chrono::steady_clock::time_point time;
    };
    std::array<ControlSend, 16> m_controlSends = {};
    size_t m_controlSendCursor = 0;
    std::string m_world;
    std::string m_worldSession;
    std::string m_controlSession;
    MinecraftVirtualCursor m_cursor;
    bool m_menuOpen = false;
    bool m_mapRayEnabled = false;
    MinecraftMapRayFrame m_mapRayFrame;
    bool m_mouseFocused = false;
    std::array<MinecraftNativeInput::ScreenEvent, 64> m_screenEventQueue{};
    size_t m_screenEventHead = 0, m_screenEventCount = 0;
    std::string m_screenEventScene;
    std::string m_screenEventScreen;
    int m_screenEventContainer = -1;
    std::chrono::steady_clock::time_point m_lastScreenClick;
    int m_lastScreenClickButton = -1;
    std::string m_lastScreenClickScreen, m_lastScreenClickScene;
    void* m_observedWindow = nullptr;
};
} // namespace Kyber
