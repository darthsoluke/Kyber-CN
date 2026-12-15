// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Bridge/MinecraftInputBridge.h>
#include <Bridge/MinecraftHud.h>
#include <SDK/SDK.h>

#include <nlohmann/json.hpp>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cwchar>
#include <mutex>

namespace Kyber
{
namespace
{
constexpr uint32_t AllButtons = 16383;
constexpr uint64_t MaxJsonInteger = 9007199254740991ULL;
constexpr double Degrees = 180.0 / 3.14159265358979323846;
constexpr wchar_t PreviousProcedureProperty[] = L"Kyber.MinecraftBridge.PreviousWindowProcedure";

std::atomic<HWND> s_observedWindow = nullptr;
std::atomic<int64_t> s_mouseX = 0, s_mouseY = 0, s_rawWheel = 0, s_legacyWheel = 0;
std::atomic<uint32_t> s_mousePressed = 0;
std::atomic<uint32_t> s_mouseReleased = 0, s_mouseHeld = 0;
std::atomic<bool> s_rawMouseSeen = false, s_absolutePending = false;
std::atomic<double> s_absoluteX = 0.5, s_absoluteY = 0.5;
std::mutex s_screenEventMutex;
std::array<MinecraftNativeInput::ScreenEvent, 32> s_screenEvents{};
size_t s_screenEventCount = 0;

void QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind kind, int code, int modifiers, int value = 0)
{
    std::lock_guard lock(s_screenEventMutex);
    if (s_screenEventCount == s_screenEvents.size())
    {
        size_t discard = s_screenEvents.size();
        for (size_t index = 0; index < s_screenEventCount; ++index)
        {
            if (s_screenEvents[index].kind == MinecraftNativeInput::ScreenEvent::Kind::MouseMove)
            {
                discard = index;
                break;
            }
        }
        if (discard == s_screenEvents.size())
        {
            if (kind != MinecraftNativeInput::ScreenEvent::Kind::MouseUp && kind != MinecraftNativeInput::ScreenEvent::Kind::KeyUp) return;
            discard = 0;
        }
        std::move(s_screenEvents.begin() + discard + 1, s_screenEvents.begin() + s_screenEventCount, s_screenEvents.begin() + discard);
        --s_screenEventCount;
    }
    s_screenEvents[s_screenEventCount++] = { kind, code, modifiers, value };
}

int ScreenModifiers()
{
    return ((GetKeyState(VK_SHIFT) & 0x8000) ? 1 : 0) | ((GetKeyState(VK_CONTROL) & 0x8000) ? 2 : 0) |
           ((GetKeyState(VK_MENU) & 0x8000) ? 4 : 0) | ((GetKeyState(VK_LWIN) & 0x8000) ? 8 : 0) |
           ((GetKeyState(VK_RWIN) & 0x8000) ? 8 : 0);
}

int GlfwKey(int key)
{
    if ((key >= 'A' && key <= 'Z') || (key >= '0' && key <= '9')) return key;
    if (key >= VK_F1 && key <= VK_F24) return 290 + key - VK_F1;
    switch (key)
    {
    case VK_ESCAPE: return 256; case VK_RETURN: return 257; case VK_TAB: return 258; case VK_BACK: return 259;
    case VK_INSERT: return 260; case VK_DELETE: return 261; case VK_RIGHT: return 262; case VK_LEFT: return 263;
    case VK_DOWN: return 264; case VK_UP: return 265; case VK_PRIOR: return 266; case VK_NEXT: return 267;
    case VK_HOME: return 268; case VK_END: return 269; case VK_CAPITAL: return 280; case VK_SCROLL: return 281;
    case VK_NUMLOCK: return 282; case VK_SNAPSHOT: return 283; case VK_PAUSE: return 284; case VK_SPACE: return 32;
    case VK_SHIFT: return 340; case VK_CONTROL: return 341; case VK_MENU: return 342; case VK_LWIN: return 343; case VK_RWIN: return 347;
    case VK_OEM_1: return 59; case VK_OEM_PLUS: return 61; case VK_OEM_COMMA: return 44; case VK_OEM_MINUS: return 45;
    case VK_OEM_PERIOD: return 46; case VK_OEM_2: return 47; case VK_OEM_3: return 96; case VK_OEM_4: return 91;
    case VK_OEM_5: return 92; case VK_OEM_6: return 93; case VK_OEM_7: return 39;
    default: return -1;
    }
}

void DiscardMouse()
{
    s_mouseX.exchange(0);
    s_mouseY.exchange(0);
    s_rawWheel.exchange(0);
    s_legacyWheel.exchange(0);
    s_mousePressed.exchange(0);
    s_mouseReleased.exchange(0);
    s_mouseHeld.exchange(0);
    std::lock_guard lock(s_screenEventMutex);
    s_screenEventCount = 0;
    s_absolutePending.exchange(false);
}

LRESULT CALLBACK ObserveWindowInput(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    // Observation leaves the game's original procedure responsible for normal
    // input and RIM_INPUT cleanup. No Raw Input registration is replaced, and
    // no assumption is made that Frostbite only receives input through here.
    if (window == s_observedWindow.load() && GetAncestor(GetForegroundWindow(), GA_ROOT) == window)
    {
        if (message == WM_INPUT && GET_RAWINPUT_CODE_WPARAM(wparam) == RIM_INPUT)
        {
            RAWINPUT input = {};
            UINT size = sizeof(input);
            const UINT received = GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT, &input, &size, sizeof(RAWINPUTHEADER));
            if (received != UINT(-1) && received >= sizeof(RAWINPUTHEADER) + sizeof(RAWMOUSE) && input.header.dwSize == received &&
                input.header.dwSize <= sizeof(input) && input.header.dwType == RIM_TYPEMOUSE)
            {
                s_rawMouseSeen = true;
                const auto& mouse = input.data.mouse;
                if ((mouse.usFlags & MOUSE_MOVE_ABSOLUTE) != 0)
                {
                    const bool virtualDesktop = (mouse.usFlags & MOUSE_VIRTUAL_DESKTOP) != 0;
                    const int left = virtualDesktop ? GetSystemMetrics(SM_XVIRTUALSCREEN) : 0;
                    const int top = virtualDesktop ? GetSystemMetrics(SM_YVIRTUALSCREEN) : 0;
                    const int width = GetSystemMetrics(virtualDesktop ? SM_CXVIRTUALSCREEN : SM_CXSCREEN);
                    const int height = GetSystemMetrics(virtualDesktop ? SM_CYVIRTUALSCREEN : SM_CYSCREEN);
                    POINT point = { left + MulDiv(mouse.lLastX, width, 65535), top + MulDiv(mouse.lLastY, height, 65535) };
                    RECT client;
                    if (ScreenToClient(window, &point) && GetClientRect(window, &client) && client.right > 0 && client.bottom > 0)
                    {
                        s_absoluteX = std::clamp(static_cast<double>(point.x) / client.right, 0.0, 1.0);
                        s_absoluteY = std::clamp(static_cast<double>(point.y) / client.bottom, 0.0, 1.0);
                        s_absolutePending = true;
                    }
                }
                else
                {
                    s_mouseX.fetch_add(std::clamp(mouse.lLastX, LONG(-20000), LONG(20000)));
                    s_mouseY.fetch_add(std::clamp(mouse.lLastY, LONG(-20000), LONG(20000)));
                }
                if ((mouse.usButtonFlags & RI_MOUSE_WHEEL) != 0)
                {
                    s_rawWheel.fetch_add(static_cast<SHORT>(mouse.usButtonData));
                }
                uint32_t pressed = 0;
                uint32_t released = 0;
                if ((mouse.usButtonFlags & RI_MOUSE_LEFT_BUTTON_DOWN) != 0)
                {
                    pressed |= MinecraftAttack;
                    s_mouseHeld.fetch_or(1);
                    QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseDown, 0, ScreenModifiers());
                }
                if ((mouse.usButtonFlags & RI_MOUSE_LEFT_BUTTON_UP) != 0) { released |= MinecraftAttack; s_mouseHeld.fetch_and(~1u); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseUp, 0, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_RIGHT_BUTTON_DOWN) != 0)
                {
                    pressed |= MinecraftUse;
                    s_mouseHeld.fetch_or(2);
                    QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseDown, 1, ScreenModifiers());
                }
                if ((mouse.usButtonFlags & RI_MOUSE_RIGHT_BUTTON_UP) != 0) { released |= MinecraftUse; s_mouseHeld.fetch_and(~2u); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseUp, 1, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_MIDDLE_BUTTON_DOWN) != 0)
                {
                    pressed |= MinecraftPick;
                    s_mouseHeld.fetch_or(4);
                    QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseDown, 2, ScreenModifiers());
                }
                if ((mouse.usButtonFlags & RI_MOUSE_MIDDLE_BUTTON_UP) != 0) { released |= MinecraftPick; s_mouseHeld.fetch_and(~4u); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseUp, 2, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_BUTTON_4_DOWN) != 0) { s_mouseHeld.fetch_or(8); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseDown, 3, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_BUTTON_4_UP) != 0) { s_mouseHeld.fetch_and(~8u); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseUp, 3, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_BUTTON_5_DOWN) != 0) { s_mouseHeld.fetch_or(16); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseDown, 4, ScreenModifiers()); }
                if ((mouse.usButtonFlags & RI_MOUSE_BUTTON_5_UP) != 0) { s_mouseHeld.fetch_and(~16u); QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseUp, 4, ScreenModifiers()); }
                s_mousePressed.fetch_or(pressed);
                s_mouseReleased.fetch_or(released);
                if ((mouse.usButtonFlags & RI_MOUSE_WHEEL) != 0)
                {
                    QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::MouseWheel, 0, ScreenModifiers(), static_cast<SHORT>(mouse.usButtonData) / WHEEL_DELTA);
                }
            }
        }
        else if (message == WM_MOUSEWHEEL)
        {
            s_legacyWheel.fetch_add(GET_WHEEL_DELTA_WPARAM(wparam));
        }
        else if (message == WM_KEYDOWN || message == WM_SYSKEYDOWN || message == WM_KEYUP || message == WM_SYSKEYUP)
        {
            const int key = GlfwKey(static_cast<int>(wparam));
            if (key >= 0)
            {
                QueueScreenEvent((message == WM_KEYDOWN || message == WM_SYSKEYDOWN) ? MinecraftNativeInput::ScreenEvent::Kind::KeyDown :
                                                                                     MinecraftNativeInput::ScreenEvent::Kind::KeyUp,
                    key, ScreenModifiers(), static_cast<int>((lparam >> 16) & 0x1ff));
            }
        }
        else if (message == WM_CHAR || message == WM_UNICHAR)
        {
            const uint32_t codepoint = static_cast<uint32_t>(wparam);
            if (codepoint <= 0x10ffff && !(codepoint >= 0xd800 && codepoint <= 0xdfff))
            {
                QueueScreenEvent(MinecraftNativeInput::ScreenEvent::Kind::Character, 0, 0, static_cast<int>(codepoint));
            }
        }
    }
    const auto previous = reinterpret_cast<WNDPROC>(GetPropW(window, PreviousProcedureProperty));
    const LRESULT result =
        previous == nullptr ? DefWindowProcW(window, message, wparam, lparam) : CallWindowProcW(previous, window, message, wparam, lparam);
    if (message == WM_NCDESTROY)
    {
        HWND expected = window;
        s_observedWindow.compare_exchange_strong(expected, nullptr);
        RemovePropW(window, PreviousProcedureProperty);
    }
    return result;
}

