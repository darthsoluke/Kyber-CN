// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include "frosty_mod.h"

#include "parse_common.h"

#include <stdlib.h>
#include <string.h>

const uint64_t kFrostyMagic = 0x01005954534F5246;

const uint64_t kFrostyLowestVersion = 1;
const uint64_t kFrostyHighestVersion = 5;

RTErrorT _ParseModHeader(FILE* fp, RTFrostyModT* mod)
{
    // Read magic values & data header
    RT_SAFE_RET(RT_READ_FP(mod->magic, uint64_t, fp));
    RT_SAFE_RET(RT_READ_FP(mod->version, uint32_t, fp));

    if (mod->magic != kFrostyMagic || mod->version < kFrostyLowestVersion || mod->version > kFrostyHighestVersion)
    {
        return RT_ERROR_INVALID_MOD_HEADER;
    }

    RT_SAFE_RET(RT_READ_FP(mod->dataOffset, int64_t, fp));
    RT_SAFE_RET(RT_READ_FP(mod->dataCount, int32_t, fp));
    if (mod->dataOffset < 0 || mod->dataCount < 0)
    {
        return RT_ERROR_INVALID_FILE;
    }
    RT_SAFE_RET(RT_ValidateFileRange(fp, mod->dataOffset, (int64_t)mod->dataCount * 16));

    // Read profile string
    RT_SAFE_RET(RT_ReadSizedString(fp, &mod->profile));

    // Read game version
    RT_SAFE_RET(RT_READ_FP(mod->gameVersion, int32_t, fp));

    return RT_SUCCESS;
}

RTErrorT _ParseModDetails(FILE* fp, FrostyModDetailsT* details, uint32_t version)
{
    RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->title));
    RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->author));
    RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->category));
    RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->version));
    RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->description));

    if (version >= 5)
    {
        RT_SAFE_RET(RT_ReadTerminatedString(fp, &details->link));
    }

    return RT_SUCCESS;
}

RTErrorT RT_FrostyLoadMod(FILE* fp, RTFrostyModT** outMod)
{
    if (outMod != NULL)
    {
        *outMod = NULL;
    }

    if (fp == NULL || outMod == NULL)
    {
        if (fp != NULL)
        {
            fclose(fp);
        }
        return RT_ERROR_INVALID_ARGUMENT;
    }

    // Allocate new mod
    RTFrostyModT* mod = malloc(sizeof(RTFrostyModT));
    if (mod == NULL)
    {
        fclose(fp);
        return RT_ERROR_ALLOCATION_FAILED;
    }

    // Zero-out to avoid panics when freeing after an error
    memset(mod, 0, sizeof(RTFrostyModT));

    mod->fp = fp;

    RTErrorT parseErr = _ParseModHeader(fp, mod);
    if (parseErr != RT_SUCCESS)
    {
        RT_FrostyDestroyMod(mod);
        return parseErr;
    }

    parseErr = _ParseModDetails(fp, &mod->details, mod->version);
    if (parseErr != RT_SUCCESS)
    {
        RT_FrostyDestroyMod(mod);
        return parseErr;
    }

    RT_LogF("Parsing mod '%s' by '%s'", mod->details.title, mod->details.author);

    parseErr = RT_FrostyParseResources(fp, &mod->resources, mod->version);
    if (parseErr != RT_SUCCESS)
    {
        RT_FrostyDestroyMod(mod);
        return parseErr;
    }

    int64_t resourceEnd = 0;
    parseErr = RT_GetFilePosition(fp, &resourceEnd);
    if (parseErr != RT_SUCCESS || resourceEnd > mod->dataOffset)
    {
        RT_FrostyDestroyMod(mod);
        return parseErr != RT_SUCCESS ? parseErr : RT_ERROR_INVALID_FILE;
    }

    const size_t resourceCount = RT_ArrayGetSize(mod->resources);
    for (size_t i = 0; i < resourceCount; ++i)
    {
        RTFrostyResourceT* resource = (RTFrostyResourceT*)RT_ArrayGetElement(mod->resources, i);
        if (resource == NULL || resource->resourceIndex < -1 || resource->resourceIndex >= mod->dataCount)
        {
            RT_FrostyDestroyMod(mod);
            return RT_ERROR_INVALID_FILE;
        }
    }

    *outMod = mod;
    return RT_SUCCESS;
}

