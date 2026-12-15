// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include "frosty_resource.h"

#include "parse_common.h"

#include <zstd.h>

#include <stdlib.h>
#include <string.h>

char* s_emptyResourceName = "Empty";

static RTErrorT _ValidateCount(FILE* fp, int32_t count, size_t elementSize)
{
    if (count < 0 || elementSize == 0)
    {
        return RT_ERROR_INVALID_FILE;
    }

    int64_t position = 0;
    int64_t fileSize = 0;
    RT_SAFE_RET(RT_GetFilePosition(fp, &position));
    RT_SAFE_RET(RT_GetFileSize(fp, &fileSize));
    if (position > fileSize || (uint64_t)count > (uint64_t)(fileSize - position) / elementSize)
    {
        return RT_ERROR_INVALID_FILE;
    }

    return RT_SUCCESS;
}

RTErrorT RT_FrostyParseResource(FILE* fp, RTFrostyResourceT* resource, uint32_t version)
{
    if (fp == NULL || resource == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    uint8_t serializedType = 0;
    RT_SAFE_RET(RT_READ_FP(serializedType, uint8_t, fp));
    if (serializedType >= FrostyResourceType_Bundle)
    {
        return RT_ERROR_INVALID_FILE;
    }

    resource->type = (RTFrostyResourceTypeE)(serializedType + 1);

    RT_SAFE_RET(RT_READ_FP(resource->resourceIndex, int32_t, fp));
    if (resource->resourceIndex < -1)
    {
        return RT_ERROR_INVALID_FILE;
    }

    if ((version <= 3 && resource->resourceIndex != -1) || version > 3)
    {
        RT_SAFE_RET(RT_ReadTerminatedString(fp, &resource->name));
    }
    else
    {
        resource->name = NULL;
    }

    if (resource->resourceIndex != -1)
    {
        RT_SAFE_RET(RT_ReadSha1(fp, resource->sha1));

        RT_SAFE_RET(RT_READ_FP(resource->size, int64_t, fp));
        if (resource->size < 0)
        {
            return RT_ERROR_INVALID_FILE;
        }

        RT_SAFE_RET(RT_READ_FP(resource->flags, uint8_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->handlerHash, int32_t, fp));

        if (version >= 3)
        {
            RT_SAFE_RET(RT_ReadTerminatedString(fp, &resource->userData));
        }
        else
        {
            resource->userData = NULL;
        }
    }

    RT_SAFE_RET(RT_ArrayCreate(sizeof(uintptr_t), &resource->addedBundles));

    int32_t count = 0;
    if (version <= 3 && resource->resourceIndex != -1)
    {
        RT_SAFE_RET(RT_READ_FP(count, int32_t, fp));
        RT_SAFE_RET(_ValidateCount(fp, count, sizeof(int32_t)));
        for (int32_t i = 0; i < count; ++i)
        {
            int32_t _ = 0;
            RT_SAFE_RET(RT_READ_FP(_, int32_t, fp));
        }

        RT_SAFE_RET(RT_READ_FP(count, int32_t, fp));
        RT_SAFE_RET(_ValidateCount(fp, count, sizeof(uint32_t)));
        for (int32_t i = 0; i < count; ++i)
        {
            uintptr_t bundleHash = 0;
            RT_SAFE_RET(RT_READ_FP(bundleHash, uint32_t, fp));
            RT_SAFE_RET(RT_ArrayAppend(resource->addedBundles, (void*)bundleHash));
        }
    }
    else if (version > 3)
    {
        RT_SAFE_RET(RT_READ_FP(count, int32_t, fp));
        RT_SAFE_RET(_ValidateCount(fp, count, sizeof(uint32_t)));
        for (int32_t i = 0; i < count; ++i)
        {
            uintptr_t bundleHash = 0;
            RT_SAFE_RET(RT_READ_FP(bundleHash, uint32_t, fp));
            RT_SAFE_RET(RT_ArrayAppend(resource->addedBundles, (void*)bundleHash));
        }
    }
    else
    {
        RT_LogF("Skipping bundles", count);
    }

    // Special handling for bundle/res/chunk resources
    if (resource->type == FrostyResourceType_Bundle)
    {
        RT_SafeFree(resource->name);
        resource->name = NULL;
        RT_SAFE_RET(RT_ReadTerminatedString(fp, &resource->name));

        int32_t count = 0;
        RT_SAFE_RET(RT_READ_FP(count, int32_t, fp));
        if (count < 0)
        {
            return RT_ERROR_INVALID_FILE;
        }
    }
    else if (resource->type == FrostyResourceType_Res)
    {
        RT_SAFE_RET(RT_READ_FP(resource->resType, uint32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->resRid, uint64_t, fp));

        int32_t metaSize = 0;
        RT_SAFE_RET(RT_READ_FP(metaSize, int32_t, fp));
        if (metaSize < 0 || (size_t)metaSize > sizeof(resource->resMeta))
        {
            return RT_ERROR_INVALID_FILE;
        }

        RT_SAFE_RET(RT_ReadExact(fp, resource->resMeta, (size_t)metaSize));
    }
    else if (resource->type == FrostyResourceType_Chunk)
    {
        RT_SAFE_RET(RT_READ_FP(resource->rangeStart, uint32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->rangeEnd, uint32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->logicalOffset, uint32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->logicalSize, uint32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->h32, int32_t, fp));
        RT_SAFE_RET(RT_READ_FP(resource->firstMip, int32_t, fp));

        if (resource->firstMip == -1 && resource->rangeStart != 0)
        {
            resource->firstMip = 0;
        }
    }

    if (resource->name == NULL)
    {
        RT_LogF("Resource has no name! Type: %d", resource->type);
        resource->name = s_emptyResourceName;
    }

    return RT_SUCCESS;
}

RTErrorT RT_FrostyParseResources(FILE* fp, RTArrayT** outResources, uint32_t version)
{
    if (fp == NULL || outResources == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    *outResources = NULL;

    int32_t count = 0;
    RT_SAFE_RET(RT_READ_FP(count, int32_t, fp));
    RT_SAFE_RET(_ValidateCount(fp, count, sizeof(uint8_t) + sizeof(int32_t)));

    RTArrayT* arr = NULL;
    RT_SAFE_RET(RT_ArrayCreate(sizeof(RTFrostyResourceT*), &arr));

    RT_LogF("Reading %d resources", count);

    for (int32_t i = 0; i < count; ++i)
    {
        RTFrostyResourceT* resource = malloc(sizeof(RTFrostyResourceT));
        if (resource == NULL)
        {
            for (size_t j = 0; j < RT_ArrayGetSize(arr); ++j)
            {
                RT_FrostyDestroyResource((RTFrostyResourceT*)RT_ArrayGetElement(arr, j));
            }
            RT_ArrayDestroy(arr);
            return RT_ERROR_ALLOCATION_FAILED;
        }

        memset(resource, 0, sizeof(RTFrostyResourceT));

        RTErrorT error = RT_FrostyParseResource(fp, resource, version);
        if (error == RT_SUCCESS)
        {
            error = RT_ArrayAppend(arr, resource);
        }
        if (error != RT_SUCCESS)
        {
            RT_FrostyDestroyResource(resource);
            for (size_t j = 0; j < RT_ArrayGetSize(arr); ++j)
            {
                RT_FrostyDestroyResource((RTFrostyResourceT*)RT_ArrayGetElement(arr, j));
            }
            RT_ArrayDestroy(arr);
            return error;
        }
    }

    *outResources = arr;

    return RT_SUCCESS;
}

void RT_FrostyDestroyResource(RTFrostyResourceT* resource)
{
    if (resource == NULL)
    {
        return;
    }

    if (resource->name != s_emptyResourceName)
    {
        RT_SafeFree(resource->name);
    }

    RT_SafeFree(resource->userData);
    RT_ArrayDestroy(resource->addedBundles);

    free(resource);
}

static uint32_t _SwapEndiannessU32(uint32_t val)
{
    return ((val >> 24) & 0xff) | ((val << 8) & 0xff0000) | ((val >> 8) & 0xff00) | ((val << 24) & 0xff000000);
}

static int32_t _SwapEndiannessS32(int32_t val)
{
    int32_t result = 0;
    result |= (val & 0x000000FF) << 24;
    result |= (val & 0x0000FF00) << 8;
    result |= (val & 0x00FF0000) >> 8;
    result |= (val & 0xFF000000) >> 24;
    return result;
}

static uint16_t _SwapEndiannessU16(uint16_t val)
{
    uint16_t result = 0;
    result |= (val & 0x00FF) << 8;
    result |= (val & 0xFF00) >> 8;
    return result;
}

RTErrorT RT_FrostyDecompressEbx(const char* buf, size_t size, char** outBuf, size_t* outSize)
{
    if (outBuf != NULL)
    {
        *outBuf = NULL;
    }
    if (outSize != NULL)
    {
        *outSize = 0;
    }
    if (buf == NULL || size == 0)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    char* writer = NULL;
    size_t total = 0;

    while (size > 0)
    {
        if (size < 8)
        {
            free(writer);
            return RT_ERROR_INVALID_FILE;
        }

        // Read chunk meta
        uint32_t bufferSize = RT_READ_BUF(uint32_t, &buf);
        bufferSize = _SwapEndiannessU32(bufferSize);
        if (bufferSize == 0)
        {
            free(writer);
            return RT_ERROR_INVALID_FILE;
        }

        // There are some weird huge resources that fail to decompress
        if (bufferSize > 0x10000)
        {
            RT_LogF("Failing to read resource of size %d (%d)", bufferSize, size);
            free(writer);
            return RT_ERROR_RESOURCE_TOO_BIG;
        }

        uint16_t compressCode = RT_READ_BUF(uint16_t, &buf);
        RT_UNUSED(compressCode);

        uint16_t compressSize = RT_READ_BUF(uint16_t, &buf);
        compressSize = _SwapEndiannessU16(compressSize);
        if ((size_t)compressSize > size - 8)
        {
            free(writer);
            return RT_ERROR_INVALID_FILE;
        }
        if ((size_t)bufferSize > SIZE_MAX - total)
        {
            free(writer);
            return RT_ERROR_ALLOCATION_FAILED;
        }

        // Extend the buffer
        char* newBuf = realloc(writer, total + bufferSize);
        if (newBuf == NULL && bufferSize != 0)
        {
            free(writer);
            return RT_ERROR_ALLOCATION_FAILED;
        }
        writer = newBuf;

        // Decompress
        size_t err = ZSTD_decompress(writer + total, bufferSize, buf, compressSize);
        if (ZSTD_isError(err) || err != bufferSize)
        {
            if (ZSTD_isError(err))
            {
                RT_LogF("Decompression failed: %s", ZSTD_getErrorName(err));
            }
            free(writer);
            return RT_ERROR_DECOMPRESSION_FAILED;
        }

        buf += compressSize;

        size -= (size_t)compressSize + 8;
        total += bufferSize;
    }

    if (outBuf != NULL)
    {
        *outBuf = writer;
    }
    else
    {
        free(writer);
    }

    if (outSize != NULL)
    {
        *outSize = total;
    }

    return RT_SUCCESS;
}