void DetachWindow(void* observed)
{
    const HWND window = static_cast<HWND>(observed);
    HWND expected = window;
    s_observedWindow.compare_exchange_strong(expected, nullptr);
    if (window != nullptr && IsWindow(window) && GetWindowLongPtrW(window, GWLP_WNDPROC) == reinterpret_cast<LONG_PTR>(&ObserveWindowInput))
    {
        const auto previous = reinterpret_cast<WNDPROC>(GetPropW(window, PreviousProcedureProperty));
        if (previous != nullptr)
        {
            SetLastError(0);
            if (SetWindowLongPtrW(window, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(previous)) != 0 || GetLastError() == 0)
            {
                RemovePropW(window, PreviousProcedureProperty);
            }
        }
    }
    // If another overlay subclassed after this observer, leave the pinned,
    // disabled forwarding procedure in its chain rather than overwriting it.
    DiscardMouse();
}

bool AttachWindow(HWND window)
{
    if (window == nullptr || !IsWindow(window))
    {
        return false;
    }
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    if (pid != GetCurrentProcessId())
    {
        return false;
    }
    if (GetPropW(window, PreviousProcedureProperty) != nullptr)
    {
        s_observedWindow = window;
        return true;
    }
    const auto previous = reinterpret_cast<WNDPROC>(GetWindowLongPtrW(window, GWLP_WNDPROC));
    if (previous == nullptr || !SetPropW(window, PreviousProcedureProperty, reinterpret_cast<HANDLE>(previous)))
    {
        return false;
    }
    SetLastError(0);
    const LONG_PTR result = SetWindowLongPtrW(window, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(&ObserveWindowInput));
    if (result == 0 && GetLastError() != 0)
    {
        RemovePropW(window, PreviousProcedureProperty);
        return false;
    }
    if (result != 0)
    {
        SetPropW(window, PreviousProcedureProperty, reinterpret_cast<HANDLE>(result));
    }
    DiscardMouse();
    s_rawMouseSeen = false;
    s_observedWindow = window;
    return true;
}

