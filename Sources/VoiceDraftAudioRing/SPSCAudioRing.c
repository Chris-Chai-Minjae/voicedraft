#include "SPSCAudioRing.h"

#include <stdlib.h>
#include <string.h>

static uint32_t vd_next_power_of_two(uint32_t value) {
    if (value <= 1) {
        return 2;
    }
    if (value > (1u << 30)) {
        return (1u << 30);
    }
    uint32_t v = value - 1;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    return v + 1;
}

VDSPSCAudioRing * _Nullable vd_spsc_ring_create(uint32_t minCapacity) {
    uint32_t capacity = vd_next_power_of_two(minCapacity < 256 ? 256 : minCapacity);
    VDSPSCAudioRing *ring = (VDSPSCAudioRing *)calloc(1, sizeof(VDSPSCAudioRing));
    if (!ring) {
        return NULL;
    }
    float *buffer = (float *)calloc(capacity, sizeof(float));
    if (!buffer) {
        free(ring);
        return NULL;
    }
    ring->buffer = buffer;
    ring->capacity = capacity;
    ring->mask = capacity - 1;
    atomic_init(&ring->writeIndex, 0);
    atomic_init(&ring->readIndex, 0);
    atomic_init(&ring->droppedFrames, 0);
    atomic_init(&ring->totalWrittenFrames, 0);
    return ring;
}

void vd_spsc_ring_destroy(VDSPSCAudioRing * _Nullable ring) {
    if (!ring) {
        return;
    }
    free(ring->buffer);
    ring->buffer = NULL;
    free(ring);
}

void vd_spsc_ring_reset(VDSPSCAudioRing * _Nonnull ring) {
    atomic_store_explicit(&ring->writeIndex, 0, memory_order_release);
    atomic_store_explicit(&ring->readIndex, 0, memory_order_release);
    atomic_store_explicit(&ring->droppedFrames, 0, memory_order_release);
    atomic_store_explicit(&ring->totalWrittenFrames, 0, memory_order_release);
}

uint32_t vd_spsc_ring_write(VDSPSCAudioRing * _Nonnull ring,
                            const float * _Nonnull samples,
                            uint32_t count) {
    if (!ring->buffer || count == 0) {
        return 0;
    }
    uint32_t w = atomic_load_explicit(&ring->writeIndex, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->readIndex, memory_order_acquire);
    uint32_t used = w - r;
    uint32_t freeSpace = (used <= ring->capacity) ? (ring->capacity - used) : 0;
    uint32_t toWrite = (count <= freeSpace) ? count : freeSpace;

    if (toWrite > 0) {
        uint32_t offset = w & ring->mask;
        uint32_t firstChunk = ring->capacity - offset;
        if (firstChunk > toWrite) {
            firstChunk = toWrite;
        }
        memcpy(&ring->buffer[offset], samples, firstChunk * sizeof(float));
        uint32_t secondChunk = toWrite - firstChunk;
        if (secondChunk > 0) {
            memcpy(&ring->buffer[0], samples + firstChunk, secondChunk * sizeof(float));
        }
        atomic_store_explicit(&ring->writeIndex, w + toWrite, memory_order_release);
        atomic_fetch_add_explicit(&ring->totalWrittenFrames, toWrite, memory_order_relaxed);
    }

    if (toWrite < count) {
        atomic_fetch_add_explicit(&ring->droppedFrames, (uint64_t)(count - toWrite), memory_order_relaxed);
    }
    return toWrite;
}

uint32_t vd_spsc_ring_read(VDSPSCAudioRing * _Nonnull ring,
                           float * _Nonnull outSamples,
                           uint32_t maxCount) {
    if (!ring->buffer || maxCount == 0) {
        return 0;
    }
    uint32_t r = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    uint32_t available = w - r;
    uint32_t toRead = (maxCount <= available) ? maxCount : available;

    if (toRead > 0) {
        uint32_t offset = r & ring->mask;
        uint32_t firstChunk = ring->capacity - offset;
        if (firstChunk > toRead) {
            firstChunk = toRead;
        }
        memcpy(outSamples, &ring->buffer[offset], firstChunk * sizeof(float));
        uint32_t secondChunk = toRead - firstChunk;
        if (secondChunk > 0) {
            memcpy(outSamples + firstChunk, &ring->buffer[0], secondChunk * sizeof(float));
        }
        atomic_store_explicit(&ring->readIndex, r + toRead, memory_order_release);
    }
    return toRead;
}

uint32_t vd_spsc_ring_available_read(const VDSPSCAudioRing * _Nonnull ring) {
    uint32_t r = atomic_load_explicit((_Atomic uint32_t *)&ring->readIndex, memory_order_acquire);
    uint32_t w = atomic_load_explicit((_Atomic uint32_t *)&ring->writeIndex, memory_order_acquire);
    return w - r;
}

uint64_t vd_spsc_ring_dropped_frames(const VDSPSCAudioRing * _Nonnull ring) {
    return atomic_load_explicit((_Atomic uint64_t *)&ring->droppedFrames, memory_order_acquire);
}

uint64_t vd_spsc_ring_total_written_frames(const VDSPSCAudioRing * _Nonnull ring) {
    return atomic_load_explicit((_Atomic uint64_t *)&ring->totalWrittenFrames, memory_order_acquire);
}
