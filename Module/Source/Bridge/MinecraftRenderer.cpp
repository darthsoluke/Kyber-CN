// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftRenderer.h>
#include <Bridge/MinecraftGuiSurface.h>
#include <Bridge/MinecraftOwnedBlocks.h>

#include <SDK/SDK.h>
#include <MinHook.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <d3dcompiler.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <glm/gtc/matrix_transform.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <deque>
#include <cstring>
#include <condition_variable>
#include <filesystem>
#include <limits>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

namespace Kyber
{
namespace
{
using Microsoft::WRL::ComPtr;
using Clock = std::chrono::steady_clock;
constexpr float Pi = 3.14159265358979323846f;
constexpr size_t MaxVertices = 400000;
constexpr GUID DepthEpochTag = { 0xb3ba8450, 0x8ca0, 0x4e82, { 0x9f, 0xc5, 0x25, 0x80, 0x98, 0xfb, 0x46, 0xf1 } };
struct Vertex
{
    float x, y, z, r, g, b, a, u, v, textured;
};
struct RenderBatch
{
    UINT offset, count;
    ComPtr<ID3D11ShaderResourceView> texture;
};
struct Effect
{
    MinecraftRenderEvent event;
    Clock::time_point born;
};
struct DepthCapture
{
    ID3D11DeviceContext* context = nullptr; // Identity only; never dereferenced after capture.
    ComPtr<ID3D11DeviceContext> contextGuard;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11Texture2D> texture;
    D3D11_DEPTH_STENCIL_VIEW_DESC view{};
    D3D11_TEXTURE2D_DESC desc{};
    glm::mat4 camera{};
    D3D11_VIEWPORT viewport{};
    bool observed = false;
    bool reversedZ = true;
    bool hasColorTarget = false;
};
struct CommandDepth
{
    ComPtr<ID3D11CommandList> commands;
    std::vector<DepthCapture> captures;
    uint64_t serial = 0;
    bool overflow = false;
};
struct RecordedDepth
{
    ComPtr<ID3D11DeviceContext> context;
    std::vector<DepthCapture> captures;
    bool overflow = false;
};
struct ContextFunction
{
    UINT slot = 0;
    void* target = nullptr;
    void* original = nullptr;
    bool enabled = false;
};
struct State
{
    std::mutex inputLock, captureLock, drawLock;
    std::mutex hookLock;
    std::mutex callbacksLock;
    std::condition_variable callbacksIdle;
    std::atomic<uint32_t> callbacks{ 0 };
    std::atomic<bool> enabled{ false };
    std::vector<void*> hookTargets;
    MinecraftRendererConfig config;
    MinecraftRendererStatus status;
    std::vector<MinecraftRenderActor> actors;
    std::vector<MinecraftRenderBlock> blocks;
    MinecraftHudSnapshot hud;
    glm::vec2 cursorNormalized{ 0.5f, 0.5f };
    std::vector<Effect> effects;
    std::deque<std::string> recentIds;
    std::unordered_set<std::string> seenIds;
    std::vector<DepthCapture> captures;
    std::unordered_map<ID3D11DeviceContext*, DepthCapture> boundDepth;
    std::unordered_map<ID3D11DeviceContext*, RecordedDepth> recordedDepth;
    std::unordered_map<ID3D11CommandList*, CommandDepth> commandDepth;
    uint64_t commandSerial = 0;
    std::atomic<uint64_t> captureEpoch{ 1 };
    std::atomic<bool> depthMarkerFailure{ false };
    std::array<ContextFunction, 128> contextFunctions{};
    std::atomic<uint32_t> contextFunctionCount{ 0 };
    std::atomic<uint64_t> presentCalls{ 0 }, immediateDrawCalls{ 0 }, deferredDrawCalls{ 0 }, targetBindCalls{ 0 };
    std::atomic<uint64_t> commandListsFinished{ 0 }, commandListsExecuted{ 0 }, untrackedCommandLists{ 0 };
    std::atomic<uint64_t> depthStateRejects{ 0 }, depthTargetRejects{ 0 }, depthViewportRejects{ 0 }, depthCameraRejects{ 0 };
    std::atomic<uint64_t> observedDepthDraws{ 0 }, depthSizeRejects{ 0 };
    std::atomic<uint64_t> depthRecordingDrops{ 0 };
    std::atomic<uint32_t> lastDepthWidth{ 0 }, lastDepthHeight{ 0 }, lastViewportWidth{ 0 }, lastViewportHeight{ 0 };
    std::atomic<uint32_t> lastDepthComparison{ 0 };
    ComPtr<ID3D11Device> hookedDevice;
    bool depthOverflow = false;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> deferred;
    ComPtr<ID3D11VertexShader> vertexShader;
    ComPtr<ID3D11PixelShader> pixelShader;
    ComPtr<ID3D11PixelShader> nativeGuiPixelShader;
    ComPtr<ID3D11InputLayout> layout;
    ComPtr<ID3D11Buffer> vertices, constants;
    ComPtr<ID3D11RasterizerState> rasterizer;
    ComPtr<ID3D11BlendState> blend, nativeGuiBlend;
    ComPtr<ID3D11SamplerState> sampler;
    std::unordered_map<std::string, ComPtr<ID3D11ShaderResourceView>> textures;
    ComPtr<ID3D11DepthStencilState> solidDepth, particleDepth, hudDepth;
    ComPtr<ID3D11Texture2D> privateDepth;
    ComPtr<ID3D11DepthStencilView> privateView;
    D3D11_TEXTURE2D_DESC privateDesc{};
    D3D11_DEPTH_STENCIL_VIEW_DESC privateViewDesc{};
    ComPtr<ID3D11Texture2D> paddedColor;
    ComPtr<ID3D11RenderTargetView> paddedColorView;
    D3D11_TEXTURE2D_DESC paddedColorDesc{};
    ComPtr<ID3D11Texture2D> nativeGuiBlackTexture, nativeGuiWhiteTexture, nativeGuiBackground;
    ComPtr<ID3D11ShaderResourceView> nativeGuiBlackView, nativeGuiWhiteView, nativeGuiBackgroundView;
    MinecraftGuiSurfaceIdentity nativeGuiIdentity;
    std::weak_ptr<const MinecraftGuiSurfaceFrame> uploadedNativeGuiFrame;
    uint64_t uploadedNativeGuiSequence = 0;
    uint32_t nativeGuiTextureWidth = 0, nativeGuiTextureHeight = 0;
    uint32_t nativeGuiBackgroundWidth = 0, nativeGuiBackgroundHeight = 0;
    DXGI_FORMAT nativeGuiBackgroundFormat = DXGI_FORMAT_UNKNOWN;
    size_t vertexCapacity = 0;
    bool attemptedHooks = false;
    bool depthReversed = true;
    uint32_t rejectedActors = 0;
};
// Process lifetime avoids static destruction while a graphics callback is still active.
State& Data()
{
    static State* state = new State;
    return *state;
}
struct CallbackGuard
{
    CallbackGuard()
    {
        ++Data().callbacks;
    }
    ~CallbackGuard()
    {
        auto& s = Data();
        std::lock_guard<std::mutex> lock(s.callbacksLock);
        if (--s.callbacks == 0)
        {
            s.callbacksIdle.notify_all();
        }
    }
};
thread_local bool s_ownPass = false;
thread_local bool s_replayingCommands = false;
thread_local bool s_inPresent = false;
using PresentFn = HRESULT(STDMETHODCALLTYPE*)(IDXGISwapChain*, UINT, UINT);
using Present1Fn = HRESULT(STDMETHODCALLTYPE*)(IDXGISwapChain1*, UINT, UINT, const DXGI_PRESENT_PARAMETERS*);
using ResizeFn = HRESULT(STDMETHODCALLTYPE*)(IDXGISwapChain*, UINT, UINT, UINT, DXGI_FORMAT, UINT);
using TargetsFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, ID3D11RenderTargetView* const*, ID3D11DepthStencilView*);
using TargetsUavFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, ID3D11RenderTargetView* const*, ID3D11DepthStencilView*, UINT,
    UINT, ID3D11UnorderedAccessView* const*, const UINT*);
PresentFn s_present = nullptr;
Present1Fn s_present1 = nullptr;
ResizeFn s_resize = nullptr;
TargetsFn s_targets = nullptr;
TargetsUavFn s_targetsUav = nullptr;
using DrawFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, UINT);
using DrawIndexedFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, UINT, INT);
using DrawInstancedFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, UINT, UINT, UINT);
using DrawIndexedInstancedFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, UINT, UINT, UINT, INT, UINT);
using DrawAutoFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*);
using DrawIndirectFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, ID3D11Buffer*, UINT);
DrawFn s_draw = nullptr;
DrawIndexedFn s_drawIndexed = nullptr;
DrawInstancedFn s_drawInstanced = nullptr;
DrawIndexedInstancedFn s_drawIndexedInstanced = nullptr;
DrawAutoFn s_drawAuto = nullptr;
DrawIndirectFn s_drawIndirect = nullptr, s_drawIndexedIndirect = nullptr;
using ExecuteFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, ID3D11CommandList*, BOOL);
using ClearStateFn = void(STDMETHODCALLTYPE*)(ID3D11DeviceContext*);
using FinishFn = HRESULT(STDMETHODCALLTYPE*)(ID3D11DeviceContext*, BOOL, ID3D11CommandList**);
ExecuteFn s_execute = nullptr;
ClearStateFn s_clearState = nullptr;
FinishFn s_finish = nullptr;

template<typename Fn>
Fn ContextOriginal(ID3D11DeviceContext* context, UINT slot, Fn fallback)
{
    // Tables keep their original function addresses: MinHook changes code, not COM vtables.
    // Immutable entries are published before enabling each target; no lock in a draw callback.
    void* target = (*reinterpret_cast<void***>(context))[slot];
    auto& s = Data();
    const uint32_t count = s.contextFunctionCount.load(std::memory_order_acquire);
    for (uint32_t i = 0; i < count; ++i)
    {
        const auto& entry = s.contextFunctions[i];
        if (entry.slot == slot && entry.target == target)
        {
            return reinterpret_cast<Fn>(entry.original);
        }
    }
    return fallback;
}

bool Finite(const Vec3& v)
{
    return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z);
}
bool FiniteMatrix(const glm::mat4& m)
{
    for (int i = 0; i < 4; ++i)
    {
        for (int j = 0; j < 4; ++j)
        {
            if (!std::isfinite(m[i][j]))
            {
                return false;
            }
        }
    }
    return true;
}
bool ReadSceneCamera(glm::mat4& camera)
{
    GameRenderer* renderer = GameRenderer::Get();
    if (!renderer || !renderer->renderView || renderer->renderView->fovRad <= 0 || !std::isfinite(renderer->renderView->fovRad))
    {
        return false;
    }
    camera = renderer->renderView->viewProjectionMatrix;
    return FiniteMatrix(camera);
}
// The isolated GPU test can supply a camera without touching engine memory.
// Production exposes no setter and always starts with the SDK reader.
auto s_cameraReader = ReadSceneCamera;
uint64_t ReadDepthEpoch(ID3D11DeviceChild* object)
{
    uint64_t epoch = 0;
    UINT bytes = sizeof(epoch);
    const HRESULT result = object->GetPrivateData(DepthEpochTag, &bytes, &epoch);
    if (result == DXGI_ERROR_NOT_FOUND)
    {
        return 0;
    }
    if (FAILED(result) || bytes != sizeof(epoch))
    {
        Data().depthMarkerFailure = true;
        return 0;
    }
    return epoch;
}
void WriteDepthEpoch(ID3D11DeviceChild* object, uint64_t epoch)
{
    if (FAILED(object->SetPrivateData(DepthEpochTag, epoch ? sizeof(epoch) : 0, epoch ? &epoch : nullptr)))
    {
        Data().depthMarkerFailure = true;
    }
}
bool SameCamera(const glm::mat4& a, const glm::mat4& b)
{
    for (int i = 0; i < 4; ++i)
    {
        for (int j = 0; j < 4; ++j)
        {
            const float tolerance = 0.00001f * (1 + std::abs(a[i][j]));
            if (std::abs(a[i][j] - b[i][j]) > tolerance)
            {
                return false;
            }
        }
    }
    return true;
}
bool DepthMatchesBackBuffer(const DepthCapture& capture, const D3D11_TEXTURE2D_DESC& backBuffer, bool allowAlignedPadding)
{
    if (capture.desc.Height != backBuffer.Height || capture.desc.SampleDesc.Count != backBuffer.SampleDesc.Count ||
        capture.desc.SampleDesc.Quality != backBuffer.SampleDesc.Quality)
    {
        return false;
    }
    if (capture.desc.Width == backBuffer.Width)
    {
        return true;
    }
    if (!allowAlignedPadding || backBuffer.SampleDesc.Count != 1 || backBuffer.SampleDesc.Quality != 0 ||
        backBuffer.Width > std::numeric_limits<UINT>::max() - 3)
    {
        return false;
    }
    const UINT paddedWidth = (backBuffer.Width + 3) & ~UINT(3);
    return paddedWidth > backBuffer.Width && capture.desc.Width == paddedWidth;
}
void Error(const std::string& message)
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    s.status.error = message;
    s.status.depthReady = false;
    s.status.blockDrawnCount = 0;
}
bool Failed(HRESULT hr, const char* operation)
{
    if (SUCCEEDED(hr))
    {
        return false;
    }
    Error(std::string(operation) + " failed (HRESULT " + std::to_string(static_cast<uint32_t>(hr)) + ")");
    return true;
}