bool Finite(MinecraftPoint value)
{
    return std::isfinite(value.x) && std::isfinite(value.y) && std::isfinite(value.z) && std::abs(value.x) <= 30000000 &&
           std::abs(value.y) <= 30000000 && std::abs(value.z) <= 30000000;
}

MinecraftPoint InverseDirection(const MinecraftCoordinateMapping& mapping, MinecraftPoint value)
{
    const double sine = std::sin(mapping.yawRadians);
    const double cosine = std::cos(mapping.yawRadians);
    MinecraftPoint result = { value.x * cosine - value.z * sine, value.y, value.x * sine + value.z * cosine };
    if (mapping.mirrorZ)
    {
        result.z = -result.z;
    }
    return result;
}

bool NativePose(
    const MinecraftNativeInput& input, const MinecraftCoordinateMapping& mapping, MinecraftPoint& position, double& yaw, double& pitch)
{
    if (!Finite(input.position) || !Finite(input.forward) || !std::isfinite(mapping.scale) || mapping.scale <= 0 || mapping.scale > 100 ||
        !std::isfinite(mapping.yawRadians) || !Finite(mapping.minecraftOrigin) || !Finite(mapping.battlefrontOrigin))
    {
        return false;
    }
    const auto relative =
        InverseDirection(mapping, { input.position.x - mapping.battlefrontOrigin.x, input.position.y - mapping.battlefrontOrigin.y,
                                      input.position.z - mapping.battlefrontOrigin.z });
    position = { mapping.minecraftOrigin.x + relative.x / mapping.scale, mapping.minecraftOrigin.y + relative.y / mapping.scale,
        mapping.minecraftOrigin.z + relative.z / mapping.scale };
    const auto direction = InverseDirection(mapping, input.forward);
    const double length = std::sqrt(direction.x * direction.x + direction.y * direction.y + direction.z * direction.z);
    if (!Finite(position) || !std::isfinite(length) || length < 0.001)
    {
        return false;
    }
    yaw = std::atan2(-direction.x, direction.z) * Degrees;
    pitch = std::asin(std::clamp(-direction.y / length, -1.0, 1.0)) * Degrees;
    return std::isfinite(yaw) && std::isfinite(pitch);
}

bool BattlefrontHost()
{
    wchar_t path[MAX_PATH] = {};
    const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
    if (length == 0 || length >= MAX_PATH)
    {
        return false;
    }
    const wchar_t* name = std::wcsrchr(path, L'\\');
    return _wcsicmp(name == nullptr ? path : name + 1, L"starwarsbattlefrontii.exe") == 0;
}

// This helper has no C++ objects requiring unwinding. The existing SDK fields
// are observed only inside the fingerprint-checked game, and a transitional
// stale pointer invalidates the entire input sample instead of crashing it.
bool ReadSoldier(MinecraftNativeInput& output)
{
    __try
    {
        const auto fail = [&output](MinecraftNativeBodyReason reason) {
            output.soldierReason = reason;
            return false;
        };
        ClientGameContext* context = ClientGameContext::Get();
        if (context == nullptr)
        {
            return fail(MinecraftNativeBodyReason::ContextUnavailable);
        }
        if (context->playerManager == nullptr)
        {
            return fail(MinecraftNativeBodyReason::PlayerManagerUnavailable);
        }
        auto& players = context->playerManager->m_localPlayers;
        output.localPlayerCount = static_cast<uint32_t>(players.size());
        if (players.size() == 0 || players.size() > 4)
        {
            return fail(MinecraftNativeBodyReason::LocalPlayersUnavailable);
        }
        ClientPlayer* player = nullptr;
        for (size_t index = 0; index < players.size(); ++index)
        {
            if (players[index] != nullptr && players[index]->m_localPlayerId == LocalPlayerId_0)
            {
                if (player != nullptr)
                {
                    return fail(MinecraftNativeBodyReason::LocalPlayerAmbiguous);
                }
                player = players[index];
            }
        }
        output.localPlayerIdentity = reinterpret_cast<uintptr_t>(player);
        ClientSoldierEntity* soldier = player == nullptr ? nullptr : player->controlledControllable;
        if (soldier == nullptr)
        {
            return fail(MinecraftNativeBodyReason::ControllableUnavailable);
        }
        const TypeInfo* type = soldier->getType();
        output.bodyTypeIdentity = reinterpret_cast<uintptr_t>(type);
        if (type != nullptr)
        {
            const char* name = type->typeInfoData == nullptr ? nullptr : type->typeInfoData->name;
            for (size_t index = 0; name != nullptr && index + 1 < output.bodyTypeName.size() && name[index] != 0; ++index)
            {
                const unsigned char value = static_cast<unsigned char>(name[index]);
                output.bodyTypeName[index] = value >= 32 && value < 127 ? static_cast<char>(value) : '?';
            }
        }
        if (type != typeInfo_WSClientSoldierEntity)
        {
            return fail(MinecraftNativeBodyReason::TypeUnsupported);
        }
        if (soldier->clientSoldierPrediction == nullptr)
        {
            return fail(MinecraftNativeBodyReason::PredictionUnavailable);
        }
        if (soldier->clientSoldierHealthComponent == nullptr)
        {
            return fail(MinecraftNativeBodyReason::HealthUnavailable);
        }
        output.nativeHealth = soldier->clientSoldierHealthComponent->m_health;
        if (!std::isfinite(output.nativeHealth))
        {
            return fail(MinecraftNativeBodyReason::HealthInvalid);
        }
        if (output.nativeHealth <= 0)
        {
            return fail(MinecraftNativeBodyReason::NotAlive);
        }
        GameRenderer* renderer = GameRenderer::Get();
        if (renderer == nullptr)
        {
            return fail(MinecraftNativeBodyReason::RendererUnavailable);
        }
        if (renderer->renderView == nullptr)
        {
            return fail(MinecraftNativeBodyReason::RenderViewUnavailable);
        }
        const auto& location = soldier->clientSoldierPrediction->Location;
        output.position = { location.x, location.y, location.z };
        const auto& view = *renderer->renderView;
        const auto& camera = view.transform;
        const glm::vec3 direction(camera.forward.x, camera.forward.y, camera.forward.z);
        const float length = glm::length(direction);
        if (!std::isfinite(length) || length < 0.01f)
        {
            return fail(MinecraftNativeBodyReason::CameraForwardInvalid);
        }
        const glm::vec3 unit = direction / length;
        const glm::vec3 origin(camera.trans.x, camera.trans.y, camera.trans.z);
        const glm::vec4 positive = view.viewProjectionMatrix * glm::vec4(origin + unit * 2.0f, 1.0f);
        const glm::vec4 negative = view.viewProjectionMatrix * glm::vec4(origin - unit * 2.0f, 1.0f);
        output.soldierIdentity = reinterpret_cast<uintptr_t>(soldier);
        output.soldierReason =
            MinecraftValidateNativePose(output.position, { direction.x, direction.y, direction.z }, positive.w, negative.w, output.forward);
        return output.soldierReason == MinecraftNativeBodyReason::Ready;
    }
    __except (EXCEPTION_EXECUTE_HANDLER)
    {
        output.soldierReason = MinecraftNativeBodyReason::ReadFault;
        return false;
    }
}

