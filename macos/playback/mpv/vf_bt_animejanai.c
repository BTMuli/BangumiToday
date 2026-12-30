/*
 * BangumiToday's spatial AnimeJaNai bridge for the pinned mpv 0.36.0.
 * Copyright (c) BangumiToday contributors.
 * SPDX-License-Identifier: LGPL-2.1-or-later
 *
 * The filter borrows VideoToolbox frames, never downloads their pixels, and
 * hands retained IOSurface outputs back to the existing VideoToolbox GL mapper.
 * The two-slot shim signals completion without calling pin APIs on workers.
 * Core ML can copy tensors internally; this is not an end-to-end zero-copy API.
 */
#include <CoreVideo/CoreVideo.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <libavutil/buffer.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixfmt.h>

#include "common/common.h"
#include "common/msg.h"
#include "filters/filter.h"
#include "filters/filter_internal.h"
#include "filters/user_filters.h"
#include "options/m_option.h"
#include "osdep/timer.h"
#include "video/mp_image.h"
#include "aji_macos.h"

struct opts {
    char *conf;
    int slot;
    double fps;  // Retained frames per wall-clock second, 0 if not known.
    double rate;
};

struct shim_api {
    int (*create_prepared)(const bt_aji_macos_config *, uint64_t,
                           bt_aji_macos_context **);
    int (*pipeline_create)(const bt_aji_macos_config *, uint64_t, void (*)(void *),
                           void *, bt_aji_macos_pipeline **);
    int (*pipeline_submit)(bt_aji_macos_pipeline *, CVPixelBufferRef);
    int (*pipeline_receive)(bt_aji_macos_pipeline *, CVPixelBufferRef *,
                            bt_aji_macos_status *, double *);
    void (*pipeline_reset)(bt_aji_macos_pipeline *);
    void (*pipeline_close)(bt_aji_macos_pipeline *);
    int (*process)(bt_aji_macos_context *, CVPixelBufferRef, CVPixelBufferRef *);
    int (*reset)(bt_aji_macos_context *);
    int (*get_status)(bt_aji_macos_context *, bt_aji_macos_status *);
    void (*close)(bt_aji_macos_context *);
    void (*last_error)(char *, size_t);
};

struct priv {
    struct opts *opts;
    char *lib, *cache, *manifest, *models[2][2], *stats, *prepared_model_text;
    uint64_t prepared_model;
    void *library;
    struct shim_api api;
    bt_aji_macos_context *context;
    bt_aji_macos_pipeline *pipeline;
    struct mp_frame pending[2];
    int count;
    AVBufferRef *output_hwctx;
    void *source_device;
    int width, height, output_swfmt;
    uint64_t inferred, dropped, index;
    double start_pts, selected_pts, selected_bucket;
    bool have_pts, have_bucket;
    int64_t last_stats;
    bt_aji_macos_status status;
    double processing_ms, source_fps;
    char error[512];
    bool failed;
    bool stats_owned;
};

static bool absolute_path(const char *path)
{
    return path && path[0] == '/' && !strchr(path, '\r') &&
           !strchr(path, '\n');
}

static void clean_text(char *dst, size_t size, const char *src)
{
    if (!size)
        return;
    size_t i = 0;
    for (; src && src[i] && i + 1 < size; i++) {
        unsigned char c = src[i];
        dst[i] = c < 32 || c == 127 ? ' ' : c;
    }
    dst[i] = 0;
}

static double finite_nonnegative(double value)
{
    return isfinite(value) && value > 0 ? value : 0;
}