void CaptureDepth(ID3D11DeviceContext* context, UINT count, ID3D11RenderTargetView* const* targets, ID3D11DepthStencilView* depth)
{
    if (!Data().enabled || s_ownPass || s_replayingCommands || count == D3D11_KEEP_RENDER_TARGETS_AND_DEPTH_STENCIL)
    {
        return;
    }
    auto& s = Data();
    DepthCapture retiredBinding;
    {
        std::lock_guard<std::mutex> lock(s.captureLock);
        auto bound = s.boundDepth.find(context);
        if (bound != s.boundDepth.end())
        {
            retiredBinding = std::move(bound->second);
            s.boundDepth.erase(bound);
        }
    }
    if (!depth || count > D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT || (count && !targets))
    {
        ++s.depthTargetRejects;
        return;
    }
    DepthCapture candidate;
    candidate.context = context;
    candidate.contextGuard = context;
    context->GetDevice(&candidate.device);
    ComPtr<ID3D11Resource> resource;
    depth->GetResource(&resource);
    if (FAILED(resource.As(&candidate.texture)))
    {
        ++s.depthTargetRejects;
        return;
    }
    candidate.texture->GetDesc(&candidate.desc);
    depth->GetDesc(&candidate.view);
    s.lastDepthWidth = candidate.desc.Width;
    s.lastDepthHeight = candidate.desc.Height;
    if (candidate.desc.ArraySize != 1 || candidate.desc.MipLevels != 1 || candidate.desc.Width < 320 || candidate.desc.Height < 200 ||
        (candidate.view.ViewDimension != D3D11_DSV_DIMENSION_TEXTURE2D && candidate.view.ViewDimension != D3D11_DSV_DIMENSION_TEXTURE2DMS))
    {
        ++s.depthTargetRejects;
        return;
    }
    // A depth-only prepass legitimately has zero color targets. When color targets do exist,
    // validate every nonempty slot; RTV slot zero alone does not establish whether the pass has color.
    for (UINT i = 0; i < count; ++i)
    {
        if (!targets[i])
        {
            continue;
        }
        ComPtr<ID3D11Resource> color;
        ComPtr<ID3D11Texture2D> colorTexture;
        targets[i]->GetResource(&color);
        if (FAILED(color.As(&colorTexture)))
        {
            ++s.depthTargetRejects;
            return;
        }
        D3D11_TEXTURE2D_DESC colorDesc{};
        colorTexture->GetDesc(&colorDesc);
        if (colorDesc.Width != candidate.desc.Width || colorDesc.Height != candidate.desc.Height ||
            colorDesc.SampleDesc.Count != candidate.desc.SampleDesc.Count ||
            colorDesc.SampleDesc.Quality != candidate.desc.SampleDesc.Quality)
        {
            ++s.depthTargetRejects;
            return;
        }
        candidate.hasColorTarget = true;
    }
    std::lock_guard<std::mutex> lock(s.captureLock);
    if (s.boundDepth.size() >= 64)
    {
        // This is a binding cache, not the complete candidate set. Eviction is
        // safe because ObserveDraw queries actual OM state for any cache miss.
        auto oldest = s.boundDepth.begin();
        retiredBinding = std::move(oldest->second);
        s.boundDepth.erase(oldest);
    }
    s.boundDepth[context] = std::move(candidate);
}
void STDMETHODCALLTYPE TargetsHook(ID3D11DeviceContext* c, UINT n, ID3D11RenderTargetView* const* r, ID3D11DepthStencilView* d)
{
    CallbackGuard callback;
    ContextOriginal(c, 33, s_targets)(c, n, r, d);
    try
    {
        if (Data().enabled && !s_ownPass && !s_replayingCommands)
        {
            ++Data().targetBindCalls;
        }
        CaptureDepth(c, n, r, d);
    }
    catch (...)
    {
        Error("Scene depth capture failed");
    }
}
bool StoreDepth(std::vector<DepthCapture>& captures, DepthCapture candidate)
{
    auto previous = std::find_if(
        captures.begin(), captures.end(), [&](const DepthCapture& value) { return value.texture.Get() == candidate.texture.Get(); });
    if (previous != captures.end())
    {
        *previous = std::move(candidate);
    }
    else if (captures.size() < 32)
    {
        captures.push_back(std::move(candidate));
    }
    else
    {
        return false;
    }
    return true;
}

void ObserveDraw(ID3D11DeviceContext* context, const glm::mat4* cameraOverride = nullptr)
{
    if (!Data().enabled || s_ownPass || s_replayingCommands)
    {
        return;
    }
    auto& s = Data();
    const bool deferred = context->GetType() == D3D11_DEVICE_CONTEXT_DEFERRED;
    if (deferred)
    {
        ++s.deferredDrawCalls;
    }
    else
    {
        ++s.immediateDrawCalls;
    }
    DepthCapture candidate;
    bool cachedBinding = false;
    {
        std::lock_guard<std::mutex> lock(s.captureLock);
        auto bound = s.boundDepth.find(context);
        if (bound != s.boundDepth.end())
        {
            if (bound->second.observed)
            {
                return;
            }
            candidate = bound->second;
            cachedBinding = true;
        }
    }
    ComPtr<ID3D11DepthStencilState> state;
    UINT reference = 0;
    context->OMGetDepthStencilState(&state, &reference);
    D3D11_DEPTH_STENCIL_DESC desc{};
    if (state)
    {
        state->GetDesc(&desc);
    }
    else
    {
        desc.DepthEnable = TRUE;
        desc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
        desc.DepthFunc = D3D11_COMPARISON_LESS;
    }
    if (!desc.DepthEnable || desc.DepthWriteMask != D3D11_DEPTH_WRITE_MASK_ALL)
    {
        ++s.depthStateRejects;
        return;
    }
    const bool greater = desc.DepthFunc == D3D11_COMPARISON_GREATER || desc.DepthFunc == D3D11_COMPARISON_GREATER_EQUAL;
    const bool lesser = desc.DepthFunc == D3D11_COMPARISON_LESS || desc.DepthFunc == D3D11_COMPARISON_LESS_EQUAL;
    s.lastDepthComparison = desc.DepthFunc;
    if (!greater && !lesser)
    {
        ++s.depthStateRejects;
        return;
    }
    // Bindings can persist across Present or be restored by command lists without calling a setter.
    // Revalidate the real binding on the first depth-writing draw, rather than trusting cached COM identities.
    std::array<ComPtr<ID3D11RenderTargetView>, D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT> targets;
    ID3D11RenderTargetView* targetPointers[D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT]{};
    ComPtr<ID3D11DepthStencilView> depth;
    context->OMGetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, targetPointers, &depth);
    for (size_t i = 0; i < targets.size(); ++i)
    {
        targets[i].Attach(targetPointers[i]);
    }
    ComPtr<ID3D11Resource> actualResource;
    ComPtr<ID3D11Texture2D> actualTexture;
    if (depth)
    {
        depth->GetResource(&actualResource);
    }
    if (actualResource)
    {
        actualResource.As(&actualTexture);
    }
    if (!cachedBinding || !actualTexture || actualTexture.Get() != candidate.texture.Get())
    {
        CaptureDepth(context, D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, targetPointers, depth.Get());
        std::lock_guard<std::mutex> lock(s.captureLock);
        auto bound = s.boundDepth.find(context);
        if (bound == s.boundDepth.end())
        {
            return;
        }
        candidate = bound->second;
    }
    UINT count = 1;
    context->RSGetViewports(&count, &candidate.viewport);
    const auto& viewport = candidate.viewport;
    s.lastViewportWidth = std::isfinite(viewport.Width) && viewport.Width > 0 ? static_cast<uint32_t>(viewport.Width) : 0;
    s.lastViewportHeight = std::isfinite(viewport.Height) && viewport.Height > 0 ? static_cast<uint32_t>(viewport.Height) : 0;
    if (count != 1 || std::abs(viewport.TopLeftX) > 0.001f || std::abs(viewport.TopLeftY) > 0.001f ||
        std::abs(viewport.Width - candidate.desc.Width) > 0.01f || std::abs(viewport.Height - candidate.desc.Height) > 0.01f ||
        viewport.MinDepth != 0 || viewport.MaxDepth != 1)
    {
        ++s.depthViewportRejects;
        return;
    }
    if (cameraOverride)
    {
        candidate.camera = *cameraOverride;
    }
    else
    {
        if (!s_cameraReader(candidate.camera))
        {
            ++s.depthCameraRejects;
            return;
        }
    }
    if (!FiniteMatrix(candidate.camera))
    {
        ++s.depthCameraRejects;
        return;
    }
    candidate.reversedZ = greater;
    candidate.observed = true;
    std::lock_guard<std::mutex> lock(s.captureLock);
    auto bound = s.boundDepth.find(context);
    if (bound == s.boundDepth.end() || bound->second.texture.Get() != candidate.texture.Get())
    {
        return;
    }
    bound->second.observed = true;
    ++s.observedDepthDraws;
    // The bound cache / pending recording retain context identity. Completed
    // depth metadata needs only the texture, so command caches do not pin contexts.
    candidate.contextGuard.Reset();
    if (deferred)
    {
        if (!s.recordedDepth.count(context) && s.recordedDepth.size() >= 64)
        {
            // Do not let an unsubmitted recording reject an unrelated frame.
            // A constant-size, COM-owned marker survives until Finish, without
            // retaining extra quads or guessing whether an address was reused.
            ++s.depthRecordingDrops;
            WriteDepthEpoch(context, s.captureEpoch.load());
            return;
        }
        auto& recorded = s.recordedDepth[context];
        recorded.context = context; // Prevent COM address reuse before Finish or scene cleanup.
        recorded.overflow |= !StoreDepth(recorded.captures, std::move(candidate));
    }
    else
    {
        s.depthOverflow |= !StoreDepth(s.captures, std::move(candidate));
    }
}

void FinishDepth(ID3D11DeviceContext* context, ID3D11CommandList* commands, BOOL restore)
{
    auto& s = Data();
    if (!s.enabled || s_ownPass || s_replayingCommands)
    {
        return;
    }
    ++s.commandListsFinished;
    const uint64_t droppedEpoch = ReadDepthEpoch(context);
    if (droppedEpoch)
    {
        WriteDepthEpoch(context, 0);
    }
    ComPtr<ID3D11DeviceContext> retainedContext;
    DepthCapture retiredBinding;
    CommandDepth retiredCommand;
    std::lock_guard<std::mutex> lock(s.captureLock);
    auto recorded = s.recordedDepth.find(context);
    const bool dropped = droppedEpoch && droppedEpoch == s.captureEpoch.load();
    if (commands && (recorded != s.recordedDepth.end() || dropped))
    {
        if (s.commandDepth.size() >= 64)
        {
            auto oldest = std::min_element(s.commandDepth.begin(), s.commandDepth.end(),
                [](const auto& a, const auto& b) { return a.second.serial < b.second.serial; });
            retiredCommand = std::move(oldest->second);
            s.commandDepth.erase(oldest);
        }
        CommandDepth value;
        value.commands = commands;
        if (recorded != s.recordedDepth.end())
        {
            value.captures = std::move(recorded->second.captures);
            value.overflow = recorded->second.overflow;
        }
        value.overflow |= dropped;
        value.serial = ++s.commandSerial;
        // If the bounded metadata cache later evicts this list, Execute can
        // still reject its incomplete observation using the list's own marker.
        WriteDepthEpoch(commands, s.captureEpoch.load());
        s.commandDepth[commands] = std::move(value);
    }
    if (recorded != s.recordedDepth.end())
    {
        retainedContext = std::move(recorded->second.context);
    }
    s.recordedDepth.erase(context);
    auto bound = s.boundDepth.find(context);
    if (bound != s.boundDepth.end())
    {
        retiredBinding = std::move(bound->second);
        s.boundDepth.erase(bound);
    }
    // For either native restore mode, a future draw queries actual restored OM state.
    static_cast<void>(restore);
}

void ExecuteDepth(ID3D11DeviceContext* context, ID3D11CommandList* commands)
{
    auto& s = Data();
    if (!s.enabled || s_ownPass || s_replayingCommands)
    {
        return;
    }
    ++s.commandListsExecuted;
    std::lock_guard<std::mutex> lock(s.captureLock);
    auto recorded = s.commandDepth.find(commands);
    if (recorded == s.commandDepth.end())
    {
        ++s.untrackedCommandLists;
        const uint64_t epoch = ReadDepthEpoch(commands);
        s.depthOverflow |= epoch && epoch == s.captureEpoch.load();
    }
    else
    {
        recorded->second.serial = ++s.commandSerial;
        s.depthOverflow |= recorded->second.overflow;
        glm::mat4 camera;
        const bool cameraReady = s_cameraReader(camera) && FiniteMatrix(camera);
        for (auto candidate : recorded->second.captures)
        {
            // A reused list or queued worker recording cannot lend an old camera
            // to this frame. Reject it until its observed camera matches the live scene.
            if (!cameraReady || !SameCamera(candidate.camera, camera))
            {
                ++s.depthCameraRejects;
                continue;
            }
            s.depthOverflow |= !StoreDepth(s.captures, std::move(candidate));
        }
    }
    // Executing a list can restore or mutate OM bindings without a setter callback.
    auto bound = s.boundDepth.find(context);
    if (bound != s.boundDepth.end())
    {
        bound->second.observed = false;
    }
}
void ClearDepthCaptures(State& s)
{
    // Releasing an unfinished context can clear its native pipeline. Let any
    // resulting context callbacks run after captureLock has been released.
    decltype(s.recordedDepth) retiredRecordings;
    decltype(s.commandDepth) retiredCommands;
    decltype(s.boundDepth) retiredBindings;
    {
        std::lock_guard<std::mutex> lock(s.captureLock);
        s.captures.clear();
        retiredRecordings.swap(s.recordedDepth);
        retiredCommands.swap(s.commandDepth);
        retiredBindings.swap(s.boundDepth);
        s.depthOverflow = false;
        ++s.captureEpoch;
        s.depthMarkerFailure = false;
    }
}
void ObserveSafely(ID3D11DeviceContext* c)
{
    try
    {
        ObserveDraw(c);
    }
    catch (...)
    {
        Error("Scene draw depth verification failed");
    }
}
void STDMETHODCALLTYPE DrawHook(ID3D11DeviceContext* c, UINT n, UINT first)
{
    CallbackGuard callback;
    ContextOriginal(c, 13, s_draw)(c, n, first);
    if (n)
    {
        ObserveSafely(c);
    }
}
void STDMETHODCALLTYPE DrawIndexedHook(ID3D11DeviceContext* c, UINT n, UINT first, INT base)
{
    CallbackGuard callback;
    ContextOriginal(c, 12, s_drawIndexed)(c, n, first, base);
    if (n)
    {
        ObserveSafely(c);
    }
}
void STDMETHODCALLTYPE DrawInstancedHook(ID3D11DeviceContext* c, UINT n, UINT instances, UINT first, UINT start)
{
    CallbackGuard callback;
    ContextOriginal(c, 21, s_drawInstanced)(c, n, instances, first, start);
    if (n && instances)
    {
        ObserveSafely(c);
    }
}
void STDMETHODCALLTYPE DrawIndexedInstancedHook(ID3D11DeviceContext* c, UINT n, UINT instances, UINT first, INT base, UINT start)
{
    CallbackGuard callback;
    ContextOriginal(c, 20, s_drawIndexedInstanced)(c, n, instances, first, base, start);
    if (n && instances)
    {
        ObserveSafely(c);
    }
}
void STDMETHODCALLTYPE DrawAutoHook(ID3D11DeviceContext* c)
{
    CallbackGuard callback;
    ContextOriginal(c, 38, s_drawAuto)(c);
    ObserveSafely(c);
}
void STDMETHODCALLTYPE DrawIndirectHook(ID3D11DeviceContext* c, ID3D11Buffer* b, UINT offset)
{
    CallbackGuard callback;
    ContextOriginal(c, 40, s_drawIndirect)(c, b, offset);
    ObserveSafely(c);
}
void STDMETHODCALLTYPE DrawIndexedIndirectHook(ID3D11DeviceContext* c, ID3D11Buffer* b, UINT offset)
{
    CallbackGuard callback;
    ContextOriginal(c, 39, s_drawIndexedIndirect)(c, b, offset);
    ObserveSafely(c);
}
void STDMETHODCALLTYPE ExecuteHook(ID3D11DeviceContext* c, ID3D11CommandList* commands, BOOL restore)
{
    CallbackGuard callback;
    struct ReplayGuard
    {
        bool previous = s_replayingCommands;
        ReplayGuard()
        {
            s_replayingCommands = true;
        }
        ~ReplayGuard()
        {
            s_replayingCommands = previous;
        }
    };
    {
        // The runtime may implement playback by invoking immediate-context
        // methods. Those are execution of already-observed commands, not new
        // draws with a new camera. Publish only the list metadata after replay.
        ReplayGuard replay;
        ContextOriginal(c, 58, s_execute)(c, commands, restore);
    }
    try
    {
        ExecuteDepth(c, commands);
    }
    catch (...)
    {
        Error("Executed scene depth tracking failed");
    }
}
HRESULT STDMETHODCALLTYPE FinishHook(ID3D11DeviceContext* c, BOOL restore, ID3D11CommandList** commands)
{
    CallbackGuard callback;
    HRESULT result = ContextOriginal(c, 114, s_finish)(c, restore, commands);
    if (SUCCEEDED(result))
    {
        try
        {
            FinishDepth(c, commands ? *commands : nullptr, restore);
        }
        catch (...)
        {
            Error("Recorded scene depth tracking failed");
        }
    }
    return result;
}
void STDMETHODCALLTYPE ClearStateHook(ID3D11DeviceContext* c)
{
    CallbackGuard callback;
    ContextOriginal(c, 110, s_clearState)(c);
    if (!Data().enabled || s_ownPass || s_replayingCommands)
    {
        return;
    }
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.captureLock);
    s.boundDepth.erase(c);
}
void STDMETHODCALLTYPE TargetsUavHook(ID3D11DeviceContext* c, UINT n, ID3D11RenderTargetView* const* r, ID3D11DepthStencilView* d,
    UINT start, UINT count, ID3D11UnorderedAccessView* const* u, const UINT* initial)
{
    CallbackGuard callback;
    ContextOriginal(c, 34, s_targetsUav)(c, n, r, d, start, count, u, initial);
    try
    {
        if (Data().enabled && !s_ownPass && !s_replayingCommands)
        {
            ++Data().targetBindCalls;
        }
        CaptureDepth(c, n, r, d);
    }
    catch (...)
    {
        Error("Scene depth capture failed");
    }
}

