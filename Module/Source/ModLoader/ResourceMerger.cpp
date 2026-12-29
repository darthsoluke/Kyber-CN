// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include <Base/Pch.h>

#include <Core/Program.h>
#include <ModLoader/ResourceMerger.h>
#include <ModLoader/BundleMerger.h>

#include <ByteBuffer/ByteBuffer.hpp>

#include <EASTL/sort.h>
#include <cstdint>
#include <cstring>
#include <memory>
#include <unordered_map>

namespace Kyber
{
enum ResourceType
{
    ResourceType_MeshSet = 0x49B156D4,
    ResourceType_AssetBank = 0x51A3C853,
    ResourceType_ShaderBlockDepot = 0xD8F5DAAF,
};

class ResourceLoader
{
public:
    virtual ~ResourceLoader() = 0;
    virtual void* getTypes(uint32_t& count) const = 0;
};

TL_DECLARE_FUNC(0x1454B6B10, ResourceLoader*, ResourceManager_getLoader, uint32_t nameHash, void* flags, uint32_t* rangeCountPerResource);

void ResourceManagerAddLoaderHk(ResourceLoader* loader)
{
    static const auto trampoline = HookManager::Call(ResourceManagerAddLoaderHk);
    KYBER_LOG(Trace, "ResourceManager::addLoader(" << std::hex << loader << ")");
    trampoline(loader);
}

struct TurboBulkData2
{
    void* arena;
    unsigned int resourceTypeHash;
    unsigned int count;
    const unsigned int* originalFileSizes;
    void* headers;
    const char** debugNames;
    void** reloadTargets;
};

uint64_t ShaderBlockDepotLoaderPrepareTurboBulkHk(void* inst, void* data, void* range, uint64_t rangeCount)
{
    // 147C949A0
    return 0;
}

class ShaderBlockResourceMeta
{
public:
    uint32_t N000012C9;       // 0x0000
    uint32_t fullSize;        // 0x0004
    uint32_t relocTableCount; // 0x0008
    uint32_t sbResourceCount; // 0x000C
};

struct TurboBulkData
{
    uint32_t compartment;
    MemoryArena* arena;
    MemoryArena* fixupArena;
};

struct TurboLoadData
{
    void* unk1;
    ShaderBlockResourceMeta* meta;
    const char* name;
};

struct TurboLoadRange2
{
    uint8_t* dstEa;
    char gap8[4];
    uint32_t fileOffset;
    uint32_t eaSize;
    char gap14[20];
    void* dstEa2;
    char gap30[4];
    uint32_t fileOffset2;
    uint32_t eaSize2;
};

static void WritePadding(bb::ByteBuffer& buffer, uint32_t alignment)
{
    while (buffer.getWritePos() % alignment != 0)
    {
        buffer.put((uint8_t)0x00);
    }
}

static void ReadPadding(bb::ByteBuffer& buffer, uint32_t alignment)
{
    while (buffer.getReadPos() % alignment != 0)
    {
        buffer.setReadPos(buffer.getReadPos() + 1);
    }
}

using RelocTable = eastl::vector<uint32_t>;
using ShaderBlockEntryList = eastl::vector<class ShaderBlockResource*>;

class ShaderBlockResource
{
public:
    virtual ~ShaderBlockResource() = default;

    virtual void Read(bb::ByteBuffer& buffer, ShaderBlockEntryList* entries)
    {
        m_hash = buffer.getLong();
    }

    virtual void Write(bb::ByteBuffer& buffer, RelocTable& table, uint64_t& startOffset)
    {
        startOffset = buffer.getWritePos();
        buffer.putLong(m_hash);
        table.push_back(buffer.getWritePos());
    }

    uint32_t m_index = 0;
    uint64_t m_hash = 0;
};

class ShaderStaticParamDbBlock : public ShaderBlockResource
{
public:
    virtual ~ShaderStaticParamDbBlock() = default;

    virtual void Read(bb::ByteBuffer& buffer, ShaderBlockEntryList* entries) override
    {
        ShaderBlockResource::Read(buffer, entries);

        uint64_t offset = buffer.getLong();
        uint64_t size = buffer.getLong();

        buffer.setReadPos(offset);

        if (offset > buffer.size() || size > (buffer.size() - offset) / sizeof(uint32_t))
        {
            m_indices.push_back(UINT32_MAX);
            return;
        }
        for (uint64_t i = 0; i < size; ++i) m_indices.push_back(buffer.getInt());
    }