bool Down(int key)
{
    return (GetAsyncKeyState(key) & 0x8000) != 0;
}
} // namespace

const char* MinecraftNativeBodyReasonName(MinecraftNativeBodyReason reason)
{
    switch (reason)
    {
    case MinecraftNativeBodyReason::NotSampled:
        return "not_sampled";
    case MinecraftNativeBodyReason::UnsupportedHost:
        return "unsupported_host";
    case MinecraftNativeBodyReason::ContextUnavailable:
        return "context_unavailable";
    case MinecraftNativeBodyReason::PlayerManagerUnavailable:
        return "player_manager_unavailable";
    case MinecraftNativeBodyReason::LocalPlayersUnavailable:
        return "local_players_unavailable";
    case MinecraftNativeBodyReason::LocalPlayerAmbiguous:
        return "local_player_ambiguous";
    case MinecraftNativeBodyReason::ControllableUnavailable:
        return "controllable_unavailable";
    case MinecraftNativeBodyReason::TypeUnsupported:
        return "controllable_type_unsupported";
    case MinecraftNativeBodyReason::PredictionUnavailable:
        return "prediction_unavailable";
    case MinecraftNativeBodyReason::HealthUnavailable:
        return "health_unavailable";
    case MinecraftNativeBodyReason::HealthInvalid:
        return "health_invalid";
    case MinecraftNativeBodyReason::NotAlive:
        return "not_alive";
    case MinecraftNativeBodyReason::RendererUnavailable:
        return "renderer_unavailable";
    case MinecraftNativeBodyReason::RenderViewUnavailable:
        return "render_view_unavailable";
    case MinecraftNativeBodyReason::CameraForwardInvalid:
        return "camera_forward_invalid";
    case MinecraftNativeBodyReason::CameraProjectionInvalid:
        return "camera_projection_sign_invalid";
    case MinecraftNativeBodyReason::PositionInvalid:
        return "position_invalid";
    case MinecraftNativeBodyReason::ReadFault:
        return "native_read_fault";
    case MinecraftNativeBodyReason::Ready:
        return "ready";
    }
    return "unknown";
}

MinecraftNativeBodyReason MinecraftValidateNativePose(
    MinecraftPoint position, MinecraftPoint cameraForward, double positiveClipW, double negativeClipW, MinecraftPoint& visibleForward)
{
    if (!Finite(position))
    {
        return MinecraftNativeBodyReason::PositionInvalid;
    }
    const double length =
        std::sqrt(cameraForward.x * cameraForward.x + cameraForward.y * cameraForward.y + cameraForward.z * cameraForward.z);
    if (!Finite(cameraForward) || !std::isfinite(length) || length < 0.01)
    {
        return MinecraftNativeBodyReason::CameraForwardInvalid;
    }
    if (!std::isfinite(positiveClipW) || !std::isfinite(negativeClipW) || (positiveClipW > 0.01) == (negativeClipW > 0.01))
    {
        return MinecraftNativeBodyReason::CameraProjectionInvalid;
    }
    const double direction = (positiveClipW > 0.01 ? 1.0 : -1.0) / length;
    visibleForward = { cameraForward.x * direction, cameraForward.y * direction, cameraForward.z * direction };
    return MinecraftNativeBodyReason::Ready;
}

MinecraftNativeInput MinecraftInputGate::Update(MinecraftNativeInput raw)
{
    const uint32_t mousePressed = raw.pressed & (MinecraftAttack | MinecraftUse | MinecraftPick);
    raw.buttons &= AllButtons;
    raw.hotbarDown &= 511;
    raw.f4Pressed = false;
    raw.pressed = 0;
    raw.hotbar = -1;
    if (!raw.foreground)
    {
        Reset();
        raw.buttons = 0;
        raw.mouseHeld = 0;
        raw.mouseReleased = 0;
        raw.screenEventCount = 0;
        raw.hotbarDown = 0;
        raw.wheelDelta = 0;
        raw.cursorReady = false;
        return raw;
    }
    const bool freshFocus = !m_focused;
    if (freshFocus)
    {
        m_focused = true;
        m_f4Down = raw.f4Down;
        m_previousButtons = raw.buttons;
        m_suppressedButtons = raw.buttons;
        m_previousHotbar = raw.hotbarDown;
        m_suppressedHotbar = raw.hotbarDown;
    }
    else
    {
        raw.f4Pressed = raw.f4Down && !m_f4Down;
        m_f4Down = raw.f4Down;
    }
    m_suppressedButtons &= raw.buttons;
    m_suppressedHotbar &= raw.hotbarDown;
    raw.pressed = raw.buttons & ~m_previousButtons & ~m_suppressedButtons;
    if (!freshFocus)
    {
        raw.pressed |= mousePressed & ~m_suppressedButtons;
    }
    const uint16_t hotbarPressed = raw.hotbarDown & ~m_previousHotbar & ~m_suppressedHotbar;
    for (int slot = 0; slot < 9; ++slot)
    {
        if ((hotbarPressed & (1 << slot)) != 0)
        {
            raw.hotbar = slot;
            break;
        }
    }
    m_previousButtons = raw.buttons;
    m_previousHotbar = raw.hotbarDown;
    raw.buttons &= ~m_suppressedButtons;
    return raw;
}

void MinecraftVirtualCursor::Reset()
{
    m_position = { 0.5, 0.5, 0 };
}
void MinecraftVirtualCursor::MoveRelative(int dx, int dy, int viewportWidth, int viewportHeight)
{
    if (viewportWidth > 0 && viewportHeight > 0)
    {
        SetNormalized(m_position.x + static_cast<double>(dx) / viewportWidth, m_position.y + static_cast<double>(dy) / viewportHeight);
    }
}
void MinecraftVirtualCursor::SetNormalized(double x, double y)
{
    if (std::isfinite(x) && std::isfinite(y))
    {
        m_position = { std::clamp(x, 0.0, 1.0), std::clamp(y, 0.0, 1.0), 0 };
    }
}
MinecraftPoint MinecraftVirtualCursor::Position() const
{
    return m_position;
}

void MinecraftInputGate::Reset()
{
    m_focused = false;
    m_f4Down = false;
    m_previousButtons = 0;
    m_suppressedButtons = 0;
    m_previousHotbar = 0;
    m_suppressedHotbar = 0;
}

