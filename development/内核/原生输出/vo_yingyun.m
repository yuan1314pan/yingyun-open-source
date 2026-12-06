/* YingYun native iOS output for mpv 0.37.0. LGPL-2.1-or-later. */
#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <CoreVideo/CVMetalTextureCache.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurfaceRef.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <libavutil/hwcontext.h>
#include <libavutil/log.h>
#include <libavutil/frame.h>
#include <libavutil/pixdesc.h>
#include <libavutil/mastering_display_metadata.h>
#include <libswscale/swscale.h>
#include "config.h"
#include "common/common.h"
#include "common/msg.h"
#include "options/m_option.h"
#include "osdep/timer.h"
#include "sub/osd.h"
#include "video/mp_image.h"
#include "video/mp_image_pool.h"
#include "video/hwdec.h"
#include "video/fmt-conversion.h"
#include "vo.h"
#include "yingyun_native_video.h"
#define YY_EXPORT __attribute__((visibility("default")))

struct yy_output {
    char *token;
    pthread_mutex_t lock;
    pthread_cond_t idle;
    atomic_int references;
    bool closed, state[3], diagnostics, limit_4k, trim_dovi;
    int dovi_profile;
    unsigned callbacks;
    uint64_t generation;
    yy_video_callback frame;
    yy_video_event_callback event;
    yy_subtitle_callback subtitle;
    void *user;
    struct vo *vo;
    struct yy_output *next;
};
static pthread_mutex_t registry_lock = PTHREAD_MUTEX_INITIALIZER;
static struct yy_output *registry;
static void output_unref(struct yy_output *o) {
    if (atomic_fetch_sub(&o->references, 1) != 1) return;
    pthread_cond_destroy(&o->idle); pthread_mutex_destroy(&o->lock);
    free(o->token); free(o);
}
static struct yy_output *output_acquire(const char *token) {
    pthread_mutex_lock(&registry_lock);
    struct yy_output *o = registry;
    while (o && strcmp(o->token, token)) o = o->next;
    if (o) atomic_fetch_add(&o->references, 1);
    pthread_mutex_unlock(&registry_lock);
    return o;
}
YY_EXPORT int mpv_yy_native_abi(void) { return YY_NATIVE_VIDEO_ABI; }
YY_EXPORT void *mpv_yy_native_create(const char *token, yy_video_callback f,
                                    yy_video_event_callback e, void *user) {
    if (!token || !f) return NULL;
    struct yy_output *o = calloc(1, sizeof(*o));
    if (!o) return NULL;
    o->token = strdup(token);
    if (!o->token) { free(o); return NULL; }
    pthread_mutex_init(&o->lock, NULL); pthread_cond_init(&o->idle, NULL);
    atomic_init(&o->references, 1); o->frame = f; o->event = e; o->user = user;
    o->state[1] = o->state[2] = true;
    pthread_mutex_lock(&registry_lock);
    for (struct yy_output *it = registry; it; it = it->next) {
        if (!strcmp(it->token, token)) { pthread_mutex_unlock(&registry_lock); output_unref(o); return NULL; }
    }
    o->next = registry; registry = o;
    pthread_mutex_unlock(&registry_lock);
    return o;
}
YY_EXPORT void mpv_yy_native_close(void *ptr) {
    struct yy_output *o = ptr;
    pthread_mutex_lock(&registry_lock);
    struct yy_output **it = &registry;
    while (*it && *it != o) it = &(*it)->next;
    if (*it) *it = o->next;
    pthread_mutex_unlock(&registry_lock);
    pthread_mutex_lock(&o->lock);
    o->closed = true; o->frame = NULL; o->event = NULL; o->subtitle = NULL;
    // Swift callbacks only retain a packet and enqueue work; never wait on main/VO.
    while (o->callbacks) pthread_cond_wait(&o->idle, &o->lock);
    o->user = NULL;
    pthread_mutex_unlock(&o->lock);
    output_unref(o);
}
YY_EXPORT void mpv_yy_native_set_state(void *ptr, int state, bool value) {
    struct yy_output *o = ptr;
    if (state < 0 || state > 2) return;
    pthread_mutex_lock(&o->lock);
    bool changed = o->state[state] != value;
    o->state[state] = value;
    if (changed && !value && state == 2) {
        o->trim_dovi = true;
        if (!o->closed && o->vo) vo_wakeup(o->vo);
    }
    // vo_event only wakes the VO; no synchronous callback into this object.
    if (changed && value && !o->closed && o->vo) vo_event(o->vo, VO_EVENT_EXPOSE);
    pthread_mutex_unlock(&o->lock);
}
YY_EXPORT void mpv_yy_native_set_4k_limit(void *ptr, bool enabled) {
    struct yy_output *o = ptr;
    if (!o) return;
    pthread_mutex_lock(&o->lock);
    if (!o->closed) o->limit_4k = enabled;
    pthread_mutex_unlock(&o->lock);
}
YY_EXPORT void mpv_yy_native_set_subtitle_callback(void *ptr, yy_subtitle_callback cb) {
    struct yy_output *o = ptr;
    if (!o) return;
    pthread_mutex_lock(&o->lock);
    if (!o->closed) o->subtitle = cb;
    pthread_mutex_unlock(&o->lock);
}
YY_EXPORT void mpv_yy_native_set_dovi_profile(void *ptr, int profile) {
    struct yy_output *o = ptr;
    pthread_mutex_lock(&o->lock);
    if (!o->closed) o->dovi_profile = profile;
    pthread_mutex_unlock(&o->lock);
}
YY_EXPORT void mpv_yy_native_reset(void *ptr) {
    struct yy_output *o = ptr;
    pthread_mutex_lock(&o->lock); o->generation++; o->state[0] = false; pthread_mutex_unlock(&o->lock);
}
YY_EXPORT uint64_t mpv_yy_native_generation(void *ptr) {
    struct yy_output *o = ptr;
    pthread_mutex_lock(&o->lock); uint64_t value = o->generation; pthread_mutex_unlock(&o->lock);
    return value;
}
YY_EXPORT void mpv_yy_native_diagnostics(void *ptr, bool enabled) {
    struct yy_output *o = ptr;
    pthread_mutex_lock(&o->lock); o->diagnostics = enabled; pthread_mutex_unlock(&o->lock);
}
static bool output_ready(struct yy_output *o, uint64_t *generation) {
    pthread_mutex_lock(&o->lock);
    bool ready = !o->closed && o->state[0] && o->state[1] && o->state[2];
    *generation = o->generation;
    pthread_mutex_unlock(&o->lock);
    return ready;
}
static void callback_done(struct yy_output *o) {
    pthread_mutex_lock(&o->lock);
    if (--o->callbacks == 0) pthread_cond_broadcast(&o->idle);
    pthread_mutex_unlock(&o->lock);
}
static void emit_event(struct yy_output *o, int kind, int64_t a, int64_t b) {
    pthread_mutex_lock(&o->lock);
    yy_video_event_callback cb = !o->closed && (o->diagnostics || kind == 7 || kind == 3) ? o->event : NULL;
    void *user = o->user;
    if (cb) o->callbacks++;
    pthread_mutex_unlock(&o->lock);
    if (cb) { cb(user, kind, a, b); callback_done(o); }
}
static void emit_frame(struct yy_output *o, const yy_video_frame *frame) {
    pthread_mutex_lock(&o->lock);
    yy_video_callback cb = !o->closed && o->generation == frame->generation &&
        o->state[0] && o->state[1] && o->state[2] ? o->frame : NULL;
    void *user = o->user;
    if (cb) o->callbacks++;
    pthread_mutex_unlock(&o->lock);
    if (cb) { cb(user, frame); callback_done(o); }
}
static void emit_subtitle(struct yy_output *o, const yy_subtitle_frame *sub) {
    pthread_mutex_lock(&o->lock);
    yy_subtitle_callback cb = !o->closed && o->generation == sub->generation &&
        o->state[0] && o->state[1] && o->state[2] ? o->subtitle : NULL;
    void *user = o->user;
    if (cb) o->callbacks++;
    pthread_mutex_unlock(&o->lock);
    if (cb) { cb(user, sub); callback_done(o); }
}
static bool has_subtitle_callback(struct yy_output *o) {
    pthread_mutex_lock(&o->lock);
    bool enabled = !o->closed && o->subtitle != NULL;
    pthread_mutex_unlock(&o->lock);
    return enabled;
}

struct priv {
    char *token;
    bool decode_benchmark;
    int64_t benchmark_start;
    unsigned benchmark_native, benchmark_other;
    struct yy_output *output;
    struct mp_hwdec_ctx hw;
    struct mp_image_pool *downloads;
    struct SwsContext *sws;
    CVPixelBufferPoolRef software_pool, composite_pool, scale_pool;
    int scale_w, scale_h, logged_w, logged_h;
    OSType scale_format;
    int sw_w, sw_h, comp_w, comp_h;
    OSType sw_format, comp_format;
    void *ci_context, *subtitle_cache;
    VTPixelTransferSessionRef transfer_session;
    void    *mtl_device, *mtl_queue, *mtl_pipeline, *mtl_cache;
    bool     mtl_ready;
    void *dovi_pipeline;
    CVPixelBufferPoolRef dovi_pool;
    int dovi_w, dovi_h;
    OSType dovi_format;
    int dovi_limit, dovi_limit_override;
    int64_t dovi_pause_trim_ns;
    unsigned dovi_pool_misses, dovi_surface_count;
    IOSurfaceID dovi_surfaces[6];
    size_t dovi_surface_bytes;
    bool dovi_defer_gpu;
    void *dovi_command;
    CVPixelBufferRef dovi_input;
    CVMetalTextureRef dovi_textures[4];
    int64_t dovi_ns, dovi_max_ns, dovi_wait_ns, dovi_wait_max_ns;
    double dovi_gpu_ms;
    unsigned dovi_completed;
    unsigned dovi_frames, dovi_native_frames;
    bool     transfer_configured;
    int64_t  stat_scale_ns, stat_vt_ns, stat_draw_ns;
    int64_t  stat_scale_max, stat_vt_max, stat_draw_max;
    int      stat_scale_n;
    int64_t  stat_draw_start;
    int64_t subtitle_change;
    int subtitle_w, subtitle_h;
    CGImageRef subtitle_cgimage;
    int64_t subtitle_emitted_change;
    int subtitle_emitted_w, subtitle_emitted_h;
    uint64_t subtitle_emitted_gen;
    bool pending_sub_valid;
    yy_subtitle_frame pending_sub;
    yy_video_frame pending;
    int last_error;
    bool pool_busy;
    int64_t last_report;
    uint64_t hardware, software, composited, dropped;