void Box(std::vector<Vertex>& output, const glm::mat4& pose, glm::vec3 center, glm::vec3 half, glm::vec4 color)
{
    if (output.size() + 36 > MaxVertices)
    {
        return;
    }
    const glm::vec3 corners[] = { { -1, -1, -1 }, { 1, -1, -1 }, { 1, 1, -1 }, { -1, 1, -1 }, { -1, -1, 1 }, { 1, -1, 1 }, { 1, 1, 1 },
        { -1, 1, 1 } };
    const int faces[][4] = { { 4, 5, 6, 7 }, { 1, 0, 3, 2 }, { 0, 4, 7, 3 }, { 5, 1, 2, 6 }, { 3, 7, 6, 2 }, { 0, 1, 5, 4 } };
    const glm::vec3 normals[] = { { 0, 0, 1 }, { 0, 0, -1 }, { -1, 0, 0 }, { 1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 } };
    const int triangle[] = { 0, 1, 2, 0, 2, 3 };
    for (int face = 0; face < 6; ++face)
    {
        glm::vec3 normal = glm::normalize(glm::mat3(pose) * normals[face]);
        const float light = 0.58f + 0.42f * glm::max(0.0f, glm::dot(normal, glm::normalize(glm::vec3(-0.4f, 1, 0.3f))));
        for (int index : triangle)
        {
            glm::vec3 p = glm::vec3(pose * glm::vec4(center + corners[faces[face][index]] * half, 1));
            output.push_back({ p.x, p.y, p.z, color.r * light, color.g * light, color.b * light, color.a });
        }
    }
}
glm::mat4 Pose(glm::vec3 position, float yaw)
{
    return glm::rotate(glm::translate(glm::mat4(1), position), yaw, glm::vec3(0, 1, 0));
}
void Limb(std::vector<Vertex>& v, const glm::mat4& root, glm::vec3 shoulder, glm::vec3 size, float angle, glm::vec4 color)
{
    glm::mat4 pose = glm::rotate(glm::translate(root, shoulder), angle, glm::vec3(1, 0, 0));
    Box(v, pose, { 0, -size.y * 0.5f, 0 }, size * 0.5f, color);
}
void ActorGeometry(std::vector<Vertex>& vertices, const MinecraftRenderActor& actor, float attack)
{
    const bool creeper = actor.type == "minecraft:creeper" || actor.type == "creeper";
    const bool skeleton = actor.type == "minecraft:skeleton" || actor.type == "skeleton";
    const bool zombie = actor.type == "minecraft:zombie" || actor.type == "zombie";
    const float p = actor.height / 32.0f;
    const float width = actor.width / 0.6f;
    glm::mat4 root = Pose(actor.position.ToGlm(), actor.yawRadians);
    const glm::vec4 skin =
        zombie ? glm::vec4(0.30f, 0.52f, 0.22f, 1) : (skeleton ? glm::vec4(0.78f, 0.78f, 0.74f, 1) : glm::vec4(0.66f, 0.43f, 0.31f, 1));
    const glm::vec4 shirt = skeleton ? skin : glm::vec4(0.04f, 0.63f, 0.66f, 1);
    const glm::vec4 pants = skeleton ? skin : glm::vec4(0.20f, 0.20f, 0.55f, 1);
    const glm::vec4 black(0.025f, 0.025f, 0.025f, 1);
    const float walk = std::sin(actor.walkPhase) * 0.65f;
    if (creeper)
    {
        glm::vec4 green(0.29f, 0.66f, 0.24f, 1);
        Box(vertices, root, { 0, 18 * p, 0 }, { 4 * p * width, 6 * p, 2 * p }, green);
        Box(vertices, root, { 0, 28 * p, 0 }, { 4 * p * width, 4 * p, 4 * p }, green);
        for (int side : { -1, 1 })
        {
            for (int depth : { -1, 1 })
            {
                Limb(vertices, root, { side * 2 * p * width, 12 * p, depth * 2 * p }, { 4 * p * width, 12 * p, 4 * p }, walk * side * depth,
                    green);
            }
        }
        for (int side : { -1, 1 })
        {
            Box(vertices, root, { side * 2 * p, 29 * p, 4.05f * p }, { p, p, 0.12f * p }, black);
        }
        Box(vertices, root, { 0, 26.5f * p, 4.05f * p }, { p, 1.5f * p, 0.12f * p }, black);
        for (int side : { -1, 1 })
        {
            Box(vertices, root, { side * 1.5f * p, 25 * p, 4.05f * p }, { 0.5f * p, p, 0.12f * p }, black);
        }
        return;
    }
    const float crouch = actor.crouching ? 3 * p : 0;
    const float legWidth = skeleton ? 2 * p : 4 * p;
    for (int side : { -1, 1 })
    {
        Limb(vertices, root, { side * 2 * p * width, 12 * p - crouch, 0 }, { legWidth * width, 12 * p - crouch, legWidth }, walk * side,
            pants);
    }
    glm::mat4 torso = glm::rotate(glm::translate(root, { 0, 12 * p - crouch, 0 }), actor.crouching ? -0.30f : 0.0f, { 1, 0, 0 });
    Box(vertices, torso, { 0, 6 * p, 0 }, { 4 * p * width, 6 * p, (skeleton ? 1 : 2) * p }, shirt);
    glm::mat4 head = glm::rotate(glm::translate(torso, { 0, 16 * p, 0 }), actor.pitchRadians, { 1, 0, 0 });
    Box(vertices, head, { 0, 0, 0 }, { 4 * p * width, 4 * p, 4 * p }, skin);
    if (!skeleton && !zombie)
    {
        Box(vertices, head, { 0, 3.25f * p, 0 }, { 4.02f * p * width, 0.80f * p, 4.02f * p }, { 0.20f, 0.12f, 0.08f, 1 });
    }
    for (int side : { -1, 1 })
    {
        Box(vertices, head, { side * 2 * p, 0.5f * p, 4.05f * p }, { p, 0.55f * p, 0.10f * p },
            skeleton ? black : glm::vec4(0.92f, 0.92f, 0.90f, 1));
        if (!skeleton)
        {
            Box(vertices, head, { side * 1.6f * p, 0.5f * p, 4.18f * p }, { 0.40f * p, 0.55f * p, 0.10f * p }, { 0.19f, 0.17f, 0.50f, 1 });
        }
    }
    Box(vertices, head, { 0, -2 * p, 4.05f * p }, { 1.4f * p, 0.40f * p, 0.10f * p }, black);
    const float armWidth = (skeleton ? 2 : 4) * p;
    for (int side : { -1, 1 })
    {
        float angle = zombie ? -Pi * 0.5f : -walk * side;
        if (side == 1 && attack > 0)
        {
            angle = -1.8f + 1.5f * std::sin(attack * Pi);
        }
        const glm::vec3 shoulder(side * (4 * p * width + armWidth * width * 0.5f), 24 * p - crouch, 0);
        Limb(vertices, root, shoulder, { armWidth * width, 12 * p, armWidth }, angle, skin);
        if (!skeleton)
        {
            Limb(vertices, root, shoulder, { armWidth * width * 1.02f, 4 * p, armWidth * 1.02f }, angle, shirt);
        }
    }
}
void MeshGeometry(std::vector<Vertex>& vertices, const MinecraftRenderActor& actor, const std::vector<MinecraftMeshQuad>& quads,
    const std::array<float, 4>& color)
{
    const glm::mat4 pose = Pose(actor.position.ToGlm(), actor.yawRadians);
    const int triangle[] = { 0, 1, 2, 0, 2, 3 };
    for (const auto& quad : quads)
    {
        if (vertices.size() + 6 > MaxVertices)
        {
            break;
        }
        const glm::vec3 a(quad[0], quad[1], quad[2]), b(quad[5], quad[6], quad[7]), c(quad[10], quad[11], quad[12]);
        glm::vec3 normal = glm::cross(b - a, c - a);
        const float length = glm::length(normal);
        if (length <= 0.0000001f)
        {
            continue;
        }
        normal = glm::mat3(pose) * (normal / length);
        const float light = 0.68f + 0.32f * glm::max(0.0f, glm::dot(normal, glm::normalize(glm::vec3(-0.4f, 1, 0.3f))));
        for (int index : triangle)
        {
            const size_t offset = index * 5;
            glm::vec3 p = glm::vec3(pose * glm::vec4(quad[offset], quad[offset + 1], quad[offset + 2], 1));
            vertices.push_back(
                { p.x, p.y, p.z, light * color[0], light * color[1], light * color[2], color[3], quad[offset + 3], quad[offset + 4], 1 });
        }
    }
}
ComPtr<ID3D11ShaderResourceView> LoadTexture(State& s, const std::string& rootString, const std::string& relativeString)
{
    if (rootString.empty() || relativeString.empty())
    {
        return {};
    }
    std::filesystem::path relative = std::filesystem::u8path(relativeString);
    if (relative.is_absolute() || relative.has_root_name() || relative.has_root_directory() || relative.extension() != L".png")
    {
        return {};
    }
    std::error_code error;
    const auto root = std::filesystem::weakly_canonical(std::filesystem::u8path(rootString), error);
    if (error || !std::filesystem::is_directory(root, error))
    {
        return {};
    }
    const auto path = std::filesystem::weakly_canonical(root / relative, error);
    if (error)
    {
        return {};
    }
    auto filePart = path.begin();
    for (auto rootPart = root.begin(); rootPart != root.end(); ++rootPart, ++filePart)
    {
        if (filePart == path.end() || _wcsicmp(rootPart->c_str(), filePart->c_str()) != 0)
        {
            return {};
        }
    }
    if (filePart == path.end() || !std::filesystem::is_regular_file(path, error))
    {
        return {};
    }
    const uintmax_t size = std::filesystem::file_size(path, error);
    if (error || !size || size > 16 * 1024 * 1024)
    {
        return {};
    }
    const std::string key = rootString + "\n" + relativeString;
    auto cached = s.textures.find(key);
    if (cached != s.textures.end())
    {
        return cached->second;
    }
    if (s.textures.size() >= 64)
    {
        s.textures.erase(s.textures.begin());
    }
    const HRESULT apartment = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(apartment) && apartment != RPC_E_CHANGED_MODE)
    {
        return {};
    }
    struct ApartmentGuard
    {
        HRESULT result;
        ~ApartmentGuard()
        {
            if (SUCCEEDED(result))
            {
                CoUninitialize();
            }
        }
    } guard{ apartment };
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> converter;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) ||
        FAILED(factory->CreateDecoderFromFilename(path.c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnLoad, &decoder)) ||
        FAILED(decoder->GetFrame(0, &frame)) || FAILED(factory->CreateFormatConverter(&converter)) ||
        FAILED(converter->Initialize(
            frame.Get(), GUID_WICPixelFormat32bppRGBA, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom)))
    {
        return {};
    }
    UINT width = 0, height = 0;
    if (FAILED(converter->GetSize(&width, &height)) || !width || !height || width > 2048 || height > 2048)
    {
        return {};
    }
    std::vector<uint8_t> pixels(static_cast<size_t>(width) * height * 4);
    if (FAILED(converter->CopyPixels(nullptr, width * 4, static_cast<UINT>(pixels.size()), pixels.data())))
    {
        return {};
    }
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA initial{};
    initial.pSysMem = pixels.data();
    initial.SysMemPitch = width * 4;
    ComPtr<ID3D11Texture2D> texture;
    ComPtr<ID3D11ShaderResourceView> view;
    if (FAILED(s.device->CreateTexture2D(&desc, &initial, &texture)) ||
        FAILED(s.device->CreateShaderResourceView(texture.Get(), nullptr, &view)))
    {
        return {};
    }
    s.textures.emplace(key, view);
    return view;
}
uint32_t Seed(const std::string& id)
{
    uint32_t value = 2166136261u;
    for (unsigned char c : id)
    {
        value = (value ^ c) * 16777619u;
    }
    return value;
}
float Random(uint32_t& state)
{
    state = state * 1664525u + 1013904223u;
    return (state >> 8) / 16777216.0f;
}
float Lifetime(MinecraftRenderEventKind kind)
{
    return kind == MinecraftRenderEventKind::Explosion ? 1.8f : (kind == MinecraftRenderEventKind::Projectile ? 2.0f : 0.45f);
}
void EffectGeometry(std::vector<Vertex>& vertices, const Effect& effect, float age)
{
    if (effect.event.kind == MinecraftRenderEventKind::Attack)
    {
        return;
    }
    const auto& e = effect.event;
    if (e.kind == MinecraftRenderEventKind::Projectile)
    {
        auto direction = e.direction.ToGlm();
        const float length = glm::length(direction);
        if (length < 0.0001f)
        {
            return;
        }
        direction /= length;
        for (int i = 0; i < 5; ++i)
        {
            Box(vertices, glm::mat4(1), e.position.ToGlm() + direction * (age * 20.0f - i * 0.07f), { 0.035f, 0.035f, 0.035f },
                { 1, 0.75f, 0.16f, 1 - i * 0.15f });
        }
        return;
    }
    uint32_t random = Seed(e.id);
    const bool explosion = e.kind == MinecraftRenderEventKind::Explosion;
    const int count = explosion ? 40 : 10;
    for (int i = 0; i < count; ++i)
    {
        glm::vec3 direction(Random(random) * 2 - 1, Random(random) * 2 - 1, Random(random) * 2 - 1);
        const float length = glm::length(direction);
        if (length < 0.01f)
        {
            continue;
        }
        direction /= length;
        const float speed = explosion ? e.radius * (1.5f + Random(random) * 2.0f) : (1 + Random(random) * 3);
        glm::vec3 position = e.position.ToGlm() + direction * (age * speed);
        const bool smoke = explosion && i >= 24;
        position.y += smoke ? age * 1.2f : -age * age * 2.0f;
        const float half = smoke ? (0.09f + age * 0.16f) * std::sqrt(e.radius) : 0.035f * (explosion ? 2 : 1);
        glm::vec4 color = smoke ? glm::vec4(0.27f, 0.27f, 0.27f, 0.5f * (1 - age / 1.8f))
                                : glm::vec4(1, 0.35f + Random(random) * 0.45f, 0.08f, 1 - age / Lifetime(e.kind));
        Box(vertices, glm::mat4(1), position, { half, half, half }, color);
    }
}