    // Resolve after replacements and removal of live-edit blocks, not while parsing.
    bool Remap(const ShaderBlockEntryList& entries)
    {
        for (auto& index : m_indices)
        {
            if (index >= entries.size() || !entries[index]) return false;
            index = entries[index]->m_index;
        }
        return true;
    }

    virtual void Write(bb::ByteBuffer& buffer, RelocTable& table, uint64_t& startOffset) override
    {
        uint64_t offset = buffer.getWritePos();

        for (uint32_t index : m_indices) buffer.putInt(index);

        WritePadding(buffer, 0x08);

        ShaderBlockResource::Write(buffer, table, startOffset);

        buffer.putLong(offset);
        buffer.putLong(m_indices.size());
    }

private:
    eastl::vector<uint32_t> m_indices;
};

class ShaderBlockEntry : public ShaderStaticParamDbBlock
{
public:
};

class ParameterEntry
{
public:
    ParameterEntry(bb::ByteBuffer& buffer)
    {
        m_parameterHash = buffer.getLong();
        m_typeHash = buffer.getInt();
        m_used = buffer.getShort();
        m_nameHash = (uint32_t)((uint32_t)buffer.getShort() << 16 | (((m_parameterHash >> 48) & 0xFFFF)));

        int32_t size = buffer.getInt();
        if (m_typeHash == 0xad0abfd3) // ITexture
        {
            size = 16;
        }

        m_value.resize(size);
        buffer.getBytes(m_value.data(), size);
    }

    void Write(bb::ByteBuffer& buffer)
    {
        buffer.putLong(m_parameterHash);
        buffer.putInt(m_typeHash);
        buffer.putShort(m_used);
        buffer.putShort((uint16_t)(m_nameHash >> 16));
        buffer.putInt((m_typeHash == 0xad0abfd3) ? 1 : m_value.size());
        buffer.putBytes(m_value.data(), m_value.size());
    }

private:
    uint32_t m_nameHash;
    uint32_t m_typeHash;
    uint16_t m_used;
    std::vector<uint8_t> m_value;
    uint64_t m_parameterHash;
};

class ShaderPersistentParamDbBlock : public ShaderBlockResource
{
public:
    virtual void Read(bb::ByteBuffer& buffer, ShaderBlockEntryList* entries) override
    {
        ShaderBlockResource::Read(buffer, entries);

        uint64_t offset = buffer.getLong();
        uint64_t size = buffer.getLong();

        buffer.setReadPos(offset);
        int32_t count = buffer.getInt();

        for (uint32_t i = 0; i < count; i++)
        {
            m_parameters.emplace_back(buffer);
        }
    }

    virtual void Write(bb::ByteBuffer& buffer, RelocTable& table, uint64_t& startOffset) override
    {
        uint64_t offset = buffer.getWritePos();

        buffer.putInt(m_parameters.size());
        for (auto& parameter : m_parameters)
        {
            parameter.Write(buffer);
        }

        uint64_t size = (buffer.getWritePos() - offset);
        WritePadding(buffer, 0x8);

        ShaderBlockResource::Write(buffer, table, startOffset);

        buffer.putLong(offset);
        buffer.putLong(size);
    }

private:
    std::vector<ParameterEntry> m_parameters;
};

class MeshParamDbBlock : public ShaderBlockResource
{
public:
    virtual void Read(bb::ByteBuffer& buffer, ShaderBlockEntryList* entries) override
    {
        ShaderBlockResource::Read(buffer, entries);

        uint64_t offset = buffer.getLong();
        uint64_t size = buffer.getInt();
        m_lodIndex = buffer.getInt();
        buffer.getBytes(m_guid.data, 16);

        buffer.setReadPos(offset);

        int32_t count = buffer.getInt();
        for (uint32_t i = 0; i < count; i++)
        {
            m_parameters.emplace_back(buffer);
        }
    }