MinecraftNativeInput MinecraftInputBridge::Sample()
{
    MinecraftNativeInput raw;
    DWORD foregroundPid = 0;
    const HWND foreground = GetForegroundWindow();
    if (foreground != nullptr)
    {
        GetWindowThreadProcessId(foreground, &foregroundPid);
    }
    const bool hostIsBattlefront = BattlefrontHost();
    raw.foreground = foregroundPid == GetCurrentProcessId() && hostIsBattlefront;
    // Keep the native body identity observable while unfocused so Alt-Tab
    // releases control without being mistaken for death or a new map.
    if (hostIsBattlefront)
    {
        raw.soldierValid = ReadSoldier(raw);
    }
    else
    {
        raw.soldierReason = MinecraftNativeBodyReason::UnsupportedHost;
    }
    if (raw.foreground)
    {
        const HWND rootWindow = GetAncestor(foreground, GA_ROOT);
        if (rootWindow != m_observedWindow && raw.soldierValid)
        {
            DetachWindow(m_observedWindow);
            m_observedWindow = AttachWindow(rootWindow) ? rootWindow : nullptr;
        }
        if (!m_mouseFocused)
        {
            DiscardMouse();
            m_wheelRemainder = 0;
            m_mouseFocused = true;
        }
        const int dx = static_cast<int>(std::clamp(s_mouseX.exchange(0), int64_t(-20000), int64_t(20000)));
        const int dy = static_cast<int>(std::clamp(s_mouseY.exchange(0), int64_t(-20000), int64_t(20000)));
        raw.pressed = s_mousePressed.exchange(0);
        raw.mouseReleased = s_mouseReleased.exchange(0);
        raw.mouseHeld = s_mouseHeld.load();
        {
            std::lock_guard lock(s_screenEventMutex);
            raw.screenEventCount = static_cast<uint8_t>(std::min(s_screenEvents.size(), s_screenEventCount));
            std::copy_n(s_screenEvents.begin(), raw.screenEventCount, raw.screenEvents.begin());
            s_screenEventCount = 0;
        }
        const int64_t rawWheel = s_rawWheel.exchange(0), legacyWheel = s_legacyWheel.exchange(0);
        m_wheelRemainder += static_cast<int>(std::clamp(s_rawMouseSeen ? rawWheel : legacyWheel, int64_t(-960), int64_t(960)));
        raw.wheelDelta = m_wheelRemainder / WHEEL_DELTA;
        m_wheelRemainder %= WHEEL_DELTA;
        if (m_menuOpen)
        {
            RECT client;
            if (GetClientRect(rootWindow, &client))
            {
                m_cursor.MoveRelative(dx, dy, client.right, client.bottom);
            }
            if (s_absolutePending.exchange(false))
            {
                m_cursor.SetNormalized(s_absoluteX, s_absoluteY);
            }
        }
        else
        {
            s_absolutePending.exchange(false);
        }
        raw.cursorNormalized = m_cursor.Position();
        raw.cursorReady = m_observedWindow != nullptr && s_rawMouseSeen;
        if ((dx != 0 || dy != 0) && raw.mouseHeld != 0 && raw.screenEventCount < raw.screenEvents.size())
        {
            int button = (raw.mouseHeld & 1) ? 0 : (raw.mouseHeld & 2) ? 1 : (raw.mouseHeld & 4) ? 2 :
                         (raw.mouseHeld & 8) ? 3 : 4;
            raw.screenEvents[raw.screenEventCount++] = { MinecraftNativeInput::ScreenEvent::Kind::MouseDrag, button,
                ScreenModifiers(), 0, static_cast<double>(dx), static_cast<double>(dy) };
        }
        else if ((dx != 0 || dy != 0) && raw.mouseHeld == 0 && raw.screenEventCount < raw.screenEvents.size())
        {
            raw.screenEvents[raw.screenEventCount++] = { MinecraftNativeInput::ScreenEvent::Kind::MouseMove, 0, ScreenModifiers() };
        }
        raw.f4Down = Down(VK_F4);
        const struct
        {
            int key;
            uint32_t button;
        } bindings[] = {
            { VK_LBUTTON, MinecraftAttack },
            { VK_RBUTTON, MinecraftUse },
            { VK_SPACE, MinecraftJump },
            { VK_CONTROL, MinecraftSneak },
            { VK_SHIFT, MinecraftSprint },
            { 'W', MinecraftForward },
            { 'S', MinecraftBack },
            { 'A', MinecraftLeft },
            { 'D', MinecraftRight },
            { 'Q', MinecraftDrop },
            { 'F', MinecraftSwap },
            { 'E', MinecraftInventory },
            { VK_MBUTTON, MinecraftPick },
            { VK_ESCAPE, MinecraftEscape },
        };
        for (const auto& binding : bindings)
        {
            if (Down(binding.key))
            {
                raw.buttons |= binding.button;
            }
        }
        for (int slot = 0; slot < 9; ++slot)
        {
            if (Down('1' + slot))
            {
                raw.hotbarDown |= 1 << slot;
            }
        }
        for (size_t eventIndex = 0; eventIndex < raw.screenEventCount; ++eventIndex)
        {
            raw.screenEvents[eventIndex].cursorX = raw.cursorNormalized.x;
            raw.screenEvents[eventIndex].cursorY = raw.cursorNormalized.y;
            raw.screenEvents[eventIndex].hasCursor = raw.cursorReady;
        }
    }
    else
    {
        m_mouseFocused = false;
        m_wheelRemainder = 0;
        DiscardMouse();
        raw.mouseHeld = 0;
        raw.mouseReleased = 0;
        raw.screenEventCount = 0;
    }
    auto input = m_gate.Update(raw);
    input.mouseLeftPressed = (input.pressed & MinecraftAttack) != 0;
    input.mouseRightPressed = (input.pressed & MinecraftUse) != 0;
    input.shiftDown = (input.buttons & MinecraftSprint) != 0;
    return input;
}

MinecraftInputBridge::~MinecraftInputBridge()
{
    Shutdown();
}
void MinecraftInputBridge::SetMenuOpen(bool open)
{
    if (open != m_menuOpen)
    {
        m_menuOpen = open;
        m_cursor.Reset();
        DiscardMouse();
        m_wheelRemainder = 0;
        m_pendingWheel = 0;
        m_pendingPressed &= ~(MinecraftAttack | MinecraftUse | MinecraftPick);
        m_suppressedButtons |= MinecraftAttack | MinecraftUse | MinecraftPick;
        if (!open)
        {
            m_screenEventHead = m_screenEventCount = 0;
            m_screenEventScene.clear();
            m_screenEventScreen.clear();
            m_screenEventContainer = -1;
            m_lastScreenClick = {};
            m_lastScreenClickButton = -1;
            m_lastScreenClickScreen.clear();
            m_lastScreenClickScene.clear();
        }
    }
}
void MinecraftInputBridge::Shutdown()
{
    DetachWindow(m_observedWindow);
    m_observedWindow = nullptr;
    m_mouseFocused = false;
    m_menuOpen = false;
    m_gate.Reset();
    Reset();
}

