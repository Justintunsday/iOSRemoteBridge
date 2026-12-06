#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Compare every visible BGRA byte; skip stride padding. The saved rows are packed. */
static inline bool IRBCompareAndSavePixels(const uint8_t *frame,size_t stride,
                                           uint8_t *saved,size_t rowBytes,size_t height,bool compare) {
    if(compare) {
        size_t y=0;
        while(y<height&&!memcmp(frame+y*stride,saved+y*rowBytes,rowBytes)) ++y;
        if(y==height) return true;
    }
    for(size_t y=0;y<height;++y) memcpy(saved+y*rowBytes,frame+y*stride,rowBytes);
    return false;
}
