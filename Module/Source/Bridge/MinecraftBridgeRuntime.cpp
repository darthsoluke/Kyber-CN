// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Bridge/MinecraftBridgeRuntime.h>
#include <Bridge/MinecraftBridgeDiagnostics.h>
#include <Bridge/MinecraftCoordinates.h>
#include <Bridge/MinecraftInputBridge.h>
#include <Bridge/MinecraftNativeInputAdapter.h>
#include <Bridge/MinecraftNativeUi.h>
#include <Bridge/MinecraftNativeVisual.h>
#include <Bridge/MinecraftNativeCombat.h>
#include <Bridge/MinecraftNativeRayQuery.h>
#include <Bridge/MinecraftGameplay.h>
#include <Bridge/MinecraftHud.h>
#include <Bridge/MinecraftRenderer.h>
#include <Bridge/MinecraftMeshParts.h>
#include <Bridge/MinecraftOwnedBlocks.h>
#include <Bridge/SharedMemoryBridge.h>
#include <Base/Log.h>
#include <Core/DebugHooks.h>
#include <SDK/SDK.h>

#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <stdexcept>

namespace Kyber
{
namespace
{
using Json = nlohmann::json;
using Clock = std::chrono::steady_clock;

std::mutex s_statusMutex;
Json s_status = { { "enabled", false }, { "connected", false }, { "error", "Bridge has not been enabled" } };

double Number(const Json& object, const char* key, double fallback)
{
    if (!object.contains(key))
    {
        return fallback;
    }

    if (!object.at(key).is_number())
    {
        throw std::runtime_error(std::string("Expected number: ") + key);
    }

    const double value = object.at(key).get<double>();
    if (!std::isfinite(value) || std::abs(value) > 30000000)
    {
        throw std::runtime_error(std::string("Invalid finite number: ") + key);
    }

    return value;
}

std::string Text(const Json& object, const char* key, size_t maximum = 128)
{
    const std::string value = object.at(key).get<std::string>();
    if (value.empty() || value.size() > maximum)
    {
        throw std::runtime_error(std::string("Invalid string: ") + key);
    }

    return value;
}

MinecraftPoint Point(const Json& object)
{
    if (!object.contains("x") || !object.contains("y") || !object.contains("z"))
    {
        throw std::runtime_error("Position must contain x, y and z");
    }

    return { Number(object, "x", 0), Number(object, "y", 0), Number(object, "z", 0) };
}

MinecraftPoint Origin(const Json& config, const char* key)
{
    if (!config.contains(key))
    {
        return {};
    }

    const auto& value = config.at(key);
    if (!value.is_array() || value.size() != 3)
    {
        throw std::runtime_error(std::string("Expected three coordinates: ") + key);
    }

    Json coordinates = { { "x", value[0] }, { "y", value[1] }, { "z", value[2] } };
    return Point(coordinates);
}

Vec3 NativePoint(const MinecraftPoint& value)
{
    return Vec3(static_cast<float>(value.x), static_cast<float>(value.y), static_cast<float>(value.z));
}

std::filesystem::path DefaultConfigPath()
{
    const wchar_t* local = _wgetenv(L"LOCALAPPDATA");
    return local == nullptr ? std::filesystem::path() : std::filesystem::path(local) / L"Kyber" / L"minecraft-bridge.json";
}

class MinecraftBridgeRuntime : public GenericUpdateListener
{
public:
    void Update(UpdateType type, const UpdateParameters&) override
    {
        std::lock_guard<std::mutex> lock(m_updateMutex);
        if (m_stopping)
        {
            return;
        }

        if (type != UpdateType_Client_PreFrame)
        {
            return;
        }

        if (!m_initialized)
        {
            Initialize();
        }

        if (!m_enabled)
        {
            return;
        }

        const auto now = Clock::now();
        m_input.SetMenuOpen(m_activation.CanPlayEffects() && m_hud.Snapshot().active && m_hud.Snapshot().menuOpen);
        m_nativeInput = m_input.Sample();
        if (m_activation.IsActive() && m_nativeInput.foreground && (m_nativeInput.pressed & MinecraftEscape) != 0)
        {
            // Restore native menus before BF2 handles Escape. Reactivation is
            // explicit F4, so a pause screen cannot be hidden by a renewed lease.
            ResetScene("Minecraft scene released for the native pause menu; press F4 after returning", false);
        }
        UpdateNativeMasks(now);
        GameWorld* world = g_gameWorld[Realm_Client];
        SubLevel* rootLevel = world == nullptr ? nullptr : world->m_rootLevel;
        if (world != m_gameWorld || rootLevel != m_rootLevel)
        {
            ++m_mapIdentityChanges;
            m_coordinateAnchor.Clear();
            ResetScene("Battlefront map changed; enter a map and press F4", false);
            m_gameWorld = world;
            m_rootLevel = rootLevel;
        }

        if (m_activation.IsActive() && (!m_nativeInput.soldierValid || m_nativeInput.soldierIdentity != m_soldierIdentity))
        {
            ++m_soldierIdentityChanges;
            ResetScene("Native soldier changed or became unavailable; press F4 after spawning", false);
        }

        m_mapRay.Update(world, rootLevel);

        if (m_nativeInput.f4Pressed)
        {
            if (m_nativeInput.foreground && m_nativeInput.soldierValid && world != nullptr && rootLevel != nullptr)
            {
                // Release the old control lease before realigning. Keep the
                // input edge gate and current world/session, then require a
                // complete actor frame newer than any observed before F4.
                m_input.Update(m_bridge, m_nativeInput, m_world, m_session, m_mapping, false, now, m_ownedScene);
                ClearActors();
                m_activation.Reset();
                m_f4Requested = true;
                m_soldierIdentity = m_nativeInput.soldierIdentity;
                m_anchorFeet = m_nativeInput.position;
                m_activationHint = "F4 accepted; draining older Minecraft messages before the fresh frame";
            }
            else
            {
                m_activationHint = "F4 requires a living local soldier in a Battlefront map";
            }
        }

        if (!m_bridge.IsOpen())
        {
            if (now < m_nextConnect)
            {
                PublishStatus();
                return;
            }

            m_nextConnect = now + std::chrono::seconds(1);
            const auto result = m_bridge.Open(m_path.wstring(), BridgeRole::Battlefront);
            if (result != BridgeStatus::Ok)
            {
                SetError(std::string("Shared memory: ") + BridgeStatusName(result));
                PublishStatus();
                return;
            }

            m_generation = m_bridge.GetGeneration();
            ResetScene("Minecraft bridge connected; enter a map and press F4");
            SetError("");
            KYBER_LOG(Info, "[Minecraft] Shared-memory render bridge connected");
        }

        // Never wait for the other process on the game thread. Bound parsing and
        // delivery work per frame, and retain the queue head when its lock is busy.
        bool queueCaughtUp = false;
        for (size_t budget = 0; budget < 32; ++budget)
        {
            SharedMemoryMessage message;
            const BridgeStatus result = m_bridge.Peek(message);
            if (m_generation != m_bridge.GetGeneration())
            {
                m_generation = m_bridge.GetGeneration();
                ResetScene("Minecraft peer restarted; press F4 to align the new scene");
            }

            if (result == BridgeStatus::Empty || result == BridgeStatus::Busy)
            {
                queueCaughtUp = result == BridgeStatus::Empty;
                break;
            }

            if (result != BridgeStatus::Ok)
            {
                SetError(std::string("Shared memory: ") + BridgeStatusName(result));
                m_bridge.Close();
                ResetScene("Minecraft connection failed; waiting for reconnect and F4");
                break;
            }

            const Json packet = Json::parse(message.payload, nullptr, false);
            const BridgeStatus accepted = m_bridge.Ack(message);
            if (accepted == BridgeStatus::Busy)
            {
                break;
            }

            if (accepted != BridgeStatus::Ok)
            {
                if (accepted == BridgeStatus::StaleMessage)
                {
                    m_generation = m_bridge.GetGeneration();
                    ResetScene("Minecraft peer restarted; press F4 to align the new scene");
                    continue;
                }

                SetError(std::string("Acknowledgement: ") + BridgeStatusName(accepted));
                break;
            }

            try
            {
                Apply(packet, now);
            }
            catch (const std::exception& error)
            {
                ++m_rejected;
                m_packetDiagnostics.Rejected(packet, error.what(), message.payload.size());
                SetError(std::string("Rejected Minecraft message: ") + m_packetDiagnostics.LastReason());
            }
        }

        if (m_f4Requested && queueCaughtUp)
        {
            if (m_nativeInput.soldierValid && m_nativeInput.foreground && m_nativeInput.soldierIdentity == m_soldierIdentity &&
                world != nullptr && rootLevel != nullptr)
            {
                m_anchorFeet = m_nativeInput.position;
                m_activation.Arm(m_latestActorTick, m_hasLatestActorTick);
                m_activationHint = "Waiting for a fresh Minecraft local-player frame";
            }
            else
            {
                ResetScene("Native soldier unavailable; enter a map and press F4", false);
            }
            m_f4Requested = false;
        }

        if (m_lastActors != Clock::time_point{} && now - m_lastActors > std::chrono::milliseconds(m_staleMs))
        {
            ResetScene("Minecraft state expired; press F4 after fresh state arrives", false);
            SetError("Minecraft state expired; waiting for a fresh snapshot");
        }

        UpdateMapRay(now);
        m_inputStatus = m_input.Update(
            m_bridge, m_nativeInput, m_world, m_session, m_mapping, m_activation.CanPlayEffects() && m_anchored, now, m_ownedScene);
        UpdateNativeMasks(now);
        m_hud.SetGameplayState(m_gameplay.Snapshot(now));
        const bool nativeGuiAllowed = m_activation.CanPlayEffects() && m_anchored && m_nativeInput.foreground &&
            m_input.IsActive() && m_hud.Snapshot().active && m_controlAckSession == m_input.Session() &&
            m_input.HasFreshAcknowledgement(m_controlAckSequence, now);
        std::shared_ptr<const MinecraftGuiSurfaceFrame> nativeGui;
        if (nativeGuiAllowed && MinecraftRenderer::Get().GetStatus().nativeGuiBackbufferCompatible &&
            m_guiReader.Open(m_path.wstring()))
        {
            const auto wallTime = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch()).count();
            nativeGui = m_guiReader.Poll({ m_world, m_session, m_input.Session(), m_ownedScene, m_localPlayerId },
                static_cast<uint64_t>(wallTime));
        }
        else if (!nativeGuiAllowed)
        {
            m_guiReader.Clear();
        }
        m_hud.SetNativeGuiFrame(std::move(nativeGui));
        const glm::vec2 cursor(static_cast<float>(m_nativeInput.cursorNormalized.x), static_cast<float>(m_nativeInput.cursorNormalized.y));
        if (m_activation.CanPlayEffects() && m_anchored && m_input.IsActive())
        {
            const auto& hud = m_hud.Snapshot();
            if (hud.active && hud.menuOpen)
            {
                const auto renderer = MinecraftRenderer::Get().GetStatus();
                m_menuClickStatus = m_input.UpdateMenuEvents(m_bridge, m_nativeInput, hud,
                    renderer.viewportWidth, renderer.viewportHeight, m_ownedScene, now);
            }
            MinecraftRenderer::Get().SubmitHud(hud, cursor);
        }
        else
        {
            MinecraftRenderer::Get().SubmitHud({});
        }