BridgeStatus MinecraftInputBridge::Update(SharedMemoryBridge& bridge, const MinecraftNativeInput& input, const std::string& world,
    const std::string& session, const MinecraftCoordinateMapping& mapping, bool sceneActive, std::chrono::steady_clock::time_point now,
    const std::string& sceneSession)
{
    if (!bridge.IsOpen())
    {
        Reset();
        return BridgeStatus::NotOpen;
    }
    if (bridge.GetGeneration() != m_generation || world != m_world || session != m_worldSession)
    {
        Reset();
        m_generation = bridge.GetGeneration();
        m_world = world;
        m_worldSession = session;
    }
    MinecraftPoint position;
    double yaw = 0, pitch = 0;
    const bool active = sceneActive && input.foreground && input.soldierValid && !world.empty() && !session.empty() &&
                        world.size() <= 128 && session.size() <= 128 && NativePose(input, mapping, position, yaw, pitch);
    if (active && !m_active && !m_releasePending)
    {
        const auto stamp = std::chrono::system_clock::now().time_since_epoch().count();
        LARGE_INTEGER counter;
        QueryPerformanceCounter(&counter);
        m_controlSession = std::to_string(GetCurrentProcessId()) + "-" + std::to_string(stamp) + "-" + std::to_string(counter.QuadPart);
        m_sequence = 0;
        m_controlSends = {};
        m_controlSendCursor = 0;
        m_suppressedButtons = input.buttons;
        m_pendingPressed = 0;
        m_pendingHotbar = -1;
        m_pendingWheel = 0;
        m_nextSend = {};
    }
    if (!active)
    {
        m_releasePending = m_releasePending || m_lastSentActive;
        m_pendingPressed = 0;
        m_pendingHotbar = -1;
        m_pendingWheel = 0;
        m_suppressedButtons = 0;
    }
    m_active = active && !m_releasePending;
    m_suppressedButtons &= input.buttons;
    if (m_active)
    {
        const uint32_t gameplayButtons = m_menuOpen ? ~(MinecraftAttack | MinecraftUse | MinecraftPick) : AllButtons;
        m_pendingPressed |= input.pressed & ~m_suppressedButtons & gameplayButtons;
        if (input.hotbar >= 0 && input.hotbar <= 8)
        {
            m_pendingHotbar = input.hotbar;
        }
        if (!m_menuOpen)
        {
            m_pendingWheel = std::clamp(m_pendingWheel + input.wheelDelta, -8, 8);
        }
    }
    // A pending release always precedes any new authorization. It may wait for
    // the file's short lock, while the receiver's 250 ms lease expires safely.
    const bool sendActive = m_active;
    if (!m_releasePending && (!active || now < m_nextSend))
    {
        return BridgeStatus::Ok;
    }
    if (m_sequence >= MaxJsonInteger)
    {
        return BridgeStatus::Corrupt;
    }
    const auto wallTime =
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
    nlohmann::json packet = { { "version", 1 }, { "kind", "control" }, { "world", m_world }, { "session", m_worldSession },
        { "controlSession", m_controlSession }, { "sceneSession", sceneSession }, { "sceneActive", sceneActive },
        { "sceneOrigin", { { "x", mapping.minecraftOrigin.x }, { "y", mapping.minecraftOrigin.y }, { "z", mapping.minecraftOrigin.z } } },
        { "inputSeq", m_sequence + 1 }, { "active", sendActive }, { "ttlMs", 250 }, { "sentAtUnixMs", wallTime },
        { "motionAuthority", "battlefront" },
        // Permission is advertised only by a verified native movement backend.
        // The current BF soldier-following path cannot provide creative flight.
        { "flightControllerReady", false },
        { "buttons", sendActive ? input.buttons & ~m_suppressedButtons &
                                      (m_menuOpen ? ~(MinecraftAttack | MinecraftUse | MinecraftPick) : AllButtons)
                                : 0 },
        { "pressed", sendActive ? m_pendingPressed : 0 }, { "hotbar", sendActive ? m_pendingHotbar : -1 },
        { "wheelDelta", sendActive ? m_pendingWheel : 0 },
        { "pose", { { "x", position.x }, { "y", position.y }, { "z", position.z }, { "yaw", yaw }, { "pitch", pitch } } } };
    if (sendActive && m_mapRayEnabled)
    {
        packet["mapRayActive"] = true;
        const auto& ray = m_mapRayFrame;
        const double normalLength = std::sqrt(ray.normal.x * ray.normal.x + ray.normal.y * ray.normal.y + ray.normal.z * ray.normal.z);
        if (ray.queryId > 0 && ray.queryId <= MaxJsonInteger && ray.createdMs > 0 && wallTime - ray.createdMs <= 100 &&
            ray.createdMs - wallTime <= 50 && (!ray.hit || (Finite(ray.position) && Finite(ray.normal) &&
                normalLength >= 0.99 && normalLength <= 1.01)))
        {
            packet["mapHit"] = { { "queryId", ray.queryId }, { "hit", ray.hit }, { "createdMs", ray.createdMs },
                { "x", ray.position.x }, { "y", ray.position.y }, { "z", ray.position.z },
                { "nx", ray.normal.x }, { "ny", ray.normal.y }, { "nz", ray.normal.z } };
        }
    }
    const auto status = bridge.TrySend(packet.dump(), nullptr, m_generation);
    if (status == BridgeStatus::Ok)
    {
        ++m_sequence;
        ++m_commands;
        m_lastSentActive = sendActive;
        m_releasePending = false;
        if (sendActive)
        {
            m_pendingPressed = 0;
            m_pendingHotbar = -1;
            m_pendingWheel = 0;
            m_lastLease = now;
            m_controlSends[m_controlSendCursor++ % m_controlSends.size()] = { m_sequence, now };
        }
        m_nextSend = now + std::chrono::milliseconds(50);
    }
    else if (status == BridgeStatus::StaleMessage)
    {
        Reset();
    }
    return status;
}

void MinecraftInputBridge::SetMapRay(bool enabled, const MinecraftMapRayFrame& frame)
{
    m_mapRayEnabled = enabled;
    m_mapRayFrame = enabled ? frame : MinecraftMapRayFrame{};
}

