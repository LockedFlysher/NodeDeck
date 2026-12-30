#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

#import <errno.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <sys/time.h>

// =============================================================================
// 1. Hardware Microphone Capture (AudioToolbox AudioQueueNewInput)
// =============================================================================

#define ND_MIC_NUM_BUFFERS 4

typedef struct {
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[ND_MIC_NUM_BUFFERS];
    uint8_t *ring;
    size_t ring_cap;
    size_t read_pos;
    size_t write_pos;
    size_t avail;
    size_t frame_bytes;
    pthread_mutex_t mutex;
    pthread_cond_t cond;
    atomic_bool running;
} NDMacMicContext;

static void nd_mic_input_callback(
    void *inUserData,
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer,
    const AudioTimeStamp *inStartTime,
    UInt32 inNumPackets,
    const AudioStreamPacketDescription *inPacketDesc
) {
    (void)inStartTime;
    (void)inNumPackets;
    (void)inPacketDesc;

    NDMacMicContext *ctx = (NDMacMicContext *)inUserData;
    if (!ctx || !atomic_load(&ctx->running)) {
        return;
    }

    uint32_t bytes = inBuffer->mAudioDataByteSize;
    if (bytes > 0 && inBuffer->mAudioData != NULL) {
        const uint8_t *src = (const uint8_t *)inBuffer->mAudioData;
        pthread_mutex_lock(&ctx->mutex);
        if (atomic_load(&ctx->running)) {
            if (bytes >= ctx->ring_cap) {
                // Keep only the freshest ring_cap bytes aligned to frame_bytes.
                size_t keep = (ctx->ring_cap / ctx->frame_bytes) * ctx->frame_bytes;
                const uint8_t *tail = src + (bytes - keep);
                memcpy(ctx->ring, tail, keep);
                ctx->read_pos = 0;
                ctx->write_pos = keep % ctx->ring_cap;
                ctx->avail = keep;
            } else {
                // If overflowing, drop oldest complete frames to keep real-time latency low.
                if (ctx->avail + bytes > ctx->ring_cap) {
                    size_t drop = (ctx->avail + bytes) - ctx->ring_cap;
                    // Round up to frame_bytes so sample alignment is never broken.
                    size_t rem = drop % ctx->frame_bytes;
                    if (rem != 0) {
                        drop += (ctx->frame_bytes - rem);
                    }
                    if (drop >= ctx->avail) {
                        ctx->read_pos = ctx->write_pos;
                        ctx->avail = 0;
                    } else {
                        ctx->read_pos = (ctx->read_pos + drop) % ctx->ring_cap;
                        ctx->avail -= drop;
                    }
                }

                size_t first = ctx->ring_cap - ctx->write_pos;
                if (first > bytes) {
                    first = bytes;
                }
                memcpy(ctx->ring + ctx->write_pos, src, first);
                if (bytes > first) {
                    memcpy(ctx->ring, src + first, bytes - first);
                }
                ctx->write_pos = (ctx->write_pos + bytes) % ctx->ring_cap;
                ctx->avail += bytes;
            }
            pthread_cond_signal(&ctx->cond);
        }
        pthread_mutex_unlock(&ctx->mutex);
    }

    if (atomic_load(&ctx->running)) {
        AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
    }
}

/// Returns macOS microphone TCC permission status:
///  1 = Authorized
///  0 = NotDetermined
/// -1 = Denied
/// -2 = Restricted
int32_t nd_macos_mic_permission_status(void) {
    @autoreleasepool {
        AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        switch (st) {
            case AVAuthorizationStatusAuthorized:
                return 1;
            case AVAuthorizationStatusNotDetermined:
                return 0;
            case AVAuthorizationStatusDenied:
                return -1;
            case AVAuthorizationStatusRestricted:
                return -2;
            default:
                return -1;
        }
    }
}