    // 调度诊断（5 秒）
    bool     stat_started;
    int64_t  stat_in;
    int64_t  stat_prepared;
    int64_t  stat_late;
    int64_t  stat_emitted;
    int      stat_pts_n, stat_arr_n;
    double   stat_pts_sum, stat_pts_max;
    double   stat_arr_sum, stat_arr_max;
    double   stat_drift_sum, stat_drift_max;
    double   stat_last_pts, stat_last_arr;
    double   stat_first_pts, stat_first_arr;
};
static bool finish_dovi_command(struct priv *p) {
    if (!p->dovi_command) return true;
    id<MTLCommandBuffer> command = CFBridgingRelease(p->dovi_command);
    p->dovi_command = NULL;
    int64_t start = mp_time_ns();
    [command waitUntilCompleted];
    int64_t elapsed = mp_time_ns() - start;
    p->dovi_wait_ns += elapsed;
    p->dovi_wait_max_ns = MPMAX(p->dovi_wait_max_ns, elapsed);
    bool success = command.status == MTLCommandBufferStatusCompleted;
    if (success) {
        p->dovi_completed++;
        if (command.GPUStartTime > 0 && command.GPUEndTime >= command.GPUStartTime)
            p->dovi_gpu_ms += (command.GPUEndTime - command.GPUStartTime) * 1000;
    }
    for (int i = 0; i < 4; i++) {
        if (p->dovi_textures[i]) CFRelease(p->dovi_textures[i]);
        p->dovi_textures[i] = NULL;
    }
    CVPixelBufferRelease(p->dovi_input);
    p->dovi_input = NULL;
    return success;
}
static void release_pending(struct priv *p) {
    finish_dovi_command(p);
    if (p->pending.pixel_buffer) CVPixelBufferRelease(p->pending.pixel_buffer);
    p->pending = (yy_video_frame){0};
    if (p->pending_sub.image) CGImageRelease(p->pending_sub.image);
    p->pending_sub = (yy_subtitle_frame){0};
    p->pending_sub_valid = false;
}
static void trim_dovi_pool(struct priv *p) {
    if (!p->dovi_pool) return;
    if (p->mtl_cache) CVMetalTextureCacheFlush(p->mtl_cache, 0);
    CVPixelBufferPoolFlush(p->dovi_pool, kCVPixelBufferPoolFlushExcessBuffers);
    p->dovi_surface_count = 0;
    p->dovi_surface_bytes = 0;
}
static CVPixelBufferRef pool_buffer(CVPixelBufferPoolRef *pool, int *old_w, int *old_h,
                                   OSType *old_format, int w, int h, OSType format,
                                   int limit_count, bool *busy) {
    if (*pool && (*old_w != w || *old_h != h || *old_format != format)) {
        CVPixelBufferPoolRelease(*pool); *pool = NULL;
    }
    if (!*pool) {
        NSDictionary *attributes = @{
            (id)kCVPixelBufferWidthKey: @(w), (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferPixelFormatTypeKey: @(format),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, pool)) return NULL;
        *old_w = w; *old_h = h; *old_format = format;
    }
    CVPixelBufferRef result = NULL;
    NSDictionary *limit = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @(limit_count)};
    CVReturn status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, *pool,
            (__bridge CFDictionaryRef)limit, &result);
    if (status) {
        if (status == kCVReturnWouldExceedAllocationThreshold) *busy = true;
        return NULL;
    }
    return result;
}
static void attach(CVPixelBufferRef buffer, CFStringRef key, CFTypeRef value) {
    if (value) CVBufferSetAttachment(buffer, key, value, kCVAttachmentMode_ShouldPropagate);
}
static void copy_static_color_attachments(CVPixelBufferRef source, CVPixelBufferRef target) {
    CFStringRef keys[] = {kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
        kCVImageBufferYCbCrMatrixKey, kCVImageBufferPixelAspectRatioKey,
        kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        CFTypeRef value = CVBufferCopyAttachment(source, keys[i], NULL);
        attach(target, keys[i], value);
        if (value) CFRelease(value);
    }
}
static void store_be16(uint8_t *p, unsigned value) { p[0] = value >> 8; p[1] = value; }
static void store_be32(uint8_t *p, uint32_t value) { p[0] = value >> 24; p[1] = value >> 16; p[2] = value >> 8; p[3] = value; }
static unsigned scaled_rational(AVRational value, double scale, unsigned limit) {
    double result = value.den ? av_q2d(value) * scale : 0;
    return isfinite(result) ? (unsigned)llround(fmin(limit, fmax(0, result))) : 0;
}
static void attach_hdr(CVPixelBufferRef buffer, AVFrame *f) {
    AVFrameSideData *side = av_frame_get_side_data(f, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
    if (side && side->size >= sizeof(AVMasteringDisplayMetadata)) {
        AVMasteringDisplayMetadata *m = (void *)side->data;
        if (m->has_primaries && m->has_luminance) {
            uint8_t bytes[24] = {0}; const int gbr[] = {1, 2, 0};
            for (int c = 0; c < 3; c++) for (int xy = 0; xy < 2; xy++)
                store_be16(bytes + c * 4 + xy * 2, scaled_rational(m->display_primaries[gbr[c]][xy], 50000, 65535));
            store_be16(bytes + 12, scaled_rational(m->white_point[0], 50000, 65535));
            store_be16(bytes + 14, scaled_rational(m->white_point[1], 50000, 65535));
            store_be32(bytes + 16, scaled_rational(m->max_luminance, 10000, UINT32_MAX));
            store_be32(bytes + 20, scaled_rational(m->min_luminance, 10000, UINT32_MAX));
            NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
            attach(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, (__bridge CFDataRef)data);
        }
    }
    side = av_frame_get_side_data(f, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
    if (side && side->size >= sizeof(AVContentLightMetadata)) {
        AVContentLightMetadata *m = (void *)side->data;
        uint8_t bytes[4]; store_be16(bytes, FFMIN(m->MaxCLL, 65535)); store_be16(bytes + 2, FFMIN(m->MaxFALL, 65535));
        NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
        attach(buffer, kCVImageBufferContentLightLevelInfoKey, (__bridge CFDataRef)data);
    }
}
static void attach_colors(CVPixelBufferRef buffer, AVFrame *f) {
    CFStringRef primaries = NULL, transfer = NULL, matrix = NULL;
    switch (f->color_primaries) {
        case AVCOL_PRI_BT709: primaries = kCVImageBufferColorPrimaries_ITU_R_709_2; break;
        case AVCOL_PRI_BT2020: primaries = kCVImageBufferColorPrimaries_ITU_R_2020; break;
        case AVCOL_PRI_SMPTE432: primaries = kCVImageBufferColorPrimaries_P3_D65; break;
        case AVCOL_PRI_SMPTE170M: primaries = kCVImageBufferColorPrimaries_SMPTE_C; break;
        case AVCOL_PRI_BT470BG: primaries = kCVImageBufferColorPrimaries_EBU_3213; break;
        default: break;
    }
    switch (f->color_trc) {
        case AVCOL_TRC_BT709: case AVCOL_TRC_SMPTE170M: transfer = kCVImageBufferTransferFunction_ITU_R_709_2; break;
        case AVCOL_TRC_SMPTE2084: transfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ; break;
        case AVCOL_TRC_ARIB_STD_B67: transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG; break;
        case AVCOL_TRC_IEC61966_2_1: transfer = kCVImageBufferTransferFunction_sRGB; break;
        case AVCOL_TRC_LINEAR: transfer = kCVImageBufferTransferFunction_Linear; break;
        default: break;
    }
    switch (f->colorspace) {
        case AVCOL_SPC_BT709: matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2; break;
        case AVCOL_SPC_SMPTE170M: case AVCOL_SPC_BT470BG: matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4; break;
        case AVCOL_SPC_BT2020_NCL: case AVCOL_SPC_BT2020_CL: matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020; break;
        case AVCOL_SPC_SMPTE240M: matrix = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995; break;
        default: break;
    }
    attach(buffer, kCVImageBufferColorPrimariesKey, primaries);
    attach(buffer, kCVImageBufferTransferFunctionKey, transfer);
    attach(buffer, kCVImageBufferYCbCrMatrixKey, matrix);
    if (f->sample_aspect_ratio.num > 0 && f->sample_aspect_ratio.den > 0) {
        NSDictionary *aspect = @{
            (id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey: @(f->sample_aspect_ratio.num),
            (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey: @(f->sample_aspect_ratio.den)
        };
        attach(buffer, kCVImageBufferPixelAspectRatioKey, (__bridge CFDictionaryRef)aspect);
    }
    if (f->crop_left + f->crop_right < f->width && f->crop_top + f->crop_bottom < f->height) {
        NSDictionary *aperture = @{
            (id)kCVImageBufferCleanApertureWidthKey: @(f->width - f->crop_left - f->crop_right),
            (id)kCVImageBufferCleanApertureHeightKey: @(f->height - f->crop_top - f->crop_bottom),
            (id)kCVImageBufferCleanApertureHorizontalOffsetKey: @(((double)f->crop_left - f->crop_right) / 2),
            (id)kCVImageBufferCleanApertureVerticalOffsetKey: @(((double)f->crop_top - f->crop_bottom) / 2)
        };
        attach(buffer, kCVImageBufferCleanApertureKey, (__bridge CFDictionaryRef)aperture);
    }
    attach_hdr(buffer, f);
    // Native VT buffers keep their existing dynamic metadata. Software conversion
    // must not invent Dolby Vision RPU data from unrelated FFmpeg side-data layouts.
}
static CVPixelBufferRef convert_software(struct priv *p, struct mp_image *image) {
    AVFrame *f = mp_image_to_av_frame(image);
    if (!f) return NULL;
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(f->format);
    bool high = desc && desc->comp[0].depth > 8;
    bool full = f->color_range == AVCOL_RANGE_JPEG;
    OSType cvformat = high ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                          : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    enum AVPixelFormat target = high ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
    CVPixelBufferRef buffer = pool_buffer(&p->software_pool, &p->sw_w, &p->sw_h,
                                         &p->sw_format, f->width, f->height, cvformat, 6, &p->pool_busy);
    if (!buffer) { av_frame_free(&f); return NULL; }
    CVBufferRemoveAllAttachments(buffer);
    if (CVPixelBufferLockBaseAddress(buffer, 0)) { CVPixelBufferRelease(buffer); av_frame_free(&f); return NULL; }
    p->sws = sws_getCachedContext(p->sws, f->width, f->height, f->format,
                                f->width, f->height, target, SWS_BILINEAR, NULL, NULL, NULL);
    int ret = -1;
    if (p->sws) {
        bool hdr = f->color_trc == AVCOL_TRC_SMPTE2084 ||
                   f->color_trc == AVCOL_TRC_ARIB_STD_B67 ||
                   f->color_primaries == AVCOL_PRI_BT2020;
        int cs = f->colorspace == AVCOL_SPC_BT709 ? SWS_CS_ITU709 :
                 (f->colorspace == AVCOL_SPC_BT2020_NCL || f->colorspace == AVCOL_SPC_BT2020_CL || hdr) ? SWS_CS_BT2020 : SWS_CS_ITU601;
        const int *coeff = sws_getCoefficients(cs);
        sws_setColorspaceDetails(p->sws, coeff, full, coeff, full, 0, 1 << 16, 1 << 16);
        uint8_t *planes[4] = {CVPixelBufferGetBaseAddressOfPlane(buffer, 0), CVPixelBufferGetBaseAddressOfPlane(buffer, 1)};
        int strides[4] = {(int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)};
        ret = sws_scale(p->sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, planes, strides);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (ret != f->height) { CVPixelBufferRelease(buffer); buffer = NULL; }
    if (buffer) attach_colors(buffer, f);
    av_frame_free(&f);
    return buffer;
}
static CIImage *subtitle_image(struct vo *vo, struct mp_image *image) {
    struct priv *p = vo->priv;
    const bool formats[SUBBITMAP_COUNT] = {[SUBBITMAP_LIBASS] = true, [SUBBITMAP_BGRA] = true};
    struct mp_osd_res res = osd_res_from_image_params(&image->params);
    struct sub_bitmap_list *list = osd_render(vo->osd, res, image->pts, OSD_DRAW_SUB_ONLY, formats);
    if (!list) return nil;
    if (p->subtitle_change == list->change_id && p->subtitle_w == res.w && p->subtitle_h == res.h) {
        talloc_free(list); return (__bridge CIImage *)p->subtitle_cache;
    }
    CIImage *overlay = nil;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    for (int n = 0; n < list->num_items; n++) {
        struct sub_bitmaps *group = list->items[n];
        for (int i = 0; i < group->num_parts; i++) {
            struct sub_bitmap *b = &group->parts[i];
            if (!b->bitmap || b->w <= 0 || b->h <= 0 || b->dw <= 0 || b->dh <= 0 || b->stride <= 0) continue;
            NSData *data = nil; size_t stride = b->stride;
            if (group->format == SUBBITMAP_LIBASS) {
                stride = (size_t)b->w * 4;
                if ((size_t)b->h > SIZE_MAX / stride) continue;
                NSMutableData *rgba = [NSMutableData dataWithLength:stride * b->h];
                uint8_t *dst = rgba.mutableBytes; const uint8_t *mask = b->bitmap;
                uint32_t c = b->libass.color;
                unsigned opacity = 255 - (c & 255), r = c >> 24, g = (c >> 16) & 255, blue = (c >> 8) & 255;
                for (int y = 0; y < b->h; y++) for (int x = 0; x < b->w; x++) {
                    unsigned a = (mask[(size_t)y * b->stride + x] * opacity + 127) / 255;
                    uint8_t *px = dst + (size_t)y * stride + x * 4;
                    px[0] = (blue * a + 127) / 255; px[1] = (g * a + 127) / 255;
                    px[2] = (r * a + 127) / 255; px[3] = a;
                }
                data = rgba;
            } else if (group->format == SUBBITMAP_BGRA) {
                if (stride < (size_t)b->w * 4 || (size_t)b->h > SIZE_MAX / stride) continue;
                data = [NSData dataWithBytes:b->bitmap length:stride * b->h];
            }
            if (!data) continue;
            CIImage *part = [CIImage imageWithBitmapData:data bytesPerRow:stride
                size:CGSizeMake(b->w, b->h) format:kCIFormatBGRA8 colorSpace:srgb];
            // mpv bitmap coordinates have a top-left origin; Core Image uses bottom-left.
            part = [part imageByApplyingTransform:CGAffineTransformMakeScale((double)b->dw/b->w, (double)b->dh/b->h)];
            part = [part imageByApplyingTransform:CGAffineTransformMakeTranslation(b->x, res.h - b->y - b->dh)];
            overlay = overlay ? [part imageByCompositingOverImage:overlay] : part;
        }
    }
    CGColorSpaceRelease(srgb);
    if (p->subtitle_cache) { (void)CFBridgingRelease(p->subtitle_cache); p->subtitle_cache = NULL; }
    if (overlay) p->subtitle_cache = (void *)CFBridgingRetain(overlay);
    p->subtitle_change = list->change_id; p->subtitle_w = res.w; p->subtitle_h = res.h;
    talloc_free(list);
    return overlay;
}
// Render libass / PGS / VobSub subtitles directly into a standalone transparent sRGB CGImage.
// Only re-rasterizes when mpv's OSD change_id or canvas size changes; video frames stay 100% untouched.
static CGImageRef render_subtitle_cgimage(struct vo *vo, struct mp_image *image,
                                          int *out_w, int *out_h, int64_t *out_change) {
    struct priv *p = vo->priv;
    const bool formats[SUBBITMAP_COUNT] = {[SUBBITMAP_LIBASS] = true, [SUBBITMAP_BGRA] = true};
    struct mp_osd_res res = osd_res_from_image_params(&image->params);
    *out_w = res.w; *out_h = res.h; *out_change = 0;
    if (res.w <= 0 || res.h <= 0) {
        if (p->subtitle_cgimage) { CGImageRelease(p->subtitle_cgimage); p->subtitle_cgimage = NULL; }
        return NULL;
    }
    struct sub_bitmap_list *list = osd_render(vo->osd, res, image->pts, OSD_DRAW_SUB_ONLY, formats);
    if (!list) {
        if (p->subtitle_cgimage) { CGImageRelease(p->subtitle_cgimage); p->subtitle_cgimage = NULL; }
        p->subtitle_change = -1; p->subtitle_w = res.w; p->subtitle_h = res.h;
        return NULL;
    }
    *out_change = list->change_id;
    if (p->subtitle_change == list->change_id && p->subtitle_w == res.w && p->subtitle_h == res.h) {
        talloc_free(list);
        return p->subtitle_cgimage;
    }
    bool has_parts = false;
    for (int n = 0; n < list->num_items && !has_parts; n++) {
        struct sub_bitmaps *group = list->items[n];
        for (int i = 0; i < group->num_parts; i++) {
            struct sub_bitmap *b = &group->parts[i];
            if (b->bitmap && b->w > 0 && b->h > 0 && b->dw > 0 && b->dh > 0 && b->stride > 0) {
                has_parts = true; break;
            }
        }
    }
    if (p->subtitle_cgimage) { CGImageRelease(p->subtitle_cgimage); p->subtitle_cgimage = NULL; }
    if (!has_parts) {
        p->subtitle_change = list->change_id; p->subtitle_w = res.w; p->subtitle_h = res.h;
        talloc_free(list);
        return NULL;
    }
    // Cap standalone subtitle backing store at 1920px max edge for 4K/8K streams to bound memory.
    int cw = res.w, ch = res.h;
    const int max_edge = 1920;
    if (cw > max_edge || ch > max_edge) {
        double scale = fmin((double)max_edge / cw, (double)max_edge / ch);
        cw = FFMAX(2, (int)llround(cw * scale));
        ch = FFMAX(2, (int)llround(ch * scale));
    }
    double sx = (double)cw / res.w, sy = (double)ch / res.h;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo bitmap_info = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)cw, (size_t)ch, 8, (size_t)cw * 4, srgb, bitmap_info);
    if (ctx) {
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        for (int n = 0; n < list->num_items; n++) {
            struct sub_bitmaps *group = list->items[n];
            for (int i = 0; i < group->num_parts; i++) {
                struct sub_bitmap *b = &group->parts[i];
                if (!b->bitmap || b->w <= 0 || b->h <= 0 || b->dw <= 0 || b->dh <= 0 || b->stride <= 0) continue;
                NSData *data = nil; size_t stride = (size_t)b->stride;
                if (group->format == SUBBITMAP_LIBASS) {
                    stride = (size_t)b->w * 4;
                    if ((size_t)b->h > SIZE_MAX / stride) continue;
                    NSMutableData *bgra = [NSMutableData dataWithLength:stride * (size_t)b->h];
                    uint8_t *dst = bgra.mutableBytes; const uint8_t *mask = b->bitmap;
                    uint32_t c = b->libass.color;
                    unsigned opacity = 255 - (c & 255), r = c >> 24, g = (c >> 16) & 255, blue = (c >> 8) & 255;
                    for (int y = 0; y < b->h; y++) for (int x = 0; x < b->w; x++) {
                        unsigned a = (mask[(size_t)y * (size_t)b->stride + x] * opacity + 127) / 255;
                        uint8_t *px = dst + (size_t)y * stride + x * 4;
                        px[0] = (blue * a + 127) / 255; px[1] = (g * a + 127) / 255;
                        px[2] = (r * a + 127) / 255; px[3] = a;
                    }
                    data = bgra;
                } else if (group->format == SUBBITMAP_BGRA) {
                    if (stride < (size_t)b->w * 4 || (size_t)b->h > SIZE_MAX / stride) continue;
                    data = [NSData dataWithBytes:b->bitmap length:stride * (size_t)b->h];
                }
                if (!data) continue;
                CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
                if (!provider) continue;
                CGImageRef part = CGImageCreate((size_t)b->w, (size_t)b->h, 8, 32, stride, srgb,
                                                bitmap_info, provider, NULL, true, kCGRenderingIntentDefault);
                CGDataProviderRelease(provider);
                if (!part) continue;
                CGRect rect = CGRectMake(b->x * sx, (res.h - b->y - b->dh) * sy, b->dw * sx, b->dh * sy);
                CGContextDrawImage(ctx, rect, part);
                CGImageRelease(part);
            }
        }
        p->subtitle_cgimage = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(srgb);
    p->subtitle_change = list->change_id; p->subtitle_w = res.w; p->subtitle_h = res.h;
    talloc_free(list);
    return p->subtitle_cgimage;
}
static CVPixelBufferRef composite(struct priv *p, CVPixelBufferRef input, CIImage *overlay) {
    int w = (int)CVPixelBufferGetWidth(input), h = (int)CVPixelBufferGetHeight(input);
    OSType format = CVPixelBufferGetPixelFormatType(input);
    CVPixelBufferRef target = pool_buffer(&p->composite_pool, &p->comp_w, &p->comp_h,
                                         &p->comp_format, w, h, format, 6, &p->pool_busy);
    if (!target) return NULL;
    CVBufferRemoveAllAttachments(target);
    copy_static_color_attachments(input, target);
    CFTypeRef transfer = CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, NULL);
    CFTypeRef primaries = CVBufferCopyAttachment(input, kCVImageBufferColorPrimariesKey, NULL);
    CGColorSpaceRef explicit_color = NULL;
    if (primaries && CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_2020) && transfer) {
        if (CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ))
            explicit_color = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        else if (CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG))
            explicit_color = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_HLG);
    }
    if (transfer) CFRelease(transfer);
    if (primaries) CFRelease(primaries);
    CGColorSpaceRef color = explicit_color ?: CVImageBufferGetColorSpace(input);
    @try {
        CIContext *context = (__bridge CIContext *)p->ci_context;
        if (!context) {
            context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO,
                kCIContextUseSoftwareRenderer: @NO, kCIContextWorkingFormat: @(kCIFormatRGBAh)}];
            p->ci_context = (void *)CFBridgingRetain(context);
        }
        NSDictionary *options = color ? @{kCIImageColorSpace: (__bridge id)color} : nil;
        CIImage *video = [CIImage imageWithCVPixelBuffer:input options:options];
        CIImage *result = [[overlay imageByCompositingOverImage:video] imageByCroppingToRect:CGRectMake(0, 0, w, h)];
        [context render:result toCVPixelBuffer:target bounds:CGRectMake(0, 0, w, h) colorSpace:color];
    } @catch (NSException *exception) {
        // Never print exception text: it can contain external content.
        CVPixelBufferRelease(target); return NULL;
    } @finally {
        if (explicit_color) CGColorSpaceRelease(explicit_color);
    }

    // Keep the display format stable when subtitles appear or disappear.
    copy_static_color_attachments(input, target);
    const CFStringRef keys[] = {kCVImageBufferCleanApertureKey,
        kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        CFTypeRef value = CVBufferCopyAttachment(input, keys[i], NULL);
        if (value) {
            attach(target, keys[i], value);
            CFRelease(value);
        } else {
            CVBufferRemoveAttachment(target, keys[i]);
        }
    }
    return target;
}
// Called only on the VO thread. Returns an owned reference in every success path.
static const char *yy_metal_source =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void yy_scale(texture2d<float, access::sample> src [[texture(0)]],\n"
"                     texture2d<float, access::write> dst [[texture(1)]],\n"
"                     constant float2 &step [[buffer(0)]],\n"
"                     uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;\n"
"    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    float2 uv = (float2(gid) + 0.5) * step;\n"
"    float2 norm = uv / float2((float)src.get_width(), (float)src.get_height());\n"
"    dst.write(src.sample(s, norm), gid);\n"
"}\n";

static bool yy_metal_setup(struct priv *p) {
    if (p->mtl_ready) return true;
    id<MTLDevice> 设备 = MTLCreateSystemDefaultDevice();
    if (!设备) {
        av_log(NULL, AV_LOG_WARNING, "YY Metal 缩放：无 Metal 设备\n");
        return false;
    }
    NSError *错误 = nil;
    id<MTLLibrary> 库 = [设备 newLibraryWithSource:[NSString stringWithUTF8String:yy_metal_source]
                                           options:nil error:&错误];
    if (!库) {
        av_log(NULL, AV_LOG_WARNING, "YY Metal 缩放：shader 编译失败\n");
        return false;
    }
    id<MTLFunction> 函数 = [库 newFunctionWithName:@"yy_scale"];
    if (!函数) return false;
    id<MTLComputePipelineState> 管线 = [设备 newComputePipelineStateWithFunction:函数 error:&错误];
    if (!管线) {
        av_log(NULL, AV_LOG_WARNING, "YY Metal 缩放：管线创建失败\n");
        return false;
    }
    id<MTLCommandQueue> 队列 = [设备 newCommandQueue];
    CVMetalTextureCacheRef 缓存 = NULL;
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, 设备, NULL, &缓存) != kCVReturnSuccess || !队列) {
        av_log(NULL, AV_LOG_WARNING, "YY Metal 缩放：缓存/队列创建失败\n");
        return false;
    }
    p->mtl_device = (void *)CFBridgingRetain(设备);
    p->mtl_queue = (void *)CFBridgingRetain(队列);
    p->mtl_pipeline = (void *)CFBridgingRetain(管线);
    p->mtl_cache = (void *)缓存;
    p->mtl_ready = true;
    av_log(NULL, AV_LOG_WARNING, "YY Metal 缩放已启用\n");
    return true;
}

