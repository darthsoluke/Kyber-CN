// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <cmath>
#include <array>
#include <cstdint>
#include <string>

namespace Kyber
{
struct MinecraftPoint
{
    double x = 0;
    double y = 0;
    double z = 0;
};

struct MinecraftClipPoint
{
    double x = 0;
    double y = 0;
    double z = 0;
    double w = 0;
};

// Matches the renderer's column_major HLSL matrix and unchanged glm upload.
inline MinecraftClipPoint MinecraftProject(const std::array<double, 16>& matrix, MinecraftPoint point)
{
    return { matrix[0] * point.x + matrix[4] * point.y + matrix[8] * point.z + matrix[12],
        matrix[1] * point.x + matrix[5] * point.y + matrix[9] * point.z + matrix[13],
        matrix[2] * point.x + matrix[6] * point.y + matrix[10] * point.z + matrix[14],
        matrix[3] * point.x + matrix[7] * point.y + matrix[11] * point.z + matrix[15] };
}

inline bool MinecraftCameraAnchor(MinecraftPoint camera, MinecraftPoint forward, const std::array<double, 16>& viewProjection,
    MinecraftPoint& feet, double distance = 5, double eyeHeight = 1.6)
{
    if (!std::isfinite(camera.x) || !std::isfinite(camera.y) || !std::isfinite(camera.z) || !std::isfinite(forward.x) ||
        !std::isfinite(forward.y) || !std::isfinite(forward.z) || !std::isfinite(distance) || distance <= 0 || !std::isfinite(eyeHeight) ||
        eyeHeight < 0)
    {
        return false;
    }
    for (double value : viewProjection)
    {
        if (!std::isfinite(value))
        {
            return false;
        }
    }
    const MinecraftPoint positive = { camera.x + forward.x * distance, camera.y + forward.y * distance, camera.z + forward.z * distance };
    const MinecraftPoint negative = { camera.x - forward.x * distance, camera.y - forward.y * distance, camera.z - forward.z * distance };
    const double positiveW = MinecraftProject(viewProjection, positive).w;
    const double negativeW = MinecraftProject(viewProjection, negative).w;
    const bool positiveFront = std::isfinite(positiveW) && positiveW > 0.000001;
    const bool negativeFront = std::isfinite(negativeW) && negativeW > 0.000001;
    if (positiveFront == negativeFront)
    {
        return false; // A mismatched/orthographic camera must not silently pick a side.
    }
    feet = positiveFront ? positive : negative;
    feet.y -= eyeHeight;
    return std::isfinite(feet.x) && std::isfinite(feet.y) && std::isfinite(feet.z);
}

// F4 arms one scene. An actor frame newer than the pre-key frame is required
// before actors or effects become visible. Map/session changes reset the gate.
class MinecraftSceneActivation
{
public:
    void Arm(uint64_t latestTick, bool hasLatestTick)
    {
        m_active = true;
        m_freshFrame = false;
        m_tickFloor = latestTick;
        m_hasTickFloor = hasLatestTick;
    }

    void Reset()
    {
        m_active = false;
        m_freshFrame = false;
        m_hasTickFloor = false;
    }

    bool AllowsSnapshot(uint64_t tick) const
    {
        return m_active && (!m_hasTickFloor || tick > m_tickFloor);
    }

    void CommitSnapshot()
    {
        m_freshFrame = m_active;
    }

    bool IsActive() const
    {
        return m_active;
    }

    bool WaitingForSnapshot() const
    {
        return m_active && !m_freshFrame;
    }

    bool CanPlayEffects() const
    {
        return m_active && m_freshFrame;
    }

private:
    bool m_active = false;
    bool m_freshFrame = false;
    bool m_hasTickFloor = false;
    uint64_t m_tickFloor = 0;
};

struct MinecraftCoordinateMapping
{
    MinecraftPoint minecraftOrigin;
    MinecraftPoint battlefrontOrigin;
    double scale = 1;
    double yawRadians = 0;
    bool mirrorZ = false;

    MinecraftPoint Direction(MinecraftPoint point) const
    {
        if (mirrorZ)
        {
            point.z = -point.z;
        }

        const double sine = std::sin(yawRadians);
        const double cosine = std::cos(yawRadians);
        return { point.x * cosine + point.z * sine, point.y, point.z * cosine - point.x * sine };
    }

    MinecraftPoint Position(MinecraftPoint point) const
    {
        const MinecraftPoint rotated = Direction(
            { (point.x - minecraftOrigin.x) * scale, (point.y - minecraftOrigin.y) * scale, (point.z - minecraftOrigin.z) * scale });
        return { rotated.x + battlefrontOrigin.x, rotated.y + battlefrontOrigin.y, rotated.z + battlefrontOrigin.z };
    }

    MinecraftPoint InverseDirection(MinecraftPoint point) const
    {
        const double sine = std::sin(yawRadians);
        const double cosine = std::cos(yawRadians);
        MinecraftPoint unrotated = { point.x * cosine - point.z * sine, point.y, point.z * cosine + point.x * sine };
        if (mirrorZ) unrotated.z = -unrotated.z;
        return unrotated;
    }

    MinecraftPoint InversePosition(MinecraftPoint point) const
    {
        const MinecraftPoint unrotated = InverseDirection(
            { point.x - battlefrontOrigin.x, point.y - battlefrontOrigin.y, point.z - battlefrontOrigin.z });
        return { minecraftOrigin.x + unrotated.x / scale, minecraftOrigin.y + unrotated.y / scale,
            minecraftOrigin.z + unrotated.z / scale };
    }

    MinecraftPoint Aim(double yawDegrees, double pitchDegrees) const
    {
        constexpr double degrees = 3.14159265358979323846 / 180.0;
        const double yaw = yawDegrees * degrees;
        const double pitch = pitchDegrees * degrees;
        return Direction({ -std::sin(yaw) * std::cos(pitch), -std::sin(pitch), std::cos(yaw) * std::cos(pitch) });
    }
};

// Releasing a control lease must not move already placed blocks. Retain only
// one exact map/world/process/player coordinate space, never scene authority.
class MinecraftCoordinateAnchor
{
public:
    void Remember(uint64_t mapEpoch, const std::string& world, const std::string& session, const std::string& player,
        const MinecraftCoordinateMapping& mapping)
    {
        m_valid = !world.empty() && !session.empty() && !player.empty();
        m_mapEpoch = mapEpoch;
        m_world = world;
        m_session = session;
        m_player = player;
        m_mapping = mapping;
    }

    bool Restore(uint64_t mapEpoch, const std::string& world, const std::string& session, const std::string& player,
        MinecraftCoordinateMapping& mapping) const
    {
        if (!m_valid || mapEpoch != m_mapEpoch || world != m_world || session != m_session || player != m_player)
        {
            return false;
        }
        mapping = m_mapping;
        return true;
    }

    bool MatchesSource(const std::string& world, const std::string& session) const
    {
        return m_valid && world == m_world && session == m_session;
    }

    void Clear()
    {
        m_valid = false;
        m_world.clear();
        m_session.clear();
        m_player.clear();
    }

private:
    bool m_valid = false;
    uint64_t m_mapEpoch = 0;
    std::string m_world, m_session, m_player;
    MinecraftCoordinateMapping m_mapping;
};
} // namespace Kyber