        PublishStatus();
    }

    void Stop()
    {
        std::lock_guard<std::mutex> lock(m_updateMutex);
        m_stopping = true;
        m_enabled = false;
        m_coordinateAnchor.Clear();
        ResetScene("Minecraft bridge stopped");
        m_mapRay.Reset();
        m_input.Shutdown();
        m_bridge.Close();
        PublishStatus();
    }

private:
    void UpdateNativeMasks(Clock::time_point now)
    {
        const auto& hud = m_hud.Snapshot();
        const bool accepted = m_input.IsActive() && hud.active && hud.controlSession == m_input.Session() &&
                              m_controlAckSession == m_input.Session() && m_input.HasFreshAcknowledgement(m_controlAckSequence, now);
        m_nativeMasks.Update({ m_activation.CanPlayEffects() && m_anchored, m_nativeInput.foreground, accepted, accepted && hud.menuOpen,
            m_soldierIdentity });
        const bool nativeReplacement = m_activation.CanPlayEffects() && m_anchored && m_nativeInput.foreground && accepted;
        m_nativeUi.Update({ nativeReplacement, m_nativeInput.foreground, accepted, false });
        RequestMinecraftNativeVisual(nativeReplacement, m_nativeInput.localPlayerIdentity, m_nativeInput.soldierIdentity);
        RequestMinecraftNativeCombat(nativeReplacement, m_nativeInput.localPlayerIdentity, m_nativeInput.soldierIdentity);
    }

