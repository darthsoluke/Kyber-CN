// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <SDK/Transform.h>
#include <Bridge/MinecraftHud.h>
#include <Bridge/MinecraftMeshParts.h>

#include <cstdint>
#include <array>
#include <string>
#include <vector>

namespace Kyber
{
struct MinecraftRenderActor
{
    std::string id;
    std::string type = "minecraft:player";
    Vec3 position{}; // Feet, in Battlefront world units. No coordinate conversion in the renderer.
    float yawRadians = 0;
    float pitchRadians = 0;
    float width = 0.6f;
    float height = 1.8f;
    float walkPhase = 0;
    float attackProgress = 0;
    bool crouching = false;
    // Four x,y,z,u,v vertices per posed quad. Local feet origin, BF2 axes/units;
    // entity yaw is applied by this renderer. Legacy single-material API.
    std::vector<std::array<float, 20>> quads;
    std::string textureFile;                  // Relative PNG path confined to config.textureRoot.
    std::vector<MinecraftMeshPart> meshParts; // Atomic posed frame; each part has its own texture and tint.
};

struct MinecraftRenderBlock
{
    Vec3 position{};
    std::vector<MinecraftMeshPart> meshParts; // Actual block-local geometry mapped to BF2 axes/units, without actor yaw.
};

enum class MinecraftRenderEventKind
{
    Attack,
    Projectile,
    Hit,
    Explosion
};
struct MinecraftRenderEvent
{
    std::string id;
    std::string actorId;
    MinecraftRenderEventKind kind = MinecraftRenderEventKind::Attack;
    Vec3 position{};
    Vec3 direction{ 0, 0, 1 };
    float radius = 1;
};

struct MinecraftRendererConfig
{
    bool reversedZ = true;
    bool allowAlignedSceneDepthPadding = false; // Explicit opt-in for a full-size scene depth target padded to a 4-pixel width.
    uint32_t maxActors = 128;
    uint32_t maxEffects = 128;
    std::string textureRoot;
    int32_t sceneDepthIndex = -1; // Default: require one validated depth resource. Override only after live scene inspection.
};

struct MinecraftRendererStatus
{
    bool hooksInstalled = false;
    bool depthReady = false;
    uint64_t renderedFrames = 0;
    uint64_t hudRenderedFrames = 0;
    uint64_t nativeGuiRenderedFrames = 0;
    uint64_t nativeGuiSequence = 0;
    bool nativeGuiBackbufferCompatible = false;
    uint32_t viewportWidth = 0, viewportHeight = 0;
    uint32_t sourceViewportWidth = 0, sourceViewportHeight = 0, depthPaddingPixels = 0;
    uint32_t actorCount = 0;
    uint32_t effectCount = 0;
    uint32_t skippedActors = 0;
    uint32_t blockCount = 0, skippedBlocks = 0, blockDrawnCount = 0;
    uint64_t blockRenderedFrames = 0;
    uint32_t depthCandidates = 0;
    uint32_t depthOnlyCandidates = 0;
    uint32_t colorDepthCandidates = 0;
    uint64_t presentCalls = 0, immediateDrawCalls = 0, deferredDrawCalls = 0, targetBindCalls = 0;
    uint64_t commandListsFinished = 0, commandListsExecuted = 0, untrackedCommandLists = 0;
    uint64_t depthStateRejects = 0, depthTargetRejects = 0, depthViewportRejects = 0, depthCameraRejects = 0;
    uint64_t observedDepthDraws = 0, depthSizeRejects = 0;
    uint64_t depthRecordingDrops = 0;
    uint32_t contextHookCount = 0;
    uint32_t lastDepthWidth = 0, lastDepthHeight = 0, lastViewportWidth = 0, lastViewportHeight = 0;
    uint32_t lastDepthComparison = 0;
    std::string contextHookError;
    std::string depthSource; // Acquisition type only; it does not identify a native main-world render pass.
    std::string error;
    std::string hudError;
    std::string nativeGuiError;
    std::string blockError;
};

// A separate D3D11 pass. It never replaces native assets or changes game health/physics.
// A compatible scene depth capture is mandatory; there is no depthless overlay fallback.
class MinecraftRenderer
{
public:
    static MinecraftRenderer& Get();
    bool Configure(const MinecraftRendererConfig& config);
    void Submit(std::vector<MinecraftRenderActor> actors, std::vector<MinecraftRenderEvent> events = {});
    bool SubmitBlocks(std::vector<MinecraftRenderBlock> blocks); // Complete bridge-owned scene only; no native terrain access.
    void QueueEvents(std::vector<MinecraftRenderEvent> events);
    void SubmitHud(MinecraftHudSnapshot snapshot, glm::vec2 cursorNormalized = { 0.5f, 0.5f });
    void Clear();
    void Shutdown(); // Disable this component's hooks before unloading the Module DLL.
    MinecraftRendererStatus GetStatus() const;
    static bool SupportsType(const std::string& type);

private:
    MinecraftRenderer() = default;
};
} // namespace Kyber