static CVMetalTextureRef yy_mtl_texture(CVMetalTextureCacheRef 缓存, CVPixelBufferRef 缓冲,
                                        MTLPixelFormat 格式, size_t 宽, size_t 高, size_t 平面) {
    CVMetalTextureRef 纹理 = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, 缓存, 缓冲, NULL,
            格式, 宽, 高, 平面, &纹理) != kCVReturnSuccess)
        return NULL;
    return 纹理;
}

// The decoded base layer carries Dolby Vision code values, not BT.2020 YCbCr.
// Apply the per-frame reshape and LMS matrices before producing displayable PQ.
static const char yy_dovi_source[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Curve { float pivot[9]; float coeff[8][22]; uint count; int order[8]; };\n"
"struct Params { Curve curve[3]; float offset[3]; float nonlinear[9]; float linear[9]; };\n"
"float3 transform(constant float *m, float3 v) {\n"
"    return float3(dot(float3(m[0],m[1],m[2]),v), dot(float3(m[3],m[4],m[5]),v), dot(float3(m[6],m[7],m[8]),v));\n"
"}\n"
"float3 convert(float3 s, constant Params &p) {\n"
"    for (uint c=0; c<3; c++) {\n"
"        constant Curve &curve=p.curve[c];\n"
"        if (curve.count>1) s[c]=clamp(s[c],curve.pivot[0],curve.pivot[curve.count-1]);\n"
"    }\n"
"    float3 v=s;\n"
"    for (uint c=0; c<3; c++) {\n"
"        constant Curve &curve=p.curve[c];\n"
"        if (curve.count<2) continue;\n"
"        uint i=0;\n"
"        while (i+2<curve.count && s[c]>=curve.pivot[i+1]) i++;\n"
"        constant float *k=curve.coeff[i];\n"
"        float value=k[0];\n"
"        if (curve.order[i]==0) {\n"
"            value+=(k[1]+k[2]*s[c])*s[c];\n"
"        } else {\n"
"            float basis[7]={s.x,s.y,s.z,s.x*s.y,s.x*s.z,s.y*s.z,s.x*s.y*s.z};\n"
"            for (uint j=0;j<7;j++) {\n"
"                float power=basis[j];\n"
"                for (int n=0;n<curve.order[i];n++) { value+=k[1+7*n+j]*power; power*=basis[j]; }\n"
"            }\n"
"        }\n"
"        v[c]=clamp(value,0.0,1.0);\n"
"    }\n"
"    constexpr float m1=2610.0/16384, m2=2523.0/32, c1=3424.0/4096, c2=2413.0/128, c3=2392.0/128;\n"
"    v=transform(p.nonlinear,v-float3(p.offset[0],p.offset[1],p.offset[2]));\n"
"    v=pow(clamp(v,0.0,1.0),float3(1/m2));\n"
"    v=pow(max(v-c1,0.0)/(c2-c3*v),float3(1/m1));\n"
"    v=transform(p.linear,v);\n"
"    v=float3(dot(v,float3(3.06441879,-2.16597676,0.10155818)),\n"
"             dot(v,float3(-0.65612108,1.78554118,-0.12943749)),\n"
"             dot(v,float3(0.01736321,-0.04725154,1.03004253)));\n"
"    v=pow(clamp(v,0.0,1.0),float3(m1));\n"
"    v=pow((c1+c2*v)/(1+c3*v),float3(m2));\n"
"    float y=dot(v,float3(0.2627,0.6780,0.0593));\n"
"    return float3(y,(v.b-y)/1.8814,(v.r-y)/1.4746);\n"
"}\n"
"kernel void yy_dovi(texture2d<float,access::sample> y [[texture(0)]],\n"
"    texture2d<float,access::sample> uv [[texture(1)]], texture2d<float,access::write> outY [[texture(2)]],\n"
"    texture2d<float,access::write> outUV [[texture(3)]], constant Params &p [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x>=outUV.get_width() || gid.y>=outUV.get_height()) return;\n"
"    constexpr sampler chroma(coord::normalized,filter::linear,address::clamp_to_edge);\n"
"    float2 sum=0; float count=0;\n"
"    for (uint j=0;j<2;j++) for (uint i=0;i<2;i++) {\n"
"        uint2 pos=gid*2+uint2(i,j);\n"
"        if (pos.x>=outY.get_width() || pos.y>=outY.get_height()) continue;\n"
"        float2 coord=(float2(pos)+0.5)/float2(outY.get_width(),outY.get_height());\n"
"        float3 v=convert(float3(y.sample(chroma,coord).r,uv.sample(chroma,coord).rg)*(65535.0/65536.0),p);\n"
"        outY.write(float4(round(clamp(v.x,0.0,1.0)*876+64)*(64.0/65535.0)),pos);\n"
"        sum+=v.yz; count++;\n"
"    }\n"
"    float2 codes=round(clamp(sum/max(count,1.0),-0.5,0.5)*896+512);\n"
"    outUV.write(float4(codes*(64.0/65535.0),0,0),gid);\n"
"}\n";

struct yy_dovi_params {
    struct {
        float pivot[9], coeff[8][22];
        uint32_t count;
        int32_t order[8];
    } curve[3];
    float offset[3], nonlinear[9], linear[9];
};

static void output_size(struct priv *p, int iw, int ih, int *w, int *h) {
    pthread_mutex_lock(&p->output->lock);
    bool enabled = p->output->limit_4k;
    pthread_mutex_unlock(&p->output->lock);
    int maxw = iw >= ih ? 3840 : 2160, maxh = iw >= ih ? 2160 : 3840;
    double ratio = enabled ? fmin(1.0, fmin((double)maxw / iw, (double)maxh / ih)) : 1.0;
    *w = ratio < 1 ? FFMAX(2, ((int)floor(iw * ratio)) & ~1) : iw;
    *h = ratio < 1 ? FFMAX(2, ((int)floor(ih * ratio)) & ~1) : ih;
}

static CVPixelBufferRef yy_convert_dovi(struct priv *p, CVPixelBufferRef input,
                                       const struct pl_dovi_metadata *metadata, bool defer_gpu) {
    OSType format = CVPixelBufferGetPixelFormatType(input);
    if (format != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange &&
        format != kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        return NULL;

    struct yy_dovi_params params = {0};
    memcpy(params.offset, metadata->nonlinear_offset, sizeof(params.offset));
    memcpy(params.nonlinear, metadata->nonlinear.m, sizeof(params.nonlinear));
    memcpy(params.linear, metadata->linear.m, sizeof(params.linear));
    for (int c = 0; c < 3; c++) {
        const struct pl_reshape_data *curve = &metadata->comp[c];
        if (curve->num_pivots > 9 || curve->num_pivots == 1) return NULL;
        params.curve[c].count = curve->num_pivots;
        memcpy(params.curve[c].pivot, curve->pivots, sizeof(curve->pivots));
        for (int i = 0; i + 1 < curve->num_pivots; i++) {
            float *coeff = params.curve[c].coeff[i];
            if (curve->method[i] == 0) {
                memcpy(coeff, curve->poly_coeffs[i], sizeof(curve->poly_coeffs[i]));
            } else if (curve->method[i] == 1 && curve->mmr_order[i] >= 1 && curve->mmr_order[i] <= 3) {
                params.curve[c].order[i] = curve->mmr_order[i];
                coeff[0] = curve->mmr_constant[i];
                memcpy(coeff + 1, curve->mmr_coeffs[i], curve->mmr_order[i] * 7 * sizeof(float));
            } else {
                return NULL;
            }
        }
    }
    if (!yy_metal_setup(p)) return NULL;
    if (!p->dovi_pipeline) {
        id<MTLDevice> device = (__bridge id<MTLDevice>)p->mtl_device;
        id<MTLLibrary> library = [device newLibraryWithSource:@(yy_dovi_source) options:nil error:nil];
        id<MTLFunction> function = [library newFunctionWithName:@"yy_dovi"];
        if (!function) return NULL;
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:nil];
        if (!pipeline) return NULL;
        p->dovi_pipeline = (void *)CFBridgingRetain(pipeline);
    }

    int iw = (int)CVPixelBufferGetWidth(input), ih = (int)CVPixelBufferGetHeight(input);
    int w, h;
    output_size(p, iw, ih, &w, &h);
    if (!p->dovi_pool || p->dovi_w != w || p->dovi_h != h) {
        trim_dovi_pool(p);
        p->dovi_limit = p->dovi_limit_override ? p->dovi_limit_override :
            ((int64_t)w * h > 3840LL * 2160 ? 4 : 6);
    }
    CVPixelBufferRef output = pool_buffer(&p->dovi_pool, &p->dovi_w, &p->dovi_h, &p->dovi_format,
        w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, p->dovi_limit, &p->pool_busy);
    if (!output && p->pool_busy) {
        p->dovi_pool_misses++;
        CVMetalTextureCacheFlush(p->mtl_cache, 0);
        p->pool_busy = false;
        output = pool_buffer(&p->dovi_pool, &p->dovi_w, &p->dovi_h, &p->dovi_format,
            w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, p->dovi_limit, &p->pool_busy);
        // Grow only when existing surfaces cannot cover this frame. A device
        // that needs the old limit can still deliver the current frame.
        while (!output && p->pool_busy && !p->dovi_limit_override && p->dovi_limit < 6) {
            p->dovi_limit++;
            p->pool_busy = false;
            output = pool_buffer(&p->dovi_pool, &p->dovi_w, &p->dovi_h, &p->dovi_format,
                w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, p->dovi_limit, &p->pool_busy);
        }
    }
    if (!output) return NULL;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(output);
    if (surface && p->dovi_surface_count < MP_ARRAY_SIZE(p->dovi_surfaces)) {
        IOSurfaceID id = IOSurfaceGetID(surface);
        unsigned i = 0;
        while (i < p->dovi_surface_count && p->dovi_surfaces[i] != id) i++;
        if (i == p->dovi_surface_count) {
            p->dovi_surfaces[p->dovi_surface_count++] = id;
            p->dovi_surface_bytes += IOSurfaceGetAllocSize(surface);
        }
    }
    CVMetalTextureRef textures[4] = {0};
    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)p->mtl_queue;
    id<MTLCommandBuffer> command = [queue commandBuffer];
    bool success = false;
    for (int i = 0; i < 4; i++) {
        CVPixelBufferRef buffer = i < 2 ? input : output;
        size_t plane = i % 2;
        textures[i] = yy_mtl_texture(p->mtl_cache, buffer,
            plane ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane);
        if (!textures[i]) goto done;
    }
    {
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) goto done;
        [encoder setComputePipelineState:(__bridge id<MTLComputePipelineState>)p->dovi_pipeline];
        for (int i = 0; i < 4; i++) [encoder setTexture:CVMetalTextureGetTexture(textures[i]) atIndex:i];
        [encoder setBytes:&params length:sizeof(params) atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(CVPixelBufferGetWidthOfPlane(output, 1),
            CVPixelBufferGetHeightOfPlane(output, 1), 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [encoder endEncoding];
        p->dovi_command = (void *)CFBridgingRetain(command);
        p->dovi_input = CVPixelBufferRetain(input);
        memcpy(p->dovi_textures, textures, sizeof(textures));
        memset(textures, 0, sizeof(textures));
        [command commit];
        success = defer_gpu || finish_dovi_command(p);
    }
done:
    for (int i = 0; i < 4; i++) if (textures[i]) CFRelease(textures[i]);
    if (!success) {
        CVPixelBufferRelease(output);
        return NULL;
    }
    CVBufferRemoveAllAttachments(output);
    const CFStringRef geometry[] = {kCVImageBufferPixelAspectRatioKey, kCVImageBufferCleanApertureKey};
    for (size_t i = 0; i < sizeof(geometry) / sizeof(geometry[0]); i++) {
        CFTypeRef value = CVBufferCopyAttachment(input, geometry[i], NULL);
        if (value) {
            if (geometry[i] == kCVImageBufferCleanApertureKey && (w != iw || h != ih)) {
                NSDictionary *source = (__bridge NSDictionary *)value;
                NSMutableDictionary *aperture = [source mutableCopy];
                for (NSString *key in source) {
                    double ratio = [key isEqualToString:(__bridge NSString *)kCVImageBufferCleanApertureWidthKey] ||
                                   [key isEqualToString:(__bridge NSString *)kCVImageBufferCleanApertureHorizontalOffsetKey]
                        ? (double)w / iw : (double)h / ih;
                    aperture[key] = @([source[key] doubleValue] * ratio);
                }
                attach(output, geometry[i], (__bridge CFDictionaryRef)aperture);
            } else {
                attach(output, geometry[i], value);
            }
            CFRelease(value);
        }
    }
    attach(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020);
    attach(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    attach(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020);
    return output;
}

static bool yy_metal_scale(struct priv *p, CVPixelBufferRef 输入, CVPixelBufferRef 输出,
                           int 输入宽, int 输入高, int 输出宽, int 输出高) {
    if (!p->mtl_ready) return false;
    CVMetalTextureCacheRef 缓存 = (CVMetalTextureCacheRef)p->mtl_cache;
    id<MTLCommandQueue> 队列 = (__bridge id<MTLCommandQueue>)p->mtl_queue;
    id<MTLComputePipelineState> 管线 = (__bridge id<MTLComputePipelineState>)p->mtl_pipeline;

    CVMetalTextureRef 源Y = yy_mtl_texture(缓存, 输入, MTLPixelFormatR16Unorm, 输入宽, 输入高, 0);
    CVMetalTextureRef 目标Y = yy_mtl_texture(缓存, 输出, MTLPixelFormatR16Unorm, 输出宽, 输出高, 0);
    CVMetalTextureRef 源C = yy_mtl_texture(缓存, 输入, MTLPixelFormatRG16Unorm, 输入宽 / 2, 输入高 / 2, 1);
    CVMetalTextureRef 目标C = yy_mtl_texture(缓存, 输出, MTLPixelFormatRG16Unorm, 输出宽 / 2, 输出高 / 2, 1);
    if (!源Y || !目标Y || !源C || !目标C) {
        if (源Y) CFRelease(源Y); if (目标Y) CFRelease(目标Y);
        if (源C) CFRelease(源C); if (目标C) CFRelease(目标C);
        return false;
    }

    id<MTLCommandBuffer> 命令 = [队列 commandBuffer];
    id<MTLComputeCommandEncoder> 编码 = [命令 computeCommandEncoder];
    [编码 setComputePipelineState:管线];
    MTLSize 线程组 = MTLSizeMake(16, 16, 1);
    float 步长Y[2] = {(float)输入宽 / 输出宽, (float)输入高 / 输出高};
    [编码 setTexture:CVMetalTextureGetTexture(源Y) atIndex:0];
    [编码 setTexture:CVMetalTextureGetTexture(目标Y) atIndex:1];
    [编码 setBytes:步长Y length:sizeof(步长Y) atIndex:0];
    [编码 dispatchThreadgroups:MTLSizeMake((输出宽 + 15) / 16, (输出高 + 15) / 16, 1)
          threadsPerThreadgroup:线程组];
    float 步长C[2] = {(float)(输入宽 / 2) / (输出宽 / 2), (float)(输入高 / 2) / (输出高 / 2)};
    [编码 setTexture:CVMetalTextureGetTexture(源C) atIndex:0];
    [编码 setTexture:CVMetalTextureGetTexture(目标C) atIndex:1];
    [编码 setBytes:步长C length:sizeof(步长C) atIndex:0];
    [编码 dispatchThreadgroups:MTLSizeMake(((输出宽 / 2) + 15) / 16, ((输出高 / 2) + 15) / 16, 1)
          threadsPerThreadgroup:线程组];
    [编码 endEncoding];
    [命令 commit];
    [命令 waitUntilCompleted];
    bool 成功 = 命令.error == nil;

    CFRelease(源Y); CFRelease(目标Y); CFRelease(源C); CFRelease(目标C);
    return 成功;
}

static CVPixelBufferRef scale_output(struct priv *p, CVPixelBufferRef input) {
    int64_t 缩放开始 = mp_time_ns();
    int iw = (int)CVPixelBufferGetWidth(input), ih = (int)CVPixelBufferGetHeight(input);
    int w, h;
    output_size(p, iw, ih, &w, &h);
    if (p->logged_w != w || p->logged_h != h) {
        p->logged_w = w; p->logged_h = h;
        emit_event(p->output, 10, ((int64_t)iw << 32) | (uint32_t)ih,
                   ((int64_t)w << 32) | (uint32_t)h);
    }
    if (w == iw && h == ih) {
        if (p->scale_pool) { CVPixelBufferPoolRelease(p->scale_pool); p->scale_pool = NULL; }
        return CVPixelBufferRetain(input);
    }
    if (!finish_dovi_command(p)) return NULL;
    CVPixelBufferRef target = pool_buffer(&p->scale_pool, &p->scale_w, &p->scale_h,
        &p->scale_format, w, h, CVPixelBufferGetPixelFormatType(input), 6, &p->pool_busy);
    if (!target) return NULL;
    CVBufferRemoveAllAttachments(target);
    copy_static_color_attachments(input, target);
    OSType 输入格式 = CVPixelBufferGetPixelFormatType(input);
    if ((输入格式 == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
         输入格式 == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) &&
        (!getenv("YY_METAL_SCALE") || getenv("YY_METAL_SCALE")[0] != '0') &&
        yy_metal_setup(p) && yy_metal_scale(p, input, target, iw, ih, w, h)) {
        int64_t 缩放耗时 = mp_time_ns() - 缩放开始;
        p->stat_scale_ns += 缩放耗时;
        if (缩放耗时 > p->stat_scale_max) p->stat_scale_max = 缩放耗时;
        p->stat_scale_n++;
        return target;
    }

    // 回退：VideoToolbox 硬件缩放（P010 → P010）。
    OSStatus transfer_status = kVTPropertyNotSupportedErr;
    if (!p->transfer_session) {
        if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &p->transfer_session) != noErr)
            p->transfer_session = NULL;
    }
    if (p->transfer_session && !p->transfer_configured) {
        p->transfer_configured = true;
        VTSessionSetProperty(p->transfer_session, kVTPixelTransferPropertyKey_RealTime, kCFBooleanTrue);
        CFStringRef 源键[] = {kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey};
        CFStringRef 目标键[] = {kVTPixelTransferPropertyKey_DestinationColorPrimaries,
            kVTPixelTransferPropertyKey_DestinationTransferFunction,
            kVTPixelTransferPropertyKey_DestinationYCbCrMatrix};
        for (int i = 0; i < 3; i++) {
            CFTypeRef 值 = CVBufferCopyAttachment(input, 源键[i], NULL);
            if (值) { VTSessionSetProperty(p->transfer_session, 目标键[i], 值); CFRelease(值); }
        }
    }
    if (p->transfer_session) {
        int64_t 转换开始 = mp_time_ns();
        transfer_status = VTPixelTransferSessionTransferImage(p->transfer_session, input, target);
        int64_t 转换耗时 = mp_time_ns() - 转换开始;
        p->stat_vt_ns += 转换耗时;
        if (转换耗时 > p->stat_vt_max) p->stat_vt_max = 转换耗时;
    }
    if (transfer_status != noErr) {
        @try {
            CIContext *context = (__bridge CIContext *)p->ci_context;
            if (!context) {
                context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO,
                    kCIContextUseSoftwareRenderer: @NO, kCIContextWorkingFormat: @(kCIFormatRGBAh)}];
                p->ci_context = (void *)CFBridgingRetain(context);
            }
            CIImage *image = [[CIImage imageWithCVPixelBuffer:input]
                imageByApplyingTransform:CGAffineTransformMakeScale((double)w/iw, (double)h/ih)];
            [context render:image toCVPixelBuffer:target bounds:CGRectMake(0, 0, w, h)
                 colorSpace:CVImageBufferGetColorSpace(input)];
        } @catch (NSException *exception) {
            CVPixelBufferRelease(target); return NULL;
        }
    }
    {
        int64_t 缩放耗时 = mp_time_ns() - 缩放开始;
        p->stat_scale_ns += 缩放耗时;
        if (缩放耗时 > p->stat_scale_max) p->stat_scale_max = 缩放耗时;
        p->stat_scale_n++;
    }
    return target;
}
static bool supported_buffer(CVPixelBufferRef buffer) {
    OSType f = CVPixelBufferGetPixelFormatType(buffer);
    return f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
           f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
           f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange || f == kCVPixelFormatType_32BGRA;
}
static void report_error(struct priv *p, int error) {
    if (p->last_error != error) { p->last_error = error; emit_event(p->output, 3, error, 0); }
}
static bool draw_frame(struct vo *vo, struct vo_frame *frame) {
    struct priv *p = vo->priv;
    if (p->decode_benchmark) {
        if (!frame->current || frame->redraw || frame->repeat) return false;
        int64_t now = mp_time_ns();
        if (!p->benchmark_start) p->benchmark_start = now;
        if (frame->current->imgfmt == IMGFMT_VIDEOTOOLBOX)
            p->benchmark_native++;
        else
            p->benchmark_other++;
        double seconds = (now - p->benchmark_start) / 1e9;
        if (seconds >= 5) {
            MP_WARN(vo, "[YY Decode Benchmark] seconds=%.3f native=%u other=%u native_fps=%.2f\n",
                    seconds, p->benchmark_native, p->benchmark_other, p->benchmark_native / seconds);
            p->benchmark_start = now;
            p->benchmark_native = p->benchmark_other = 0;
        }
        return true;
    }
    p->stat_draw_start = mp_time_ns();

    double now = mp_time_sec();
    if (frame->current) {
        double pts = frame->current->pts;
        if (pts != MP_NOPTS_VALUE && isfinite(pts)) {
            if (!p->stat_started) {
                p->stat_started = true;
                p->stat_first_pts = pts;
                p->stat_first_arr = now;
            } else if (p->stat_pts_n > 0) {
                double d = pts - p->stat_last_pts;
                if (d > 0 && d < 10.0) {
                    p->stat_pts_sum += d;
                    if (d > p->stat_pts_max) p->stat_pts_max = d;
                    p->stat_pts_n++;
                }
            }
            if (p->stat_pts_n == 0) p->stat_pts_n = 1;
            p->stat_last_pts = pts;
            double drift = (now - p->stat_first_arr) - (pts - p->stat_first_pts);
            p->stat_drift_sum += drift;
            if (drift > p->stat_drift_max) p->stat_drift_max = drift;
            if (drift > 0.033) p->stat_late++;
        }
        if (p->stat_arr_n > 0) {
            double d = now - p->stat_last_arr;
            if (d > 0 && d < 10.0) {
                p->stat_arr_sum += d;
                if (d > p->stat_arr_max) p->stat_arr_max = d;
            }
        }
        p->stat_arr_n++;
        p->stat_last_arr = now;
        p->stat_in++;
    }

    release_pending(p); p->pool_busy = false;
    pthread_mutex_lock(&p->output->lock);
    bool trim = p->output->trim_dovi;
    int dovi_profile = p->output->dovi_profile;
    p->output->trim_dovi = false;
    pthread_mutex_unlock(&p->output->lock);
    if (trim) trim_dovi_pool(p);
    uint64_t generation = 0;
    if (!frame->current || !output_ready(p->output, &generation)) { p->dropped++; return false; }
    @autoreleasepool {
        struct mp_image *image = frame->current, *download = NULL;
        CVPixelBufferRef buffer = NULL;
        CVPixelBufferRef decoder_buffer = NULL;
        bool hardware = false;
        bool system_dolby = false;
        if (image->imgfmt == IMGFMT_VIDEOTOOLBOX) {
            CVPixelBufferRef native = (CVPixelBufferRef)image->planes[3];
            if (native && supported_buffer(native)) {
                buffer = CVPixelBufferRetain(native); hardware = true;
                decoder_buffer = native;
                CFTypeRef signal = CVBufferCopyAttachment(buffer, CFSTR("top.pyzo.yingyun.dovi-candidate"), NULL);
                if (signal) {
                    system_dolby = CFGetTypeID(signal) == CFDataGetTypeID() && CFDataGetLength(signal) == 1;
                    int w, h;
                    output_size(p, (int)CVPixelBufferGetWidth(buffer), (int)CVPixelBufferGetHeight(buffer), &w, &h);
                    bool compatible = has_subtitle_callback(p->output) &&
                        w == CVPixelBufferGetWidth(buffer) && h == CVPixelBufferGetHeight(buffer);
                    bool fallback = false;
                    if (system_dolby) {
                        _Atomic unsigned char *requested = (_Atomic unsigned char *)
                            CFDataGetMutableBytePtr((CFMutableDataRef)signal);
                        if (!compatible) atomic_store(requested, 1);
                        fallback = atomic_load(requested);
                    }
                    CFRelease(signal);
                    if (fallback) {
                        CVPixelBufferRelease(buffer);
                        p->dropped++;
                        return false;
                    }
                }
                if (!system_dolby) {
                    AVFrame *av = mp_image_to_av_frame(image);
                    if (av) { attach_colors(buffer, av); av_frame_free(&av); }
                }
            } else {
                download = mp_image_hw_download(image, p->downloads);
                if (!download) { report_error(p, -101); return false; }
                image = download;
            }
        }
        if (!buffer) buffer = convert_software(p, image);
        if (!buffer) {
            talloc_free(download);
            if (p->pool_busy) p->dropped++; else report_error(p, -102);
            return false;
        }
        const struct pl_color_repr *repr = &frame->current->params.repr;
        if (system_dolby && p->dovi_pool) {
            trim_dovi_pool(p);
            CVPixelBufferPoolRelease(p->dovi_pool);
            p->dovi_pool = NULL;
        }
        bool separate_subtitles = has_subtitle_callback(p->output);
        bool metal_dolby = !system_dolby && repr->sys == PL_COLOR_SYSTEM_DOLBYVISION && repr->dovi;
        if (dovi_profile == 5 && !metal_dolby && !system_dolby) {
            CVPixelBufferRelease(buffer);
            talloc_free(download);
            p->dropped++;
            return false;
        }
        if (metal_dolby) {
            int64_t start = mp_time_ns();
            // With separate subtitles, no later VO stage reads the pixels before flip_page.
            CVPixelBufferRef converted = yy_convert_dovi(p, buffer, repr->dovi,
                p->dovi_defer_gpu && separate_subtitles);
            int64_t elapsed = mp_time_ns() - start;
            p->dovi_ns += elapsed;
            if (elapsed > p->dovi_max_ns) p->dovi_max_ns = elapsed;
            p->dovi_frames++;
            p->dovi_native_frames += hardware;
            CVPixelBufferRelease(buffer);
            buffer = converted;
            if (!buffer) {
                talloc_free(download);
                if (p->pool_busy) p->dropped++; else report_error(p, -106);
                return false;
            }
        }
        bool composed = false;
        if (separate_subtitles || system_dolby) {
            int sub_w = 0, sub_h = 0; int64_t sub_change = -1;
            CGImageRef sub_img = render_subtitle_cgimage(vo, frame->current, &sub_w, &sub_h, &sub_change);
            if (sub_change != p->subtitle_emitted_change || sub_w != p->subtitle_emitted_w ||
                sub_h != p->subtitle_emitted_h || generation != p->subtitle_emitted_gen) {
                p->pending_sub = (yy_subtitle_frame){
                    .image = sub_img ? CGImageRetain(sub_img) : NULL,
                    .canvas_width = sub_w,
                    .canvas_height = sub_h,
                    .generation = generation
                };
                p->pending_sub_valid = true;
                p->subtitle_emitted_change = sub_change;
                p->subtitle_emitted_w = sub_w;
                p->subtitle_emitted_h = sub_h;
                p->subtitle_emitted_gen = generation;
            }
        } else {
            CIImage *overlay = subtitle_image(vo, frame->current);
            if (overlay && repr->sys == PL_COLOR_SYSTEM_DOLBYVISION && repr->dovi) {
                double sx = (double)CVPixelBufferGetWidth(buffer) / frame->current->params.w;
                double sy = (double)CVPixelBufferGetHeight(buffer) / frame->current->params.h;
                if (sx != 1 || sy != 1)
                    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
            }
            composed = overlay != nil;
            if (composed) {
                CVPixelBufferRef result = composite(p, buffer, overlay);
                CVPixelBufferRelease(buffer); buffer = result;
                if (!buffer) {
                    talloc_free(download);
                    if (p->pool_busy) p->dropped++; else report_error(p, -103);
                    return false;
                }
                p->composited++;
            }
        }
        CVPixelBufferRef scaled = scale_output(p, buffer);
        CVPixelBufferRelease(buffer); buffer = scaled;
        if (!buffer) {
            talloc_free(download);
            if (p->pool_busy) p->dropped++; else report_error(p, -105);
            return false;
        }
        double pts = frame->current->pts;
        double duration = frame->approx_duration > 0 ? frame->approx_duration : frame->current->pkt_duration;
        if (!isfinite(pts) || pts == MP_NOPTS_VALUE) {
            CVPixelBufferRelease(buffer); talloc_free(download); report_error(p, -104); return false;
        }
        p->pending = (yy_video_frame){.pixel_buffer = buffer, .pts = pts,
            .duration = isfinite(duration) && duration > 0 ? duration : 0,
            .generation = generation, .hardware = hardware, .composited = composed,
            .decoder_surface = buffer == decoder_buffer, .metal_dolby = metal_dolby,
            .system_dolby_candidate = system_dolby};
        if (hardware) p->hardware++; else p->software++;
        p->stat_prepared++;
        talloc_free(download); p->last_error = 0;
    }
    return true;
}
static void get_vsync(struct vo *vo, struct vo_vsync_info *info)
{
    // AVSampleBufferDisplayLayer 异步呈现：以屏幕刷新率作为显示时钟，
    // 估算最后一帧的显示时刻，供 mpv 的 display-* 同步模式使用。
    info->vsync_duration = (int64_t)(1000000000.0 / 60.0);
    info->last_queue_display_time = mp_time_ns() + info->vsync_duration;
    info->skipped_vsyncs = -1;
}