    virtual void Write(bb::ByteBuffer& buffer, RelocTable& table, uint64_t& startOffset) override
    {
        uint64_t offset = buffer.getWritePos();

        buffer.putInt(m_parameters.size());
        for (auto& parameter : m_parameters)
        {
            parameter.Write(buffer);
        }

        uint64_t size = (buffer.getWritePos() - offset);
        WritePadding(buffer, 0x08);

        ShaderBlockResource::Write(buffer, table, startOffset);

        buffer.putLong(offset);
        buffer.putInt(size);
        buffer.putInt(m_lodIndex);
        buffer.putBytes(m_guid.data, 16);
    }

private:
    Guid m_guid;
    int32_t m_lodIndex;
    std::vector<ParameterEntry> m_parameters;
};

class ShaderBlockMeshVariationEntry : public ShaderBlockResource
{
public:
    virtual void Read(bb::ByteBuffer& buffer, ShaderBlockEntryList* entries) override
    {
        ShaderBlockResource::Read(buffer, entries);

        uint64_t offset = buffer.getLong();
        uint64_t count = buffer.getLong();

        buffer.setReadPos(offset);

        for (uint32_t i = 0; i < count; i++)
        {
            Guid guid;
            buffer.getBytes(guid.data, 16);
            m_rvmShaderRefGuids.push_back(guid);

            m_rvmShaderRefInts.push_back(buffer.getInt());
        }
    }

    virtual void Write(bb::ByteBuffer& buffer, RelocTable& table, uint64_t& startOffset) override
    {
        uint64_t offset = buffer.getWritePos();

        for (uint32_t i = 0; i < m_rvmShaderRefGuids.size(); i++)
        {
            buffer.putBytes(m_rvmShaderRefGuids[i].data, 16);
            buffer.putInt(m_rvmShaderRefInts[i]);
        }

        WritePadding(buffer, 0x8);

        ShaderBlockResource::Write(buffer, table, startOffset);

        buffer.putLong(offset);
        buffer.putLong(m_rvmShaderRefGuids.size());
    }

private:
    eastl::vector<Guid> m_rvmShaderRefGuids;
    eastl::vector<int32_t> m_rvmShaderRefInts;
};

class ModifiedShaderBlockDepot
{
public:
    ModifiedShaderBlockDepot(eastl::string resName)
        : m_resName(resName)
    {}

    void Load(bb::ByteBuffer& buf)
    {
        const int count = buf.getInt();
        if (count <= 0 || buf.size() < 16 || static_cast<uint32_t>(count) > (buf.size() - 16) / 16) return;
        for (int i = 0; i < count; ++i)
        {
            buf.setReadPos(16 + 16 * i);
            const uint64_t offset = buf.getLong();
            const uint64_t type = buf.getLong();
            if (type == 5) continue;
            if (buf.size() < 24 || offset > buf.size() - 24) return;
            std::unique_ptr<ShaderBlockResource> resource;
            switch (type)
            {
            case 0: resource = std::make_unique<ShaderBlockEntry>(); break;
            case 1: resource = std::make_unique<ShaderPersistentParamDbBlock>(); break;
            case 2: resource = std::make_unique<ShaderStaticParamDbBlock>(); break;
            case 3: resource = std::make_unique<MeshParamDbBlock>(); break;
            case 4: resource = std::make_unique<ShaderBlockMeshVariationEntry>(); break;
            default:
                KYBER_LOG(Warning, "[ModLoader] Unsupported shader modification type " << type);
                continue;
            }

            buf.setReadPos(static_cast<uint32_t>(offset));
            resource->Read(buf, nullptr);
            const auto hash = resource->m_hash;
            m_resources[hash] = std::move(resource);
        }
    }

    bool HasResources() const { return !m_resources.empty(); }

    std::unique_ptr<ShaderBlockResource> Take(uint64_t hash)
    {
        auto it = m_resources.find(hash);
        if (it == m_resources.end()) return nullptr;
        return std::move(it->second);
    }

    void Collect()
    {
        // The highest priority mod is stored first and must win on duplicate hashes.
        for (auto it = g_modLoader->m_modResources.rbegin(); it != g_modLoader->m_modResources.rend(); ++it)
        {
            const auto& resource = *it;
            if (resource.type != FrostyResourceType_Res || resource.name != m_resName)
            {
                continue;
            }

            if (resource.handlerHash == 0 || !resource.data.buffer || !resource.data.size) continue;
            auto* start = static_cast<const uint8_t*>(resource.data.buffer);
            auto* end = static_cast<const uint8_t*>(std::memchr(start, 0, resource.data.size));
            if (!end) continue;
            const auto prefix = end + 1 - start;
            bb::ByteBuffer changes(const_cast<uint8_t*>(end + 1), resource.data.size - prefix);
            Load(changes);
        }
    }

private:
    eastl::string m_resName;

