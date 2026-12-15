// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include "util.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef WIN32
    #include <io.h>
    #define access _access
#else
    #include <sys/types.h>
    #include <unistd.h>
#endif

static bool s_logEnabled = true;

void RT_LogF(const char* format, ...)
{
    if (!s_logEnabled)
    {
        return;
    }

    va_list fmtList;
    va_start(fmtList, format);

    char outStr[4096];
    vsprintf(outStr, format, fmtList);
    va_end(fmtList);

    printf("[RuntimeTweaker] %s\n", outStr);
}

void RT_SetLogEnabled(bool enabled)
{
    s_logEnabled = enabled;
}

RTErrorT RT_ReadExact(FILE* fp, void* outBuf, size_t size)
{
    if (fp == NULL || (outBuf == NULL && size != 0))
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    if (size != 0 && fread(outBuf, 1, size, fp) != size)
    {
        return RT_ERROR_READ_FAILED;
    }

    return RT_SUCCESS;
}

RTErrorT RT_SeekFile(FILE* fp, int64_t offset, int origin)
{
    if (fp == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

#ifdef _WIN32
    return _fseeki64(fp, offset, origin) == 0 ? RT_SUCCESS : RT_ERROR_READ_FAILED;
#else
    return fseeko(fp, (off_t)offset, origin) == 0 ? RT_SUCCESS : RT_ERROR_READ_FAILED;
#endif
}

RTErrorT RT_GetFilePosition(FILE* fp, int64_t* outPosition)
{
    if (fp == NULL || outPosition == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

#ifdef _WIN32
    const int64_t position = _ftelli64(fp);
#else
    const int64_t position = (int64_t)ftello(fp);
#endif
    if (position < 0)
    {
        return RT_ERROR_READ_FAILED;
    }

    *outPosition = position;
    return RT_SUCCESS;
}

RTErrorT RT_GetFileSize(FILE* fp, int64_t* outSize)
{
    if (fp == NULL || outSize == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    int64_t position = 0;
    RT_SAFE_RET(RT_GetFilePosition(fp, &position));

    RTErrorT error = RT_SeekFile(fp, 0, SEEK_END);
    if (error != RT_SUCCESS)
    {
        return error;
    }

    int64_t size = 0;
    error = RT_GetFilePosition(fp, &size);
    const RTErrorT restoreError = RT_SeekFile(fp, position, SEEK_SET);
    if (error != RT_SUCCESS)
    {
        return error;
    }
    if (restoreError != RT_SUCCESS)
    {
        return restoreError;
    }

    *outSize = size;
    return RT_SUCCESS;
}

RTErrorT RT_ValidateFileRange(FILE* fp, int64_t offset, int64_t size)
{
    if (fp == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }
    if (offset < 0 || size < 0)
    {
        return RT_ERROR_INVALID_FILE;
    }

    int64_t fileSize = 0;
    RT_SAFE_RET(RT_GetFileSize(fp, &fileSize));
    if (offset > fileSize || size > fileSize - offset)
    {
        return RT_ERROR_INVALID_FILE;
    }

    return RT_SUCCESS;
}

bool RT_FileExists(const char* file)
{
    return access(file, 0) == 0;
}

RTErrorT RT_LoadFile(const char* file, char** outBuf, size_t* outSize)
{
    if (outBuf != NULL)
    {
        *outBuf = NULL;
    }
    if (outSize != NULL)
    {
        *outSize = 0;
    }
    if (file == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    FILE* fp = fopen(file, "rb");
    if (fp == NULL)
    {
        return RT_ERROR_INVALID_FILE;
    }

    int64_t fileSize = 0;
    RTErrorT error = RT_GetFileSize(fp, &fileSize);
    if (error == RT_SUCCESS)
    {
        error = RT_SeekFile(fp, 0, SEEK_SET);
    }
    if (error != RT_SUCCESS || fileSize < 0 || (uint64_t)fileSize >= SIZE_MAX)
    {
        fclose(fp);
        return error != RT_SUCCESS ? error : RT_ERROR_INVALID_FILE;
    }

    // allocate a buffer large enough to hold the file's contents
    const size_t size = (size_t)fileSize;
    char* buffer = malloc(size + 1);
    if (buffer == NULL)
    {
        fclose(fp);
        return RT_ERROR_ALLOCATION_FAILED;
    }

    // read the file into the buffer
    error = RT_ReadExact(fp, buffer, size);
    if (error != RT_SUCCESS)
    {
        free(buffer);
        fclose(fp);
        return error;
    }

    buffer[size] = 0;
    fclose(fp);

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
        *outSize = size;
    }

    return RT_SUCCESS;
}

RTErrorT RT_SaveFile(const char* file, const char* buffer, size_t size)
{
    FILE* fp = fopen(file, "wb");
    if (fp == NULL)
    {
        return RT_ERROR_INVALID_FILE;
    }

    fwrite(buffer, size, 1, fp);
    fclose(fp);

    return RT_SUCCESS;
}

void RT_SafeFree(void* mem)
{
    if (mem != NULL)
    {
        free(mem);
    }
}