static void write_status(struct mp_filter *f, const char *phase, bool force)
{
    struct priv *p = f->priv;
    int64_t now = mp_time_us();
    if (!p->stats || (!force && now - p->last_stats < 1000000))
        return;
    p->last_stats = now;
    char *tmp = talloc_asprintf(p, "%s.tmp", p->stats);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    FILE *file = fd >= 0 ? fdopen(fd, "w") : NULL;
    if (!file) {
        if (fd >= 0) {
            close(fd);
            unlink(tmp);
        }
        MP_WARN(f, "Cannot write Core ML status snapshot: %s\n", strerror(errno));
        talloc_free(tmp);
        return;
    }
    char gpu[sizeof(p->status.gpu_name)];
    clean_text(gpu, sizeof(gpu), p->status.gpu_name);
    double gpu_ms = finite_nonnegative(p->status.last_input_gpu_ms) +
                    finite_nonnegative(p->status.last_output_gpu_ms);
    int written = fprintf(file,
        "schemaVersion=1\nbuildRequired=0\nphase=%s\nbackend=coreml\n"
        "reason=%s\nbackendReason=Core ML; Metal YUV conversion\n"
        "framesInferred=%" PRIu64 "\nframesDropped=%" PRIu64 "\n"
        "lastGpuMs=%.6f\nprocessingMs=%.6f\npredictionMs=%.6f\n"
        "sourceFps=%.6f\ngpuName=%s\ngpuVendor=0\ngpuSm=0\ngpuDriver=0\n"
        "width=%d\nheight=%d\noutputWidth=%d\noutputHeight=%d\n"
        "inputCopyBytes=%" PRIu64 "\noutputCopyBytes=%" PRIu64 "\n",
        phase, p->error, p->inferred, p->dropped, gpu_ms,
        finite_nonnegative(p->processing_ms),
        finite_nonnegative(p->status.last_prediction_ms),
        finite_nonnegative(p->source_fps), gpu,
        p->width, p->height, p->width * 2, p->height * 2,
        p->status.input_copy_bytes, p->status.output_copy_bytes);
    bool complete = written >= 0 && !ferror(file);
    if (fclose(file))
        complete = false;
    if (!complete || rename(tmp, p->stats)) {
        unlink(tmp);
        MP_WARN(f, "Cannot publish Core ML status snapshot\n");
    } else {
        p->stats_owned = true;
    }
    talloc_free(tmp);
}

static void fail(struct mp_filter *f, const char *reason)
{
    struct priv *p = f->priv;
    clean_text(p->error, sizeof(p->error), reason);
    p->failed = true;
    MP_ERR(f, "Core ML AnimeJaNai: %s\n", p->error);
    write_status(f, "failed", true);
    mp_filter_internal_mark_failed(f);
}

static bool read_configuration(struct mp_filter *f)
{
    struct priv *p = f->priv;
    if (!absolute_path(p->opts->conf))
        return false;
    FILE *file = fopen(p->opts->conf, "r");
    if (!file)
        return false;
    struct { const char *key; char **value; } entries[] = {
        {"lib", &p->lib}, {"cache", &p->cache},
        {"manifest_sha256", &p->manifest}, {"stats", &p->stats},
        {"prepared_model", &p->prepared_model_text},
        {"model_slot1_720", &p->models[0][0]},
        {"model_slot1_1080", &p->models[0][1]},
        {"model_slot2_720", &p->models[1][0]},
        {"model_slot2_1080", &p->models[1][1]},
    };
    char line[8192];
    bool ok = true;
    while (fgets(line, sizeof(line), file)) {
        size_t size = strlen(line);
        if ((size == sizeof(line) - 1 && line[size - 1] != '\n') ||
            (size && line[size - 1] != '\n' && !feof(file))) {
            ok = false;
            break;
        }
        while (size && (line[size - 1] == '\r' || line[size - 1] == '\n'))
            line[--size] = 0;
        if (!size || line[0] == '#')
            continue;
        char *equal = strchr(line, '=');
        if (!equal || equal == line || !equal[1]) {
            ok = false;
            break;
        }
        *equal++ = 0;
        bool found = false;
        for (size_t i = 0; i < MP_ARRAY_SIZE(entries); i++) {
            if (strcmp(entries[i].key, line))
                continue;
            if (*entries[i].value) {
                ok = false;
                break;
            }
            *entries[i].value = talloc_strdup(p, equal);
            found = true;
            break;
        }
        if (!found || !ok) {
            ok = false;
            break;
        }
    }
    if (ferror(file))
        ok = false;
    fclose(file);
    for (size_t i = 0; i < MP_ARRAY_SIZE(entries); i++) {
        if (entries[i].value != &p->manifest &&
            entries[i].value != &p->prepared_model_text &&
            !absolute_path(*entries[i].value))
            ok = false;
    }
    if (!p->manifest || strlen(p->manifest) != 64 ||
        strspn(p->manifest, "0123456789abcdef") != 64)
        ok = false;
    if (!p->prepared_model_text || !p->prepared_model_text[0] ||
        strspn(p->prepared_model_text, "0123456789") !=
            strlen(p->prepared_model_text)) {
        ok = false;
    } else {
        errno = 0;
        p->prepared_model = strtoull(p->prepared_model_text, NULL, 10);
        if (errno == ERANGE || !p->prepared_model)
            ok = false;
    }
    return ok;
}