    std::unordered_map<uint64_t, std::unique_ptr<ShaderBlockResource>> m_resources;
};

void* ShaderBlockDepotLoaderFixupTurboBulkHk(void* inst, TurboBulkData* bulk, TurboLoadData* data, TurboLoadRange2* ranges)
{
    static const auto trampoline = HookManager::Call(ShaderBlockDepotLoaderFixupTurboBulkHk);
    // KYBER_LOG(Trace, "ShaderBlockDepotLoader::fixupTurboBulk(" << data->name << ", " << data->meta->sbResourceCount << ", " << ranges->eaSize
    //                                                           << ", " << ranges->eaSize2 << ", " << data->meta->fullSize << ", " << std::hex
    //                                                           << data << ", " << ranges << ")");

    bb::ByteBuffer buffer(ranges->dstEa, ranges->eaSize);

    ModifiedShaderBlockDepot depot(data->name);
    depot.Collect();

    if (!depot.HasResources())
    {
        return trampoline(inst, bulk, data, ranges);
    }

    eastl::vector<uint64_t> offsets;
    eastl::vector<ShaderBlockResource*> resources;
    std::vector<std::unique_ptr<ShaderBlockResource>> owned;
    if (data->meta->sbResourceCount > ranges->eaSize / 16) return trampoline(inst, bulk, data, ranges);
    owned.reserve(data->meta->sbResourceCount);

    for (uint32_t i = 0; i < data->meta->sbResourceCount; i++)
    {
        uint64_t offset = buffer.getLong();
        uint64_t type = buffer.getLong();

        ShaderBlockResource* resource = nullptr;
        switch (type)
        {
        case 0:
            resource = new ShaderBlockEntry();
            break;
        case 1:
            resource = new ShaderPersistentParamDbBlock();
            break;
        case 2:
            resource = new ShaderStaticParamDbBlock();
            break;
        case 3:
            resource = new MeshParamDbBlock();
            break;
        case 4:
            resource = new ShaderBlockMeshVariationEntry();
            break;
        case 5:
            KYBER_LOG(Debug, "[ModLoader] Skipped live edit resource in " << data->name << " at " << i << " "
                << std::hex << HIWORD(data->meta->N000012C9) << " "
                << std::hex << LOWORD(data->meta->N000012C9)
            );

            offsets.push_back(UINT64_MAX);
            resources.push_back(nullptr);
            continue; // some type of live edit debug resource that is not needed, we can skip it
        default:
            KYBER_LOG(Error, "[ModLoader] ShaderBlockDepot " << data->name << " has unknown resource type " << type << ", loading it unmodified");
            return trampoline(inst, bulk, data, ranges);
        }

        owned.emplace_back(resource);
        if (offset > ranges->eaSize || ranges->eaSize - offset < 24) return trampoline(inst, bulk, data, ranges);
        offsets.push_back(offset);
        resources.push_back(resource);
    }

    uint32_t runningSkipCount = 0;
    for (uint64_t i = 0; i < offsets.size(); ++i)
    {
        if (resources[i] == nullptr)
        {
            runningSkipCount++;
            continue;
        }

        buffer.setReadPos(offsets[i]);
        resources[i]->Read(buffer, &resources);

        if (auto replacement = depot.Take(resources[i]->m_hash))
        {
            owned[i - runningSkipCount] = std::move(replacement);
            resources[i] = owned[i - runningSkipCount].get();
        }

        resources[i]->m_index = i - runningSkipCount;
    }

    eastl::vector<ShaderBlockResource*> rebuiltResources;
    rebuiltResources.reserve(resources.size() - runningSkipCount);

    for (ShaderBlockResource* resource : resources)
    {
        if (resource != nullptr)
        {
            auto* block = dynamic_cast<ShaderStaticParamDbBlock*>(resource);
            if (block && !block->Remap(resources))
            {
                KYBER_LOG(Warning, "[ModLoader] Invalid shader block reference in " << data->name);
                return trampoline(inst, bulk, data, ranges);
            }
            rebuiltResources.push_back(resource);
        }
    }

    bb::ByteBuffer writeBuffer;

    for (int i = 0; i < rebuiltResources.size(); i++)
    {
        writeBuffer.putLong(0);
        writeBuffer.putLong(0);
    }

    eastl::vector<uint64_t> writeOffsets;
    RelocTable relocTable;

    writeOffsets.reserve(rebuiltResources.size());
    relocTable.reserve(rebuiltResources.size());

    for (int i = 0; i < rebuiltResources.size(); ++i)
    {
        uint32_t offset = writeBuffer.getWritePos();

        uint64_t startOffset = 0;
        rebuiltResources[i]->Write(writeBuffer, relocTable, startOffset);
        writeOffsets.push_back(startOffset);

        relocTable.push_back(i * 0x10);
    }

    WritePadding(writeBuffer, 0x10);

    uint32_t fullSize = writeBuffer.getWritePos();

    writeBuffer.setWritePos(0);
    for (int i = 0; i < rebuiltResources.size(); i++)
    {
        writeBuffer.putLong(writeOffsets[i]);

        ShaderBlockResource* resource = rebuiltResources[i];
        if (dynamic_cast<ShaderBlockEntry*>(resource) != nullptr)
        {
            writeBuffer.putLong(0);
        }
        else if (dynamic_cast<ShaderPersistentParamDbBlock*>(resource) != nullptr)
        {
            writeBuffer.putLong(1);
        }
        else if (dynamic_cast<ShaderStaticParamDbBlock*>(resource) != nullptr)
        {
            writeBuffer.putLong(2);
        }
        else if (dynamic_cast<MeshParamDbBlock*>(resource) != nullptr)
        {
            writeBuffer.putLong(3);
        }
        else if (dynamic_cast<ShaderBlockMeshVariationEntry*>(resource) != nullptr)
        {
            writeBuffer.putLong(4);
        }
        else
        {
            KYBER_LOG(Error, "Unknown resource type " << typeid(resource).name());
        }
    }

    data->meta->fullSize = fullSize;
    data->meta->relocTableCount = relocTable.size() * 4;
    data->meta->sbResourceCount = rebuiltResources.size();

    bb::ByteBuffer relocBuffer;
    for (uint32_t offset : relocTable)
    {
        relocBuffer.putInt(offset);
    }

    // if (ranges->eaSize != fullSize)
    // {
    //     KYBER_LOG(Error, "Mismatched sizes: " << fullSize << " " << ranges->eaSize);
    //     mismatch = true;
    // }

    // if (memcmp(ranges->dstEa, writeBuffer.getBuf().data(), fullSize) != 0)
    // {
    //     KYBER_LOG(Debug, "SBD mismatch! Probably because it was edited");
    //     mismatch = true;
    // }

    void* bufferFb = bulk->arena->alloc(fullSize);
    memcpy(bufferFb, writeBuffer.getBuf().data(), fullSize);

    ranges->dstEa = (uint8_t*)bufferFb;
    ranges->eaSize = fullSize;

    uint32_t relocSize = relocBuffer.getWritePos();
    void* relocBufferFb = bulk->fixupArena->alloc(relocSize);
    memcpy(relocBufferFb, relocBuffer.getBuf().data(), relocSize);

    // if (memcmp(ranges->dstEa2, relocBufferFb, relocSize) != 0)
    // {
    //     KYBER_LOG(Error, "Reloc mismatch!");
    //     mismatch = true;
    // }

    bulk->fixupArena->free(ranges->dstEa2);
    // if (relocSize != ranges->eaSize2)
    // {
    //     KYBER_LOG(Error, "Mismatched sizes " << relocSize << " " << ranges->eaSize2);
    //     mismatch = true;
    // }

    ranges->dstEa2 = (uint8_t*)relocBufferFb;
    ranges->eaSize2 = relocSize;
    return trampoline(inst, bulk, data, ranges);
}

ResourceMerger::ResourceMerger()
{
    // clang-format off
    HookTemplate hookOffsets[] = {
        { HOOK_OFFSET(0x14021ED40), ResourceManagerAddLoaderHk },
        { HOOK_OFFSET(0x147C86050), ShaderBlockDepotLoaderFixupTurboBulkHk },
    };
    // clang-format on

    for (HookTemplate& hook : hookOffsets)
    {
        HookManager::CreateHook(hook.offset, hook.hook);
    }
    Hook::ApplyQueuedActions();
}

void ResourceMerger::onResourceManagerInitialized()
{
    ResourceLoader* shaderBlockLoader = ResourceManager_getLoader(ResourceType_AssetBank, nullptr, nullptr);
    if (shaderBlockLoader == nullptr)
    {
        KYBER_LOG(Error, "Failed to get shader block loader");
        return;
    }

    KYBER_LOG(Debug, "Got shader block loader: " << std::hex << shaderBlockLoader);
}
} // namespace Kyber