/// Starts native macOS microphone capture using AudioQueueNewInput (Linear PCM16LE).
/// Returns an opaque handle on success (with *out_error = 0), or NULL on error:
/// -1 = permission denied
/// -2 = permission restricted
/// -3 = AudioQueueNewInput failed (no input device / unsupported format)
/// -4 = AudioQueueStart failed
/// -5 = buffer allocation failed
void *nd_macos_mic_start(uint32_t sample_rate, uint16_t channels, int32_t *out_error) {
    if (out_error) {
        *out_error = 0;
    }

    @autoreleasepool {
        AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (st == AVAuthorizationStatusDenied) {
            if (out_error) *out_error = -1;
            return NULL;
        }
        if (st == AVAuthorizationStatusRestricted) {
            if (out_error) *out_error = -2;
            return NULL;
        }
        if (st == AVAuthorizationStatusNotDetermined) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL granted = NO;
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                     completionHandler:^(BOOL ok) {
                granted = ok;
                dispatch_semaphore_signal(sem);
            }];
            dispatch_time_t waitTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15LL * NSEC_PER_SEC));
            long timedOut = dispatch_semaphore_wait(sem, waitTime);
            if (timedOut != 0 || !granted) {
                if (out_error) *out_error = -1;
                return NULL;
            }
        }
    }

    uint32_t sr = sample_rate == 0 ? 48000u : sample_rate;
    if (sr < 8000u) sr = 8000u;
    if (sr > 96000u) sr = 96000u;
    uint16_t ch = channels == 0 ? 1u : channels;
    if (ch > 2u) ch = 2u;
    size_t frame_bytes = (size_t)ch * 2u;

    NDMacMicContext *ctx = (NDMacMicContext *)calloc(1, sizeof(NDMacMicContext));
    if (!ctx) {
        if (out_error) *out_error = -5;
        return NULL;
    }

    size_t desired_cap = ((size_t)sr * frame_bytes * 400u) / 1000u;
    if (desired_cap < 65536u) {
        desired_cap = 65536u;
    }
    desired_cap = (desired_cap / frame_bytes) * frame_bytes;
    ctx->ring = (uint8_t *)calloc(1, desired_cap);
    if (!ctx->ring) {
        free(ctx);
        if (out_error) *out_error = -5;
        return NULL;
    }
    ctx->ring_cap = desired_cap;
    ctx->frame_bytes = frame_bytes;
    pthread_mutex_init(&ctx->mutex, NULL);
    pthread_cond_init(&ctx->cond, NULL);
    atomic_store(&ctx->running, true);

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = (Float64)sr;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = ch;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = (UInt32)frame_bytes;
    fmt.mBytesPerPacket = (UInt32)frame_bytes;

    OSStatus rc = AudioQueueNewInput(&fmt, nd_mic_input_callback, ctx, NULL, NULL, 0, &ctx->queue);
    if (rc != noErr || ctx->queue == NULL) {
        atomic_store(&ctx->running, false);
        pthread_cond_destroy(&ctx->cond);
        pthread_mutex_destroy(&ctx->mutex);
        free(ctx->ring);
        free(ctx);
        if (out_error) *out_error = -3;
        return NULL;
    }

    // 20ms per AudioQueue buffer for responsive real-time capture
    UInt32 buf_bytes = (UInt32)(((size_t)sr * frame_bytes * 20u) / 1000u);
    if (buf_bytes < 320u) buf_bytes = 320u;
    buf_bytes = (UInt32)((buf_bytes / frame_bytes) * frame_bytes);

    for (int i = 0; i < ND_MIC_NUM_BUFFERS; i++) {
        rc = AudioQueueAllocateBuffer(ctx->queue, buf_bytes, &ctx->buffers[i]);
        if (rc != noErr || ctx->buffers[i] == NULL) {
            atomic_store(&ctx->running, false);
            AudioQueueDispose(ctx->queue, true);
            pthread_cond_destroy(&ctx->cond);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx->ring);
            free(ctx);
            if (out_error) *out_error = -5;
            return NULL;
        }
        rc = AudioQueueEnqueueBuffer(ctx->queue, ctx->buffers[i], 0, NULL);
        if (rc != noErr) {
            atomic_store(&ctx->running, false);
            AudioQueueDispose(ctx->queue, true);
            pthread_cond_destroy(&ctx->cond);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx->ring);
            free(ctx);
            if (out_error) *out_error = -5;
            return NULL;
        }
    }

    rc = AudioQueueStart(ctx->queue, NULL);
    if (rc != noErr) {
        atomic_store(&ctx->running, false);
        AudioQueueDispose(ctx->queue, true);
        pthread_cond_destroy(&ctx->cond);
        pthread_mutex_destroy(&ctx->mutex);
        free(ctx->ring);
        free(ctx);
        if (out_error) *out_error = -4;
        return NULL;
    }

    return (void *)ctx;
}