static bool load_shim(struct mp_filter *f)
{
    struct priv *p = f->priv;
    p->library = dlopen(p->lib, RTLD_NOW | RTLD_LOCAL);
    if (!p->library)
        return false;
#define RESOLVE(member) do { \
    *(void **)(&p->api.member) = dlsym(p->library, "bt_aji_macos_" #member); \
    if (!p->api.member) return false; \
} while (0)
    RESOLVE(create_prepared);
    RESOLVE(pipeline_create);
    RESOLVE(pipeline_submit);
    RESOLVE(pipeline_receive);
    RESOLVE(pipeline_reset);
    RESOLVE(pipeline_close);
    RESOLVE(process);
    RESOLVE(reset);
    RESOLVE(get_status);
    RESOLVE(close);
    RESOLVE(last_error);
#undef RESOLVE
    return true;
}

static void reset_selection(struct priv *p)
{
    p->index = 0;
    p->have_pts = p->have_bucket = false;
}

static bool select_frame(struct priv *p, double pts)
{
    uint64_t index = p->index++;
    // A positive FPS can also cap inference at normal or slow playback speed.
    // Selection precedes context/GPU work and retains the original frame PTS.
    if (p->opts->rate <= 1 && p->opts->fps <= 0)
        return true;
    if (p->opts->fps <= 0) {
        return index == 0 || floor(index / p->opts->rate) >
                             floor((index - 1) / p->opts->rate);
    }
    if (!isfinite(pts) || pts == MP_NOPTS_VALUE)
        return true;
    if (!p->have_pts || pts < p->selected_pts) {
        p->start_pts = pts;
        p->have_pts = true;
        p->have_bucket = false;
    }
    double bucket = floor((pts - p->start_pts) * p->opts->fps /
                          p->opts->rate + 0.000001);
    if (p->have_bucket && bucket <= p->selected_bucket)
        return false;
    p->selected_pts = pts;
    p->selected_bucket = bucket;
    p->have_bucket = true;
    return true;
}

static bool set_attachment(CVPixelBufferRef pixel, CFStringRef key,
                           CFStringRef value)
{
    CFTypeRef existing = CVBufferCopyAttachment(pixel, key, NULL);
    if (existing) {
        bool same = CFEqual(existing, value);
        CFRelease(existing);
        return same;
    }
    CVBufferSetAttachment(pixel, key, value, kCVAttachmentMode_ShouldPropagate);
    return true;
}