void ReleaseDevice(State& s)
{
    s.nativeGuiBlackView.Reset();
    s.nativeGuiWhiteView.Reset();
    s.nativeGuiBackgroundView.Reset();
    s.nativeGuiBlackTexture.Reset();
    s.nativeGuiWhiteTexture.Reset();
    s.nativeGuiBackground.Reset();
    s.nativeGuiPixelShader.Reset();
    s.nativeGuiIdentity = {};
    s.uploadedNativeGuiFrame.reset();
    s.uploadedNativeGuiSequence = 0;
    s.nativeGuiTextureWidth = s.nativeGuiTextureHeight = 0;
    s.nativeGuiBackgroundWidth = s.nativeGuiBackgroundHeight = 0;
    s.nativeGuiBackgroundFormat = DXGI_FORMAT_UNKNOWN;
    s.privateView.Reset();
    s.privateDepth.Reset();
    s.paddedColorView.Reset();
    s.paddedColor.Reset();
    s.particleDepth.Reset();
    s.solidDepth.Reset();
    s.hudDepth.Reset();
    s.nativeGuiBlend.Reset();
    s.blend.Reset();
    s.sampler.Reset();
    s.textures.clear();
    s.rasterizer.Reset();
    s.constants.Reset();
    s.vertices.Reset();
    s.layout.Reset();
    s.pixelShader.Reset();
    s.vertexShader.Reset();
    s.deferred.Reset();
    s.device.Reset();
    s.vertexCapacity = 0;
    s.privateDesc = {};
    s.privateViewDesc = {};
    s.paddedColorDesc = {};
}
bool CreatePipeline(State& s, ID3D11Device* device)
{
    ReleaseDevice(s);
    s.device = device;
    const char* shader = R"(
cbuffer Camera : register(b0) { column_major float4x4 viewProjection; };
Texture2D skin : register(t0); SamplerState pointSampler : register(s0);
Texture2D sceneColor : register(t1); Texture2D blackPlane : register(t2); Texture2D whitePlane : register(t3);
struct Input { float3 position : POSITION; float4 color : COLOR; float2 uv : TEXCOORD0; float textured : TEXCOORD1; };
struct Output { float4 position : SV_POSITION; float4 color : COLOR; float2 uv : TEXCOORD0; float textured : TEXCOORD1; };
Output VS(Input value) { Output o; o.position = mul(viewProjection,float4(value.position,1)); o.color = value.color; o.uv = value.uv; o.textured = value.textured; return o; }
float4 PS(Output value) : SV_TARGET { float4 color = value.color; if (value.textured > 0.5) color *= skin.Sample(pointSampler,value.uv); clip(color.a-0.05); return color; }
float4 NativeGuiPS(Output value) : SV_TARGET { float4 background = sceneColor.Load(int3(int2(value.position.xy),0)); float3 black = blackPlane.Sample(pointSampler,value.uv).rgb; float3 white = whitePlane.Sample(pointSampler,value.uv).rgb; return float4(black + (white - black) * background.rgb, background.a); }
)";
    ComPtr<ID3DBlob> vs, ps, nativeGuiPs, errors;
    if (Failed(D3DCompile(shader, strlen(shader), "MinecraftBridge", nullptr, nullptr, "VS", "vs_5_0", D3DCOMPILE_ENABLE_STRICTNESS, 0, &vs,
                   &errors),
            "Minecraft vertex shader compile") ||
        Failed(D3DCompile(shader, strlen(shader), "MinecraftBridge", nullptr, nullptr, "PS", "ps_5_0", D3DCOMPILE_ENABLE_STRICTNESS, 0, &ps,
                   &errors),
            "Minecraft pixel shader compile") ||
        Failed(D3DCompile(shader, strlen(shader), "MinecraftBridge", nullptr, nullptr, "NativeGuiPS", "ps_5_0", D3DCOMPILE_ENABLE_STRICTNESS, 0,
                   &nativeGuiPs, &errors),
            "Native GUI pixel shader compile"))
    {
        return false;
    }
    if (Failed(device->CreateDeferredContext(0, &s.deferred), "Deferred context") ||
        Failed(device->CreateVertexShader(vs->GetBufferPointer(), vs->GetBufferSize(), nullptr, &s.vertexShader), "Vertex shader") ||
        Failed(device->CreatePixelShader(ps->GetBufferPointer(), ps->GetBufferSize(), nullptr, &s.pixelShader), "Pixel shader") ||
        Failed(device->CreatePixelShader(nativeGuiPs->GetBufferPointer(), nativeGuiPs->GetBufferSize(), nullptr, &s.nativeGuiPixelShader),
            "Native GUI pixel shader"))
    {
        return false;
    }
    const D3D11_INPUT_ELEMENT_DESC elements[] = { { "POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 12, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 28, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TEXCOORD", 1, DXGI_FORMAT_R32_FLOAT, 0, 36, D3D11_INPUT_PER_VERTEX_DATA, 0 } };
    if (Failed(device->CreateInputLayout(elements, 4, vs->GetBufferPointer(), vs->GetBufferSize(), &s.layout), "Input layout"))
    {
        return false;
    }
    D3D11_BUFFER_DESC buffer{};
    buffer.ByteWidth = sizeof(glm::mat4);
    buffer.Usage = D3D11_USAGE_DYNAMIC;
    buffer.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    buffer.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (Failed(device->CreateBuffer(&buffer, nullptr, &s.constants), "Camera buffer"))
    {
        return false;
    }
    D3D11_RASTERIZER_DESC raster{};
    raster.FillMode = D3D11_FILL_SOLID;
    raster.CullMode = D3D11_CULL_NONE;
    raster.DepthClipEnable = TRUE;
    if (Failed(device->CreateRasterizerState(&raster, &s.rasterizer), "Rasterizer"))
    {
        return false;
    }
    D3D11_BLEND_DESC blend{};
    blend.RenderTarget[0].BlendEnable = TRUE;
    blend.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
    blend.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    blend.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    blend.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    blend.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_ZERO;
    blend.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    blend.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    D3D11_BLEND_DESC nativeGuiBlend{};
    nativeGuiBlend.RenderTarget[0].BlendEnable = FALSE;
    nativeGuiBlend.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
    nativeGuiBlend.RenderTarget[0].DestBlend = D3D11_BLEND_ZERO;
    nativeGuiBlend.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    nativeGuiBlend.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    nativeGuiBlend.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_ZERO;
    nativeGuiBlend.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    nativeGuiBlend.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    D3D11_SAMPLER_DESC sampler{};
    sampler.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.MaxLOD = D3D11_FLOAT32_MAX;
    sampler.ComparisonFunc = D3D11_COMPARISON_NEVER;
    D3D11_DEPTH_STENCIL_DESC hudDepth{};
    hudDepth.DepthEnable = FALSE;
    hudDepth.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    hudDepth.DepthFunc = D3D11_COMPARISON_ALWAYS;
    return !Failed(device->CreateDepthStencilState(&hudDepth, &s.hudDepth), "HUD depth-disabled state") &&
           !Failed(device->CreateBlendState(&blend, &s.blend), "Blend state") &&
           !Failed(device->CreateBlendState(&nativeGuiBlend, &s.nativeGuiBlend), "Native GUI blend-disabled state") &&
           !Failed(device->CreateSamplerState(&sampler, &s.sampler), "Minecraft point sampler");
}
bool PrepareDepth(State& s, const DepthCapture& source, bool reversed)
{
    if (!s.solidDepth || s.depthReversed != reversed)
    {
        s.solidDepth.Reset();
        s.particleDepth.Reset();
        D3D11_DEPTH_STENCIL_DESC depth{};
        depth.DepthEnable = TRUE;
        depth.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
        depth.DepthFunc = reversed ? D3D11_COMPARISON_GREATER_EQUAL : D3D11_COMPARISON_LESS_EQUAL;
        if (Failed(s.device->CreateDepthStencilState(&depth, &s.solidDepth), "Actor depth state"))
        {
            return false;
        }
        depth.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
        if (Failed(s.device->CreateDepthStencilState(&depth, &s.particleDepth), "Particle depth state"))
        {
            return false;
        }
        s.depthReversed = reversed;
    }
    auto desired = source.desc;
    desired.Usage = D3D11_USAGE_DEFAULT;
    desired.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    desired.CPUAccessFlags = 0;
    desired.MiscFlags = 0;
    auto view = source.view;
    view.Flags = 0;
    if (!s.privateDepth || memcmp(&s.privateDesc, &desired, sizeof(desired)) || memcmp(&s.privateViewDesc, &view, sizeof(view)))
    {
        s.privateView.Reset();
        s.privateDepth.Reset();
        if (Failed(s.device->CreateTexture2D(&desired, nullptr, &s.privateDepth), "Private depth texture") ||
            Failed(s.device->CreateDepthStencilView(s.privateDepth.Get(), &view, &s.privateView), "Private depth view"))
        {
            return false;
        }
        s.privateDesc = desired;
        s.privateViewDesc = view;
    }
    return true;
}
bool Upload(State& s, const std::vector<Vertex>& vertices, const glm::mat4& camera)
{
    if (vertices.size() > s.vertexCapacity)
    {
        s.vertices.Reset();
        s.vertexCapacity = std::min(MaxVertices, std::max<size_t>(vertices.size(), 4096));
        D3D11_BUFFER_DESC desc{};
        desc.ByteWidth = static_cast<UINT>(s.vertexCapacity * sizeof(Vertex));
        desc.Usage = D3D11_USAGE_DYNAMIC;
        desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        if (Failed(s.device->CreateBuffer(&desc, nullptr, &s.vertices), "Minecraft vertex buffer"))
        {
            return false;
        }
    }
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (Failed(s.deferred->Map(s.vertices.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped), "Vertex upload"))
    {
        return false;
    }
    memcpy(mapped.pData, vertices.data(), vertices.size() * sizeof(Vertex));
    s.deferred->Unmap(s.vertices.Get(), 0);
    if (Failed(s.deferred->Map(s.constants.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped), "Camera upload"))
    {
        return false;
    }
    memcpy(mapped.pData, &camera, sizeof(camera));
    s.deferred->Unmap(s.constants.Get(), 0);
    return true;
}
void AppendActors(State& s, const std::string& textureRoot, const std::vector<MinecraftRenderActor>& actors,
    const std::vector<Effect>& effects, Clock::time_point now, std::vector<Vertex>& geometry, std::vector<RenderBatch>& batches,
    uint32_t& skipped)
{
    skipped = 0;
    for (const auto& actor : actors)
    {
        bool incomplete = false;
        if (!actor.meshParts.empty() || !actor.quads.empty())
        {
            size_t quads = actor.quads.size();
            for (const auto& part : actor.meshParts)
            {
                quads += part.quads.size();
            }
            if (quads * 6 > MaxVertices - geometry.size())
            {
                ++skipped;
                continue;
            }
            const auto append = [&](const auto& values, const std::string& file, const std::array<float, 4>& color) {
                if (values.empty())
                {
                    return;
                }
                auto texture = LoadTexture(s, textureRoot, file);
                if (!texture)
                {
                    incomplete = true;
                    return;
                }
                const UINT first = static_cast<UINT>(geometry.size());
                MeshGeometry(geometry, actor, values, color);
                const UINT count = static_cast<UINT>(geometry.size()) - first;
                if (count)
                {
                    batches.push_back({ first, count, std::move(texture) });
                }
                else
                {
                    incomplete = true;
                }
            };
            if (!actor.meshParts.empty())
            {
                for (const auto& part : actor.meshParts)
                {
                    append(part.quads, part.textureFile, part.color);
                }
            }
            else
            {
                append(actor.quads, actor.textureFile, { 1, 1, 1, 1 });
            }
            if (!quads)
            {
                incomplete = true;
            }
        }
        else
        {
            float attack = actor.attackProgress;
            for (const auto& effect : effects)
            {
                if (effect.event.kind == MinecraftRenderEventKind::Attack && effect.event.actorId == actor.id)
                {
                    attack =
                        std::clamp(std::chrono::duration<float>(now - effect.born).count() / Lifetime(effect.event.kind), 0.001f, 0.999f);
                }
            }
            const UINT first = static_cast<UINT>(geometry.size());
            ActorGeometry(geometry, actor, attack);
            const UINT count = static_cast<UINT>(geometry.size()) - first;
            if (count)
            {
                batches.push_back({ first, count, {} });
            }
            else
            {
                incomplete = true;
            }
        }
        if (incomplete)
        {
            ++skipped;
        }
    }
}