/// Reads up to `max_bytes` of PCM16LE audio into `out_buf`, waiting up to `timeout_ms`.
/// Returns > 0 (bytes read, aligned to frame size), 0 on timeout with no data, or -1 if stopped/invalid.
int32_t nd_macos_mic_read(void *handle, uint8_t *out_buf, size_t max_bytes, uint32_t timeout_ms) {
    NDMacMicContext *ctx = (NDMacMicContext *)handle;
    if (!ctx || !out_buf || max_bytes < ctx->frame_bytes) {
        return -1;
    }

    size_t target = (max_bytes / ctx->frame_bytes) * ctx->frame_bytes;

    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t total_us = (uint64_t)tv.tv_sec * 1000000ULL + (uint64_t)tv.tv_usec + (uint64_t)timeout_ms * 1000ULL;
    struct timespec deadline;
    deadline.tv_sec = (time_t)(total_us / 1000000ULL);
    deadline.tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);

    pthread_mutex_lock(&ctx->mutex);
    while (ctx->avail < target && atomic_load(&ctx->running)) {
        int rc = pthread_cond_timedwait(&ctx->cond, &ctx->mutex, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }

    size_t avail_aligned = (ctx->avail / ctx->frame_bytes) * ctx->frame_bytes;
    size_t n = avail_aligned < target ? avail_aligned : target;
    if (n == 0) {
        bool alive = atomic_load(&ctx->running);
        pthread_mutex_unlock(&ctx->mutex);
        return alive ? 0 : -1;
    }

    size_t first = ctx->ring_cap - ctx->read_pos;
    if (first > n) {
        first = n;
    }
    memcpy(out_buf, ctx->ring + ctx->read_pos, first);
    if (n > first) {
        memcpy(out_buf + first, ctx->ring, n - first);
    }
    ctx->read_pos = (ctx->read_pos + n) % ctx->ring_cap;
    ctx->avail -= n;
    pthread_mutex_unlock(&ctx->mutex);

    return (int32_t)n;
}

/// Stops and disposes the AudioQueue and frees the capture context.
void nd_macos_mic_stop(void *handle) {
    NDMacMicContext *ctx = (NDMacMicContext *)handle;
    if (!ctx) {
        return;
    }
    atomic_store(&ctx->running, false);
    pthread_mutex_lock(&ctx->mutex);
    pthread_cond_broadcast(&ctx->cond);
    pthread_mutex_unlock(&ctx->mutex);

    if (ctx->queue != NULL) {
        AudioQueueStop(ctx->queue, true);
        AudioQueueDispose(ctx->queue, true);
        ctx->queue = NULL;
    }

    pthread_cond_destroy(&ctx->cond);
    pthread_mutex_destroy(&ctx->mutex);
    free(ctx->ring);
    free(ctx);
}

// =============================================================================
// 2. Optional Virtual Audio Output Playback (e.g. BlackHole / VB-Cable)
// =============================================================================

#define ND_VOUT_NUM_BUFFERS 8
#define ND_VOUT_BUF_BYTES 16384

typedef struct {
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[ND_VOUT_NUM_BUFFERS];
    bool in_use[ND_VOUT_NUM_BUFFERS];
    pthread_mutex_t mutex;
    atomic_bool running;
} NDMacVirtualOutContext;

static void nd_vout_callback(
    void *inUserData,
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer
) {
    (void)inAQ;
    NDMacVirtualOutContext *ctx = (NDMacVirtualOutContext *)inUserData;
    if (!ctx) return;
    pthread_mutex_lock(&ctx->mutex);
    for (int i = 0; i < ND_VOUT_NUM_BUFFERS; i++) {
        if (ctx->buffers[i] == inBuffer) {
            ctx->in_use[i] = false;
            break;
        }
    }
    pthread_mutex_unlock(&ctx->mutex);
}

static bool nd_device_has_output_channels(AudioDeviceID dev) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeOutput,
        0
    };
    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &dataSize) != noErr || dataSize == 0) {
        return false;
    }
    AudioBufferList *list = (AudioBufferList *)malloc(dataSize);
    if (!list) return false;
    bool hasOut = false;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &dataSize, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) {
            if (list->mBuffers[i].mNumberChannels > 0) {
                hasOut = true;
                break;
            }
        }
    }
    free(list);
    return hasOut;
}

static CFStringRef nd_copy_device_string_prop(AudioDeviceID dev, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, 0 };
    CFStringRef str = NULL;
    UInt32 size = sizeof(str);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &str) == noErr && str != NULL) {
        return str;
    }
    return NULL;
}

static bool nd_is_virtual_audio_device_name(NSString *name, NSString *preferred) {
    if (!name || name.length == 0) return false;
    NSString *low = [name lowercaseString];
    if (preferred && preferred.length > 0) {
        NSString *prefLow = [preferred lowercaseString];
        if ([low isEqualToString:prefLow] || [low containsString:prefLow]) {
            return true;
        }
    }
    return [low containsString:@"blackhole"] ||
           [low containsString:@"vb-cable"] ||
           [low containsString:@"vbcable"] ||
           [low containsString:@"nodedeck"] ||
           [low containsString:@"soundflower"];
}