    void Initialize()
    {
        m_initialized = true;
        try
        {
            const wchar_t* overridePath = _wgetenv(L"KYBER_MC_BRIDGE_CONFIG");
            const auto configPath = overridePath == nullptr ? DefaultConfigPath() : std::filesystem::path(overridePath);
            Json config = Json::object();
            if (!configPath.empty() && std::filesystem::exists(configPath))
            {
                std::ifstream stream(configPath);
                config = Json::parse(stream, nullptr, false);
            }

            const char* enableOverride = std::getenv("KYBER_MC_BRIDGE");
            const bool envEnabled = enableOverride != nullptr && std::string(enableOverride) == "1";
            if (config.is_discarded() || !config.is_object())
            {
                throw std::runtime_error("Invalid minecraft-bridge.json");
            }

            if (!envEnabled && !config.value("enabled", false))
            {
                return;
            }

            const wchar_t* pathOverride = _wgetenv(L"KYBER_MC_BRIDGE_PATH");
            m_path = pathOverride != nullptr         ? std::filesystem::path(pathOverride)
                     : config.contains("bridgePath") ? std::filesystem::u8path(config.at("bridgePath").get<std::string>())
                                                     : configPath.parent_path() / L"minecraft-bridge.bin";
            if (m_path.empty() || !m_path.is_absolute())
            {
                throw std::runtime_error("Shared memory requires an absolute bridgePath");
            }

            std::filesystem::create_directories(m_path.parent_path());
            m_mapping.scale = Number(config, "scale", 1);
            m_mapping.yawRadians = Number(config, "yawDegrees", 0) * 3.14159265358979323846 / 180;
            m_mapping.mirrorZ = config.value("mirrorZ", false);
            m_mapping.minecraftOrigin = Origin(config, "minecraftOrigin");
            m_mapping.battlefrontOrigin = Origin(config, "battlefrontOrigin");
            m_mapRayEnabled = config.value("enableMapRayQuery", false);
            m_mapRay.SetEnabled(m_mapRayEnabled);
            if (config.value("activationKey", std::string("F4")) != "F4")
            {
                throw std::runtime_error("The scene activation key must be F4");
            }
            m_maxActors = config.value("maxActors", 32u);
            m_staleMs = config.value("staleMs", 2000u);
            if (m_mapping.scale <= 0 || m_mapping.scale > 100 || m_maxActors == 0 || m_maxActors > 128 || m_staleMs < 100 ||
                m_staleMs > 30000)
            {
                throw std::runtime_error("Invalid scale, actor limit or state timeout");
            }

            MinecraftRendererConfig rendererConfig;
            rendererConfig.reversedZ = config.value("reversedZ", true);
            rendererConfig.maxActors = m_maxActors;
            const auto textureRoot = (m_path.parent_path() / L"assets").u8string();
            rendererConfig.textureRoot = std::string(textureRoot.begin(), textureRoot.end());
            rendererConfig.sceneDepthIndex = config.value("sceneDepthIndex", -1);
            rendererConfig.allowAlignedSceneDepthPadding = config.value("allowAlignedSceneDepthPadding", false);
            if (!MinecraftRenderer::Get().Configure(rendererConfig))
            {
                throw std::runtime_error("Could not initialize the Minecraft render pass");
            }

            m_enabled = true;
            SetError("");
        }
        catch (const std::exception& error)
        {
            SetError(error.what());
            KYBER_LOG(Warning, "[Minecraft] Bridge configuration failed: " << error.what());
        }
    }

    void ClearActors()
    {
        // F4, pause, and peer/scene releases invalidate the proof without
        // canceling the engine request. Drain its own completion before
        // accepting the next query; Update() still rejects world changes.
        m_mapRay.DiscardPending();
        m_mapRayPending = {};
        m_mapRayPublished = {};
        m_mapRayFrame = {};
        m_input.SetMapRay(m_mapRayEnabled);
        m_nativeMasks.Release();
        m_nativeUi.Release();
        ReleaseMinecraftNativeVisual();
        ReleaseMinecraftNativeCombat();
        m_controlAckSequence = 0;
        m_controlAckSession.clear();
        m_minecraftAbilities = Json::object();
        m_flightToggleReason.clear();
        m_nativeMapPlacementReason.clear();
        m_batches.clear();
        m_meshes.Clear();
        m_ownedBlocks.Clear();
        m_ownedScene.clear();
        m_actors.clear();
        m_batchTick = 0;
        m_committedTick = 0;
        m_hasCommittedTick = false;
        m_seenEvents.clear();
        m_anchored = false;
        m_localPlayerId.clear();
        m_hud.Clear();
        m_guiReader.Clear();
        m_gameplay.Clear();
        m_input.SetMenuOpen(false);
        m_lastActors = {};
        MinecraftRenderer::Get().Clear();
    }

    struct MapRayContext
    {
        uint64_t queryId = 0, mapEpoch = 0;
        int64_t createdMs = 0;
        uintptr_t soldier = 0;
        std::string world, session, player, scene, control;
        MinecraftPoint start, direction;
        bool publishable = true;
    };

    bool MapRayContextCurrent(const MapRayContext& context, int64_t wallMs) const
    {
        if (!context.queryId || context.mapEpoch != m_mapIdentityChanges || context.soldier != m_soldierIdentity ||
            context.world != m_world || context.session != m_session || context.player != m_localPlayerId ||
            context.scene != m_ownedScene || context.control != m_input.Session() || wallMs < context.createdMs ||
            wallMs - context.createdMs > 100) return false;
        const MinecraftPoint eye = { m_nativeInput.position.x, m_nativeInput.position.y + 1.6 * m_mapping.scale,
            m_nativeInput.position.z };
        const double dx = eye.x - context.start.x, dy = eye.y - context.start.y, dz = eye.z - context.start.z;
        const double dot = m_nativeInput.forward.x * context.direction.x + m_nativeInput.forward.y * context.direction.y +
            m_nativeInput.forward.z * context.direction.z;
        return dx * dx + dy * dy + dz * dz <= .04 * m_mapping.scale * m_mapping.scale && dot >= .999;
    }