static bool admit_frame(struct mp_image *image)
{
    struct mp_image_params *par = &image->params;
    if (image->imgfmt != IMGFMT_VIDEOTOOLBOX || !image->hwctx ||
        !image->planes[3] || par->rotate != 0 ||
        par->p_w <= 0 || par->p_w != par->p_h ||
        image->fields & MP_IMGFIELD_INTERLACED || image->dovi || image->dovi_buf ||
        par->color.space != MP_CSP_BT_709 ||
        par->color.primaries != MP_CSP_PRIM_BT_709 ||
        par->color.levels != MP_CSP_LEVELS_TV ||
        par->color.gamma != MP_CSP_TRC_BT_1886 ||
        !((image->w == 1280 && image->h == 720) ||
          (image->w == 1920 && image->h == 1080)))
        return false;
    CVPixelBufferRef pixel = (CVPixelBufferRef)image->planes[3];
    OSType format = CVPixelBufferGetPixelFormatType(pixel);
    if ((format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) ||
        CVPixelBufferGetWidth(pixel) != image->w ||
        CVPixelBufferGetHeight(pixel) != image->h ||
        !CVPixelBufferGetIOSurface(pixel))
        return false;
    // Only fill absent attachments after mpv has confirmed this exact SDR
    // colour contract. Conflicting decoder attachments are rejected.
    if (!set_attachment(pixel, kCVImageBufferYCbCrMatrixKey,
                        kCVImageBufferYCbCrMatrix_ITU_R_709_2) ||
        !set_attachment(pixel, kCVImageBufferColorPrimariesKey,
                        kCVImageBufferColorPrimaries_ITU_R_709_2) ||
        !set_attachment(pixel, kCVImageBufferTransferFunctionKey,
                        kCVImageBufferTransferFunction_ITU_R_709_2))
        return false;
    CFStringRef chroma = NULL;
    CFTypeRef attached_chroma = CVBufferCopyAttachment(
        pixel, kCVImageBufferChromaLocationTopFieldKey, NULL);
    switch (par->chroma_location) {
    case MP_CHROMA_LEFT: chroma = kCVImageBufferChromaLocation_Left; break;
    case MP_CHROMA_CENTER: chroma = kCVImageBufferChromaLocation_Center; break;
    case MP_CHROMA_TOPLEFT: chroma = kCVImageBufferChromaLocation_TopLeft; break;
    default: break;
    }
    // mpv 0.36 cannot express Top in its enum. An explicit Core Video chroma
    // attachment remains authoritative when the mpv location is unspecified.
    if (!chroma && par->chroma_location == MP_CHROMA_AUTO && attached_chroma &&
        (CFEqual(attached_chroma, kCVImageBufferChromaLocation_Left) ||
         CFEqual(attached_chroma, kCVImageBufferChromaLocation_Center) ||
         CFEqual(attached_chroma, kCVImageBufferChromaLocation_TopLeft) ||
         CFEqual(attached_chroma, kCVImageBufferChromaLocation_Top)))
        chroma = (CFStringRef)attached_chroma;
    bool valid = chroma &&
        set_attachment(pixel, kCVImageBufferChromaLocationTopFieldKey, chroma) &&
        set_attachment(pixel, kCVImageBufferChromaLocationBottomFieldKey, chroma);
    if (attached_chroma)
        CFRelease(attached_chroma);
    return valid;
}

static void wakeup_filter(void *opaque)
{
    mp_filter_wakeup(opaque);
}

static void clear_pending(struct priv *p)
{
    while (p->count)
        mp_frame_unref(&p->pending[--p->count]);
}

static void close_context(struct priv *p)
{
    if (p->pipeline) {
        p->api.pipeline_close(p->pipeline);
        p->pipeline = NULL;
        clear_pending(p);
    }
    if (p->context) {
        p->api.close(p->context);
        p->context = NULL;
    }
}