void AppendBlocks(State& s, const std::string& textureRoot, const std::vector<MinecraftRenderBlock>& blocks, std::vector<Vertex>& geometry,
    std::vector<RenderBatch>& batches, uint32_t& skipped, uint32_t& drawn)
{
    skipped = drawn = 0;
    for (const auto& block : blocks)
    {
        size_t quads = 0;
        for (const auto& part : block.meshParts)
        {
            quads += part.quads.size();
        }
        if (!quads || geometry.size() > MaxVertices || quads * 6 > MaxVertices - geometry.size())
        {
            ++skipped;
            continue;
        }
        MinecraftRenderActor model;
        model.position = block.position;
        bool incomplete = false, submitted = false;
        for (const auto& part : block.meshParts)
        {
            auto texture = LoadTexture(s, textureRoot, part.textureFile);
            if (!texture)
            {
                incomplete = true;
                continue; // A missing native block texture never produces a fake white cube.
            }
            const UINT first = static_cast<UINT>(geometry.size());
            MeshGeometry(geometry, model, part.quads, part.color);
            const UINT count = static_cast<UINT>(geometry.size()) - first;
            if (count)
            {
                batches.push_back({ first, count, std::move(texture) });
                submitted = true;
            }
            else
            {
                incomplete = true;
            }
        }
        if (incomplete)
        {
            ++skipped;
        }
        if (submitted)
        {
            ++drawn;
        }
    }
}

// Shared by the game pass and WARP tests. Records on a separate deferred
// context; ExecuteCommandList(TRUE) restores the game's immediate state.
bool RecordWorld(State& s, ID3D11RenderTargetView* target, const D3D11_VIEWPORT& viewport, const DepthCapture& capture,
    const std::vector<Vertex>& geometry, const std::vector<RenderBatch>& batches, UINT solidCount)
{
    s.deferred->ClearState();
    s.deferred->CopyResource(s.privateDepth.Get(), capture.texture.Get());
    if (!Upload(s, geometry, capture.camera))
    {
        s.deferred->ClearState();
        return false;
    }
    s.deferred->OMSetRenderTargets(1, &target, s.privateView.Get());
    s.deferred->RSSetViewports(1, &viewport);
    s.deferred->RSSetState(s.rasterizer.Get());
    s.deferred->OMSetBlendState(s.blend.Get(), nullptr, 0xffffffff);
    s.deferred->IASetInputLayout(s.layout.Get());
    s.deferred->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    UINT stride = sizeof(Vertex), offset = 0;
    ID3D11Buffer* buffer = s.vertices.Get();
    s.deferred->IASetVertexBuffers(0, 1, &buffer, &stride, &offset);
    s.deferred->VSSetShader(s.vertexShader.Get(), nullptr, 0);
    s.deferred->PSSetShader(s.pixelShader.Get(), nullptr, 0);
    buffer = s.constants.Get();
    s.deferred->VSSetConstantBuffers(0, 1, &buffer);
    s.deferred->SetPredication(nullptr, FALSE);
    ID3D11SamplerState* sampler = s.sampler.Get();
    s.deferred->PSSetSamplers(0, 1, &sampler);
    s.deferred->OMSetDepthStencilState(s.solidDepth.Get(), 0);
    for (const auto& batch : batches)
    {
        ID3D11ShaderResourceView* texture = batch.texture.Get();
        s.deferred->PSSetShaderResources(0, 1, &texture);
        s.deferred->Draw(batch.count, batch.offset);
    }
    ID3D11ShaderResourceView* emptyTexture = nullptr;
    s.deferred->PSSetShaderResources(0, 1, &emptyTexture);
    s.deferred->OMSetDepthStencilState(s.particleDepth.Get(), 0);
    if (geometry.size() > solidCount)
    {
        s.deferred->Draw(static_cast<UINT>(geometry.size()) - solidCount, solidCount);
    }
    return true;
}

bool EnsurePaddedColorTarget(State& s, ID3D11Device* device, const D3D11_TEXTURE2D_DESC& backDesc, const DepthCapture& capture)
{
    auto desired = backDesc;
    desired.Width = capture.desc.Width;
    desired.Usage = D3D11_USAGE_DEFAULT;
    desired.BindFlags = D3D11_BIND_RENDER_TARGET;
    desired.CPUAccessFlags = 0;
    desired.MiscFlags = 0;
    if (!s.paddedColor || memcmp(&s.paddedColorDesc, &desired, sizeof(desired)))
    {
        s.paddedColorView.Reset();
        s.paddedColor.Reset();
        if (Failed(device->CreateTexture2D(&desired, nullptr, &s.paddedColor), "Aligned scene color target") ||
            Failed(device->CreateRenderTargetView(s.paddedColor.Get(), nullptr, &s.paddedColorView), "Aligned scene color view"))
        {
            return false;
        }
        s.paddedColorDesc = desired;
    }
    return true;
}

bool ExecuteWorldPass(State& s, ID3D11DeviceContext* immediate, ID3D11Texture2D* back, const D3D11_TEXTURE2D_DESC& backDesc,
    const DepthCapture& capture, bool allowAlignedPadding, const std::vector<Vertex>& geometry,
    const std::vector<RenderBatch>& batches, UINT solidCount)
{
    if (!DepthMatchesBackBuffer(capture, backDesc, allowAlignedPadding))
    {
        Error("Scene depth dimensions do not map to the swapchain target");
        return false;
    }
    const bool padded = capture.desc.Width != backDesc.Width;
    ComPtr<ID3D11RenderTargetView> backView;
    ID3D11RenderTargetView* target = nullptr;
    if (padded)
    {
        if (!EnsurePaddedColorTarget(s, s.device.Get(), backDesc, capture))
        {
            return false;
        }
        const D3D11_BOX backRegion{ 0, 0, 0, backDesc.Width, backDesc.Height, 1 };
        // Seed the intermediate so alpha blending retains the native scene in the visible region.
        s.deferred->ClearState();
        s.deferred->CopySubresourceRegion(s.paddedColor.Get(), 0, 0, 0, 0, back, 0, &backRegion);
        target = s.paddedColorView.Get();
    }
    else
    {
        if (Failed(s.device->CreateRenderTargetView(back, nullptr, &backView), "Back buffer target"))
        {
            return false;
        }
        target = backView.Get();
    }
    if (!RecordWorld(s, target, capture.viewport, capture, geometry, batches, solidCount))
    {
        return false;
    }
    if (padded)
    {
        s.deferred->OMSetRenderTargets(0, nullptr, nullptr);
        const D3D11_BOX visibleRegion{ 0, 0, 0, backDesc.Width, backDesc.Height, 1 };
        s.deferred->CopySubresourceRegion(back, 0, 0, 0, 0, s.paddedColor.Get(), 0, &visibleRegion);
    }
    ComPtr<ID3D11CommandList> commands;
    if (Failed(s.deferred->FinishCommandList(FALSE, &commands), "Minecraft render command list"))
    {
        return false;
    }
    // ExecuteCommandList(TRUE) restores the game's immediate state. The padded path
    // copies only the visible left region back from a color target matching the scene depth.
    immediate->ExecuteCommandList(commands.Get(), TRUE);
    return true;
}

bool EnsureContextHooks(ID3D11Device* device, ID3D11DeviceContext* immediate);

void Render(IDXGISwapChain* swap)
{
    auto& s = Data();
    std::lock_guard<std::mutex> drawLock(s.drawLock);
    if (!s.enabled)
    {
        return;
    }
    if (s.depthMarkerFailure)
    {
        Error("Scene depth metadata failed; waiting for scene reset before selecting incomplete captures");
        return;
    }
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> immediate;
    ComPtr<ID3D11Texture2D> back;
    if (FAILED(swap->GetDevice(IID_PPV_ARGS(&device))))
    {
        return;
    }
    device->GetImmediateContext(&immediate);
    if (!EnsureContextHooks(device.Get(), immediate.Get()))
    {
        Error("Cannot attach the actual DirectX 11 context implementations; inspect contextHookError");
        return;
    }
    if (FAILED(swap->GetBuffer(0, IID_PPV_ARGS(&back))))
    {
        return;
    }
    D3D11_TEXTURE2D_DESC backDesc{};
    back->GetDesc(&backDesc);
    MinecraftRendererConfig config;
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        config = s.config;
        s.status.viewportWidth = backDesc.Width;
        s.status.viewportHeight = backDesc.Height;
    }
    DepthCapture capture;
    std::vector<DepthCapture> eligible;
    decltype(s.boundDepth) retiredBindings;
    bool overflow = false, wrongComparison = false;
    {
        std::lock_guard<std::mutex> lock(s.captureLock);
        for (const auto& candidate : s.captures)
        {
            if (candidate.device.Get() == device.Get() &&
                DepthMatchesBackBuffer(candidate, backDesc, config.allowAlignedSceneDepthPadding))
            {
                if (candidate.reversedZ == config.reversedZ)
                {
                    eligible.push_back(candidate);
                }
                else
                {
                    wrongComparison = true;
                }
            }
            else if (candidate.device.Get() == device.Get())
            {
                ++s.depthSizeRejects;
            }
        }
        // A scene depth must have been bound in this frame; never use depth from an old camera/level.
        s.captures.erase(
            std::remove_if(s.captures.begin(), s.captures.end(), [&](const DepthCapture& c) { return c.device.Get() == device.Get(); }),
            s.captures.end());
        for (auto entry = s.boundDepth.begin(); entry != s.boundDepth.end();)
        {
            if (entry->second.device.Get() == device.Get())
            {
                retiredBindings.emplace(entry->first, std::move(entry->second));
                entry = s.boundDepth.erase(entry);
            }
            else
            {
                ++entry;
            }
        }
        overflow = s.depthOverflow;
        s.depthOverflow = false;
    }
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.depthCandidates = static_cast<uint32_t>(eligible.size());
        s.status.depthOnlyCandidates = s.status.colorDepthCandidates = 0;
        s.status.sourceViewportWidth = s.status.sourceViewportHeight = s.status.depthPaddingPixels = 0;
        s.status.depthSource.clear();
        for (const auto& candidate : eligible)
        {
            if (candidate.hasColorTarget)
            {
                ++s.status.colorDepthCandidates;
            }
            else
            {
                ++s.status.depthOnlyCandidates;
            }
        }
    }
    if (s.depthMarkerFailure)
    {
        Error("Scene depth metadata failed; waiting for scene reset before selecting incomplete captures");
        return;
    }
    if (overflow)
    {
        Error("Scene depth capture capacity exceeded; refusing an incomplete depth selection");
        return;
    }
    if (eligible.empty())
    {
        Error(wrongComparison ? "Scene depth comparison differs from configured reversedZ"
                              : "No verified scene depth: inspect draw, command-list and depth rejection counters");
        return;
    }
    if (config.sceneDepthIndex < 0)
    {
        if (eligible.size() != 1)
        {
            Error("Ambiguous scene depth resources; inspect the live scene before setting sceneDepthIndex");
            return;
        }
        capture = eligible.front();
    }
    else
    {
        if (static_cast<size_t>(config.sceneDepthIndex) >= eligible.size())
        {
            Error("Configured sceneDepthIndex is unavailable in this frame");
            return;
        }
        capture = eligible[config.sceneDepthIndex];
    }
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.sourceViewportWidth = static_cast<uint32_t>(capture.viewport.Width);
        s.status.sourceViewportHeight = static_cast<uint32_t>(capture.viewport.Height);
        s.status.depthPaddingPixels = capture.desc.Width - backDesc.Width;
    }
    std::vector<MinecraftRenderActor> actors;
    std::vector<MinecraftRenderBlock> blocks;
    std::vector<Effect> effects;
    const auto now = Clock::now();
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.effects.erase(std::remove_if(s.effects.begin(), s.effects.end(),
                            [&](const Effect& e) { return std::chrono::duration<float>(now - e.born).count() > Lifetime(e.event.kind); }),
            s.effects.end());
        actors = s.actors;
        blocks = s.blocks;
        effects = s.effects;
        s.status.depthReady = true;
        s.status.error.clear();
        s.status.actorCount = static_cast<uint32_t>(actors.size());
        s.status.effectCount = static_cast<uint32_t>(effects.size());
        s.status.blockCount = static_cast<uint32_t>(blocks.size());
        s.status.blockDrawnCount = 0;
        s.status.depthSource = capture.hasColorTarget ? "color-and-depth" : "depth-only";
    }
    if (actors.empty() && effects.empty() && blocks.empty())
    {
        return;
    }
    if (s.device.Get() != device.Get() || !s.vertexShader)
    {
        if (!CreatePipeline(s, device.Get()))
        {
            ReleaseDevice(s);
            return;
        }
    }
    if (!PrepareDepth(s, capture, config.reversedZ))
    {
        return;
    }
    std::vector<Vertex> geometry;
    geometry.reserve(actors.size() * 500 + effects.size() * 1440);
    std::vector<RenderBatch> batches;
    uint32_t skippedDraw = 0;
    AppendActors(s, config.textureRoot, actors, effects, now, geometry, batches, skippedDraw);
    uint32_t skippedBlocks = 0, drawnBlocks = 0;
    AppendBlocks(s, config.textureRoot, blocks, geometry, batches, skippedBlocks, drawnBlocks);
    const UINT solidCount = static_cast<UINT>(geometry.size());
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.skippedActors = s.rejectedActors + skippedDraw;
        s.status.skippedBlocks = skippedBlocks;
        s.status.blockError = skippedBlocks ? "Some bridge-owned block parts skipped: missing texture or geometry capacity" : "";
        if (skippedDraw)
        {
            s.status.error = "Some actors or material parts skipped: invalid/missing exported texture or geometry capacity";
        }
    }
    GameRenderer* renderer = GameRenderer::Get();
    glm::vec3 cameraPosition = renderer && renderer->renderView ? renderer->renderView->cameraPos : glm::vec3(0);
    std::sort(effects.begin(), effects.end(), [&](const Effect& a, const Effect& b) {
        return glm::length(a.event.position.ToGlm() - cameraPosition) > glm::length(b.event.position.ToGlm() - cameraPosition);
    });
    for (const auto& effect : effects)
    {
        EffectGeometry(geometry, effect, std::chrono::duration<float>(now - effect.born).count());
    }
    if (geometry.empty())
    {
        return;
    }
    struct PassGuard
    {
        PassGuard()
        {
            s_ownPass = true;
        }
        ~PassGuard()
        {
            s_ownPass = false;
        }
    } pass;
    if (!ExecuteWorldPass(s, immediate.Get(), back.Get(), backDesc, capture, config.allowAlignedSceneDepthPadding, geometry, batches,
            solidCount))
    {
        return;
    }
    std::lock_guard<std::mutex> lock(s.inputLock);
    ++s.status.renderedFrames;
    s.status.blockDrawnCount = drawnBlocks;
    if (drawnBlocks)
    {
        ++s.status.blockRenderedFrames;
    }
}

