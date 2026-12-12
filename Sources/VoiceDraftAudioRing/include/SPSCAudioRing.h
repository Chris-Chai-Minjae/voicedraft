#ifndef VD_SPSC_AUDIO_RING_H
#define VD_SPSC_AUDIO_RING_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VDSPSCAudioRing {
    float * _Nullable buffer;
    uint32_t capacity;
    uint32_t mask;
    _Atomic uint32_t writeIndex;
    _Atomic uint32_t readIndex;
    _Atomic uint64_t droppedFrames;
    _Atomic uint64_t totalWrittenFrames;
} VDSPSCAudioRing;

VDSPSCAudioRing * _Nullable vd_spsc_ring_create(uint32_t minCapacity);
void vd_spsc_ring_destroy(VDSPSCAudioRing * _Nullable ring);
void vd_spsc_ring_reset(VDSPSCAudioRing * _Nonnull ring);

uint32_t vd_spsc_ring_write(VDSPSCAudioRing * _Nonnull ring,
                            const float * _Nonnull samples,
                            uint32_t count);
uint32_t vd_spsc_ring_read(VDSPSCAudioRing * _Nonnull ring,
                           float * _Nonnull outSamples,
                           uint32_t maxCount);

uint32_t vd_spsc_ring_available_read(const VDSPSCAudioRing * _Nonnull ring);
uint64_t vd_spsc_ring_dropped_frames(const VDSPSCAudioRing * _Nonnull ring);
uint64_t vd_spsc_ring_total_written_frames(const VDSPSCAudioRing * _Nonnull ring);

#ifdef __cplusplus
}
#endif

#endif /* VD_SPSC_AUDIO_RING_H */