static bool configure_context(struct mp_filter *f, struct mp_image *image)
{
    struct priv *p = f->priv;
    if ((p->pipeline || p->context) && p->width == image->w && p->height == image->h)
        return true;
    close_context(p);
    av_buffer_unref(&p->output_hwctx);
    p->source_device = NULL;
    p->width = image->w;
    p->height = image->h;
    p->status = (bt_aji_macos_status){.struct_size = sizeof(p->status)};
    write_status(f, "preparing", true);
    bt_aji_macos_config config = {
        .struct_size = sizeof(config),
        .abi_version = BT_AJI_MACOS_ABI_VERSION,
        .model_path = p->models[p->opts->slot - 1][image->h == 1080],
        .cache_directory = p->cache,
        .manifest_sha256 = p->manifest,
        .input_name = "input", .output_name = "output",
        .input_width = image->w, .input_height = image->h,
        .output_pool_limit = 6,
    };
    // Preparation and prediction warmup have already completed on Dart's
    // background worker. This only allocates the per-filter frame resources;
    // it never compiles, loads or specializes a model on the playback thread.
    int result = p->api.pipeline_create(&config, p->prepared_model, wakeup_filter,
                                        f, &p->pipeline);
    if (result == BT_AJI_MACOS_RESOURCE_LIMIT) {
        MP_VERBOSE(f, "Using a single Core ML slot within the Metal budget\n");
        result = p->api.create_prepared(&config, p->prepared_model, &p->context);
    }
    if (result != BT_AJI_MACOS_OK || (!p->context && !p->pipeline)) {
        p->api.last_error(p->error, sizeof(p->error));
        // last_error is external data; fail() normalizes it before publishing.
        char detail[sizeof(p->error)];
        clean_text(detail, sizeof(detail), p->error);
        fail(f, detail[0] ? detail : "Cannot create Core ML model context");
        return false;
    }
    return true;
}

static void release_pixel_buffer(void *opaque, uint8_t *data)
{
    (void)opaque;
    CVPixelBufferRelease((CVPixelBufferRef)data);
}

// Consumes pixel on every path. The dedicated hw context has the output
// geometry; reusing the decoder's source-size context would describe it wrongly.
static struct mp_image *wrap_output(struct priv *p, struct mp_image *input,
                                    CVPixelBufferRef pixel)
{
    OSType format = CVPixelBufferGetPixelFormatType(pixel);
    int swfmt = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ? AV_PIX_FMT_NV12
        : format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        ? AV_PIX_FMT_P010 : AV_PIX_FMT_NONE;
    if (swfmt == AV_PIX_FMT_NONE ||
        CVPixelBufferGetWidth(pixel) != input->w * 2 ||
        CVPixelBufferGetHeight(pixel) != input->h * 2 ||
        !CVPixelBufferGetIOSurface(pixel))
        goto fail;
    AVHWFramesContext *source = (void *)input->hwctx->data;
    if (!source->device_ref)
        goto fail;
    if (!p->output_hwctx || p->source_device != source->device_ref->data ||
        p->output_swfmt != swfmt) {
        av_buffer_unref(&p->output_hwctx);
        p->output_hwctx = av_hwframe_ctx_alloc(source->device_ref);
        if (!p->output_hwctx)
            goto fail;
        AVHWFramesContext *frames = (void *)p->output_hwctx->data;
        frames->format = AV_PIX_FMT_VIDEOTOOLBOX;
        frames->sw_format = swfmt;
        frames->width = input->w * 2;
        frames->height = input->h * 2;
        if (av_hwframe_ctx_init(p->output_hwctx) < 0) {
            av_buffer_unref(&p->output_hwctx);
            goto fail;
        }
        p->source_device = source->device_ref->data;
        p->output_swfmt = swfmt;
    }
    AVFrame *frame = av_frame_alloc();
    if (!frame)
        goto fail;
    frame->buf[0] = av_buffer_create((uint8_t *)pixel, sizeof(pixel),
                                    release_pixel_buffer, NULL,
                                    AV_BUFFER_FLAG_READONLY);
    if (!frame->buf[0]) {
        av_frame_free(&frame);
        goto fail;
    }
    // Ownership has transferred to frame->buf[0].
    frame->data[3] = (uint8_t *)pixel;
    frame->format = AV_PIX_FMT_VIDEOTOOLBOX;
    frame->width = input->w * 2;
    frame->height = input->h * 2;
    frame->hw_frames_ctx = av_buffer_ref(p->output_hwctx);
    if (!frame->hw_frames_ctx) {
        av_frame_free(&frame);
        return NULL;
    }
    frame->chroma_location = AVCHROMA_LOC_CENTER;
    struct mp_image *output = mp_image_from_av_frame(frame);
    av_frame_free(&frame);
    if (!output)
        return NULL;
    mp_image_copy_attributes(output, input);
    output->params.chroma_location = MP_CHROMA_CENTER;
    return output;
fail:
    CVPixelBufferRelease(pixel);
    return NULL;
}