// UI has its own clip-space identity camera and never binds scene depth. This
// function is also exercised with an offscreen WARP target in the GPU test.
bool RecordHud(State& s, ID3D11RenderTargetView* target, const D3D11_VIEWPORT& viewport, const MinecraftHudFrame& frame,
    const std::string& textureRoot, uint32_t& skippedTextures)
{
    struct Batch
    {
        UINT offset, count;
        ComPtr<ID3D11ShaderResourceView> texture;
    };
    std::vector<Vertex> vertices;
    std::vector<Batch> batches;
    skippedTextures = 0;
    for (const auto& batch : frame.batches)
    {
        if (batch.vertices.size() > MaxVertices - vertices.size())
        {
            return false;
        }
        ComPtr<ID3D11ShaderResourceView> texture;
        if (!batch.textureFile.empty())
        {
            texture = LoadTexture(s, textureRoot, batch.textureFile);
            if (!texture)
            {
                ++skippedTextures;
                continue;
            }
        }
        const UINT offset = static_cast<UINT>(vertices.size());
        for (const auto& value : batch.vertices)
        {
            if (!std::isfinite(value.position.x) || !std::isfinite(value.position.y) || !std::isfinite(value.position.z) ||
                !std::isfinite(value.color.r) || !std::isfinite(value.color.g) || !std::isfinite(value.color.b) ||
                !std::isfinite(value.color.a) || !std::isfinite(value.uv.x) || !std::isfinite(value.uv.y) || !std::isfinite(value.textured))
            {
                return false;
            }
            vertices.push_back({ value.position.x, value.position.y, value.position.z, value.color.r, value.color.g, value.color.b,
                value.color.a, value.uv.x, value.uv.y, value.textured });
        }
        if (vertices.size() != offset)
        {
            batches.push_back({ offset, static_cast<UINT>(vertices.size()) - offset, std::move(texture) });
        }
    }
    s.deferred->ClearState();
    if (vertices.empty())
    {
        return true;
    }
    if (!Upload(s, vertices, glm::mat4(1.0f)))
    {
        s.deferred->ClearState();
        return false;
    }
    s.deferred->OMSetRenderTargets(1, &target, nullptr);
    s.deferred->OMSetDepthStencilState(s.hudDepth.Get(), 0);
    s.deferred->RSSetViewports(1, &viewport);
    s.deferred->RSSetState(s.rasterizer.Get());
    s.deferred->OMSetBlendState(s.blend.Get(), nullptr, 0xffffffff);
    s.deferred->IASetInputLayout(s.layout.Get());
    s.deferred->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    UINT stride = sizeof(Vertex), offset = 0;
    ID3D11Buffer* buffer = s.vertices.Get();
    s.deferred->IASetVertexBuffers(0, 1, &buffer, &stride, &offset);
    s.deferred->VSSetShader(s.vertexShader.Get(), nullptr, 0);
    s.deferred->PSSetShader(s.pixelShader.Get(), nullptr, 0);
    buffer = s.constants.Get();
    s.deferred->VSSetConstantBuffers(0, 1, &buffer);
    s.deferred->SetPredication(nullptr, FALSE);
    ID3D11SamplerState* sampler = s.sampler.Get();
    s.deferred->PSSetSamplers(0, 1, &sampler);
    for (const auto& batch : batches)
    {
        ID3D11ShaderResourceView* texture = batch.texture.Get();
        s.deferred->PSSetShaderResources(0, 1, &texture);
        s.deferred->Draw(batch.count, batch.offset);
    }
    return true;
}

bool IsNativeGuiFresh(const MinecraftGuiSurfaceFrame& frame)
{
    const auto now = std::chrono::system_clock::now().time_since_epoch();
    const uint64_t nowMs = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(now).count());
    if (frame.createdMs > nowMs) return frame.createdMs - nowMs <= 100;
    return nowMs - frame.createdMs <= 500;
}

bool NativeGuiBackbufferCompatible(ID3D11Device* device, const D3D11_TEXTURE2D_DESC& backDesc, std::string* reason = nullptr)
{
    const auto fail = [reason](const char* message) {
        if (reason) *reason = message;
        return false;
    };
    if (device == nullptr || backDesc.Width == 0 || backDesc.Height == 0 ||
        backDesc.Width > static_cast<UINT>(std::numeric_limits<int>::max()) ||
        backDesc.Height > static_cast<UINT>(std::numeric_limits<int>::max()))
    {
        return fail("Native GUI backbuffer dimensions or device are invalid");
    }
    if (backDesc.SampleDesc.Count != 1 || backDesc.SampleDesc.Quality != 0)
    {
        return fail("Native GUI compositor does not support multisampled backbuffers");
    }
    if (backDesc.ArraySize != 1 || backDesc.MipLevels != 1)
    {
        return fail("Native GUI compositor requires a single-mip, single-array backbuffer");
    }
    if (backDesc.Format != DXGI_FORMAT_R8G8B8A8_UNORM && backDesc.Format != DXGI_FORMAT_B8G8R8A8_UNORM)
    {
        return fail("Native GUI compositor does not support this backbuffer format");
    }
    UINT support = 0;
    if (FAILED(device->CheckFormatSupport(backDesc.Format, &support)) ||
        (support & D3D11_FORMAT_SUPPORT_TEXTURE2D) == 0 || (support & D3D11_FORMAT_SUPPORT_SHADER_SAMPLE) == 0 ||
        (support & D3D11_FORMAT_SUPPORT_RENDER_TARGET) == 0)
    {
        return fail("Native GUI backbuffer format cannot be sampled and rendered");
    }
    return true;
}