/// Attempts to open an optional macOS virtual audio output device (e.g. BlackHole / VB-Cable)
/// for non-blocking PCM16LE playback. Returns NULL cleanly if none is installed.
void *nd_macos_virtual_out_open(
    uint32_t sample_rate,
    uint16_t channels,
    const char *preferred_name,
    char *out_name_buf,
    size_t out_name_len
) {
    if (out_name_buf && out_name_len > 0) {
        out_name_buf[0] = '\0';
    }

    @autoreleasepool {
        AudioObjectPropertyAddress devAddr = {
            kAudioHardwarePropertyDevices,
            kAudioObjectPropertyScopeGlobal,
            0
        };
        UInt32 dataSize = 0;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devAddr, 0, NULL, &dataSize) != noErr || dataSize == 0) {
            return NULL;
        }
        UInt32 count = dataSize / sizeof(AudioDeviceID);
        AudioDeviceID *devs = (AudioDeviceID *)malloc(dataSize);
        if (!devs) return NULL;
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devAddr, 0, NULL, &dataSize, devs) != noErr) {
            free(devs);
            return NULL;
        }

        NSString *pref = (preferred_name && preferred_name[0] != '\0')
            ? [NSString stringWithUTF8String:preferred_name]
            : nil;

        CFStringRef matchedUID = NULL;
        NSString *matchedName = nil;
        for (UInt32 i = 0; i < count; i++) {
            AudioDeviceID dev = devs[i];
            if (!nd_device_has_output_channels(dev)) {
                continue;
            }
            CFStringRef cfName = nd_copy_device_string_prop(dev, kAudioObjectPropertyName);
            if (!cfName) continue;
            NSString *nsName = (__bridge_transfer NSString *)cfName;
            if (nd_is_virtual_audio_device_name(nsName, pref)) {
                CFStringRef uid = nd_copy_device_string_prop(dev, kAudioDevicePropertyDeviceUID);
                if (uid) {
                    matchedUID = uid;
                    matchedName = nsName;
                    break;
                }
            }
        }
        free(devs);

        if (!matchedUID) {
            return NULL;
        }

        uint32_t sr = sample_rate == 0 ? 48000u : sample_rate;
        uint16_t ch = channels == 0 ? 1u : (channels > 2u ? 2u : channels);

        NDMacVirtualOutContext *ctx = (NDMacVirtualOutContext *)calloc(1, sizeof(NDMacVirtualOutContext));
        if (!ctx) {
            CFRelease(matchedUID);
            return NULL;
        }
        pthread_mutex_init(&ctx->mutex, NULL);
        atomic_store(&ctx->running, true);

        AudioStreamBasicDescription fmt;
        memset(&fmt, 0, sizeof(fmt));
        fmt.mSampleRate = (Float64)sr;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mFramesPerPacket = 1;
        fmt.mChannelsPerFrame = ch;
        fmt.mBitsPerChannel = 16;
        fmt.mBytesPerFrame = ch * 2u;
        fmt.mBytesPerPacket = fmt.mBytesPerFrame;

        OSStatus rc = AudioQueueNewOutput(&fmt, nd_vout_callback, ctx, NULL, NULL, 0, &ctx->queue);
        if (rc != noErr || ctx->queue == NULL) {
            CFRelease(matchedUID);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx);
            return NULL;
        }

        rc = AudioQueueSetProperty(ctx->queue, kAudioQueueProperty_CurrentDevice, &matchedUID, sizeof(matchedUID));
        CFRelease(matchedUID);
        if (rc != noErr) {
            AudioQueueDispose(ctx->queue, true);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx);
            return NULL;
        }

        for (int i = 0; i < ND_VOUT_NUM_BUFFERS; i++) {
            rc = AudioQueueAllocateBuffer(ctx->queue, ND_VOUT_BUF_BYTES, &ctx->buffers[i]);
            if (rc != noErr || ctx->buffers[i] == NULL) {
                AudioQueueDispose(ctx->queue, true);
                pthread_mutex_destroy(&ctx->mutex);
                free(ctx);
                return NULL;
            }
            ctx->in_use[i] = false;
        }

        rc = AudioQueueStart(ctx->queue, NULL);
        if (rc != noErr) {
            AudioQueueDispose(ctx->queue, true);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx);
            return NULL;
        }

        if (out_name_buf && out_name_len > 0 && matchedName) {
            const char *utf8 = [matchedName UTF8String];
            if (utf8) {
                size_t n = strlen(utf8);
                if (n >= out_name_len) n = out_name_len - 1;
                memcpy(out_name_buf, utf8, n);
                out_name_buf[n] = '\0';
            }
        }
        return (void *)ctx;
    }
}

