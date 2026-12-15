// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#pragma once

#include "error.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#ifdef __cplusplus
    #define EXTERN_C_BLOCK_START extern "C" {
    #define EXTERN_C_BLOCK_END }
#else
    #define EXTERN_C_BLOCK_START
    #define EXTERN_C_BLOCK_END
#endif

#define RT_READ_BUF_OFF(type, buf, offset)                                                                                                 \
    (*(type*)(buf + offset));                                                                                                              \
    offset += sizeof(type)
#define RT_READ_BUF(type, buf)                                                                                                             \
    *(type*)*buf;                                                                                                                          \
    *buf += sizeof(type)

#define RT_READ_FP(field, type, fp) RT_ReadExact((fp), &(field), sizeof(type))

#define RT_SAFE_RET(expression)                                                                                                            \
    do                                                                                                                                     \
    {                                                                                                                                      \
        RTErrorT rtError = (expression);                                                                                                   \
        if (rtError != RT_SUCCESS)                                                                                                         \
        {                                                                                                                                  \
            return rtError;                                                                                                                \
        }                                                                                                                                  \
    } while (0)
#define RT_UNUSED(x) (void)x

EXTERN_C_BLOCK_START

// Log something to the console
void RT_LogF(const char* format, ...);

// Set whether logs are enabled
void RT_SetLogEnabled(bool enabled);

// Read exactly size bytes from a file.
RTErrorT RT_ReadExact(FILE* fp, void* outBuf, size_t size);

// Seek to a 64-bit file offset.
RTErrorT RT_SeekFile(FILE* fp, int64_t offset, int origin);

// Get the current 64-bit file offset.
RTErrorT RT_GetFilePosition(FILE* fp, int64_t* outPosition);

// Get the file size without changing the current offset.
RTErrorT RT_GetFileSize(FILE* fp, int64_t* outSize);

// Check that a non-negative range is contained in the file.
RTErrorT RT_ValidateFileRange(FILE* fp, int64_t offset, int64_t size);

// Check if a file exists
bool RT_FileExists(const char* file);

// Load a file into memory
RTErrorT RT_LoadFile(const char* file, char** outBuf, size_t* outSize);

// Save a buffer to disk
RTErrorT RT_SaveFile(const char* file, const char* buffer, size_t size);

// free() that accepts null values
void RT_SafeFree(void* mem);

EXTERN_C_BLOCK_END
