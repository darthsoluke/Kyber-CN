// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include "parse_common.h"

#include <stdlib.h>
#include <string.h>

#define RT_MAX_TERMINATED_STRING_SIZE (1024 * 1024)

RTErrorT RT_ReadSizedString(FILE* fp, char** outStr)
{
    if (fp == NULL || outStr == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    *outStr = NULL;

    // Read and allocate string size
    size_t strSize = 0;
    RT_SAFE_RET(RT_READ_FP(strSize, uint8_t, fp));

    char* str = malloc(strSize + 1);
    if (str == NULL)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    // Copy string into the new buffer
    RTErrorT error = RT_ReadExact(fp, str, strSize);
    if (error != RT_SUCCESS)
    {
        free(str);
        return error;
    }

    // Null terminate
    str[strSize] = 0;

    *outStr = str;

    return RT_SUCCESS;
}

RTErrorT RT_ReadTerminatedString(FILE* fp, char** outStr)
{
    if (fp == NULL || outStr == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    *outStr = NULL;

    size_t maxStrSize = 1024;
    size_t strSize = 0;
    char* buf = malloc(maxStrSize);
    if (buf == NULL)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    int c;
    while ((c = fgetc(fp)) != EOF && c != '\0')
    {
        if (strSize >= maxStrSize - 1)
        {
            if (maxStrSize >= RT_MAX_TERMINATED_STRING_SIZE)
            {
                free(buf);
                return RT_ERROR_INVALID_FILE;
            }

            maxStrSize *= 2;

            char* newBuf = realloc(buf, maxStrSize);
            if (newBuf == NULL)
            {
                free(buf);
                return RT_ERROR_ALLOCATION_FAILED;
            }

            buf = newBuf;
        }

        buf[strSize++] = (char)c;
    }
    buf[strSize] = '\0';

    if (c == EOF)
    {
        free(buf);
        return RT_ERROR_READ_FAILED;
    }

    *outStr = buf;

    return RT_SUCCESS;
}

RTErrorT RT_ReadSha1(FILE* fp, char* outBuf)
{
    if (fp == NULL || outBuf == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    return RT_ReadExact(fp, outBuf, 20 * sizeof(uint8_t));
}