static void flip_page(struct vo *vo) {
    struct priv *p = vo->priv;
    if (p->stat_draw_start) {
        int64_t 单帧耗时 = mp_time_ns() - p->stat_draw_start;
        p->stat_draw_ns += 单帧耗时;
        if (单帧耗时 > p->stat_draw_max) p->stat_draw_max = 单帧耗时;
        p->stat_draw_start = 0;
    }
    // mpv's VO thread already waited until the target audio/video presentation
    // time before calling flip_page. The app must not wait on PTS a second time.
    if (!finish_dovi_command(p)) {
        report_error(p, -106);
        p->dropped++;
        release_pending(p);
    }
    if (p->pending.pixel_buffer) {
        p->stat_emitted++;
        emit_frame(p->output, &p->pending);
        if (p->pending_sub_valid) emit_subtitle(p->output, &p->pending_sub);
        release_pending(p);
    }
    int64_t now = mp_time_ns();
    if (now - p->last_report >= 5LL * 1000000000) {
        p->last_report = now;
        emit_event(p->output, 4, p->hardware, p->software);
        emit_event(p->output, 5, p->composited, p->dropped);
        if (p->dovi_frames) {
            MP_WARN(vo, "[YY Dolby Vision] frames=%u native=%u convert_avg=%.2fms convert_max=%.2fms "
                    "gpu_avg=%.2fms wait_avg=%.2fms wait_max=%.2fms deferred=%d "
                    "pool_limit=%d surfaces_seen=%u surface_mib=%.1f pool_misses=%u\n",
                    p->dovi_frames, p->dovi_native_frames, p->dovi_ns / 1e6 / p->dovi_frames,
                    p->dovi_max_ns / 1e6,
                    p->dovi_completed ? p->dovi_gpu_ms / p->dovi_completed : 0,
                    p->dovi_wait_ns / 1e6 / p->dovi_frames, p->dovi_wait_max_ns / 1e6,
                    p->dovi_defer_gpu, p->dovi_limit, p->dovi_surface_count,
                    p->dovi_surface_bytes / 1048576.0, p->dovi_pool_misses);
            p->dovi_frames = p->dovi_native_frames = 0;
            p->dovi_ns = p->dovi_max_ns = 0;
            p->dovi_wait_ns = p->dovi_wait_max_ns = 0;
            p->dovi_completed = p->dovi_pool_misses = 0;
            p->dovi_gpu_ms = 0;
        }
        {
            double pts_avg = p->stat_pts_n > 1 ? p->stat_pts_sum / (p->stat_pts_n - 1) : 0;
            double arr_avg = p->stat_arr_n > 1 ? p->stat_arr_sum / (p->stat_arr_n - 1) : 0;
            double drift_avg = p->stat_in > 0 ? p->stat_drift_sum / p->stat_in : 0;
            double 缩放均值 = p->stat_scale_n ? p->stat_scale_ns / 1e6 / p->stat_scale_n : 0;
            double 转换均值 = p->stat_scale_n ? p->stat_vt_ns / 1e6 / p->stat_scale_n : 0;
            double 单帧均值 = p->stat_in ? p->stat_draw_ns / 1e6 / p->stat_in : 0;
            MP_WARN(vo, "[YY VO 耗时] scale_avg=%.2fms scale_max=%.2fms vt_avg=%.2fms vt_max=%.2fms draw_avg=%.2fms draw_max=%.2fms n=%d\n",
                    缩放均值, p->stat_scale_max / 1e6, 转换均值, p->stat_vt_max / 1e6,
                    单帧均值, p->stat_draw_max / 1e6, p->stat_scale_n);
            MP_WARN(vo, "[YY Frame Timing] in=%lld prepared=%lld dropped=%lld pending=%d emitted=%lld late=%lld "
                        "pts_avg=%.1fms pts_max=%.1fms arr_avg=%.1fms arr_max=%.1fms "
                        "drift_avg=%.1fms drift_max=%.1fms\n",
                    (long long)p->stat_in, (long long)p->stat_prepared,
                    (long long)p->dropped, p->pending.pixel_buffer ? 1 : 0,
                    (long long)p->stat_emitted,
                    (long long)p->stat_late,
                    pts_avg * 1000, p->stat_pts_max * 1000,
                    arr_avg * 1000, p->stat_arr_max * 1000,
                    drift_avg * 1000, p->stat_drift_max * 1000);
            p->stat_started = false;
            p->stat_in = p->stat_prepared = p->stat_late = 0;
            p->stat_pts_n = p->stat_arr_n = 0;
            p->stat_pts_sum = p->stat_pts_max = 0;
            p->stat_arr_sum = p->stat_arr_max = 0;
            p->stat_drift_sum = p->stat_drift_max = 0;
            p->stat_emitted = 0;
            p->stat_scale_ns = p->stat_vt_ns = p->stat_draw_ns = 0;
            p->stat_scale_max = p->stat_vt_max = p->stat_draw_max = 0;
            p->stat_scale_n = 0;
        }
    }
}
static int query_format(struct vo *vo, int format) {
    return format == IMGFMT_VIDEOTOOLBOX || sws_isSupportedInput(imgfmt2pixfmt(format));
}
static int reconfig(struct vo *vo, struct mp_image_params *params) {
    struct priv *p = vo->priv;
    release_pending(p); p->subtitle_change = -1; p->subtitle_emitted_change = -2;
    p->dovi_pause_trim_ns = 0;
    trim_dovi_pool(p);
    emit_event(p->output, 1, params->w, params->h);
    return params->w > 0 && params->h > 0 ? 0 : -1;
}
static void wait_events(struct vo *vo, int64_t until_time_ns) {
    struct priv *p = vo->priv;
    pthread_mutex_lock(&p->output->lock);
    bool trim = p->output->trim_dovi;
    p->output->trim_dovi = false;
    pthread_mutex_unlock(&p->output->lock);
    if (trim || (p->dovi_pause_trim_ns && mp_time_ns() >= p->dovi_pause_trim_ns)) {
        p->dovi_pause_trim_ns = 0;
        trim_dovi_pool(p);
    }
    if (p->dovi_pause_trim_ns)
        until_time_ns = MPMIN(until_time_ns, p->dovi_pause_trim_ns);
    vo_wait_default(vo, until_time_ns);
}
static int control(struct vo *vo, uint32_t request, void *data) {
    struct priv *p = vo->priv;
    switch (request) {
    case VOCTRL_RESET:
        release_pending(p); p->subtitle_change = -1; p->subtitle_emitted_change = -2;
        p->dovi_pause_trim_ns = 0;
        trim_dovi_pool(p);
        mpv_yy_native_reset(p->output); emit_event(p->output, 7, 0, 0); return VO_TRUE;
    case VOCTRL_PAUSE:
        release_pending(p);
        // Keep existing surfaces warm for a short pause, without raising the pool limit.
        if (p->dovi_pool)
            p->dovi_pause_trim_ns = mp_time_ns() + 2LL * 1000000000;
        return VO_TRUE;
    case VOCTRL_RESUME:
        p->dovi_pause_trim_ns = 0;
        return VO_TRUE;
    case VOCTRL_CHECK_EVENTS: return VO_TRUE;
    default: return VO_NOTIMPL;
    }
}
static int preinit(struct vo *vo) {
    struct priv *p = vo->priv;
    const char *benchmark = getenv("YY_DECODE_BENCHMARK");
    p->decode_benchmark = benchmark && !strcmp(benchmark, "1");
    const char *dovi_limit = getenv("YY_DOVI_POOL_LIMIT");
    if (dovi_limit && dovi_limit[0] >= '3' && dovi_limit[0] <= '6' && !dovi_limit[1])
        p->dovi_limit_override = dovi_limit[0] - '0';
    const char *defer_gpu = getenv("YY_DOVI_DEFER_GPU");
    p->dovi_defer_gpu = defer_gpu && !strcmp(defer_gpu, "1");
    if (!p->token) { MP_ERR(vo, "Native output registration parameter is missing.\n"); return -1; }
    if (!(p->output = output_acquire(p->token))) {
        MP_ERR(vo, "Native output registration was not found.\n"); return -1;
    }
    pthread_mutex_lock(&p->output->lock); p->output->vo = vo; pthread_mutex_unlock(&p->output->lock);
    p->downloads = mp_image_pool_new(p); p->subtitle_change = -1; p->subtitle_emitted_change = -2;
    vo->hwdec_devs = hwdec_devices_create();
    // hw_imgfmt 是 hwdec 设备选择的关键字段（按 imgfmt 匹配）；supported_formats
    // 只影响软件格式上传，保持 NULL 表示全部允许。
    p->hw = (struct mp_hwdec_ctx){.driver_name = "videotoolbox",
        .hw_imgfmt = IMGFMT_VIDEOTOOLBOX};
    int ret = av_hwdevice_ctx_create(&p->hw.av_device_ref, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
    if (ret >= 0) hwdec_devices_add(vo->hwdec_devs, &p->hw);
    emit_event(p->output, 2, ret >= 0, ret);
    return 0; // Device failure still allows FFmpeg software decoding.
}
static void uninit(struct vo *vo) {
    struct priv *p = vo->priv;
    release_pending(p);
    if (p->output) {
        pthread_mutex_lock(&p->output->lock); p->output->vo = NULL; pthread_mutex_unlock(&p->output->lock);
    }
    if (vo->hwdec_devs) {
        hwdec_devices_remove(vo->hwdec_devs, &p->hw);
        hwdec_devices_destroy(vo->hwdec_devs); vo->hwdec_devs = NULL;
    }
    av_buffer_unref(&p->hw.av_device_ref); sws_freeContext(p->sws);
    if (p->software_pool) CVPixelBufferPoolRelease(p->software_pool);
    if (p->composite_pool) CVPixelBufferPoolRelease(p->composite_pool);
    if (p->scale_pool) CVPixelBufferPoolRelease(p->scale_pool);
    if (p->ci_context) (void)CFBridgingRelease(p->ci_context);
    if (p->transfer_session) {
        VTPixelTransferSessionInvalidate(p->transfer_session);
        CFRelease(p->transfer_session);
        p->transfer_session = NULL;
    }
    if (p->dovi_pool) CVPixelBufferPoolRelease(p->dovi_pool);
    if (p->dovi_pipeline) (void)CFBridgingRelease(p->dovi_pipeline);
    if (p->mtl_cache) { CFRelease((CVMetalTextureCacheRef)p->mtl_cache); p->mtl_cache = NULL; }
    if (p->mtl_pipeline) (void)CFBridgingRelease(p->mtl_pipeline);
    if (p->mtl_queue) (void)CFBridgingRelease(p->mtl_queue);
    if (p->mtl_device) (void)CFBridgingRelease(p->mtl_device);
    p->mtl_ready = false;
    if (p->subtitle_cache) (void)CFBridgingRelease(p->subtitle_cache);
    if (p->subtitle_cgimage) { CGImageRelease(p->subtitle_cgimage); p->subtitle_cgimage = NULL; }
    if (p->output) output_unref(p->output);
}
#define OPT_BASE_STRUCT struct priv
const struct vo_driver video_out_yingyun_native = {
    .description = "YingYun native CoreVideo output", .name = "yingyun-native",
    .preinit = preinit, .query_format = query_format, .reconfig = reconfig,
    .control = control, .draw_frame = draw_frame, .flip_page = flip_page,
    .wait_events = wait_events,
    .get_vsync = get_vsync,
    .uninit = uninit, .priv_size = sizeof(struct priv),
    .options = (const struct m_option[]){{"token", OPT_STRING(token)}, {0}},
    .options_prefix = "vo-yingyun-native",
};
