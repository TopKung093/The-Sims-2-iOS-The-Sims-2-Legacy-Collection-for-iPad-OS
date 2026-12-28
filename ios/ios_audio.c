#include "host.h"
#include <AudioToolbox/AudioToolbox.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FIFO_FRAMES 16384u
#define FIFO_MASK   (FIFO_FRAMES - 1u)
#define BUFFER_COUNT 3
#define BUFFER_FRAMES 1024u

extern void ios_audio_ensure_session(void);

static AudioQueueRef aq;
static AudioQueueBufferRef aq_buffers[BUFFER_COUNT];
static uint32_t sample_rate = 48000;
static uint32_t fifo_guest_addr = 0;
static _Atomic uint32_t fifo_read_idx = 0;
static _Atomic uint32_t fifo_write_idx = 0;
static _Atomic int running = 0;
static _Atomic int audio_paused = 0;
static _Atomic int urgent_set = 0;
static _Atomic uint32_t wake_epoch = 0;
static pthread_mutex_t aq_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t wait_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wait_cond = PTHREAD_COND_INITIALIZER;

static inline void wake_waiters_locked(void) {
    atomic_fetch_add_explicit(&wake_epoch, 1u, memory_order_release);
    pthread_mutex_lock(&wait_lock);
    pthread_cond_broadcast(&wait_cond);
    pthread_mutex_unlock(&wait_lock);
}

static inline void wake_waiters_rt(void) {
    /* Non-blocking RT callback path: bump epoch unconditionally, then trylock to signal. */
    atomic_fetch_add_explicit(&wake_epoch, 1u, memory_order_release);
    if (pthread_mutex_trylock(&wait_lock) == 0) {
        pthread_cond_signal(&wait_cond);
        pthread_mutex_unlock(&wait_lock);
    }
}

static inline uint32_t fifo_avail(void) {
    uint32_t w = atomic_load_explicit(&fifo_write_idx, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&fifo_read_idx, memory_order_acquire);
    return w - r;
}

static void aq_callback(void *user, AudioQueueRef queue, AudioQueueBufferRef buf) {
    (void)user;
    int16_t *dst = (int16_t *)buf->mAudioData;
    uint32_t frames_needed = BUFFER_FRAMES;
    uint32_t to_copy = 0;

    if (!atomic_load_explicit(&audio_paused, memory_order_acquire)) {
        uint32_t r = atomic_load_explicit(&fifo_read_idx, memory_order_relaxed);
        uint32_t w = atomic_load_explicit(&fifo_write_idx, memory_order_acquire);
        uint32_t avail = w - r;
        to_copy = avail < frames_needed ? avail : frames_needed;

        if (to_copy > 0 && fifo_guest_addr != 0) {
            int16_t *src_base = (int16_t *)&MEM8(fifo_guest_addr);
            for (uint32_t i = 0; i < to_copy; ++i) {
                uint32_t idx = (r + i) & FIFO_MASK;
                dst[i * 2]     = src_base[idx * 2];
                dst[i * 2 + 1] = src_base[idx * 2 + 1];
            }
            atomic_store_explicit(&fifo_read_idx, r + to_copy, memory_order_release);
        }
    }
    if (to_copy < frames_needed) {
        memset(dst + to_copy * 2, 0, (frames_needed - to_copy) * 4);
    }
    buf->mAudioDataByteSize = frames_needed * 4;
    if (atomic_load(&running)) {
        AudioQueueEnqueueBuffer(queue, buf, 0, NULL);
        wake_waiters_rt();
    }
}

void void_audio_log_start(void) {}

void ios_audio_set_paused(int paused) {
    int want = paused ? 1 : 0;
    atomic_store_explicit(&audio_paused, want, memory_order_release);
    pthread_mutex_lock(&aq_lock);
    if (aq && atomic_load(&running)) {
        if (want) {
            AudioQueuePause(aq);
        } else {
            ios_audio_ensure_session();
            OSStatus st = AudioQueueStart(aq, NULL);
            if (st != noErr) {
                void_log("[audio] AudioQueueStart resume error=%d", (int)st);
            }
        }
    }
    pthread_mutex_unlock(&aq_lock);
    wake_waiters_locked();
}

uint32_t void_audio_open(uint32_t min_rate, uint32_t max_rate) {
    void_blocking_begin();
    void_audio_close();
    ios_audio_ensure_session();

    sample_rate = 48000;
    if (sample_rate < min_rate) sample_rate = min_rate;
    if (sample_rate > max_rate) sample_rate = max_rate;

    if (!fifo_guest_addr) {
        fifo_guest_addr = void_galloc(FIFO_FRAMES * 4u);
    }
    atomic_store(&fifo_read_idx, 0);
    atomic_store(&fifo_write_idx, 0);

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = (Float64)sample_rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;

    pthread_mutex_lock(&aq_lock);
    OSStatus st = AudioQueueNewOutput(&fmt, aq_callback, NULL, NULL, NULL, 0, &aq);
    if (st != noErr || !aq) {
        void_log("[audio] CoreAudio AudioQueueNewOutput failed (%d)", (int)st);
        aq = NULL;
        pthread_mutex_unlock(&aq_lock);
        void_blocking_end();
        return 0;
    }
    AudioQueueSetParameter(aq, kAudioQueueParam_Volume, 1.0f);
    atomic_store(&running, 1);
    for (int i = 0; i < BUFFER_COUNT; ++i) {
        st = AudioQueueAllocateBuffer(aq, BUFFER_FRAMES * 4, &aq_buffers[i]);
        if (st != noErr || !aq_buffers[i]) {
            void_log("[audio] AudioQueueAllocateBuffer[%d] failed (%d)", i, (int)st);
            atomic_store(&running, 0);
            AudioQueueDispose(aq, true);
            aq = NULL;
            pthread_mutex_unlock(&aq_lock);
            void_blocking_end();
            return 0;
        }
        memset(aq_buffers[i]->mAudioData, 0, BUFFER_FRAMES * 4);
        aq_buffers[i]->mAudioDataByteSize = BUFFER_FRAMES * 4;
        AudioQueueEnqueueBuffer(aq, aq_buffers[i], 0, NULL);
    }
    if (!atomic_load_explicit(&audio_paused, memory_order_acquire)) {
        st = AudioQueueStart(aq, NULL);
        if (st != noErr) {
            void_log("[audio] AudioQueueStart initial failed (%d), reactivating AVAudioSession", (int)st);
            ios_audio_ensure_session();
            st = AudioQueueStart(aq, NULL);
        }
        void_log("[audio] CoreAudio opened at %u Hz (start=%d)", sample_rate, (int)st);
    } else {
        void_log("[audio] CoreAudio opened paused at %u Hz", sample_rate);
    }
    pthread_mutex_unlock(&aq_lock);
    void_blocking_end();
    return sample_rate;
}