    void UpdateMapRay(Clock::time_point now)
    {
        const auto wallMs = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::system_clock::now().time_since_epoch()).count();
        const auto& hud = m_hud.Snapshot();
        const bool active = m_mapRayEnabled && m_activation.CanPlayEffects() && m_anchored && m_nativeInput.foreground &&
            m_nativeInput.soldierValid && m_nativeInput.soldierIdentity == m_soldierIdentity && m_input.IsActive() &&
            hud.active && !hud.menuOpen && m_controlAckSession == m_input.Session() &&
            m_input.HasFreshAcknowledgement(m_controlAckSequence, now);
        if (!active)
        {
            // Inactivity invalidates proof, not the native request. Keep one
            // pending context until its matching completion is drained; it
            // can never become publishable again after this transition.
            m_mapRayPending.publishable = false;
            MinecraftNativeRayQueryResult discarded;
            if (m_mapRay.TakeResult(discarded))
            {
                m_mapRayPending = {};
            }
            else
            {
                const auto rayStatus = m_mapRay.Status();
                if (rayStatus.state == MinecraftNativeRayQueryState::TimedOut ||
                    (rayStatus.state == MinecraftNativeRayQueryState::Faulted && rayStatus.pendingRequestId == 0))
                    m_mapRayPending = {};
            }
            m_mapRayPublished = {};
            m_mapRayFrame = {};
            m_input.SetMapRay(m_mapRayEnabled);
            return;
        }
        if (!MapRayContextCurrent(m_mapRayPublished, wallMs)) m_mapRayFrame = {};
        MinecraftNativeRayQueryResult result;
        if (m_mapRay.TakeResult(result))
        {
            if (result.requestId == m_mapRayPending.queryId && m_mapRayPending.publishable &&
                MapRayContextCurrent(m_mapRayPending, wallMs) &&
                (!result.hasHit || result.normalSupported))
            {
                m_mapRayPublished = m_mapRayPending;
                m_mapRayFrame.queryId = result.requestId;
                m_mapRayFrame.createdMs = m_mapRayPending.createdMs;
                m_mapRayFrame.hit = result.hasHit;
                m_mapRayFrame.position = result.hasHit
                    ? m_mapping.InversePosition({ result.hitPosition.x, result.hitPosition.y, result.hitPosition.z }) : MinecraftPoint{};
                m_mapRayFrame.normal = result.hasHit
                    ? m_mapping.InverseDirection({ result.hitNormal.x, result.hitNormal.y, result.hitNormal.z }) : MinecraftPoint{};
            }
            m_mapRayPending = {};
        }
        // The immutable creation time belongs to the query, not this heartbeat.
        // Expired or moved contexts are retained until their own completion is
        // drained, then discarded instead of canceling the native request.
        if (m_mapRayPending.queryId && !MapRayContextCurrent(m_mapRayPending, wallMs))
            m_mapRayPending.publishable = false;
        if (m_mapRayPending.queryId)
        {
            const auto rayStatus = m_mapRay.Status();
            if (rayStatus.state == MinecraftNativeRayQueryState::TimedOut ||
                (rayStatus.state == MinecraftNativeRayQueryState::Faulted && rayStatus.pendingRequestId == 0))
                m_mapRayPending = {};
        }
        if (!m_mapRayPending.queryId && m_nextMapRayId < 9007199254740991ULL)
        {
            const MinecraftPoint start = { m_nativeInput.position.x, m_nativeInput.position.y + 1.6 * m_mapping.scale,
                m_nativeInput.position.z };
            const MinecraftPoint forward = m_nativeInput.forward;
            const MinecraftPoint stop = { start.x + forward.x * 4.5 * m_mapping.scale,
                start.y + forward.y * 4.5 * m_mapping.scale, start.z + forward.z * 4.5 * m_mapping.scale };
            const uint64_t id = ++m_nextMapRayId;
            if (m_mapRay.Queue({ NativePoint(start), NativePoint(stop), id }))
            {
                m_mapRayPending = { id, m_mapIdentityChanges, wallMs, m_soldierIdentity, m_world, m_session, m_localPlayerId,
                    m_ownedScene, m_input.Session(), start, forward };
            }
        }
        m_input.SetMapRay(m_mapRayEnabled, m_mapRayFrame);
    }