bool EnsureNativeGuiResources(State& s, ID3D11Device* device, const D3D11_TEXTURE2D_DESC& backDesc,
    const std::shared_ptr<const MinecraftGuiSurfaceFrame>& framePointer, ID3D11DeviceContext* immediate, std::string& reason)
{
    if (immediate == nullptr)
    {
        reason = "Native GUI immediate context is unavailable";
        return false;
    }
    if (!framePointer)
    {
        reason = "Native GUI frame is missing";
        return false;
    }
    const MinecraftGuiSurfaceFrame& frame = *framePointer;
    if (!NativeGuiBackbufferCompatible(device, backDesc, &reason))
    {
        return false;
    }
    if (frame.width <= 0 || frame.height <= 0 || frame.width > static_cast<int>(MinecraftGuiSurfaceProtocol::MaximumWidth) ||
        frame.height > static_cast<int>(MinecraftGuiSurfaceProtocol::MaximumHeight))
    {
        reason = "Native GUI dimensions are invalid";
        return false;
    }
    const size_t planeBytes = static_cast<size_t>(frame.width) * static_cast<size_t>(frame.height) * 4;
    if (frame.pixels.size() != planeBytes * 2)
    {
        reason = "Native GUI pixel planes are incomplete";
        return false;
    }

    if (s.nativeGuiIdentity != frame.identity)
    {
        s.nativeGuiIdentity = frame.identity;
        s.uploadedNativeGuiFrame.reset();
        s.uploadedNativeGuiSequence = 0;
    }

    if (s.nativeGuiTextureWidth != static_cast<uint32_t>(frame.width) ||
        s.nativeGuiTextureHeight != static_cast<uint32_t>(frame.height) || !s.nativeGuiBlackTexture || !s.nativeGuiWhiteTexture)
    {
        D3D11_TEXTURE2D_DESC planeDesc{};
        planeDesc.Width = static_cast<UINT>(frame.width);
        planeDesc.Height = static_cast<UINT>(frame.height);
        planeDesc.MipLevels = planeDesc.ArraySize = 1;
        planeDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        planeDesc.SampleDesc.Count = 1;
        planeDesc.Usage = D3D11_USAGE_DEFAULT;
        planeDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        D3D11_SHADER_RESOURCE_VIEW_DESC viewDesc{};
        viewDesc.Format = planeDesc.Format;
        viewDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
        viewDesc.Texture2D.MipLevels = 1;
        ComPtr<ID3D11Texture2D> blackTexture, whiteTexture;
        ComPtr<ID3D11ShaderResourceView> blackView, whiteView;
        HRESULT result = device->CreateTexture2D(&planeDesc, nullptr, &blackTexture);
        if (FAILED(result))
        {
            reason = "Native GUI black plane texture creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        result = device->CreateTexture2D(&planeDesc, nullptr, &whiteTexture);
        if (FAILED(result))
        {
            reason = "Native GUI white plane texture creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        result = device->CreateShaderResourceView(blackTexture.Get(), &viewDesc, &blackView);
        if (FAILED(result))
        {
            reason = "Native GUI black plane view creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        result = device->CreateShaderResourceView(whiteTexture.Get(), &viewDesc, &whiteView);
        if (FAILED(result))
        {
            reason = "Native GUI white plane view creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        s.nativeGuiBlackTexture = std::move(blackTexture);
        s.nativeGuiWhiteTexture = std::move(whiteTexture);
        s.nativeGuiBlackView = std::move(blackView);
        s.nativeGuiWhiteView = std::move(whiteView);
        s.nativeGuiTextureWidth = static_cast<uint32_t>(frame.width);
        s.nativeGuiTextureHeight = static_cast<uint32_t>(frame.height);
        s.uploadedNativeGuiFrame.reset();
        s.uploadedNativeGuiSequence = 0;
    }

    if (s.nativeGuiBackgroundWidth != backDesc.Width || s.nativeGuiBackgroundHeight != backDesc.Height ||
        s.nativeGuiBackgroundFormat != backDesc.Format || !s.nativeGuiBackground || !s.nativeGuiBackgroundView)
    {
        D3D11_TEXTURE2D_DESC backgroundDesc{};
        backgroundDesc.Width = backDesc.Width;
        backgroundDesc.Height = backDesc.Height;
        backgroundDesc.MipLevels = backgroundDesc.ArraySize = 1;
        backgroundDesc.Format = backDesc.Format;
        backgroundDesc.SampleDesc = backDesc.SampleDesc;
        backgroundDesc.Usage = D3D11_USAGE_DEFAULT;
        backgroundDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        D3D11_SHADER_RESOURCE_VIEW_DESC viewDesc{};
        viewDesc.Format = backDesc.Format;
        viewDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
        viewDesc.Texture2D.MipLevels = 1;
        ComPtr<ID3D11Texture2D> background;
        ComPtr<ID3D11ShaderResourceView> backgroundView;
        HRESULT result = device->CreateTexture2D(&backgroundDesc, nullptr, &background);
        if (FAILED(result))
        {
            reason = "Native GUI backbuffer copy texture creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        result = device->CreateShaderResourceView(background.Get(), &viewDesc, &backgroundView);
        if (FAILED(result))
        {
            reason = "Native GUI backbuffer copy view creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
            return false;
        }
        s.nativeGuiBackground = std::move(background);
        s.nativeGuiBackgroundView = std::move(backgroundView);
        s.nativeGuiBackgroundWidth = backDesc.Width;
        s.nativeGuiBackgroundHeight = backDesc.Height;
        s.nativeGuiBackgroundFormat = backDesc.Format;
    }

    if (s.uploadedNativeGuiFrame.lock() != framePointer || s.uploadedNativeGuiSequence != frame.sequence)
    {
        const UINT rowBytes = static_cast<UINT>(frame.width) * 4;
        immediate->UpdateSubresource(s.nativeGuiBlackTexture.Get(), 0, nullptr, frame.pixels.data(), rowBytes, 0);
        immediate->UpdateSubresource(s.nativeGuiWhiteTexture.Get(), 0, nullptr, frame.pixels.data() + planeBytes, rowBytes, 0);
        s.uploadedNativeGuiFrame = framePointer;
        s.uploadedNativeGuiSequence = frame.sequence;
    }
    return true;
}

bool RenderNativeGui(State& s, ID3D11DeviceContext* immediate, ID3D11Texture2D* back,
    const D3D11_TEXTURE2D_DESC& backDesc, const std::shared_ptr<const MinecraftGuiSurfaceFrame>& framePointer,
    std::string& reason)
{
    struct PassGuard
    {
        PassGuard()
            : previous(s_ownPass)
        {
            s_ownPass = true;
        }
        ~PassGuard() { s_ownPass = previous; }
        bool previous;
    } pass;
    if (back == nullptr || immediate == nullptr)
    {
        reason = "Native GUI backbuffer is unavailable";
        return false;
    }
    if (!EnsureNativeGuiResources(s, s.device.Get(), backDesc, framePointer, immediate, reason)) return false;
    const MinecraftGuiSurfaceFrame& frame = *framePointer;

    const auto fit = MinecraftGuiSurfaceFitRect(frame, static_cast<int>(backDesc.Width), static_cast<int>(backDesc.Height));
    if (!std::isfinite(fit.left) || !std::isfinite(fit.top) || !std::isfinite(fit.width) || !std::isfinite(fit.height) ||
        fit.left < 0 || fit.top < 0 || fit.width <= 0 || fit.height <= 0 ||
        fit.left + fit.width > backDesc.Width + 0.01f || fit.top + fit.height > backDesc.Height + 0.01f)
    {
        reason = "Native GUI fit rectangle is invalid";
        return false;
    }

    ComPtr<ID3D11RenderTargetView> target;
    HRESULT result = s.device->CreateRenderTargetView(back, nullptr, &target);
    if (FAILED(result))
    {
        reason = "Native GUI backbuffer target creation failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
        return false;
    }

    // Snapshot the current Battlefront color in the same deferred command stream
    // as the composition; ExecuteCommandList(TRUE) restores the native context.
    s.deferred->ClearState();
    s.deferred->CopyResource(s.nativeGuiBackground.Get(), back);
    const float left = fit.left * 2.0f / backDesc.Width - 1.0f;
    const float right = (fit.left + fit.width) * 2.0f / backDesc.Width - 1.0f;
    const float top = 1.0f - fit.top * 2.0f / backDesc.Height;
    const float bottom = 1.0f - (fit.top + fit.height) * 2.0f / backDesc.Height;
    const std::vector<Vertex> vertices = {
        { left, top, 0, 1, 1, 1, 1, 0, 0, 0 }, { right, top, 0, 1, 1, 1, 1, 1, 0, 0 },
        { left, bottom, 0, 1, 1, 1, 1, 0, 1, 0 }, { left, bottom, 0, 1, 1, 1, 1, 0, 1, 0 },
        { right, top, 0, 1, 1, 1, 1, 1, 0, 0 }, { right, bottom, 0, 1, 1, 1, 1, 1, 1, 0 },
    };
    if (!Upload(s, vertices, glm::mat4(1.0f)))
    {
        s.deferred->ClearState();
        reason = "Native GUI vertex upload failed";
        return false;
    }
    ID3D11RenderTargetView* nativeGuiTargetView = target.Get();
    s.deferred->OMSetRenderTargets(1, &nativeGuiTargetView, nullptr);
    const D3D11_VIEWPORT viewport{ 0, 0, static_cast<float>(backDesc.Width), static_cast<float>(backDesc.Height), 0, 1 };
    s.deferred->RSSetViewports(1, &viewport);
    s.deferred->RSSetState(s.rasterizer.Get());
    // Bind a concrete disabled state with a full sample mask. The incoming
    // immediate context may carry a mask that suppresses some UI pixels.
    s.deferred->OMSetBlendState(s.nativeGuiBlend.Get(), nullptr, 0xffffffff);
    s.deferred->OMSetDepthStencilState(s.hudDepth.Get(), 0);
    s.deferred->IASetInputLayout(s.layout.Get());
    s.deferred->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    UINT stride = sizeof(Vertex), offset = 0;
    ID3D11Buffer* vertexBuffer = s.vertices.Get();
    s.deferred->IASetVertexBuffers(0, 1, &vertexBuffer, &stride, &offset);
    s.deferred->VSSetShader(s.vertexShader.Get(), nullptr, 0);
    s.deferred->PSSetShader(s.nativeGuiPixelShader.Get(), nullptr, 0);
    ID3D11Buffer* constants = s.constants.Get();
    s.deferred->VSSetConstantBuffers(0, 1, &constants);
    s.deferred->SetPredication(nullptr, FALSE);
    ID3D11SamplerState* sampler = s.sampler.Get();
    s.deferred->PSSetSamplers(0, 1, &sampler);
    ID3D11ShaderResourceView* views[] = {
        s.nativeGuiBackgroundView.Get(), s.nativeGuiBlackView.Get(), s.nativeGuiWhiteView.Get(),
    };
    s.deferred->PSSetShaderResources(1, 3, views);
    s.deferred->Draw(static_cast<UINT>(vertices.size()), 0);
    ID3D11ShaderResourceView* emptyViews[3]{};
    s.deferred->PSSetShaderResources(1, 3, emptyViews);

    ComPtr<ID3D11CommandList> commands;
    result = s.deferred->FinishCommandList(FALSE, &commands);
    if (FAILED(result))
    {
        s.deferred->ClearState();
        reason = "Native GUI command list finish failed (HRESULT " + std::to_string(static_cast<uint32_t>(result)) + ")";
        return false;
    }
    immediate->ExecuteCommandList(commands.Get(), TRUE);
    return true;
}

void RenderHud(IDXGISwapChain* swap)
{
    auto& s = Data();
    std::lock_guard<std::mutex> drawLock(s.drawLock);
    MinecraftHudSnapshot hud;
    MinecraftRendererConfig config;
    glm::vec2 cursor;
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        if (!s.enabled)
        {
            return;
        }
        hud = s.hud;
        cursor = s.cursorNormalized;
        config = s.config;
    }
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> immediate;
    ComPtr<ID3D11Texture2D> back;
    if (FAILED(swap->GetDevice(IID_PPV_ARGS(&device))) || FAILED(swap->GetBuffer(0, IID_PPV_ARGS(&back))))
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.nativeGuiBackbufferCompatible = false;
        return;
    }
    device->GetImmediateContext(&immediate);
    D3D11_TEXTURE2D_DESC desc{};
    back->GetDesc(&desc);
    const bool nativeGuiBackbufferCompatible = NativeGuiBackbufferCompatible(device.Get(), desc);
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.nativeGuiBackbufferCompatible = nativeGuiBackbufferCompatible;
    }
    if (s.device.Get() != device.Get() || !s.vertexShader)
    {
        if (!CreatePipeline(s, device.Get()))
        {
            ReleaseDevice(s);
            if (hud.nativeGui)
            {
                std::lock_guard<std::mutex> lock(s.inputLock);
                s.status.nativeGuiError = "Native GUI D3D11 pipeline is unavailable";
            }
            return;
        }
    }
    if (hud.nativeGui && IsNativeGuiFresh(*hud.nativeGui))
    {
        std::string nativeGuiError;
        if (RenderNativeGui(s, immediate.Get(), back.Get(), desc, hud.nativeGui, nativeGuiError))
        {
            std::lock_guard<std::mutex> lock(s.inputLock);
            s.status.viewportWidth = desc.Width;
            s.status.viewportHeight = desc.Height;
            ++s.status.nativeGuiRenderedFrames;
            s.status.nativeGuiSequence = hud.nativeGui->sequence;
            s.status.nativeGuiError.clear();
            s.status.hudError.clear();
            return;
        }
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.nativeGuiError = std::move(nativeGuiError);
    }
    else if (hud.nativeGui)
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.nativeGuiError = "Native GUI frame expired or is from the future";
    }
    else
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.nativeGuiError.clear();
    }
    if (!hud.active)
    {
        return;
    }
    const auto frame = BuildMinecraftHud(hud, static_cast<int>(desc.Width), static_cast<int>(desc.Height), cursor);
    if (frame.batches.empty())
    {
        return;
    }
    ComPtr<ID3D11RenderTargetView> target;
    if (FAILED(device->CreateRenderTargetView(back.Get(), nullptr, &target)))
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.hudError = "Cannot create the Minecraft HUD backbuffer target";
        return;
    }
    struct PassGuard
    {
        PassGuard()
        {
            s_ownPass = true;
        }
        ~PassGuard()
        {
            s_ownPass = false;
        }
    } pass;
    uint32_t skipped = 0;
    D3D11_VIEWPORT viewport{ 0, 0, static_cast<float>(desc.Width), static_cast<float>(desc.Height), 0, 1 };
    if (!RecordHud(s, target.Get(), viewport, frame, config.textureRoot, skipped))
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.hudError = "Minecraft HUD geometry or upload failed";
        return;
    }
    ComPtr<ID3D11CommandList> commands;
    if (FAILED(s.deferred->FinishCommandList(FALSE, &commands)))
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.hudError = "Cannot finish the Minecraft HUD command list";
        return;
    }
    immediate->ExecuteCommandList(commands.Get(), TRUE);
    std::lock_guard<std::mutex> lock(s.inputLock);
    s.status.viewportWidth = desc.Width;
    s.status.viewportHeight = desc.Height;
    ++s.status.hudRenderedFrames;
    s.status.hudError = skipped ? "Some exported Minecraft HUD textures are missing" : "";
}
void PresentFrame(IDXGISwapChain* swap, UINT flags)
{
    if (Data().enabled && !(flags & DXGI_PRESENT_TEST))
    {
        ++Data().presentCalls;
        try
        {
            Render(swap);
            RenderHud(swap);
        }
        catch (...)
        {
            Error("Minecraft render pass failed");
        }
    }
}
void CheckDeviceResult(HRESULT result)
{
    if (result == DXGI_ERROR_DEVICE_REMOVED || result == DXGI_ERROR_DEVICE_RESET)
    {
        auto& s = Data();
        std::lock_guard<std::mutex> lock(s.drawLock);
        ReleaseDevice(s);
        ClearDepthCaptures(s);
        Error("Graphics device reset; waiting for a new scene depth");
    }
}
struct PresentGuard
{
    PresentGuard()
    {
        s_inPresent = true;
    }
    ~PresentGuard()
    {
        s_inPresent = false;
    }
};
HRESULT STDMETHODCALLTYPE PresentHook(IDXGISwapChain* swap, UINT interval, UINT flags)
{
    CallbackGuard callback;
    if (s_inPresent)
    {
        return s_present(swap, interval, flags);
    }
    PresentGuard present;
    PresentFrame(swap, flags);
    HRESULT result = s_present(swap, interval, flags);
    CheckDeviceResult(result);
    return result;
}
HRESULT STDMETHODCALLTYPE Present1Hook(IDXGISwapChain1* swap, UINT interval, UINT flags, const DXGI_PRESENT_PARAMETERS* parameters)
{
    CallbackGuard callback;
    if (s_inPresent)
    {
        return s_present1(swap, interval, flags, parameters);
    }
    PresentGuard present;
    PresentFrame(swap, flags);
    HRESULT result = s_present1(swap, interval, flags, parameters);
    CheckDeviceResult(result);
    return result;
}
HRESULT STDMETHODCALLTYPE ResizeHook(IDXGISwapChain* swap, UINT count, UINT width, UINT height, DXGI_FORMAT format, UINT flags)
{
    CallbackGuard callback;
    auto& s = Data();
    if (!s.enabled)
    {
        return s_resize(swap, count, width, height, format, flags);
    }
    std::lock_guard<std::mutex> lock(s.drawLock);
    ReleaseDevice(s);
    ClearDepthCaptures(s);
    Error("Waiting for scene depth after resize");
    return s_resize(swap, count, width, height, format, flags);
}

bool InstallContextFunctions(ID3D11DeviceContext* context)
{
    auto& s = Data();
    auto table = *reinterpret_cast<void***>(context);
    struct Binding
    {
        UINT slot;
        void* replacement;
        void** fallback;
    };
    std::vector<Binding> bindings = {
        { 33, reinterpret_cast<void*>(TargetsHook), reinterpret_cast<void**>(&s_targets) },
        { 34, reinterpret_cast<void*>(TargetsUavHook), reinterpret_cast<void**>(&s_targetsUav) },
        { 12, reinterpret_cast<void*>(DrawIndexedHook), reinterpret_cast<void**>(&s_drawIndexed) },
        { 13, reinterpret_cast<void*>(DrawHook), reinterpret_cast<void**>(&s_draw) },
        { 20, reinterpret_cast<void*>(DrawIndexedInstancedHook), reinterpret_cast<void**>(&s_drawIndexedInstanced) },
        { 21, reinterpret_cast<void*>(DrawInstancedHook), reinterpret_cast<void**>(&s_drawInstanced) },
        { 38, reinterpret_cast<void*>(DrawAutoHook), reinterpret_cast<void**>(&s_drawAuto) },
        { 39, reinterpret_cast<void*>(DrawIndexedIndirectHook), reinterpret_cast<void**>(&s_drawIndexedIndirect) },
        { 40, reinterpret_cast<void*>(DrawIndirectHook), reinterpret_cast<void**>(&s_drawIndirect) },
        { 110, reinterpret_cast<void*>(ClearStateHook), reinterpret_cast<void**>(&s_clearState) },
    };
    if (context->GetType() == D3D11_DEVICE_CONTEXT_DEFERRED)
    {
        bindings.push_back({ 114, reinterpret_cast<void*>(FinishHook), reinterpret_cast<void**>(&s_finish) });
    }
    else
    {
        bindings.push_back({ 58, reinterpret_cast<void*>(ExecuteHook), reinterpret_cast<void**>(&s_execute) });
    }
    for (const auto& binding : bindings)
    {
        const uint32_t count = s.contextFunctionCount.load(std::memory_order_acquire);
        bool installed = false;
        for (uint32_t i = 0; i < count; ++i)
        {
            if (s.contextFunctions[i].target == table[binding.slot])
            {
                if (s.contextFunctions[i].slot != binding.slot)
                {
                    std::lock_guard<std::mutex> lock(s.inputLock);
                    s.status.contextHookError = "Aliased DirectX context methods cannot be safely hooked";
                    return false;
                }
                installed = true;
                break;
            }
        }
        if (installed)
        {
            for (uint32_t i = 0; i < count; ++i)
            {
                auto& existing = s.contextFunctions[i];
                if (existing.target == table[binding.slot] && !existing.enabled)
                {
                    const auto result = MH_EnableHook(existing.target);
                    if (result != MH_OK && result != MH_ERROR_ENABLED)
                    {
                        std::lock_guard<std::mutex> lock(s.inputLock);
                        s.status.contextHookError = std::string("Cannot retry context hook: ") + MH_StatusToString(result);
                        return false;
                    }
                    existing.enabled = true;
                }
            }
            continue;
        }
        if (count >= s.contextFunctions.size())
        {
            std::lock_guard<std::mutex> lock(s.inputLock);
            s.status.contextHookError = "DirectX context hook capacity exceeded";
            return false;
        }
        auto& entry = s.contextFunctions[count];
        entry.slot = binding.slot;
        entry.target = table[binding.slot];
        entry.enabled = false;
        MH_STATUS result = MH_CreateHook(entry.target, binding.replacement, &entry.original);
        if (result != MH_OK)
        {
            std::lock_guard<std::mutex> lock(s.inputLock);
            s.status.contextHookError = std::string("Cannot create context hook: ") + MH_StatusToString(result);
            return false;
        }
        if (!*binding.fallback)
        {
            *binding.fallback = entry.original;
        }
        s.hookTargets.push_back(entry.target);
        s.contextFunctionCount.store(count + 1, std::memory_order_release);
        result = MH_EnableHook(entry.target);
        if (result != MH_OK)
        {
            // Keep registered targets until Shutdown drains callbacks. Removing an enabled
            // hook here could race a concurrent game draw or this Present callback.
            std::lock_guard<std::mutex> lock(s.inputLock);
            s.status.contextHookError = std::string("Cannot enable context hook: ") + MH_StatusToString(result);
            return false;
        }
        entry.enabled = true;
    }
    return true;
}

bool EnsureContextHooks(ID3D11Device* device, ID3D11DeviceContext* immediate)
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.hookLock);
    if (!s.enabled)
    {
        return false;
    }
    if (s.hookedDevice.Get() == device)
    {
        return true;
    }
    ComPtr<ID3D11DeviceContext> deferred;
    if (FAILED(device->CreateDeferredContext(0, &deferred)) || !InstallContextFunctions(immediate) ||
        !InstallContextFunctions(deferred.Get()))
    {
        return false;
    }
    s.hookedDevice = device;
    std::lock_guard<std::mutex> inputLock(s.inputLock);
    s.status.contextHookError.clear();
    return true;
}