void void_audio_close(void) {
    pthread_mutex_lock(&aq_lock);
    if (!aq) {
        pthread_mutex_unlock(&aq_lock);
        return;
    }
    atomic_store(&running, 0);
    wake_waiters_locked();
    AudioQueueStop(aq, true);
    AudioQueueDispose(aq, true);
    aq = NULL;
    pthread_mutex_unlock(&aq_lock);
}

int void_audio_wait(uint32_t timeout_ms) {
    void_blocking_begin();
    if (!atomic_exchange(&urgent_set, 1)) {
        void_machine_urgent(1);
    }
    if (!atomic_load_explicit(&running, memory_order_acquire)) {
        usleep(10000);
        void_blocking_end();
        return 0;
    }
    struct timespec now, end_ts;
    clock_gettime(CLOCK_REALTIME, &now);
    end_ts = now;
    end_ts.tv_sec += timeout_ms / 1000u;
    end_ts.tv_nsec += (long)(timeout_ms % 1000u) * 1000000L;
    if (end_ts.tv_nsec >= 1000000000L) { end_ts.tv_sec++; end_ts.tv_nsec -= 1000000000L; }

    uint32_t seen_epoch = atomic_load_explicit(&wake_epoch, memory_order_acquire);
    pthread_mutex_lock(&wait_lock);
    while (atomic_load_explicit(&running, memory_order_acquire) &&
           (atomic_load_explicit(&audio_paused, memory_order_acquire) || fifo_avail() >= 2048u) &&
           atomic_load_explicit(&wake_epoch, memory_order_acquire) == seen_epoch) {
        clock_gettime(CLOCK_REALTIME, &now);
        if (now.tv_sec > end_ts.tv_sec ||
            (now.tv_sec == end_ts.tv_sec && now.tv_nsec >= end_ts.tv_nsec)) {
            break;
        }
        /* Bound each wait slice to 10ms so a contended trylock in the RT callback never stalls for timeout_ms. */
        struct timespec slice_ts = now;
        slice_ts.tv_nsec += 10000000L;
        if (slice_ts.tv_nsec >= 1000000000L) { slice_ts.tv_sec++; slice_ts.tv_nsec -= 1000000000L; }
        if (slice_ts.tv_sec > end_ts.tv_sec ||
            (slice_ts.tv_sec == end_ts.tv_sec && slice_ts.tv_nsec > end_ts.tv_nsec)) {
            slice_ts = end_ts;
        }
        int rc = pthread_cond_timedwait(&wait_cond, &wait_lock, &slice_ts);
        if (rc != 0 && rc != ETIMEDOUT) break;
    }
    pthread_mutex_unlock(&wait_lock);
    void_blocking_end();
    return void_audio_want() > 0 ? 1 : 0;
}

uint32_t void_audio_want(void) {
    uint32_t high_water = 4096u;
    uint32_t avail = fifo_avail();
    if (avail >= high_water) return 0;
    return (high_water - avail) & ~15u;
}

uint32_t void_audio_region(uint32_t *guest, uint32_t frames) {
    uint32_t w = atomic_load_explicit(&fifo_write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&fifo_read_idx, memory_order_acquire);
    uint32_t free_frames = FIFO_FRAMES - (w - r);
    if (frames > free_frames) frames = free_frames;
    uint32_t idx = w & FIFO_MASK;
    uint32_t contig = FIFO_FRAMES - idx;
    if (frames > contig) frames = contig;
    if (guest) *guest = fifo_guest_addr + idx * 4u;
    return frames;
}

void void_audio_commit(uint32_t frames) {
    uint32_t w = atomic_load_explicit(&fifo_write_idx, memory_order_relaxed);
    atomic_store_explicit(&fifo_write_idx, w + frames, memory_order_release);
}

uint32_t void_audio_pending_ms(void) {
    return (fifo_avail() * 1000u) / (sample_rate ? sample_rate : 48000u);
}

void void_audio_wake(void) {
    wake_waiters_locked();
}

void void_audio_blocked_by(uint32_t owner, uint64_t ns) { (void)owner; (void)ns; }
void void_audio_producer_stopped(void) {}
int __llvm_profile_write_file(void) { return 0; }
void s2_cs_bc1_enable(int enable) { (void)enable; }
void s2_cs_targets_reset_cost(void) {}