    void ResetScene(const std::string& hint, bool forgetWorld = true)
    {
        ++m_sceneResets;
        m_lastSceneReset = hint.substr(0, 192);
        m_lastSceneResetMs = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - m_started).count());
        // A neutral release is best-effort while the old peer context is still
        // available. Reset is reserved for map/transport changes, never F4.
        m_input.Update(m_bridge, m_nativeInput, m_world, m_session, m_mapping, false, Clock::now(), m_ownedScene);
        m_input.Reset();
        m_activation.Reset();
        m_f4Requested = false;
        m_soldierIdentity = 0;
        m_activationHint = hint;
        ClearActors();
        if (forgetWorld)
        {
            m_world.clear();
            m_session.clear();
            m_latestActorTick = 0;
            m_hasLatestActorTick = false;
        }
    }

    void Apply(const Json& packet, Clock::time_point now)
    {
        if (!packet.is_object() || packet.at("version") != 1)
        {
            throw std::runtime_error("Unsupported Minecraft message version");
        }

        const std::string kind = Text(packet, "kind", 32);
        if (kind == "gameplay_state")
        {
            // Status facts never establish or switch the actor world. They
            // must belong to the already active player, lease, and F4 scene.
            if (m_activation.CanPlayEffects() && m_anchored && m_nativeInput.foreground &&
                m_controlAckSession == m_input.Session() && m_input.HasFreshAcknowledgement(m_controlAckSequence, now))
            {
                if (!m_gameplay.Apply(packet, m_world, m_session, m_input.Session(), m_ownedScene, m_localPlayerId, now))
                    m_packetDiagnostics.Ignored(packet, "gameplay_identity_replay_or_bounds");
            }
            else
            {
                m_gameplay.Clear();
                m_packetDiagnostics.Ignored(packet, "gameplay_scene_or_control_inactive");
            }
            return;
        }
        if (kind == "owned_blocks" || kind == "owned_blocks_reset")
        {
            // A placement packet has no authority to switch the actor world or
            // session. It can only update the already authorized owner scene.
            ApplyOwnedBlocks(packet);
            return;
        }
        if (kind == "reset")
        {
            // A peer reconnect republishes the same MC world/session, while
            // updateWorld generates a new session for every world instance.
            const bool sameSourceReconnect = packet.value("reason", std::string()) == "peer_reconnected" &&
                m_coordinateAnchor.MatchesSource(packet.value("world", std::string()), packet.value("session", std::string()));
            if (!sameSourceReconnect)
                m_coordinateAnchor.Clear();
            ResetScene("Minecraft world reset; press F4 to load its characters");
            return;
        }

        const std::string world = Text(packet, "world");
        const std::string session = packet.value("session", std::string());
        if (session.size() > 128)
        {
            throw std::runtime_error("Invalid world session");
        }

        if ((!m_world.empty() || !m_session.empty()) && (world != m_world || session != m_session))
        {
            ResetScene("Minecraft world changed; press F4 to align its characters");
        }
        m_world = world;
        m_session = session;

        if (kind == "control_status" || kind == "inventory" || kind == "creative_ui")
        {
            if (m_activation.CanPlayEffects() && m_anchored)
            {
                const bool accepted = m_hud.Apply(packet, m_input.Session());
                if (!accepted)
                {
                    m_packetDiagnostics.Ignored(packet, "control_session_or_menu_stale");
                }
                if (accepted && kind == "control_status")
                {
                    const auto sequence = packet.find("inputSeq");
                    if (sequence != packet.end() && sequence->is_number_integer() && sequence->get<int64_t>() > 0 &&
                        sequence->get<uint64_t>() <= 9007199254740991ULL && packet.value("motionAuthority", std::string()) == "battlefront")
                    {
                        m_controlAckSequence = sequence->get<uint64_t>();
                        m_controlAckSession = m_input.Session();
                    }
                    else
                    {
                        m_controlAckSequence = 0;
                        m_controlAckSession.clear();
                    }
                    UpdateControlFacts(packet, now);
                }
            }
            else
            {
                m_packetDiagnostics.Ignored(packet, "scene_inactive");
            }
            return;
        }

        if (kind == "actors")
        {
            ApplyActors(packet, now);
            return;
        }

        if (kind == "mesh" || kind == "mesh_parts")
        {
            ApplyMesh(packet);
            return;
        }

        if (kind != "attack" && kind != "explosion")
        {
            throw std::runtime_error("Unsupported Minecraft effect type");
        }

        if (!m_activation.CanPlayEffects() || !m_anchored)
        {
            // Inactive traffic is consumed normally. Effects from menus,
            // previous maps, or before the fresh F4 frame are never replayed.
            return;
        }

        const std::string id = Text(packet, "id");
        if (m_seenEvents.count(id) != 0)
        {
            return;
        }

        MinecraftRenderEvent event;
        event.id = id;
        event.position = NativePoint(m_mapping.Position(Point(packet)));
        if (kind == "attack")
        {
            event.kind = MinecraftRenderEventKind::Attack;
            event.actorId = Text(packet, "actor");
            event.direction = NativePoint(m_mapping.Aim(Number(packet, "yaw", 0), Number(packet, "pitch", 0)));
        }
        else
        {
            event.kind = MinecraftRenderEventKind::Explosion;
            // Client explosion packets do not always disclose power. Preserve
            // that distinction instead of treating a visual radius as damage.
            event.radius = static_cast<float>(Number(packet, "power", 2) * m_mapping.scale);
            if (event.radius <= 0 || event.radius > 64)
            {
                throw std::runtime_error("Invalid explosion visual radius");
            }
        }

        MinecraftRenderer::Get().QueueEvents({ event });
        m_seenEvents.insert(id);
        if (m_seenEvents.size() > 4096)
        {
            m_seenEvents.erase(m_seenEvents.begin());
        }

        ++m_effects;
    }

    void ApplyActors(const Json& packet, Clock::time_point now)
    {
        if (!packet.at("tick").is_number_unsigned())
        {
            throw std::runtime_error("Snapshot tick must be an unsigned integer");
        }

        const uint64_t tick = packet.at("tick").get<uint64_t>();
        if (!m_hasLatestActorTick || tick > m_latestActorTick)
        {
            m_latestActorTick = tick;
            m_hasLatestActorTick = true;
        }
        const uint32_t batch = packet.value("batch", 0u);
        const uint32_t batches = packet.value("batches", 1u);
        const auto& actors = packet.at("actors");
        if (batches == 0 || batches > 16 || batch >= batches || !actors.is_array() || actors.size() > m_maxActors)
        {
            throw std::runtime_error("Invalid bounded actor snapshot");
        }

        if (m_hasCommittedTick && tick <= m_committedTick)
        {
            return;
        }

        if (m_batches.empty() || tick > m_batchTick)
        {
            m_batches.clear();
            m_batchTick = tick;
            m_batchCount = batches;
        }

        if (tick != m_batchTick || m_batchCount != batches)
        {
            throw std::runtime_error("Mismatched snapshot batches");
        }

        m_batches[batch] = actors;
        if (m_batches.size() != batches)
        {
            return;
        }

        Json fullActors = Json::array();
        for (const auto& entry : m_batches)
        {
            for (const auto& actor : entry.second)
            {
                fullActors.push_back(actor);
            }
        }

        if (fullActors.size() > m_maxActors)
        {
            throw std::runtime_error("Complete snapshot exceeds the actor limit");
        }

        MinecraftCoordinateMapping candidateMapping = m_mapping;
        bool anchored = m_anchored;
        if (!m_activation.AllowsSnapshot(tick))
        {
            m_committedTick = tick;
            m_hasCommittedTick = true;
            m_batches.clear();
            ++m_snapshots;
            return;
        }

        if (!anchored)
        {
            const std::string localId = Text(packet, "localPlayerId");
            const Json* anchor = nullptr;
            for (const auto& actor : fullActors)
            {
                if (actor.value("id", std::string()) == localId)
                {
                    anchor = &actor;
                    break;
                }
            }
            if (anchor == nullptr || !m_nativeInput.soldierValid || m_nativeInput.soldierIdentity != m_soldierIdentity)
            {
                m_batches.clear();
                m_activationHint = "Waiting for the fresh local Minecraft player and a living native soldier";
                return;
            }
            if (!m_coordinateAnchor.Restore(m_mapIdentityChanges, m_world, m_session, localId, candidateMapping))
            {
                candidateMapping.minecraftOrigin = Point(*anchor);
                // The native body owns movement and collision. Anchor its feet,
                // never the menu camera or an arbitrary first Minecraft entity.
                m_anchorFeet = m_nativeInput.position;
                candidateMapping.battlefrontOrigin = m_anchorFeet;
            }
            m_localPlayerId = localId;
            anchored = true;
        }

        std::vector<MinecraftRenderActor> frame;
        std::set<std::string> ids;
        for (const auto& actor : fullActors)
        {
            MinecraftRenderActor output;
            output.id = Text(actor, "id");
            output.type = Text(actor, "type");
            if (!ids.insert(output.id).second)
            {
                throw std::runtime_error("Duplicate actor in a snapshot");
            }

            output.position = NativePoint(candidateMapping.Position(Point(actor)));
            const MinecraftPoint aim = candidateMapping.Aim(Number(actor, "yaw", 0), Number(actor, "pitch", 0));
            output.yawRadians = static_cast<float>(std::atan2(aim.x, aim.z));
            output.pitchRadians = static_cast<float>(Number(actor, "pitch", 0) * 3.14159265358979323846 / 180);
            output.width = static_cast<float>(Number(actor, "width", 0.6) * candidateMapping.scale);
            output.height = static_cast<float>(Number(actor, "height", 1.8) * candidateMapping.scale);
            output.walkPhase = static_cast<float>(Number(actor, "walk", 0));
            output.attackProgress = static_cast<float>(Number(actor, "swing", 0));
            output.crouching = actor.value("crouching", false);
            if (output.width <= 0 || output.width > 8 || output.height <= 0 || output.height > 16 || output.attackProgress < 0 ||
                output.attackProgress > 1)
            {
                throw std::runtime_error("Invalid actor size or swing animation");
            }

            const auto* mesh = m_meshes.Find(output.id);
            if (mesh)
            {
                AttachMesh(output, *mesh, candidateMapping);
            }

            frame.push_back(std::move(output));
        }

        m_mapping = candidateMapping;
        m_coordinateAnchor.Remember(m_mapIdentityChanges, m_world, m_session, m_localPlayerId, m_mapping);
        // F4/map activation clears mesh history. Reject any outbox mesh older
        // than this first fresh actor frame, while allowing delayed batches of
        // later mesh ticks as actor snapshots continue advancing.
        if (!m_anchored)
        {
            m_meshes.SetTickFloor(tick);
            // A map/F4 scene survives focus and short control-lease loss. Its
            // placement identity is deliberately distinct from controlSession.
            m_ownedScene = std::to_string(GetCurrentProcessId()) + "-scene-" + std::to_string(++m_sceneSequence) + "-" +
                           std::to_string(Clock::now().time_since_epoch().count());
            m_ownedBlocks.BeginScene(m_world, m_session, m_ownedScene, m_localPlayerId, m_mapping.minecraftOrigin, tick);
        }
        m_anchored = anchored;
        m_activation.CommitSnapshot();
        m_activationHint = "Minecraft character aligned to the local Battlefront soldier";
        m_actors = std::move(frame);
        MinecraftRenderer::Get().Submit(m_actors);
        m_meshes.Retain(ids);
        m_committedTick = tick;
        m_hasCommittedTick = true;
        m_batches.clear();
        m_lastActors = now;
        ++m_snapshots;
        SetError("");
    }

    static void AttachMesh(MinecraftRenderActor& actor, const MinecraftMeshFrame& mesh, const MinecraftCoordinateMapping& mapping)
    {
        actor.quads.clear();
        actor.textureFile.clear();
        actor.meshParts = MinecraftMapMeshParts(mesh.parts, mapping.scale, mapping.mirrorZ);
        const auto aim = mapping.Aim(mesh.bodyYaw, 0);
        actor.yawRadians = static_cast<float>(std::atan2(aim.x, aim.z));
    }

    void ApplyMesh(const Json& packet)
    {
        if (!m_activation.CanPlayEffects() || !m_anchored)
        {
            return;
        }
        const std::string id = Text(packet, "actor");
        if (std::none_of(m_actors.begin(), m_actors.end(), [&id](const auto& actor) { return actor.id == id; }))
        {
            return;
        }

        if (!m_meshes.Apply(packet))
        {
            return;
        }
        const auto* mesh = m_meshes.Find(id);
        for (auto& actor : m_actors)
        {
            if (actor.id == id)
            {
                AttachMesh(actor, *mesh, m_mapping);
            }
        }

        MinecraftRenderer::Get().Submit(m_actors);
    }

    void ApplyOwnedBlocks(const Json& packet)
    {
        if (!m_activation.CanPlayEffects() || !m_anchored || !m_ownedBlocks.IsActive() || m_ownedScene.empty())
        {
            return;
        }
        const auto result = m_ownedBlocks.Apply(packet);
        if (result != MinecraftOwnedBlocksResult::Committed && result != MinecraftOwnedBlocksResult::Reset)
        {
            return;
        }
        std::vector<MinecraftRenderBlock> blocks;
        for (auto& entry : m_ownedBlocks.RenderData(m_mapping))
        {
            blocks.push_back({ NativePoint(entry.position), std::move(entry.parts) });
        }
        if (!MinecraftRenderer::Get().SubmitBlocks(std::move(blocks)))
        {
            throw std::runtime_error("Renderer rejected complete bridge-owned block frame");
        }
        ++m_ownedBlockSnapshots;
    }

    void UpdateControlFacts(const Json& packet, Clock::time_point now)
    {
        m_minecraftAbilities = Json::object();
        m_flightToggleReason.clear();
        m_nativeMapPlacementReason.clear();
        const auto scene = packet.find("sceneSession");
        const auto active = packet.find("active");
        if (scene == packet.end() || !scene->is_string() || scene->get<std::string>() != m_ownedScene ||
            active == packet.end() || !active->is_boolean() || !active->get<bool>() ||
            m_controlAckSession != m_input.Session() || !m_input.HasFreshAcknowledgement(m_controlAckSequence, now)) return;
        auto diagnostic = [&packet](const char* key) {
            const auto value = packet.find(key);
            if (value == packet.end() || !value->is_string()) return std::string();
            const auto text = value->get<std::string>();
            return text.size() <= 96 && text.find('\0') == std::string::npos ? text : std::string();
        };
        m_flightToggleReason = diagnostic("flightToggleReason");
        m_nativeMapPlacementReason = diagnostic("nativeMapPlacementReason");
        const auto abilities = packet.find("abilities");
        if (abilities == packet.end() || !abilities->is_object()) return;
        Json facts = Json::object();
        for (const char* key : { "mayFly", "flying", "spectator" })
        {
            const auto value = abilities->find(key);
            if (value == abilities->end() || !value->is_boolean()) return;
            facts[key] = value->get<bool>();
        }
        for (const char* key : { "flyingSpeed", "walkingSpeed" })
        {
            const auto value = abilities->find(key);
            if (value == abilities->end() || !value->is_number()) return;
            const double speed = value->get<double>();
            if (!std::isfinite(speed) || speed < 0 || speed > 4) return;
            facts[key] = speed;
        }
        // Diagnostic facts do not enable native movement or grant mayfly.
        m_minecraftAbilities = std::move(facts);
    }

    void SetError(const std::string& error)
    {
        std::lock_guard<std::mutex> lock(s_statusMutex);
        s_status["error"] = error;
    }

    void PublishStatus()
    {
        const auto renderer = MinecraftRenderer::Get().GetStatus();
        std::lock_guard<std::mutex> lock(s_statusMutex);
        s_status["enabled"] = m_enabled;
        s_status["connected"] = m_bridge.IsOpen();
        s_status["generation"] = m_generation;
        s_status["snapshots"] = m_snapshots;
        s_status["effects"] = m_effects;
        s_status["rejected"] = m_rejected;
        s_status["rejectedByKind"] = m_packetDiagnostics.Counts();
        s_status["lastRejectedKind"] = m_packetDiagnostics.LastKind();
        s_status["lastRejectedReason"] = m_packetDiagnostics.LastReason();
        s_status["lastRejectedPayloadBytes"] = m_packetDiagnostics.LastBytes();
        s_status["ignoredByKind"] = m_packetDiagnostics.IgnoredCounts();
        s_status["lastIgnoredKind"] = m_packetDiagnostics.LastIgnoredKind();
        s_status["lastIgnoredReason"] = m_packetDiagnostics.LastIgnoredReason();
        s_status["world"] = m_world;
        s_status["anchored"] = m_anchored;
        s_status["active"] = m_activation.CanPlayEffects() && m_anchored;
        s_status["waitingF4"] = !m_activation.IsActive() && !m_f4Requested;
        s_status["waitingFreshSnapshot"] = m_activation.WaitingForSnapshot() || m_f4Requested;
        s_status["activationKey"] = "F4";
        s_status["activationHint"] = m_activationHint;
        s_status["nativeSoldierValid"] = m_nativeInput.soldierValid;
        s_status["nativeSoldierReason"] = MinecraftNativeBodyReasonName(m_nativeInput.soldierReason);
        s_status["nativeBodyType"] = m_nativeInput.bodyTypeName.data();
        s_status["nativeBodyTypeIdentity"] = m_nativeInput.bodyTypeIdentity;
        s_status["nativeLocalPlayerIdentity"] = m_nativeInput.localPlayerIdentity;
        s_status["nativeLocalPlayerCount"] = m_nativeInput.localPlayerCount;
        s_status["nativeHealth"] = std::isfinite(m_nativeInput.nativeHealth) ? Json(m_nativeInput.nativeHealth) : Json(nullptr);
        s_status["nativeGameWorldIdentity"] = reinterpret_cast<uintptr_t>(m_gameWorld);
        s_status["nativeRootLevelIdentity"] = reinterpret_cast<uintptr_t>(m_rootLevel);
        s_status["mapIdentityChanges"] = m_mapIdentityChanges;
        s_status["soldierIdentityChanges"] = m_soldierIdentityChanges;
        s_status["sceneResets"] = m_sceneResets;
        s_status["lastSceneResetReason"] = m_lastSceneReset;
        s_status["lastSceneResetUptimeMs"] = m_lastSceneResetMs;
        s_status["foreground"] = m_nativeInput.foreground;
        s_status["anchorMode"] = "native-soldier-feet";
        s_status["localPlayerId"] = m_localPlayerId;
        s_status["minecraftOrigin"] =
            m_anchored ? Json::array({ m_mapping.minecraftOrigin.x, m_mapping.minecraftOrigin.y, m_mapping.minecraftOrigin.z })
                       : Json(nullptr);
        s_status["battlefrontOrigin"] =
            m_anchored ? Json::array({ m_mapping.battlefrontOrigin.x, m_mapping.battlefrontOrigin.y, m_mapping.battlefrontOrigin.z })
                       : Json(nullptr);
        s_status["inputActive"] = m_input.IsActive();
        s_status["inputCommands"] = m_input.CommandsSent();
        s_status["inputStatus"] = BridgeStatusName(m_inputStatus);
        s_status["actorCount"] = renderer.actorCount;
        s_status["effectCount"] = renderer.effectCount;
        s_status["hudActive"] = m_hud.Snapshot().active;
        s_status["nativeGuiFrameReady"] = m_hud.Snapshot().nativeGui != nullptr;
        s_status["nativeGuiFrameSequence"] = m_hud.Snapshot().nativeGui ? m_hud.Snapshot().nativeGui->sequence : 0;
        s_status["nativeGuiSurfaceReason"] = m_guiReader.LastReason();
        s_status["menuOpen"] = m_hud.Snapshot().menuOpen;
        s_status["controlReason"] = m_hud.Snapshot().reason;
        s_status["cursorReady"] = m_nativeInput.cursorReady;
        s_status["inputSuppression"] = false;
        const auto visual = GetMinecraftNativeVisualStatus();
        s_status["nativeCharacterVisualHidden"] = visual.hidden;
        s_status["nativeCharacterVisualReason"] = visual.reason;
        s_status["nativeCharactersHidden"] = visual.currentlyHidden;
        s_status["nativeCharacterRestorePending"] = visual.restorePending;
        const auto combat = GetMinecraftNativeCombatStatus();
        s_status["nativeServerCombatInterfaceVerified"] = combat.channelBindingsVerified && combat.serverSetterVerified;
        s_status["nativeServerCombatMasksApplied"] = combat.combatSuppressionApplied;
        s_status["nativeServerCombatConsumerVerified"] = combat.aiConsumerVerified;
        s_status["nativeServerCombatRestorePending"] = combat.restorePending;
        s_status["nativeServerCombatReason"] = combat.reason;
        s_status["nativeServerCombatDisabledActions"] = combat.disabledActions;
        s_status["nativeServerCombatRestoredActions"] = combat.restoredActions;
        const auto gameplay = m_gameplay.Snapshot(Clock::now());
        s_status["minecraftGameplayStateFresh"] = gameplay.IsFresh(Clock::now());
        s_status["minecraftEffectCount"] = gameplay.effects.size();
        s_status["minecraftCooldownCount"] = gameplay.cooldowns.size();
        s_status["minecraftUsingItem"] = gameplay.usingItem;
        s_status["minecraftGameplayStateReason"] = m_gameplay.LastReason();
        s_status["minecraftMovementConnected"] = false;
        s_status["minecraftProjectileMapCollisionConnected"] = false;
        s_status["fullMinecraftIntegrationComplete"] = false;
        const auto& nativeUi = m_nativeUi.Status();
        s_status["nativeUiInterfaceVerified"] = nativeUi.interfaceVerified;
        s_status["nativeUiSuppressed"] = nativeUi.suppressionApplied;
        s_status["nativeUiRestorePending"] = nativeUi.restorePending;
        s_status["nativeUiReason"] = nativeUi.reason;
        const auto& masks = m_nativeMasks.Status();
        s_status["nativeInputInterfaceVerified"] = masks.interfaceVerified;
        s_status["nativeInputMasksApplied"] = masks.masksApplied;
        s_status["nativeInputConsumerVerified"] = false;
        s_status["nativeInputReason"] = masks.reason;
        s_status["nativeInputOwnedAnalogMask"] = masks.owned.analog;
        s_status["nativeInputOwnedDigitalMask"] = masks.owned.digital;
        s_status["nativeInputRestorePending"] = masks.restorePending;
        s_status["nativeInputAbandonedPlayers"] = masks.abandonedPlayers;
        s_status["nativeInputExternalChanges"] = masks.externalChanges;
        s_status["nativeInputOwnership"] = "owned bits only; external same-bit disable requests are not observable";
        s_status["menuClickStatus"] = BridgeStatusName(m_menuClickStatus);
        s_status["hudRenderedFrames"] = renderer.hudRenderedFrames;
        s_status["nativeGuiRenderedFrames"] = renderer.nativeGuiRenderedFrames;
        s_status["nativeGuiRenderedSequence"] = renderer.nativeGuiSequence;
        s_status["nativeGuiRenderError"] = renderer.nativeGuiError;
        s_status["nativeGuiBackbufferCompatible"] = renderer.nativeGuiBackbufferCompatible;
        s_status["hudError"] = renderer.hudError;
        s_status["depthReady"] = renderer.depthReady;
        s_status["depthCandidates"] = renderer.depthCandidates;
        s_status["depthOnlyCandidates"] = renderer.depthOnlyCandidates;
        s_status["colorDepthCandidates"] = renderer.colorDepthCandidates;
        s_status["depthSource"] = renderer.depthSource;
        s_status["renderedFrames"] = renderer.renderedFrames;
        s_status["presentCalls"] = renderer.presentCalls;
        s_status["immediateDrawCalls"] = renderer.immediateDrawCalls;
        s_status["deferredDrawCalls"] = renderer.deferredDrawCalls;
        s_status["targetBindCalls"] = renderer.targetBindCalls;
        s_status["commandListsFinished"] = renderer.commandListsFinished;
        s_status["commandListsExecuted"] = renderer.commandListsExecuted;
        s_status["untrackedCommandLists"] = renderer.untrackedCommandLists;
        s_status["depthStateRejects"] = renderer.depthStateRejects;
        s_status["depthTargetRejects"] = renderer.depthTargetRejects;
        s_status["depthViewportRejects"] = renderer.depthViewportRejects;
        s_status["depthCameraRejects"] = renderer.depthCameraRejects;
        s_status["observedDepthDraws"] = renderer.observedDepthDraws;
        s_status["depthSizeRejects"] = renderer.depthSizeRejects;
        s_status["depthRecordingDrops"] = renderer.depthRecordingDrops;
        s_status["contextHookCount"] = renderer.contextHookCount;
        s_status["contextHookError"] = renderer.contextHookError;
        s_status["lastDepthWidth"] = renderer.lastDepthWidth;
        s_status["lastDepthHeight"] = renderer.lastDepthHeight;
        s_status["lastViewportWidth"] = renderer.lastViewportWidth;
        s_status["lastViewportHeight"] = renderer.lastViewportHeight;
        s_status["lastDepthComparison"] = renderer.lastDepthComparison;
        s_status["renderWidth"] = renderer.viewportWidth;
        s_status["renderHeight"] = renderer.viewportHeight;
        s_status["sourceViewportWidth"] = renderer.sourceViewportWidth;
        s_status["sourceViewportHeight"] = renderer.sourceViewportHeight;
        s_status["depthPaddingPixels"] = renderer.depthPaddingPixels;
        s_status["skippedActors"] = renderer.skippedActors;
        s_status["renderError"] = renderer.error;
        s_status["ownedBlockScene"] = m_ownedScene;
        s_status["sceneSession"] = m_ownedScene;
        s_status["ownedBlockSnapshots"] = m_ownedBlockSnapshots;
        s_status["ownedBlockCount"] = renderer.blockCount;
        s_status["ownedBlockDrawnCount"] = renderer.blockDrawnCount;
        s_status["ownedBlockSkipped"] = renderer.skippedBlocks;
        s_status["ownedBlockRenderedFrames"] = renderer.blockRenderedFrames;
        s_status["ownedBlockError"] = renderer.blockError;
        s_status["ownedBlockNativeCollision"] = false;
        s_status["ownedBlockNativeRaycast"] = false;
        const bool factsFresh = m_activation.CanPlayEffects() && m_anchored && m_nativeInput.foreground &&
            m_hud.Snapshot().active && m_controlAckSession == m_input.Session() &&
            m_input.HasFreshAcknowledgement(m_controlAckSequence, Clock::now());
        s_status["minecraftAbilitiesPresent"] = factsFresh && !m_minecraftAbilities.empty();
        s_status["minecraftAbilities"] = factsFresh ? m_minecraftAbilities : Json::object();
        s_status["minecraftFlightToggleReason"] = factsFresh ? m_flightToggleReason : "inactive";
        s_status["nativeMapPlacementReason"] = factsFresh ? m_nativeMapPlacementReason : "inactive";
        s_status["nativeCreativeFlightControllerReady"] = false;
        s_status["nativeCreativeFlightReason"] = "native_collision_aware_movement_interface_unverified";
        const auto ray = m_mapRay.Status();
        s_status["nativeMapRayEnabled"] = m_mapRayEnabled;
        s_status["nativeMapRayState"] = static_cast<int>(ray.state);
        s_status["nativeMapRayReason"] = ray.reason;
        s_status["nativeMapRayCandidateFound"] = ray.candidateFound;
        s_status["nativeMapRayInputsVerified"] = ray.typedInputsVerified;
        s_status["nativeMapRayOutputsVerified"] = ray.typedOutputsVerified;
        s_status["nativeMapRayCompletionHookVerified"] = ray.completionHookVerified;
        s_status["nativeMapRayNormalSupported"] = ray.normalSupported;
        s_status["nativeMapRayRequests"] = ray.requestsSubmitted;
        s_status["nativeMapRayCompletions"] = ray.requestsCompleted;
        s_status["nativeMapRayTimeouts"] = ray.timeouts;
        s_status["nativeMapRayPublishedQueryId"] = m_mapRayFrame.queryId;
    }

    SharedMemoryBridge m_bridge;
    std::mutex m_updateMutex;
    bool m_stopping = false;
    std::filesystem::path m_path;
    MinecraftCoordinateMapping m_mapping;
    MinecraftCoordinateAnchor m_coordinateAnchor;
    MinecraftInputBridge m_input;
    MinecraftNativeRayQuery m_mapRay;
    bool m_mapRayEnabled = false;
    uint64_t m_nextMapRayId = 0;
    MapRayContext m_mapRayPending, m_mapRayPublished;
    MinecraftMapRayFrame m_mapRayFrame;
    Json m_minecraftAbilities = Json::object();
    std::string m_flightToggleReason, m_nativeMapPlacementReason;
    std::unique_ptr<MinecraftNativeInputBackend> m_nativeMaskBackend = CreateMinecraftNativeInputBackend();
    MinecraftNativeInputAdapter m_nativeMasks{ *m_nativeMaskBackend };
    std::unique_ptr<MinecraftNativeUiBackend> m_nativeUiBackend = CreateMinecraftNativeUiBackend();
    MinecraftNativeUiAdapter m_nativeUi{ *m_nativeUiBackend };
    MinecraftGameplayState m_gameplay;
    MinecraftNativeInput m_nativeInput;
    MinecraftSceneActivation m_activation;
    MinecraftHudState m_hud;
    MinecraftGuiSurfaceReader m_guiReader;
    MinecraftPoint m_anchorFeet;
    BridgeStatus m_inputStatus = BridgeStatus::Empty;
    BridgeStatus m_menuClickStatus = BridgeStatus::Empty;
    bool m_initialized = false;
    bool m_enabled = false;
    bool m_anchored = false;
    bool m_f4Requested = false;
    bool m_hasLatestActorTick = false;
    bool m_hasCommittedTick = false;
    uint32_t m_maxActors = 32;
    uint32_t m_staleMs = 2000;
    uint32_t m_batchCount = 0;
    uint64_t m_generation = 0;
    uint64_t m_controlAckSequence = 0;
    uint64_t m_batchTick = 0;
    uint64_t m_committedTick = 0;
    uint64_t m_latestActorTick = 0;
    uintptr_t m_soldierIdentity = 0;
    uint64_t m_snapshots = 0;
    uint64_t m_effects = 0;
    uint64_t m_rejected = 0;
    uint64_t m_ownedBlockSnapshots = 0;
    uint64_t m_sceneSequence = 0;
    uint64_t m_mapIdentityChanges = 0, m_soldierIdentityChanges = 0, m_sceneResets = 0, m_lastSceneResetMs = 0;
    MinecraftPacketDiagnostics m_packetDiagnostics;
    Clock::time_point m_started = Clock::now();
    GameWorld* m_gameWorld = nullptr;
    SubLevel* m_rootLevel = nullptr;
    Clock::time_point m_nextConnect;
    Clock::time_point m_lastActors;
    std::string m_world;
    std::string m_session;
    std::string m_localPlayerId;
    std::string m_controlAckSession;
    std::string m_ownedScene;
    std::string m_activationHint = "Enter a Battlefront map and press F4 to load Minecraft characters";
    std::string m_lastSceneReset;
    std::map<uint32_t, Json> m_batches;
    std::vector<MinecraftRenderActor> m_actors;
    MinecraftMeshPartsAssembler m_meshes;
    MinecraftOwnedBlocks m_ownedBlocks;
    std::set<std::string> m_seenEvents;
};

MinecraftBridgeRuntime s_minecraftRuntime;
KB_REGISTER_GENERIC_UPDATE_LISTENER(s_minecraftRuntime, UpdateType_Client_PreFrame);
} // namespace

std::string MinecraftBridgeStatusJson()
{
    std::lock_guard<std::mutex> lock(s_statusMutex);
    return s_status.dump();
}

void TickMinecraftBridgeRuntime(const UpdateParameters& params)
{
    s_minecraftRuntime.Update(UpdateType_Client_PreFrame, params);
}

void ShutdownMinecraftBridgeRuntime()
{
    s_minecraftRuntime.Stop();
}
} // namespace Kyber