static void publish(struct mp_filter *f, struct mp_frame frame,
                    CVPixelBufferRef pixel, int result)
{
    struct priv *p = f->priv;
    struct mp_image *input = frame.data;
    p->source_fps = finite_nonnegative(input->nominal_fps);
    p->status.error[sizeof(p->status.error) - 1] = 0;
    p->status.gpu_name[sizeof(p->status.gpu_name) - 1] = 0;
    if (result != BT_AJI_MACOS_OK || !pixel) {
        if (pixel)
            CVPixelBufferRelease(pixel);
        mp_frame_unref(&frame);
        fail(f, p->status.error[0]
             ? p->status.error : "Core ML inference failed");
        return;
    }
    struct mp_image *output = wrap_output(p, input, pixel);
    mp_frame_unref(&frame);
    if (!output) {
        fail(f, "Cannot wrap Core ML output as a VideoToolbox frame");
        return;
    }
    p->inferred++;
    write_status(f, "active", p->inferred == 1);
    mp_pin_in_write(f->ppins[1], MAKE_FRAME(MP_FRAME_VIDEO, output));
}

static void process(struct mp_filter *f)
{
    struct priv *p = f->priv;
    if (p->failed || !mp_pin_in_needs_data(f->ppins[1]))
        return;

    CVPixelBufferRef pixel = NULL;
    if (p->count) {
        int result = p->api.pipeline_receive(p->pipeline, &pixel, &p->status,
                                             &p->processing_ms);
        if (result != BT_AJI_MACOS_PENDING) {
            struct mp_frame oldest = p->pending[0];
            if (--p->count)
                p->pending[0] = p->pending[1];
            p->pending[p->count] = (struct mp_frame){0};
            publish(f, oldest, pixel, result);
            return;
        }
        if (p->count == 2)
            return;
    }
    if (!mp_pin_out_request_data(f->ppins[0]))
        return;
    struct mp_frame frame = mp_pin_out_read(f->ppins[0]);
    struct mp_image *input = frame.type == MP_FRAME_VIDEO ? frame.data : NULL;
    // Drain all earlier PTS before forwarding EOF or switching dimensions.
    if (p->count && (!input || input->w != p->width || input->h != p->height)) {
        mp_pin_out_unread(f->ppins[0], frame);
        return;
    }
    if (!input) {
        mp_pin_in_write(f->ppins[1], frame);
        return;
    }
    if (!admit_frame(input)) {
        mp_frame_unref(&frame);
        fail(f, "Requires progressive square-pixel BT.709 limited SDR VT frames at 1280x720 or 1920x1080");
        return;
    }
    if (!select_frame(p, input->pts)) {
        p->dropped++;
        mp_frame_unref(&frame);
        mp_filter_internal_mark_progress(f);
        return;
    }
    if (!configure_context(f, input)) {
        mp_frame_unref(&frame);
        return;
    }
    if (p->pipeline) {
        int result = p->api.pipeline_submit(p->pipeline, (CVPixelBufferRef)input->planes[3]);
        if (result != BT_AJI_MACOS_OK) {
            mp_frame_unref(&frame);
            fail(f, "Cannot queue Core ML input");
            return;
        }
        p->pending[p->count++] = frame;
        if (p->count < 2)
            mp_filter_internal_mark_progress(f);
        return;
    }

    int64_t before = mp_time_us();
    int result = p->api.process(p->context,
                               (CVPixelBufferRef)input->planes[3], &pixel);
    p->processing_ms = (mp_time_us() - before) / 1000.0;
    p->status.struct_size = sizeof(p->status);
    int status_result = p->api.get_status(p->context, &p->status);
    if (status_result != BT_AJI_MACOS_OK)
        p->status.error[0] = 0;
    publish(f, frame, pixel, result);
}