BridgeStatus MinecraftInputBridge::TryMenuClick(
    SharedMemoryBridge& bridge, int containerId, int slot, int button, bool shift, std::chrono::steady_clock::time_point now)
{
    if (containerId < 0 || containerId > 32767 || slot < 0 || slot >= 128 || (button != 0 && button != 1))
    {
        return BridgeStatus::InvalidPayload;
    }
    if (!bridge.IsOpen())
    {
        return BridgeStatus::NotOpen;
    }
    if (!m_active || !m_lastSentActive || m_releasePending || m_controlSession.empty() || bridge.GetGeneration() != m_generation ||
        now < m_lastLease || now - m_lastLease >= std::chrono::milliseconds(250))
    {
        return BridgeStatus::StaleMessage;
    }
    if (m_sequence >= MaxJsonInteger)
    {
        return BridgeStatus::Corrupt;
    }
    const auto wallTime =
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
    const nlohmann::json packet = { { "version", 1 }, { "kind", "menu_click" }, { "world", m_world }, { "session", m_worldSession },
        { "controlSession", m_controlSession }, { "inputSeq", m_sequence + 1 }, { "sentAtUnixMs", wallTime }, { "ttlMs", 250 },
        { "containerId", containerId }, { "slot", slot }, { "button", button }, { "shift", shift } };
    const auto status = bridge.TrySend(packet.dump(), nullptr, m_generation);
    if (status == BridgeStatus::Ok)
    {
        ++m_sequence;
        ++m_commands;
    }
    else if (status == BridgeStatus::StaleMessage)
    {
        Reset();
    }
    return status;
}

BridgeStatus MinecraftInputBridge::TryScreenInput(SharedMemoryBridge& bridge, const MinecraftNativeInput& input,
    const MinecraftNativeInput::ScreenEvent& event, const MinecraftHudSnapshot& hud, int renderWidth, int renderHeight,
    const std::string& sceneSession, std::chrono::steady_clock::time_point now)
{
    if (!hud.menuOpen || hud.containerId < 0 || hud.containerId > 32767 || hud.screen.empty() || hud.screen.size() > 128 ||
        hud.guiWidth <= 0 || hud.guiHeight <= 0 || hud.guiWidth > 16384 || hud.guiHeight > 16384 || renderWidth <= 0 || renderHeight <= 0 ||
        sceneSession.empty() || sceneSession.size() > 64 || !std::isfinite(input.cursorNormalized.x) || !std::isfinite(input.cursorNormalized.y))
    {
        return BridgeStatus::InvalidPayload;
    }
    if (!bridge.IsOpen())
    {
        return BridgeStatus::NotOpen;
    }
    if (!m_active || !m_lastSentActive || m_releasePending || m_controlSession.empty() || bridge.GetGeneration() != m_generation ||
        now < m_lastLease || now - m_lastLease >= std::chrono::milliseconds(250))
    {
        return BridgeStatus::StaleMessage;
    }
    std::string action;
    const bool pointer = event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDown ||
                         event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseUp ||
                         event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseWheel ||
                         event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseMove ||
                         event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDrag;
    MinecraftNativeInput pointerInput = input;
    if (event.hasCursor)
    {
        pointerInput.cursorNormalized = { event.cursorX, event.cursorY, 0 };
        pointerInput.cursorReady = true;
    }
    switch (event.kind)
    {
    case MinecraftNativeInput::ScreenEvent::Kind::MouseDown: action = "mouse_down"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::MouseUp: action = "mouse_up"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::MouseWheel: action = "scroll"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::MouseMove: action = "mouse_move"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::MouseDrag: action = "mouse_drag"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::KeyDown: action = "key_down"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::KeyUp: action = "key_up"; break;
    case MinecraftNativeInput::ScreenEvent::Kind::Character: action = "char"; break;
    }
    if ((event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDown || event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseUp ||
            event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDrag) &&
        (event.code < 0 || event.code > 4))
    {
        return BridgeStatus::InvalidPayload;
    }
    if ((event.kind == MinecraftNativeInput::ScreenEvent::Kind::KeyDown || event.kind == MinecraftNativeInput::ScreenEvent::Kind::KeyUp) &&
        (event.code < 0 || event.code > 348 || event.value < 0 || event.value > 511 || event.modifiers < 0 || event.modifiers > 15))
    {
        return BridgeStatus::InvalidPayload;
    }
    if (event.kind == MinecraftNativeInput::ScreenEvent::Kind::Character &&
        (event.value < 0 || event.value > 0x10ffff || (event.value >= 0xd800 && event.value <= 0xdfff)))
    {
        return BridgeStatus::InvalidPayload;
    }
    if (event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseWheel && (event.value < -8 || event.value > 8))
    {
        return BridgeStatus::InvalidPayload;
    }
    MinecraftHudHit hit;
    if (pointer)
    {
        if (!pointerInput.cursorReady || !std::isfinite(pointerInput.cursorNormalized.x) || !std::isfinite(pointerInput.cursorNormalized.y))
        {
            return BridgeStatus::InvalidPayload;
        }
        hit = HitTestMinecraftHud(hud, renderWidth, renderHeight,
            { static_cast<float>(pointerInput.cursorNormalized.x), static_cast<float>(pointerInput.cursorNormalized.y) });
        const bool dragOrRelease = event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseUp ||
                                   event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDrag;
        if (!std::isfinite(hit.screenX) || !std::isfinite(hit.screenY) || hit.screenX < -16384 || hit.screenX > 16384 ||
            hit.screenY < -16384 || hit.screenY > 16384 ||
            (!dragOrRelease && (hit.screenX < 0 || hit.screenX >= hud.guiWidth || hit.screenY < 0 || hit.screenY >= hud.guiHeight)))
        {
            return BridgeStatus::InvalidPayload;
        }
    }
    if (m_sequence >= MaxJsonInteger)
    {
        return BridgeStatus::Corrupt;
    }
    const auto wallTime =
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
    const double panelScale = std::max(1.0, std::min({ 4.0, std::floor(renderWidth / 320.0), std::floor(renderHeight / 240.0) }));
    double deltaScaleX = 1.0 / panelScale, deltaScaleY = 1.0 / panelScale;
    if (hud.nativeGui)
    {
        const auto rect = MinecraftGuiSurfaceFitRect(*hud.nativeGui, renderWidth, renderHeight);
        if (rect.width <= 0 || rect.height <= 0) return BridgeStatus::InvalidPayload;
        deltaScaleX = hud.guiWidth / rect.width;
        deltaScaleY = hud.guiHeight / rect.height;
    }
    nlohmann::json packet = { { "version", 1 }, { "kind", "screen_input" }, { "world", m_world }, { "session", m_worldSession },
        { "controlSession", m_controlSession }, { "sceneSession", sceneSession }, { "inputSeq", m_sequence + 1 },
        { "sentAtUnixMs", wallTime }, { "ttlMs", 250 }, { "containerId", hud.containerId }, { "screen", hud.screen },
        { "creative", hud.creative }, { "guiWidth", hud.guiWidth }, { "guiHeight", hud.guiHeight },
        { "screenLeft", hud.screenLeft }, { "screenTop", hud.screenTop }, { "screenWidth", hud.screenWidth },
        { "screenHeight", hud.screenHeight }, { "action", action }, { "code", event.code },
        { "modifiers", event.modifiers }, { "value", event.value }, { "x", pointer ? hit.screenX : 0.0 },
        { "y", pointer ? hit.screenY : 0.0 }, { "deltaX", event.deltaX * deltaScaleX }, { "deltaY", event.deltaY * deltaScaleY },
        { "doubleClick", event.doubleClick } };
    if (!std::isfinite(event.deltaX) || !std::isfinite(event.deltaY) || std::abs(event.deltaX) > 20000 || std::abs(event.deltaY) > 20000)
    {
        return BridgeStatus::InvalidPayload;
    }
    const auto status = bridge.TrySend(packet.dump(), nullptr, m_generation);
    if (status == BridgeStatus::Ok)
    {
        ++m_sequence;
        ++m_commands;
    }
    else if (status == BridgeStatus::StaleMessage)
    {
        Reset();
    }
    return status;
}

