// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <SDK/SDK.h>

#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

namespace Kyber
{
enum class MinecraftNativeRayQueryState
{
    Disabled,
    WaitingForWorld,
    Scanning,
    CandidateNotFound,
    BindingMismatch,
    Ready,
    InFlight,
    Completed,
    TimedOut,
    Faulted,
};

struct MinecraftNativeRayQueryRequest
{
    Vec3 start;
    Vec3 stop;
    uint64_t requestId = 0;
};

struct MinecraftNativeRayQueryResult
{
    uint64_t requestId = 0;
    Vec3 start;
    Vec3 stop;
    Vec3 hitPosition;
    Vec3 hitNormal;
    float distance = 0.0f;
    float lambda = 0.0f;
    bool hasHit = false;
    bool isTerrainHit = false;
    bool normalSupported = false;
};

struct MinecraftNativeRayQueryStatus
{
    MinecraftNativeRayQueryState state = MinecraftNativeRayQueryState::Disabled;
    bool enabled = false;
    bool hostVerified = false;
    bool candidateFound = false;
    bool runtimeTypeVerified = false;
    bool typedInputsVerified = false;
    bool typedOutputsVerified = false;
    bool completionHookVerified = false;
    bool normalSupported = false;
    bool candidateAutoEnableBehaviorVerified = false;
    uint64_t scans = 0;
    uint64_t entitiesVisited = 0;
    uint64_t requestsSubmitted = 0;
    uint64_t requestsCompleted = 0;
    uint64_t timeouts = 0;
    uint64_t rejectedCompletions = 0;
    uint64_t pendingRequestId = 0;
    uint64_t completedRequestId = 0;
    std::string reason = "ray_query_disabled_by_default";
};

// This adapter only runs engine work from Client_PreFrame. Queue() is a
// thread-safe mailbox; it never calls a game function on the caller's thread.
// The backend binds only the unique client RayCastEntityData installed by the
// private candidate prefab and refuses all guessed field/result layouts.
class MinecraftNativeRayQuery
{
public:
    MinecraftNativeRayQuery() = default;
    ~MinecraftNativeRayQuery();

    MinecraftNativeRayQuery(const MinecraftNativeRayQuery&) = delete;
    MinecraftNativeRayQuery& operator=(const MinecraftNativeRayQuery&) = delete;

    void SetEnabled(bool enabled) noexcept;
    bool Queue(const MinecraftNativeRayQueryRequest& request) noexcept;
    void Update(GameWorld* world, SubLevel* rootLevel) noexcept;
    bool TakeResult(MinecraftNativeRayQueryResult& result) noexcept;
    MinecraftNativeRayQueryStatus Status() const;
    // Discards queued/published work without canceling a native request. An
    // in-flight completion is still validated and drained by Update() on the
    // client pre-frame thread, but is never published. Safe for ordinary
    // control/scene releases that retain the same native world.
    void DiscardPending() noexcept;
    // Drops the current world/candidate and mailbox result. A verified idle
    // adapter remains enabled and rescans on the next Client_PreFrame. An
    // unresolved in-flight request is canceled and permanently disarms it.
    // This method is mailbox-only and does not call the engine.
    void Reset() noexcept;

private:
    struct CandidateIdentity
    {
        NativeEntity* entity = nullptr;
        EntityBus* bus = nullptr;
        const GameObjectData* data = nullptr;
        Guid instanceGuid{};
    };

    bool VerifyHost(std::string& reason) const noexcept;
    bool ResolveCandidate(GameWorld* world, SubLevel* rootLevel, std::string& reason) noexcept;
    bool ValidateCandidate(const CandidateIdentity& candidate, std::string& reason) noexcept;
    bool InstallCompletionHook(std::string& reason) noexcept;
    bool ProcessQueuedRequest(const MinecraftNativeRayQueryRequest& request, std::string& reason) noexcept;
    bool ReadCompletedResult(uint64_t requestId, MinecraftNativeRayQueryResult& result, std::string& reason) noexcept;
    void CancelPending(bool latchFault, const char* reason) noexcept;
    void SetReason(MinecraftNativeRayQueryState state, const char* reason) noexcept;

    mutable std::mutex m_mutex;
    std::optional<MinecraftNativeRayQueryRequest> m_queued;
    std::optional<MinecraftNativeRayQueryResult> m_result;
    MinecraftNativeRayQueryRequest m_activeRequest;
    CandidateIdentity m_candidate;
    GameWorld* m_worldIdentity = nullptr;
    SubLevel* m_rootIdentity = nullptr;
    std::thread::id m_preFrameThread;
    uint64_t m_pendingRequestId = 0;
    uint64_t m_startedAtMs = 0;
    uint64_t m_lastScanMs = 0;
    bool m_enabled = false;
    bool m_hookInstalled = false;
    bool m_disarmed = false;
    bool m_discardPendingResult = false;
    MinecraftNativeRayQueryStatus m_status;
};
} // namespace Kyber