/// Opens the macOS default audio output device (speakers/headphones) for non-blocking
/// PCM16LE playback (used by Co-op Room P2P voice chat RX mixing).
void *nd_macos_default_speaker_open(uint32_t sample_rate, uint16_t channels) {
    @autoreleasepool {
        uint32_t sr = sample_rate == 0 ? 24000u : sample_rate;
        uint16_t ch = channels == 0 ? 1u : (channels > 2u ? 2u : channels);

        NDMacVirtualOutContext *ctx = (NDMacVirtualOutContext *)calloc(1, sizeof(NDMacVirtualOutContext));
        if (!ctx) return NULL;
        pthread_mutex_init(&ctx->mutex, NULL);
        atomic_store(&ctx->running, true);

        AudioStreamBasicDescription fmt;
        memset(&fmt, 0, sizeof(fmt));
        fmt.mSampleRate = (Float64)sr;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mFramesPerPacket = 1;
        fmt.mChannelsPerFrame = ch;
        fmt.mBitsPerChannel = 16;
        fmt.mBytesPerFrame = ch * 2u;
        fmt.mBytesPerPacket = fmt.mBytesPerFrame;

        OSStatus rc = AudioQueueNewOutput(&fmt, nd_vout_callback, ctx, NULL, NULL, 0, &ctx->queue);
        if (rc != noErr || ctx->queue == NULL) {
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx);
            return NULL;
        }
        for (int i = 0; i < ND_VOUT_NUM_BUFFERS; i++) {
            rc = AudioQueueAllocateBuffer(ctx->queue, ND_VOUT_BUF_BYTES, &ctx->buffers[i]);
            if (rc != noErr || ctx->buffers[i] == NULL) {
                AudioQueueDispose(ctx->queue, true);
                pthread_mutex_destroy(&ctx->mutex);
                free(ctx);
                return NULL;
            }
            ctx->in_use[i] = false;
        }
        rc = AudioQueueStart(ctx->queue, NULL);
        if (rc != noErr) {
            AudioQueueDispose(ctx->queue, true);
            pthread_mutex_destroy(&ctx->mutex);
            free(ctx);
            return NULL;
        }
        return (void *)ctx;
    }
}

/// Non-blocking PCM16LE write to the optional macOS virtual audio output device.
/// Returns true if queued (or safely dropped due to full queue), false if queue failed.
bool nd_macos_virtual_out_write(void *handle, const uint8_t *data, size_t len) {
    NDMacVirtualOutContext *ctx = (NDMacVirtualOutContext *)handle;
    if (!ctx || !atomic_load(&ctx->running) || !ctx->queue) {
        return false;
    }
    if (!data || len == 0) {
        return true;
    }

    size_t offset = 0;
    while (offset < len) {
        size_t chunk = len - offset;
        if (chunk > ND_VOUT_BUF_BYTES) {
            chunk = ND_VOUT_BUF_BYTES;
        }

        int slot = -1;
        pthread_mutex_lock(&ctx->mutex);
        for (int i = 0; i < ND_VOUT_NUM_BUFFERS; i++) {
            if (!ctx->in_use[i]) {
                ctx->in_use[i] = true;
                slot = i;
                break;
            }
        }
        pthread_mutex_unlock(&ctx->mutex);

        if (slot < 0) {
            // Queue full: drop cleanly without ever blocking the receiver thread.
            return true;
        }

        AudioQueueBufferRef buf = ctx->buffers[slot];
        memcpy(buf->mAudioData, data + offset, chunk);
        buf->mAudioDataByteSize = (UInt32)chunk;
        OSStatus rc = AudioQueueEnqueueBuffer(ctx->queue, buf, 0, NULL);
        if (rc != noErr) {
            pthread_mutex_lock(&ctx->mutex);
            ctx->in_use[slot] = false;
            pthread_mutex_unlock(&ctx->mutex);
            return false;
        }
        offset += chunk;
    }
    return true;
}

/// Stops and disposes the optional macOS virtual audio output queue.
void nd_macos_virtual_out_close(void *handle) {
    NDMacVirtualOutContext *ctx = (NDMacVirtualOutContext *)handle;
    if (!ctx) return;
    atomic_store(&ctx->running, false);
    if (ctx->queue != NULL) {
        AudioQueueStop(ctx->queue, true);
        AudioQueueDispose(ctx->queue, true);
        ctx->queue = NULL;
    }
    pthread_mutex_destroy(&ctx->mutex);
    free(ctx);
}
