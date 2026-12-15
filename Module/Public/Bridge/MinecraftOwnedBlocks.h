// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <Bridge/MinecraftCoordinates.h>
#include <Bridge/MinecraftMeshParts.h>
#include <Bridge/SharedMemoryBridge.h>

#include <array>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace Kyber
{
struct MinecraftOwnedCollisionBox
{
    MinecraftPoint minimum, maximum; // Exact native MC block-local VoxelShape boxes, in metres.
};

struct MinecraftOwnedCollisionPlacement
{
    std::array<int32_t, 3> blockPosition{};
    MinecraftPoint centre, halfExtents, right, up, forward;
};

struct MinecraftOwnedBlock
{
    std::array<int32_t, 3> position{};
    std::string blockId;
    uint32_t stateId = 0;
    // The actual Minecraft block model, in block-local metres. Face UVs and
    // independent texture/tint materials are preserved; no cube is invented.
    std::vector<MinecraftMeshPart> parts;
    // Absent collision data remains unknown. Known empty shapes have no body.
    // These boxes are player-context facts, not a BF2 physics registration.
    bool collisionKnown = false;
    std::vector<MinecraftOwnedCollisionBox> collision;
};

struct MinecraftOwnedBlockRenderData
{
    MinecraftPoint position;
    std::vector<MinecraftMeshPart> parts; // Local vertices already in BF2 world axes and units; no actor yaw.
};

enum class MinecraftOwnedBlocksResult
{
    Ignored,
    Pending,
    Committed,
    Reset,
};

// A complete snapshot of the producer's bridge-owned placement collection.
// It has no engine handles and never writes BF2 terrain, collision or raycasts.
// The runtime authorizes BeginScene only after F4 and a fresh local actor frame.
// Packet identity cannot create, change or reactivate an authorized scene.
class MinecraftOwnedBlocks
{
public:
    static constexpr size_t MaxBlocks = 128, MaxBatches = 64, MaxQuads = 2048;
    static constexpr size_t MaxPartsPerBlock = 16, MaxQuadsPerBlock = 128;
    static constexpr double Radius = 32;

    void BeginScene(std::string world, std::string session, std::string scene, std::string owner, MinecraftPoint anchor, uint64_t tickFloor)
    {
        for (const auto* identity : { &world, &session, &scene, &owner })
        {
            if (!ValidIdentity(*identity))
            {
                throw std::runtime_error("Invalid owned-block scene identity");
            }
        }
        for (double coordinate : { anchor.x, anchor.y, anchor.z })
        {
            if (!std::isfinite(coordinate) || std::abs(coordinate) > 30000000)
            {
                throw std::runtime_error("Invalid owned-block scene anchor");
            }
        }
        Clear();
        m_world = std::move(world);
        m_session = std::move(session);
        m_scene = std::move(scene);
        m_owner = std::move(owner);
        m_anchor = anchor;
        m_tickFloor = tickFloor;
        m_active = true;
    }

    void Clear()
    {
        m_active = false;
        m_world.clear();
        m_session.clear();
        m_scene.clear();
        m_owner.clear();
        m_blocks.clear();
        m_pending = {};
        m_hasLatest = m_hasCommitted = m_hasResetBarrier = false;
        m_tickFloor = m_latestTick = m_committedTick = m_resetBarrier = 0;
    }

    MinecraftOwnedBlocksResult ApplyPayload(const std::string& payload)
    {
        if (payload.empty() || payload.size() > SharedMemoryBridge::PayloadBytes)
        {
            throw std::runtime_error("Owned-block packet exceeds transport payload budget");
        }
        return Apply(nlohmann::json::parse(payload));
    }

    MinecraftOwnedBlocksResult Apply(const nlohmann::json& packet)
    {
        if (!m_active)
        {
            return MinecraftOwnedBlocksResult::Ignored;
        }
        if (Integer(packet, "version") != 1)
        {
            throw std::runtime_error("Unsupported owned-block protocol version");
        }
        if (packet.at("world") != m_world || packet.at("session") != m_session || packet.at("scene") != m_scene ||
            packet.at("owner") != m_owner)
        {
            return MinecraftOwnedBlocksResult::Ignored;
        }
        const uint64_t tick = Integer(packet, "tick");
        if (tick < m_tickFloor || (m_hasLatest && tick < m_latestTick) || (m_hasResetBarrier && tick <= m_resetBarrier))
        {
            return MinecraftOwnedBlocksResult::Ignored;
        }
        const auto kind = packet.at("kind").get<std::string>();
        if (kind == "owned_blocks_reset")
        {
            // Keep this scene authorized, but tombstone every earlier/equal
            // snapshot, including still queued batches of a removed frame.
            m_blocks.clear();
            m_pending = {};
            m_hasResetBarrier = m_hasLatest = true;
            m_resetBarrier = m_latestTick = tick;
            return MinecraftOwnedBlocksResult::Reset;
        }
        if (kind != "owned_blocks")
        {
            throw std::runtime_error("Unsupported owned-block frame kind");
        }
        if (m_hasCommitted && tick <= m_committedTick)
        {
            return MinecraftOwnedBlocksResult::Ignored;
        }
        const uint64_t count = Integer(packet, "blocksTotal"), batches = Integer(packet, "batches"), batch = Integer(packet, "batch");
        const auto& entries = packet.at("blocks");
        if (count > MaxBlocks || !batches || batches > MaxBatches || batch >= batches || !entries.is_array() || entries.size() > count ||
            (count == 0 && (batches != 1 || batch != 0 || !entries.empty())) || (count > 0 && (entries.empty() || batches > count)))
        {
            throw std::runtime_error("Invalid bounded owned-block snapshot metadata");
        }
        std::vector<MinecraftOwnedBlock> values;
        size_t quads = 0;
        std::set<std::array<int32_t, 3>> positions;
        for (const auto& entry : entries)
        {
            auto block = ReadBlock(entry, quads);
            if (!positions.insert(block.position).second)
            {
                throw std::runtime_error("Duplicate owned-block coordinate in batch");
            }
            values.push_back(std::move(block));
        }
        if (quads > MaxQuads)
        {
            throw std::runtime_error("Owned-block frame exceeds complete quad budget");
        }

        const bool sameFrame = m_hasLatest && tick == m_latestTick && m_pending.batches != 0;
        if (sameFrame)
        {
            if (m_pending.batches != batches || m_pending.count != count)
            {
                throw std::runtime_error("Mismatched owned-block complete frame metadata");
            }
            const auto duplicate = m_pending.packets.find(batch);
            if (duplicate != m_pending.packets.end())
            {
                if (duplicate->second != entries)
                {
                    throw std::runtime_error("Conflicting owned-block duplicate batch");
                }
                return MinecraftOwnedBlocksResult::Pending;
            }
            if (values.size() > count - m_pending.blocks.size() || quads > MaxQuads - m_pending.quads)
            {
                throw std::runtime_error("Owned-block complete frame exceeds count or quad budget");
            }
            for (const auto& value : values)
            {
                if (m_pending.blocks.count(value.position))
                {
                    throw std::runtime_error("Duplicate owned-block coordinate across batches");
                }
            }
        }
        if (!sameFrame)
        {
            // All incoming fields are validated before changing a pending
            // frame. The previous complete scene survives partial replacement.
            m_pending = {};
            m_pending.batches = batches;
            m_pending.count = count;
            m_latestTick = tick;
            m_hasLatest = true;
        }
        m_pending.packets.emplace(batch, entries);
        m_pending.quads += quads;
        for (auto& value : values)
        {
            m_pending.blocks.emplace(value.position, std::move(value));
        }
        if (m_pending.packets.size() != batches)
        {
            return MinecraftOwnedBlocksResult::Pending;
        }
        if (m_pending.blocks.size() != count)
        {
            throw std::runtime_error("Complete owned-block snapshot count mismatch");
        }
        // Omitted coordinates delete only entries in this owner's bridge
        // collection. There is no BF2 terrain handle or arbitrary delete API.
        m_blocks = std::move(m_pending.blocks);
        m_pending = {};
        m_committedTick = tick;
        m_hasCommitted = true;
        return MinecraftOwnedBlocksResult::Committed;
    }

    const std::map<std::array<int32_t, 3>, MinecraftOwnedBlock>& Blocks() const
    {
        return m_blocks;
    }
    bool IsActive() const
    {
        return m_active;
    }
    uint64_t CommittedTick() const
    {
        return m_committedTick;
    }
    std::vector<MinecraftOwnedBlockRenderData> RenderData(const MinecraftCoordinateMapping& mapping) const
    {
        if (!std::isfinite(mapping.scale) || mapping.scale <= 0 || mapping.scale > 100 || !std::isfinite(mapping.yawRadians))
        {
            throw std::runtime_error("Invalid owned-block coordinate mapping");
        }
        std::vector<MinecraftOwnedBlockRenderData> result;
        for (const auto& entry : m_blocks)
        {
            const auto& block = entry.second;
            MinecraftOwnedBlockRenderData draw;
            draw.position = mapping.Position({ double(block.position[0]), double(block.position[1]), double(block.position[2]) });
            if (!std::isfinite(draw.position.x) || !std::isfinite(draw.position.y) || !std::isfinite(draw.position.z))
            {
                throw std::runtime_error("Invalid mapped owned-block position");
            }
            draw.parts = block.parts;
            for (auto& part : draw.parts)
            {
                for (auto& quad : part.quads)
                {
                    for (size_t vertex = 0; vertex < 4; ++vertex)
                    {
                        const size_t field = vertex * 5;
                        const auto local = mapping.Direction(
                            { quad[field] * mapping.scale, quad[field + 1] * mapping.scale, quad[field + 2] * mapping.scale });
                        quad[field] = static_cast<float>(local.x);
                        quad[field + 1] = static_cast<float>(local.y);
                        quad[field + 2] = static_cast<float>(local.z);
                    }
                }
            }
            result.push_back(std::move(draw));
        }
        return result;
    }

    std::vector<MinecraftOwnedCollisionPlacement> CollisionPlacements(const MinecraftCoordinateMapping& mapping) const
    {
        if (!std::isfinite(mapping.scale) || mapping.scale <= 0 || mapping.scale > 100 || !std::isfinite(mapping.yawRadians))
        {
            throw std::runtime_error("Invalid owned-block collision mapping");
        }
        std::vector<MinecraftOwnedCollisionPlacement> result;
        const double sine = std::sin(mapping.yawRadians), cosine = std::cos(mapping.yawRadians);
        for (const auto& [position, block] : m_blocks)
        {
            if (!block.collisionKnown)
            {
                continue; // Never substitute a visual bounding box for an unknown native shape.
            }
            for (const auto& box : block.collision)
            {
                MinecraftOwnedCollisionPlacement placement;
                placement.blockPosition = position;
                placement.centre = mapping.Position({ position[0] + (box.minimum.x + box.maximum.x) / 2,
                    position[1] + (box.minimum.y + box.maximum.y) / 2, position[2] + (box.minimum.z + box.maximum.z) / 2 });
                placement.halfExtents = { (box.maximum.x - box.minimum.x) * mapping.scale / 2,
                    (box.maximum.y - box.minimum.y) * mapping.scale / 2, (box.maximum.z - box.minimum.z) * mapping.scale / 2 };
                // A reflected box has the same unoriented axes; retain a right-handed
                // rigid transform instead of passing a reflection to the BF2 body.
                placement.right = { cosine, 0, -sine };
                placement.up = { 0, 1, 0 };
                placement.forward = { sine, 0, cosine };
                for (double coordinate : { placement.centre.x, placement.centre.y, placement.centre.z })
                {
                    if (!std::isfinite(coordinate) || std::abs(coordinate) > 3000000000.0)
                    {
                        throw std::runtime_error("Invalid mapped owned-block collision centre");
                    }
                }
                result.push_back(placement);
            }
        }
        return result;
    }

private:
    struct Pending
    {
        size_t batches = 0, count = 0, quads = 0;
        std::map<uint64_t, nlohmann::json> packets;
        std::map<std::array<int32_t, 3>, MinecraftOwnedBlock> blocks;
    };
    static bool ValidIdentity(const std::string& value)
    {
        return !value.empty() && value.size() <= 128 &&
               std::all_of(value.begin(), value.end(), [](unsigned char c) { return c >= 32 && c != 127; });
    }
    static uint64_t Integer(const nlohmann::json& object, const char* key)
    {
        const auto& value = object.at(key);
        if (!value.is_number_integer() || (!value.is_number_unsigned() && value.get<int64_t>() < 0))
        {
            throw std::runtime_error(std::string("Expected bounded unsigned integer: ") + key);
        }
        return value.get<uint64_t>();
    }
    static double Number(const nlohmann::json& value, double maximum)
    {
        if (!value.is_number())
        {
            throw std::runtime_error("Owned-block values must be finite numbers");
        }
        const double number = value.get<double>();
        if (!std::isfinite(number) || std::abs(number) > maximum)
        {
            throw std::runtime_error("Owned-block value exceeds finite bounds");
        }
        return number;
    }
    MinecraftOwnedBlock ReadBlock(const nlohmann::json& entry, size_t& totalQuads) const
    {
        if (entry.at("owner") != m_owner)
        {
            throw std::runtime_error("Owned-block entry belongs to a different owner");
        }
        MinecraftOwnedBlock block;
        for (size_t axis = 0; axis < 3; ++axis)
        {
            const auto& value = entry.at(axis == 0 ? "x" : axis == 1 ? "y" : "z");
            if (!value.is_number_integer())
            {
                throw std::runtime_error("Owned-block coordinates must be integral");
            }
            block.position[axis] = static_cast<int32_t>(Number(value, 30000000));
        }
        const double dx = block.position[0] - m_anchor.x, dy = block.position[1] - m_anchor.y, dz = block.position[2] - m_anchor.z;
        if (dx * dx + dy * dy + dz * dz > Radius * Radius)
        {
            throw std::runtime_error("Owned-block coordinate outside the scene volume");
        }
        block.blockId = entry.at("id").get<std::string>();
        const auto colon = block.blockId.find(':');
        if (block.blockId.size() > 256 || colon == std::string::npos || colon == 0 || colon + 1 == block.blockId.size() ||
            block.blockId.find(':', colon + 1) != std::string::npos ||
            !std::all_of(block.blockId.begin(), block.blockId.end(), [](unsigned char c) {
                return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == ':' || c == '_' || c == '-' || c == '.' || c == '/';
            }))
        {
            throw std::runtime_error("Invalid namespaced owned-block identifier");
        }
        const uint64_t state = Integer(entry, "stateId");
        if (state > uint64_t(INT32_MAX))
        {
            throw std::runtime_error("Owned-block state identifier exceeds registry bounds");
        }
        block.stateId = static_cast<uint32_t>(state);
        if (entry.contains("collision"))
        {
            const auto& collision = entry.at("collision");
            if (!collision.is_object() || Integer(collision, "version") != 1 || collision.at("contextOwner") != m_owner)
            {
                throw std::runtime_error("Invalid native collision context owner or version");
            }
            const auto& boxes = collision.at("boxes");
            if (!boxes.is_array() || boxes.size() > 32)
            {
                throw std::runtime_error("Native collision shape exceeds bounded box budget");
            }
            for (const auto& bounds : boxes)
            {
                if (!bounds.is_array() || bounds.size() != 6)
                {
                    throw std::runtime_error("Native collision box requires six coordinates");
                }
                MinecraftOwnedCollisionBox box{ { Number(bounds[0], 8), Number(bounds[1], 8), Number(bounds[2], 8) },
                    { Number(bounds[3], 8), Number(bounds[4], 8), Number(bounds[5], 8) } };
                if (box.minimum.x >= box.maximum.x || box.minimum.y >= box.maximum.y || box.minimum.z >= box.maximum.z)
                {
                    throw std::runtime_error("Native collision box must have positive volume");
                }
                block.collision.push_back(box);
            }
            block.collisionKnown = true;
        }
        const auto& parts = entry.at("parts");
        if (!parts.is_array() || parts.empty() || parts.size() > MaxPartsPerBlock)
        {
            throw std::runtime_error("Owned-block material budget exceeded");
        }
        size_t blockQuads = 0;
        for (const auto& material : parts)
        {
            MinecraftMeshPart part;
            part.textureFile = material.at("textureFile").get<std::string>();
            if (part.textureFile.empty() || !MinecraftMeshPartsAssembler::ValidTexturePath(part.textureFile))
            {
                throw std::runtime_error("Owned-block material requires a confined PNG texture");
            }
            const auto& color = material.at("color");
            if (!color.is_array() || color.size() != 4)
            {
                throw std::runtime_error("Owned-block material requires four tint channels");
            }
            for (size_t channel = 0; channel < 4; ++channel)
            {
                const double tint = Number(color[channel], 1);
                if (tint < 0)
                {
                    throw std::runtime_error("Owned-block tint outside zero and one");
                }
                part.color[channel] = static_cast<float>(tint);
            }
            const auto& quads = material.at("quads");
            if (!quads.is_array() || quads.empty() || quads.size() > MaxQuadsPerBlock - blockQuads)
            {
                throw std::runtime_error("Owned-block model exceeds complete quad budget");
            }
            for (const auto& vertices : quads)
            {
                if (!vertices.is_array() || vertices.size() != 20)
                {
                    throw std::runtime_error("Owned-block quad requires four x/y/z/u/v vertices");
                }
                MinecraftMeshQuad quad;
                for (size_t field = 0; field < quad.size(); ++field)
                {
                    quad[field] = static_cast<float>(Number(vertices[field], 8));
                }
                part.quads.push_back(quad);
            }
            blockQuads += part.quads.size();
            block.parts.push_back(std::move(part));
        }
        totalQuads += blockQuads;
        if (totalQuads > MaxQuads)
        {
            throw std::runtime_error("Owned-block complete frame exceeds quad budget");
        }
        return block;
    }
    bool m_active = false, m_hasLatest = false, m_hasCommitted = false, m_hasResetBarrier = false;
    std::string m_world, m_session, m_scene, m_owner;
    MinecraftPoint m_anchor;
    uint64_t m_tickFloor = 0, m_latestTick = 0, m_committedTick = 0, m_resetBarrier = 0;
    Pending m_pending;
    std::map<std::array<int32_t, 3>, MinecraftOwnedBlock> m_blocks;
};
} // namespace Kyber