BridgeStatus MinecraftInputBridge::UpdateMenuEvents(SharedMemoryBridge& bridge, const MinecraftNativeInput& input,
    const MinecraftHudSnapshot& hud, int renderWidth, int renderHeight, const std::string& sceneSession,
    std::chrono::steady_clock::time_point now)
{
    if (!m_active || !m_lastSentActive || m_releasePending || !hud.menuOpen || sceneSession.empty() ||
        (m_screenEventScene.size() && m_screenEventScene != sceneSession) ||
        (!m_screenEventScreen.empty() && (m_screenEventScreen != hud.screen || m_screenEventContainer != hud.containerId)))
    {
        m_screenEventHead = m_screenEventCount = 0;
        m_screenEventScene = sceneSession;
        m_screenEventScreen = hud.screen;
        m_screenEventContainer = hud.containerId;
        m_lastScreenClick = {};
        m_lastScreenClickButton = -1;
        m_lastScreenClickScreen.clear();
        m_lastScreenClickScene.clear();
        return BridgeStatus::Ok;
    }
    m_screenEventScene = sceneSession;
    m_screenEventScreen = hud.screen;
    m_screenEventContainer = hud.containerId;
    for (size_t eventIndex = 0; eventIndex < input.screenEventCount && eventIndex < input.screenEvents.size(); ++eventIndex)
    {
        const auto& event = input.screenEvents[eventIndex];
        if (event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseMove && m_screenEventCount)
        {
            const size_t last = (m_screenEventHead + m_screenEventCount - 1) % m_screenEventQueue.size();
            if (m_screenEventQueue[last].kind == MinecraftNativeInput::ScreenEvent::Kind::MouseMove)
            {
                m_screenEventQueue[last] = event;
                continue;
            }
        }
        if (m_screenEventCount == m_screenEventQueue.size())
        {
            if (event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseMove) continue;
            size_t discard = m_screenEventCount;
            for (size_t offset = 0; offset < m_screenEventCount; ++offset)
            {
                if (m_screenEventQueue[(m_screenEventHead + offset) % m_screenEventQueue.size()].kind ==
                    MinecraftNativeInput::ScreenEvent::Kind::MouseMove)
                {
                    discard = offset;
                    break;
                }
            }
            const bool release = event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseUp ||
                                 event.kind == MinecraftNativeInput::ScreenEvent::Kind::KeyUp;
            if (discard == m_screenEventCount && !release) continue;
            if (discard == m_screenEventCount) discard = 0;
            for (size_t offset = discard; offset + 1 < m_screenEventCount; ++offset)
            {
                m_screenEventQueue[(m_screenEventHead + offset) % m_screenEventQueue.size()] =
                    m_screenEventQueue[(m_screenEventHead + offset + 1) % m_screenEventQueue.size()];
            }
            --m_screenEventCount;
        }
        m_screenEventQueue[(m_screenEventHead + m_screenEventCount++) % m_screenEventQueue.size()] = event;
    }
    if (!m_screenEventCount)
    {
        return BridgeStatus::Ok;
    }
    auto event = m_screenEventQueue[m_screenEventHead];
    if (event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDown)
    {
        event.doubleClick = m_lastScreenClickButton == event.code && m_lastScreenClickScreen == hud.screen &&
                            m_lastScreenClickScene == sceneSession && m_lastScreenClick != std::chrono::steady_clock::time_point{} &&
                            now >= m_lastScreenClick && now - m_lastScreenClick <= std::chrono::milliseconds(250);
    }
    const auto status = TryScreenInput(bridge, input, event, hud, renderWidth, renderHeight, sceneSession, now);
    if (status == BridgeStatus::Ok || status == BridgeStatus::InvalidPayload)
    {
        if (status == BridgeStatus::Ok && event.kind == MinecraftNativeInput::ScreenEvent::Kind::MouseDown)
        {
            m_lastScreenClick = now;
            m_lastScreenClickButton = event.code;
            m_lastScreenClickScreen = hud.screen;
            m_lastScreenClickScene = sceneSession;
        }
        m_screenEventHead = (m_screenEventHead + 1) % m_screenEventQueue.size();
        --m_screenEventCount;
    }
    else if (status == BridgeStatus::StaleMessage || status == BridgeStatus::NotOpen)
    {
        m_screenEventHead = m_screenEventCount = 0;
    }
    return status;
}

void MinecraftInputBridge::Reset()
{
    m_mapRayFrame = {};
    m_controlSends = {};
    m_controlSendCursor = 0;
    // Preserve focus priming: a scene reset must not invent an F4 key edge.
    m_active = false;
    m_lastSentActive = false;
    m_releasePending = false;
    m_suppressedButtons = 0;
    m_pendingPressed = 0;
    m_pendingHotbar = -1;
    m_pendingWheel = 0;
    m_screenEventHead = m_screenEventCount = 0;
    m_screenEventScene.clear();
    m_screenEventScreen.clear();
    m_screenEventContainer = -1;
    m_lastScreenClick = {};
    m_lastScreenClickButton = -1;
    m_lastScreenClickScreen.clear();
    m_lastScreenClickScene.clear();
    m_generation = 0;
    m_sequence = 0;
    m_nextSend = {};
    m_lastLease = {};
    m_world.clear();
    m_worldSession.clear();
    m_controlSession.clear();
}

bool MinecraftInputBridge::IsActive() const
{
    return m_active;
}
uint64_t MinecraftInputBridge::CommandsSent() const
{
    return m_commands;
}
const std::string& MinecraftInputBridge::Session() const
{
    return m_controlSession;
}

bool MinecraftInputBridge::HasFreshAcknowledgement(uint64_t sequence, std::chrono::steady_clock::time_point now) const
{
    if (!m_active || !m_lastSentActive || m_releasePending || sequence == 0 || sequence > m_sequence)
    {
        return false;
    }
    // Find the last active control preceding this acknowledged command. The
    // command itself may be menu_click, which intentionally carries no lease.
    const ControlSend* newest = nullptr;
    for (const auto& sent : m_controlSends)
    {
        if (sent.sequence != 0 && sent.sequence <= sequence && (newest == nullptr || sent.sequence > newest->sequence))
        {
            newest = &sent;
        }
    }
    return newest != nullptr && now >= newest->time && now - newest->time <= std::chrono::milliseconds(250);
}
} // namespace Kyber
