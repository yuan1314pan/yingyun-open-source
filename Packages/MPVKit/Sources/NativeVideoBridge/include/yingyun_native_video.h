#ifndef YINGYUN_NATIVE_VIDEO_H
#define YINGYUN_NATIVE_VIDEO_H
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
#define YY_NATIVE_VIDEO_ABI 1
// Callback borrows buffer only until return. Retain it before asynchronously using it.
typedef struct yy_video_frame {
    CVPixelBufferRef pixel_buffer;
    double pts;
    double duration;
    uint64_t generation;
    bool hardware;
    bool composited;
} yy_video_frame;
// Independent transparent subtitle layer frame (libass / PGS / VobSub).
// Callback borrows image only until return (NULL clears current subtitle).
typedef struct yy_subtitle_frame {
    CGImageRef image;
    int canvas_width;
    int canvas_height;
    uint64_t generation;
} yy_subtitle_frame;
typedef void (*yy_video_callback)(void *, const yy_video_frame *);
typedef void (*yy_video_event_callback)(void *, int, int64_t, int64_t);
typedef void (*yy_subtitle_callback)(void *, const yy_subtitle_frame *);
// state: 0 playback ready; 1 display ready; 2 video visible.
// events: 1 configuration; 2 hardware device; 3 conversion error; 4 counters.
int yy_bridge_abi(void);
void *yy_bridge_create(const char *, yy_video_callback, yy_video_event_callback, void *);
void yy_bridge_close(void *);
void yy_bridge_set_state(void *, int, bool);
void yy_bridge_reset(void *);
uint64_t yy_bridge_generation(void *);
void yy_bridge_diagnostics(void *, bool);
void yy_bridge_set_4k_limit(void *, bool);
void yy_bridge_set_subtitle_callback(void *, yy_subtitle_callback);
#ifdef __cplusplus
}
#endif
#endif