RTErrorT RT_FrostyGetModResourceDataInfo(RTFrostyModT* mod, RTFrostyResourceT* resource, int64_t* outOffset, int64_t* outSize)
{
    if (outOffset != NULL)
    {
        *outOffset = 0;
    }
    if (outSize != NULL)
    {
        *outSize = 0;
    }
    if (mod == NULL || resource == NULL || mod->fp == NULL || outOffset == NULL || outSize == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }
    if (resource->resourceIndex < 0 || resource->resourceIndex >= mod->dataCount || mod->dataOffset < 0 || mod->dataCount < 0)
    {
        return RT_ERROR_INVALID_FILE;
    }

    const int64_t tableSize = (int64_t)mod->dataCount * 16;
    const int64_t tableEntryOffset = mod->dataOffset + (int64_t)resource->resourceIndex * 16;
    RT_SAFE_RET(RT_ValidateFileRange(mod->fp, tableEntryOffset, 16));
    RT_SAFE_RET(RT_SeekFile(mod->fp, tableEntryOffset, SEEK_SET));

    int64_t relativeOffset = 0;
    int64_t dataSize = 0;
    RT_SAFE_RET(RT_READ_FP(relativeOffset, int64_t, mod->fp));
    RT_SAFE_RET(RT_READ_FP(dataSize, int64_t, mod->fp));
    if (relativeOffset < 0 || dataSize <= 0 || relativeOffset > INT64_MAX - mod->dataOffset - tableSize)
    {
        return RT_ERROR_INVALID_FILE;
    }

    const int64_t offset = mod->dataOffset + tableSize + relativeOffset;
    RT_SAFE_RET(RT_ValidateFileRange(mod->fp, offset, dataSize));

    *outOffset = offset;
    *outSize = dataSize;
    return RT_SUCCESS;
}

RTErrorT RT_FrostyReadModResource(RTFrostyModT* mod, RTFrostyResourceT* resource, char** outBuf, size_t* outSize)
{
    if (outBuf != NULL)
    {
        *outBuf = NULL;
    }
    if (outSize != NULL)
    {
        *outSize = 0;
    }
    if (mod == NULL || resource == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    int64_t offset = 0;
    int64_t dataSize = 0;
    RT_SAFE_RET(RT_FrostyGetModResourceDataInfo(mod, resource, &offset, &dataSize));
    if ((uint64_t)dataSize > SIZE_MAX)
    {
        return RT_ERROR_INVALID_FILE;
    }

    RT_SAFE_RET(RT_SeekFile(mod->fp, offset, SEEK_SET));

    char* buffer = malloc((size_t)dataSize);
    if (buffer == NULL)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    // Copy the resource data to the new buffer
    RTErrorT error = RT_ReadExact(mod->fp, buffer, (size_t)dataSize);
    if (error != RT_SUCCESS)
    {
        free(buffer);
        return error;
    }

    // Intercept and decompress if EBX
    if ((resource->type == FrostyResourceType_Ebx || resource->type == FrostyResourceType_Res ||
            resource->type == FrostyResourceType_Chunk) &&
        resource->handlerHash == 0)
    {
        error = RT_FrostyDecompressEbx(buffer, (size_t)dataSize, outBuf, outSize);
        free(buffer);
        return error;
    }

    if (outBuf != NULL)
    {
        *outBuf = buffer;
    }
    else
    {
        free(buffer);
    }

    if (outSize != NULL)
    {
        *outSize = (size_t)dataSize;
    }

    return RT_SUCCESS;
}

void _DestroyModDetails(FrostyModDetailsT details)
{
    RT_SafeFree(details.title);
    RT_SafeFree(details.author);
    RT_SafeFree(details.category);
    RT_SafeFree(details.version);
    RT_SafeFree(details.description);
    RT_SafeFree(details.link);
}

void RT_FrostyDestroyMod(RTFrostyModT* mod)
{
    if (mod == NULL)
    {
        return;
    }

    // Free metadata
    _DestroyModDetails(mod->details);

    // Free resources
    if (mod->resources != NULL)
    {
        size_t resourceCount = RT_ArrayGetSize(mod->resources);
        for (size_t i = 0; i < resourceCount; ++i)
        {
            RTFrostyResourceT* resource = RT_ArrayGetElement(mod->resources, i);
            if (resource == NULL)
            {
                continue;
            }

            RT_FrostyDestroyResource(resource);
        }
        RT_ArrayDestroy(mod->resources);
    }

    // Free mod
    RT_SafeFree(mod->profile);
    if (mod->fp != NULL)
    {
        fclose(mod->fp);
    }

    free(mod);
}