static void reset(struct mp_filter *f)
{
    struct priv *p = f->priv;
    reset_selection(p);
    if (p->pipeline) {
        p->api.pipeline_reset(p->pipeline);
        clear_pending(p);
    }
    if (p->context)
        p->api.reset(p->context);
}

static bool command(struct mp_filter *f, struct mp_filter_command *cmd)
{
    struct priv *p = f->priv;
    if (cmd->type != MP_FILTER_COMMAND_TEXT ||
        strcmp(cmd->cmd, "frame-rate") || !cmd->arg)
        return false;
    double fps, rate;
    char tail;
    if (sscanf(cmd->arg, "%lf,%lf%c", &fps, &rate, &tail) != 2 ||
        !isfinite(fps) || fps < 0 || fps > 240 ||
        !isfinite(rate) || rate < 0.05 || rate > 16)
        return false;
    p->opts->fps = fps;
    p->opts->rate = rate;
    reset_selection(p);
    return true;
}

static void destroy(struct mp_filter *f)
{
    struct priv *p = f->priv;
    close_context(p);
    av_buffer_unref(&p->output_hwctx);
    if (p->library)
        dlclose(p->library);
    // The player's core can outlive Dart's weak adapter by several seconds.
    // Clear only this generation's snapshot after the final native write.
    if (p->stats_owned) {
        unlink(p->stats);
        char *tmp = talloc_asprintf(p, "%s.tmp", p->stats);
        unlink(tmp);
        talloc_free(tmp);
    }
}

static const struct mp_filter_info filter = {
    .name = "bt_animejanai",
    .priv_size = sizeof(struct priv),
    .process = process,
    .reset = reset,
    .command = command,
    .destroy = destroy,
};

static struct mp_filter *create(struct mp_filter *parent, void *options)
{
    struct mp_filter *f = mp_filter_create(parent, &filter);
    if (!f) {
        talloc_free(options);
        return NULL;
    }
    struct priv *p = f->priv;
    p->opts = talloc_steal(p, options);
    mp_filter_add_pin(f, MP_PIN_IN, "in");
    mp_filter_add_pin(f, MP_PIN_OUT, "out");
    if (!read_configuration(f) || !load_shim(f)) {
        clean_text(p->error, sizeof(p->error),
                   "Cannot read the pinned Core ML configuration or load its ABI");
        MP_ERR(f, "%s\n", p->error);
        write_status(f, "failed", true);
        talloc_free(f);
        return NULL;
    }
    write_status(f, "configured", true);
    return f;
}

#define OPT_BASE_STRUCT struct opts
static const struct m_option fields[] = {
    {"conf", OPT_STRING(conf)},
    {"slot", OPT_INT(slot), M_RANGE(1, 2)},
    {"fps", OPT_DOUBLE(fps), M_RANGE(0, 240)},
    {"rate", OPT_DOUBLE(rate), M_RANGE(0.05, 16)},
    {0},
};

const struct mp_user_filter_entry vf_bt_animejanai = {
    .desc = {
        .description = "BangumiToday Core ML AnimeJaNai (VideoToolbox)",
        .name = "bt_animejanai",
        .priv_size = sizeof(struct opts),
        .priv_defaults = &(const struct opts){.slot = 1, .rate = 1},
        .options = fields,
    },
    .create = create,
};
