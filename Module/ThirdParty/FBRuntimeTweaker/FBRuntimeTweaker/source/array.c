// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.

#include "array.h"

#include <stdint.h>
#include <stdlib.h>

struct RTArrayT
{
    size_t typeSize;
    size_t size;
    void** elements;
};

RTErrorT RT_ArrayCreate(size_t typeSize, RTArrayT** outArr)
{
    if (outArr == NULL || typeSize == 0)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    *outArr = NULL;

    RTArrayT* arr = malloc(sizeof(RTArrayT));
    if (arr == NULL)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    arr->typeSize = typeSize;
    arr->size = 0;
    arr->elements = NULL;

    *outArr = arr;
    return RT_SUCCESS;
}

static RTErrorT _ArrayResize(RTArrayT* arr, size_t size)
{
    if (arr == NULL)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }
    if (size > SIZE_MAX / arr->typeSize)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    if (size == 0)
    {
        RT_SafeFree(arr->elements);
        arr->elements = NULL;
        arr->size = 0;
        return RT_SUCCESS;
    }

    void* newBuf = realloc(arr->elements, size * arr->typeSize);
    if (newBuf == NULL)
    {
        return RT_ERROR_ALLOCATION_FAILED;
    }

    arr->elements = newBuf;
    arr->size = size;
    return RT_SUCCESS;
}

RTErrorT RT_ArrayAppend(RTArrayT* arr, void* element)
{
    if (arr == NULL || arr->size == SIZE_MAX)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    RT_SAFE_RET(_ArrayResize(arr, arr->size + 1));
    arr->elements[arr->size - 1] = element;

    return RT_SUCCESS;
}

RTErrorT RT_ArrayRemove(RTArrayT* arr, size_t index)
{
    if (arr == NULL || index >= arr->size)
    {
        return RT_ERROR_INVALID_ARGUMENT;
    }

    for (size_t i = index; i + 1 < arr->size; ++i)
    {
        arr->elements[i] = arr->elements[i + 1];
    }

    --arr->size;
    if (arr->size == 0)
    {
        RT_SafeFree(arr->elements);
        arr->elements = NULL;
    }

    return RT_SUCCESS;
}

size_t RT_ArrayGetSize(RTArrayT* arr)
{
    return arr == NULL ? 0 : arr->size;
}

void* RT_ArrayGetElement(RTArrayT* arr, size_t index)
{
    if (arr == NULL || index >= arr->size)
    {
        return NULL;
    }

    return arr->elements[index];
}

void RT_ArrayDestroy(RTArrayT* arr)
{
    if (arr == NULL)
    {
        return;
    }

    RT_SafeFree(arr->elements);
    free(arr);
}