bool InstallHooks()
{
    HWND window = CreateWindowExW(
        0, L"STATIC", L"Kyber Minecraft bridge", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (!window)
    {
        Error("Cannot create hidden graphics bootstrap surface");
        return false;
    }
    DXGI_SWAP_CHAIN_DESC desc{};
    desc.BufferCount = 1;
    desc.BufferDesc.Width = desc.BufferDesc.Height = 1;
    desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.OutputWindow = window;
    desc.Windowed = TRUE;
    ComPtr<IDXGISwapChain> swap;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    D3D_FEATURE_LEVEL feature = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDeviceAndSwapChain(
        nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, &feature, 1, D3D11_SDK_VERSION, &desc, &swap, &device, nullptr, &context);
    DestroyWindow(window);
    if (Failed(hr, "DirectX 11 hook bootstrap"))
    {
        return false;
    }
    auto swapTable = *reinterpret_cast<void***>(swap.Get());
    struct Detour
    {
        void* address;
        void* replacement;
        void** original;
    };
    std::vector<Detour> hooks = { { swapTable[8], reinterpret_cast<void*>(PresentHook), reinterpret_cast<void**>(&s_present) },
        { swapTable[13], reinterpret_cast<void*>(ResizeHook), reinterpret_cast<void**>(&s_resize) } };
    ComPtr<IDXGISwapChain1> swap1;
    if (SUCCEEDED(swap.As(&swap1)))
    {
        void* present1 = (*reinterpret_cast<void***>(swap1.Get()))[22];
        if (present1 != swapTable[8])
        {
            hooks.push_back({ present1, reinterpret_cast<void*>(Present1Hook), reinterpret_cast<void**>(&s_present1) });
        }
    }
    MH_STATUS init = MH_Initialize();
    if (init != MH_OK && init != MH_ERROR_ALREADY_INITIALIZED)
    {
        Error("Cannot initialize graphics hooks");
        return false;
    }
    size_t created = 0;
    for (auto& hook : hooks)
    {
        MH_STATUS result = MH_CreateHook(hook.address, hook.replacement, hook.original);
        if (result != MH_OK)
        {
            for (size_t i = 0; i < created; ++i)
            {
                MH_RemoveHook(hooks[i].address);
            }
            Error(std::string("Cannot create graphics hook: ") + MH_StatusToString(result));
            return false;
        }
        ++created;
    }
    for (auto& hook : hooks)
    {
        MH_STATUS result = MH_EnableHook(hook.address);
        if (result != MH_OK)
        {
            for (auto& existing : hooks)
            {
                MH_DisableHook(existing.address);
            }
            {
                std::unique_lock<std::mutex> lock(Data().callbacksLock);
                Data().callbacksIdle.wait(lock, [] { return Data().callbacks.load() == 0; });
            }
            for (auto& existing : hooks)
            {
                MH_RemoveHook(existing.address);
            }
            Error(std::string("Cannot enable graphics hook: ") + MH_StatusToString(result));
            return false;
        }
    }
    for (auto& hook : hooks)
    {
        Data().hookTargets.push_back(hook.address);
    }
    ComPtr<ID3D11DeviceContext> deferred;
    if (FAILED(device->CreateDeferredContext(0, &deferred)) || !InstallContextFunctions(context.Get()) ||
        !InstallContextFunctions(deferred.Get()))
    {
        Error("Cannot install immediate/deferred graphics hooks; inspect contextHookError");
        return false;
    }
    Data().enabled = true;
    std::lock_guard<std::mutex> lock(Data().inputLock);
    Data().status.hooksInstalled = true;
    Data().status.error = "Waiting for a compatible DirectX 11 scene depth";
    return true;
}
void AddEventsLocked(State& s, std::vector<MinecraftRenderEvent> events)
{
    const auto now = Clock::now();
    if (events.size() > 256)
    {
        events.resize(256);
    }
    for (auto& event : events)
    {
        if (event.id.empty() || event.id.size() > 128 || !Finite(event.position) || !Finite(event.direction) ||
            !std::isfinite(event.radius) || event.radius <= 0 || event.radius > 64 || s.seenIds.count(event.id))
        {
            continue;
        }
        s.seenIds.insert(event.id);
        s.recentIds.push_back(event.id);
        if (s.recentIds.size() > 2048)
        {
            s.seenIds.erase(s.recentIds.front());
            s.recentIds.pop_front();
        }
        if (s.effects.size() >= s.config.maxEffects)
        {
            s.effects.erase(s.effects.begin());
        }
        s.effects.push_back({ std::move(event), now });
    }
}
} // namespace

MinecraftRenderer& MinecraftRenderer::Get()
{
    static MinecraftRenderer renderer;
    return renderer;
}
bool MinecraftRenderer::SupportsType(const std::string& type)
{
    return type == "minecraft:player" || type == "player" || type == "minecraft:zombie" || type == "zombie" ||
           type == "minecraft:skeleton" || type == "skeleton" || type == "minecraft:creeper" || type == "creeper";
}
bool MinecraftRenderer::Configure(const MinecraftRendererConfig& config)
{
    auto& s = Data();
    std::lock_guard<std::mutex> drawLock(s.drawLock);
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.config = config;
        s.config.sceneDepthIndex = std::clamp(config.sceneDepthIndex, -1, 31);
        s.config.maxActors = std::clamp(config.maxActors, 1u, 256u);
        s.config.maxEffects = std::clamp(config.maxEffects, 1u, 128u);
        if (s.actors.size() > s.config.maxActors)
        {
            s.actors.resize(s.config.maxActors);
        }
        if (s.effects.size() > s.config.maxEffects)
        {
            s.effects.resize(s.config.maxEffects);
        }
        if (s.status.hooksInstalled)
        {
            return true;
        }
    }
    if (s.attemptedHooks)
    {
        return false;
    }
    s.attemptedHooks = true;
    return InstallHooks();
}
void MinecraftRenderer::Submit(std::vector<MinecraftRenderActor> actors, std::vector<MinecraftRenderEvent> events)
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    std::vector<MinecraftRenderActor> valid;
    valid.reserve(std::min<size_t>(actors.size(), s.config.maxActors));
    std::unordered_set<std::string> ids;
    uint32_t skipped = 0;
    for (auto& actor : actors)
    {
        const bool hasMesh = !actor.quads.empty() || std::any_of(actor.meshParts.begin(), actor.meshParts.end(),
                                                         [](const auto& part) { return !part.quads.empty(); });
        if (valid.size() >= s.config.maxActors || actor.id.empty() || actor.id.size() > 128 || !ids.insert(actor.id).second ||
            (!hasMesh && !SupportsType(actor.type)) || !Finite(actor.position) || !std::isfinite(actor.yawRadians) ||
            !std::isfinite(actor.pitchRadians) || !std::isfinite(actor.walkPhase) || !std::isfinite(actor.attackProgress) ||
            !std::isfinite(actor.width) || !std::isfinite(actor.height) || actor.width <= 0 || actor.width > 8 || actor.height <= 0 ||
            actor.height > 16)
        {
            ++skipped;
            continue;
        }
        if (actor.quads.size() > 2048 || actor.meshParts.size() > 32 || (!actor.meshParts.empty() && !actor.quads.empty()) ||
            !MinecraftMeshPartsAssembler::ValidTexturePath(actor.textureFile))
        {
            ++skipped;
            continue;
        }
        bool validMesh = true;
        size_t totalQuads = actor.quads.size();
        const auto validate = [&](const auto& quads) {
            for (const auto& quad : quads)
            {
                for (size_t i = 0; i < quad.size(); ++i)
                {
                    if (!std::isfinite(quad[i]) || std::abs(quad[i]) > (i % 5 < 3 ? 3200.0f : 8.0f))
                    {
                        validMesh = false;
                    }
                }
            }
        };
        validate(actor.quads);
        for (const auto& part : actor.meshParts)
        {
            if (part.quads.size() > 2048 - totalQuads || part.textureFile.empty() ||
                !MinecraftMeshPartsAssembler::ValidTexturePath(part.textureFile))
            {
                validMesh = false;
                break;
            }
            totalQuads += part.quads.size();
            for (float channel : part.color)
            {
                if (!std::isfinite(channel) || channel < 0 || channel > 1)
                {
                    validMesh = false;
                }
            }
            validate(part.quads);
        }
        if (!validMesh)
        {
            ++skipped;
            continue;
        }
        actor.attackProgress = std::clamp(actor.attackProgress, 0.0f, 1.0f);
        actor.pitchRadians = std::clamp(actor.pitchRadians, -Pi * 0.5f, Pi * 0.5f);
        valid.push_back(std::move(actor));
    }
    s.actors = std::move(valid);
    s.status.actorCount = static_cast<uint32_t>(s.actors.size());
    s.status.skippedActors = s.rejectedActors = skipped;
    AddEventsLocked(s, std::move(events));
}
void MinecraftRenderer::QueueEvents(std::vector<MinecraftRenderEvent> events)
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    AddEventsLocked(s, std::move(events));
}
bool MinecraftRenderer::SubmitBlocks(std::vector<MinecraftRenderBlock> blocks)
{
    bool valid = blocks.size() <= MinecraftOwnedBlocks::MaxBlocks;
    size_t frameQuads = 0;
    for (const auto& block : blocks)
    {
        if (!Finite(block.position) || block.meshParts.empty() || block.meshParts.size() > MinecraftOwnedBlocks::MaxPartsPerBlock)
        {
            valid = false;
            break;
        }
        size_t blockQuads = 0;
        for (const auto& part : block.meshParts)
        {
            if (part.quads.empty() || part.quads.size() > MinecraftOwnedBlocks::MaxQuadsPerBlock - blockQuads || part.textureFile.empty() ||
                !MinecraftMeshPartsAssembler::ValidTexturePath(part.textureFile))
            {
                valid = false;
                break;
            }
            blockQuads += part.quads.size();
            for (float channel : part.color)
            {
                if (!std::isfinite(channel) || channel < 0 || channel > 1)
                {
                    valid = false;
                }
            }
            for (const auto& quad : part.quads)
            {
                for (size_t field = 0; field < quad.size(); ++field)
                {
                    if (!std::isfinite(quad[field]) || std::abs(quad[field]) > (field % 5 < 3 ? 2400.0f : 8.0f))
                    {
                        valid = false;
                    }
                }
            }
        }
        if (blockQuads > MinecraftOwnedBlocks::MaxQuads - frameQuads)
        {
            valid = false;
            break;
        }
        frameQuads += blockQuads;
    }
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    if (!valid)
    {
        s.status.blockError = "Rejected invalid complete bridge-owned block scene";
        return false;
    }
    s.blocks = std::move(blocks);
    s.status.blockCount = static_cast<uint32_t>(s.blocks.size());
    s.status.skippedBlocks = s.status.blockDrawnCount = 0;
    s.status.blockError.clear();
    return true;
}
void MinecraftRenderer::SubmitHud(MinecraftHudSnapshot snapshot, glm::vec2 cursorNormalized)
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    if (snapshot.slots.size() > 128 || !std::isfinite(snapshot.health) || !std::isfinite(snapshot.maxHealth) || snapshot.maxHealth <= 0 ||
        !std::isfinite(snapshot.food) || !std::isfinite(snapshot.xp) || !std::isfinite(cursorNormalized.x) ||
        !std::isfinite(cursorNormalized.y))
    {
        s.hud = {};
        s.status.hudError = "Invalid Minecraft HUD snapshot";
        return;
    }
    s.hud = std::move(snapshot);
    s.cursorNormalized = glm::clamp(cursorNormalized, glm::vec2(0), glm::vec2(1));
    if (!s.hud.active)
    {
        s.status.hudError.clear();
    }
}
void MinecraftRenderer::Clear()
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    s.actors.clear();
    s.blocks.clear();
    s.effects.clear();
    s.hud = {};
    s.status.hudError.clear();
    s.status.nativeGuiError.clear();
    s.status.nativeGuiSequence = 0;
    s.status.nativeGuiBackbufferCompatible = false;
    s.status.blockError.clear();
    s.recentIds.clear();
    s.seenIds.clear();
    s.status.actorCount = s.status.effectCount = s.status.skippedActors = s.rejectedActors = 0;
    s.status.blockCount = s.status.skippedBlocks = s.status.blockDrawnCount = 0;
    ClearDepthCaptures(s);
}
void MinecraftRenderer::Shutdown()
{
    auto& s = Data();
    s.enabled = false;
    {
        std::lock_guard<std::mutex> hookLock(s.hookLock);
        for (void* target : s.hookTargets)
        {
            MH_DisableHook(target);
        }
    }
    {
        std::unique_lock<std::mutex> lock(s.callbacksLock);
        s.callbacksIdle.wait(lock, [&] { return s.callbacks.load() == 0; });
    }
    std::lock_guard<std::mutex> drawLock(s.drawLock);
    std::lock_guard<std::mutex> hookLock(s.hookLock);
    for (void* target : s.hookTargets)
    {
        MH_RemoveHook(target);
    }
    s.hookTargets.clear();
    s.contextFunctionCount = 0;
    s.hookedDevice.Reset();
    s_targets = nullptr;
    s_targetsUav = nullptr;
    s_draw = nullptr;
    s_drawIndexed = nullptr;
    s_drawInstanced = nullptr;
    s_drawIndexedInstanced = nullptr;
    s_drawAuto = nullptr;
    s_drawIndirect = s_drawIndexedIndirect = nullptr;
    s_execute = nullptr;
    s_clearState = nullptr;
    s_finish = nullptr;
    ReleaseDevice(s);
    ClearDepthCaptures(s);
    {
        std::lock_guard<std::mutex> lock(s.inputLock);
        s.status.hooksInstalled = s.status.depthReady = false;
        s.status.error = "Renderer stopped";
        s.status.depthCandidates = s.status.depthOnlyCandidates = s.status.colorDepthCandidates = 0;
        s.status.depthSource.clear();
    }
    Clear();
    s.attemptedHooks = false;
}
MinecraftRendererStatus MinecraftRenderer::GetStatus() const
{
    auto& s = Data();
    std::lock_guard<std::mutex> lock(s.inputLock);
    auto status = s.status;
    status.presentCalls = s.presentCalls;
    status.immediateDrawCalls = s.immediateDrawCalls;
    status.deferredDrawCalls = s.deferredDrawCalls;
    status.targetBindCalls = s.targetBindCalls;
    status.commandListsFinished = s.commandListsFinished;
    status.commandListsExecuted = s.commandListsExecuted;
    status.untrackedCommandLists = s.untrackedCommandLists;
    status.depthStateRejects = s.depthStateRejects;
    status.depthTargetRejects = s.depthTargetRejects;
    status.depthViewportRejects = s.depthViewportRejects;
    status.depthCameraRejects = s.depthCameraRejects;
    status.observedDepthDraws = s.observedDepthDraws;
    status.depthSizeRejects = s.depthSizeRejects;
    status.depthRecordingDrops = s.depthRecordingDrops;
    status.contextHookCount = s.contextFunctionCount;
    status.lastDepthWidth = s.lastDepthWidth;
    status.lastDepthHeight = s.lastDepthHeight;
    status.lastViewportWidth = s.lastViewportWidth;
    status.lastViewportHeight = s.lastViewportHeight;
    status.lastDepthComparison = s.lastDepthComparison;
    return status;
}
} // namespace Kyber
