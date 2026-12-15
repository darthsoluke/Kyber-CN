// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <nlohmann/json.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace Kyber
{
using MinecraftMeshQuad = std::array<float, 20>;
struct MinecraftMeshPart
{
    std::vector<MinecraftMeshQuad> quads;
    std::string textureFile;
    std::array<float, 4> color{ 1, 1, 1, 1 };
};
struct MinecraftMeshFrame
{
    uint64_t tick = 0;
    double bodyYaw = 0; // Minecraft degrees; runtime maps the common body basis once.
    std::vector<MinecraftMeshPart> parts;
};

inline std::vector<MinecraftMeshPart> MinecraftMapMeshParts(const std::vector<MinecraftMeshPart>& parts, double scale, bool mirrorZ)
{
    if (!std::isfinite(scale) || scale <= 0 || scale > 100)
        throw std::runtime_error("Invalid mesh world scale");
    auto output = parts;
    for (auto& part : output)
        for (auto& quad : part.quads)
            for (size_t field = 0; field < quad.size(); ++field)
            {
                if (field % 5 < 3)
                    quad[field] = static_cast<float>(quad[field] * scale);
                // The world Z reflection reverses handedness. Reflect local X
                // after runtime maps the shared body heading, for every part.
                if (field % 5 == 0 && mirrorZ)
                    quad[field] = -quad[field];
            }
    return output;
}

// Pure bounded assembly. World/session and actor membership are checked by the
// runtime before Apply. Clear/Retain remove both partial and committed frames.
// One tick floor is shared by legacy mesh and mesh_parts, including partials.
class MinecraftMeshPartsAssembler
{
public:
    static constexpr size_t MaxParts = 32, MaxMessages = 64, MaxQuads = 2048;

    bool Apply(const nlohmann::json& packet)
    {
        const auto kind = packet.at("kind").get<std::string>();
        const bool multipart = kind == "mesh_parts";
        if (!multipart && kind != "mesh")
            throw std::runtime_error("Unsupported mesh frame kind");
        const auto id = packet.at("actor").get<std::string>();
        if (id.empty() || id.size() > 128 || id.find('\0') != std::string::npos)
            throw std::runtime_error("Invalid mesh actor identity");
        const uint64_t tick = Integer(packet, "tick");
        if (m_hasTickFloor && tick < m_tickFloor)
            return false;
        auto found = m_actors.find(id);
        if (found != m_actors.end() && found->second.seen &&
            (tick < found->second.latestTick || (found->second.hasFrame && tick <= found->second.frame.tick)))
            return false;

        const uint64_t parts = multipart ? Integer(packet, "parts") : 1;
        const uint64_t part = multipart ? Integer(packet, "part") : 0;
        const uint64_t batches = Integer(packet, "batches"), batch = Integer(packet, "batch");
        if (!parts || parts > MaxParts || part >= parts || !batches || batches > 32 || batch >= batches)
            throw std::runtime_error("Invalid bounded mesh frame metadata");
        const double yaw = packet.contains("bodyYaw") ? Finite(packet.at("bodyYaw"), 30000000) : 0;
        if (multipart && !packet.contains("bodyYaw"))
            throw std::runtime_error("Mesh parts require a common bodyYaw");
        const std::string texture = packet.value("textureFile", std::string());
        if (!ValidTexturePath(texture) || (multipart && texture.empty()))
            throw std::runtime_error("Invalid confined mesh texture path");
        std::array<float, 4> color{ 1, 1, 1, 1 };
        if (multipart)
        {
            const auto& tint = packet.at("color");
            if (!tint.is_array() || tint.size() != color.size())
                throw std::runtime_error("Mesh part color requires four channels");
            for (size_t i = 0; i < color.size(); ++i)
            {
                const double channel = Finite(tint[i], 1);
                if (channel < 0)
                    throw std::runtime_error("Mesh color must remain within zero and one");
                color[i] = static_cast<float>(channel);
            }
        }
        const auto& quads = packet.at("quads");
        if (!quads.is_array() || quads.size() > MaxQuads)
            throw std::runtime_error("Mesh quad budget exceeded");
        std::vector<MinecraftMeshQuad> values;
        values.reserve(quads.size());
        for (const auto& quad : quads)
        {
            if (!quad.is_array() || quad.size() != 20)
                throw std::runtime_error("A quad requires four x/y/z/u/v vertices");
            MinecraftMeshQuad value;
            for (size_t i = 0; i < value.size(); ++i)
                value[i] = static_cast<float>(Finite(quad[i], i % 5 < 3 ? 32 : 8));
            values.push_back(value);
        }
        if (found == m_actors.end())
        {
            if (m_actors.size() >= 128)
                throw std::runtime_error("Mesh actor budget exceeded");
            found = m_actors.emplace(id, Actor{}).first;
        }
        Actor& actor = found->second;
        if (!actor.seen || tick > actor.latestTick)
        {
            // Start only after every field is validated. Preserve the previous
            // displayed frame until this whole replacement is complete.
            actor.pending = {};
            actor.pending.parts.resize(parts);
            actor.pending.multipart = multipart;
            actor.pending.yaw = yaw;
            actor.latestTick = tick;
            actor.seen = true;
        }
        Pending& pending = actor.pending;
        if (pending.parts.size() != parts || pending.multipart != multipart || pending.yaw != yaw)
            throw std::runtime_error("Mismatched common mesh frame metadata");
        Part& target = pending.parts[part];
        if (target.count && (target.count != batches || target.texture != texture || target.color != color))
            throw std::runtime_error("Mismatched material part metadata");
        auto duplicate = target.batches.find(batch);
        if (duplicate != target.batches.end())
        {
            if (duplicate->second != values)
                throw std::runtime_error("Conflicting duplicate mesh batch");
            return false; // Exact duplicates never consume another message/quad allowance.
        }
        const size_t declared = pending.declaredMessages + (target.count ? 0 : batches);
        const size_t announced = pending.announcedParts + (target.count ? 0 : 1);
        if (declared + (parts - announced) > MaxMessages || pending.messages + 1 > MaxMessages || values.size() > MaxQuads - pending.quads)
            throw std::runtime_error("Complete mesh frame exceeds its resource budget");
        if (!target.count)
        {
            target.count = batches;
            target.texture = texture;
            target.color = color;
            pending.declaredMessages = declared;
            pending.announcedParts = announced;
        }
        pending.quads += values.size();
        ++pending.messages;
        target.batches.emplace(batch, std::move(values));
        if (pending.announcedParts != parts || pending.messages != pending.declaredMessages)
            return false;
        MinecraftMeshFrame complete;
        complete.tick = tick;
        complete.bodyYaw = yaw;
        complete.parts.reserve(parts);
        for (const auto& material : pending.parts)
        {
            if (material.batches.size() != material.count)
                return false;
            MinecraftMeshPart output;
            output.textureFile = material.texture;
            output.color = material.color;
            for (const auto& entry : material.batches)
                output.quads.insert(output.quads.end(), entry.second.begin(), entry.second.end());
            complete.parts.push_back(std::move(output));
        }
        actor.frame = std::move(complete);
        actor.hasFrame = true;
        actor.pending = {};
        return true;
    }

    const MinecraftMeshFrame* Find(const std::string& id) const
    {
        const auto found = m_actors.find(id);
        return found == m_actors.end() || !found->second.hasFrame ? nullptr : &found->second.frame;
    }
    void Clear()
    {
        m_actors.clear();
        m_hasTickFloor = false;
        m_tickFloor = 0;
    }
    void SetTickFloor(uint64_t tick)
    {
        if (m_hasTickFloor && tick <= m_tickFloor)
            return;
        m_hasTickFloor = true;
        m_tickFloor = tick;
        for (auto i = m_actors.begin(); i != m_actors.end();)
        {
            if (i->second.latestTick < tick)
                i = m_actors.erase(i);
            else
            {
                if (i->second.hasFrame && i->second.frame.tick < tick)
                {
                    i->second.frame = {};
                    i->second.hasFrame = false;
                }
                ++i;
            }
        }
    }
    void Retain(const std::set<std::string>& ids)
    {
        for (auto i = m_actors.begin(); i != m_actors.end();)
            if (!ids.count(i->first))
                i = m_actors.erase(i);
            else
                ++i;
    }
    static bool ValidTexturePath(const std::string& path)
    {
        if (path.empty())
            return true; // Legacy packets may omit a skin; renderer skips that texture.
        if (path.size() > 256 || path.front() == '/' || path.front() == '\\' || path.find(':') != std::string::npos || path.size() < 4 ||
            path.substr(path.size() - 4) != ".png")
            return false;
        size_t begin = 0;
        for (size_t i = 0; i <= path.size(); ++i)
        {
            if (i < path.size() && static_cast<unsigned char>(path[i]) < 32)
                return false;
            if (i == path.size() || path[i] == '/' || path[i] == '\\')
            {
                if (path.substr(begin, i - begin) == "..")
                    return false;
                begin = i + 1;
            }
        }
        return true;
    }

private:
    struct Part
    {
        size_t count = 0;
        std::string texture;
        std::array<float, 4> color{};
        std::map<size_t, std::vector<MinecraftMeshQuad>> batches;
    };
    struct Pending
    {
        bool multipart = false;
        double yaw = 0;
        size_t declaredMessages = 0, announcedParts = 0, messages = 0, quads = 0;
        std::vector<Part> parts;
    };
    struct Actor
    {
        bool seen = false, hasFrame = false;
        uint64_t latestTick = 0;
        Pending pending;
        MinecraftMeshFrame frame;
    };
    static uint64_t Integer(const nlohmann::json& object, const char* key)
    {
        const auto& value = object.at(key);
        if (!value.is_number_integer() || (!value.is_number_unsigned() && value.get<int64_t>() < 0))
            throw std::runtime_error(std::string("Expected unsigned integer: ") + key);
        return value.get<uint64_t>();
    }
    static double Finite(const nlohmann::json& value, double maximum)
    {
        if (!value.is_number())
            throw std::runtime_error("Mesh values must be finite numbers");
        const double result = value.get<double>();
        if (!std::isfinite(result) || std::abs(result) > maximum)
            throw std::runtime_error("Mesh value exceeds its finite bounds");
        return result;
    }
    std::map<std::string, Actor> m_actors;
    bool m_hasTickFloor = false;
    uint64_t m_tickFloor = 0;
};
} // namespace Kyber
