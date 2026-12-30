#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    AVCodecContext *context;
    AVPacket *packet;
    AVFrame *decoded;
    AVFrame *download;
    AVFrame *rgba;
    struct SwsContext *scale;
} Decoder;

typedef struct {
    const uint8_t *pixels;
    int width, height, stride, hardware;
    int64_t sequence;
} Picture;

void qd_decoder_free(Decoder *decoder) {
    if (!decoder) return;
    avcodec_free_context(&decoder->context);
    av_packet_free(&decoder->packet);
    av_frame_free(&decoder->decoded);
    av_frame_free(&decoder->download);
    av_frame_free(&decoder->rgba);
    sws_freeContext(decoder->scale);
    av_free(decoder);
}

static enum AVPixelFormat choose_format(AVCodecContext *context, const enum AVPixelFormat *formats) {
    for (const enum AVPixelFormat *format = formats; *format != AV_PIX_FMT_NONE; ++format) {
        if (*format == AV_PIX_FMT_VAAPI) return *format;
    }
    return avcodec_default_get_format(context, formats);
}

int qd_decoder_available(int hevc) {
    return avcodec_find_decoder(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264) != NULL;
}

Decoder *qd_decoder_new(int hevc, int hardware, int max_edge, int64_t max_pixels) {
    const AVCodec *codec = avcodec_find_decoder(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264);
    Decoder *decoder = av_mallocz(sizeof(*decoder));
    if (!codec || !decoder) goto fail;
    decoder->context = avcodec_alloc_context3(codec);
    decoder->packet = av_packet_alloc();
    decoder->decoded = av_frame_alloc();
    decoder->download = av_frame_alloc();
    decoder->rgba = av_frame_alloc();
    if (!decoder->context || !decoder->packet || !decoder->decoded ||
        !decoder->download || !decoder->rgba) goto fail;
    decoder->context->max_pixels = max_pixels;
    decoder->context->thread_count = 2;
    decoder->context->thread_type = FF_THREAD_SLICE;
    decoder->context->flags |= AV_CODEC_FLAG_LOW_DELAY;
    decoder->rgba->format = AV_PIX_FMT_RGBA;
    // Width and height are bounded independently from the coded-pixel budget.
    decoder->context->opaque = (void *)(intptr_t)max_edge;
#ifdef __linux__
    if (hardware) {
        for (int i = 0; ; ++i) {
            const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
            if (!config) break;
            if (config->device_type == AV_HWDEVICE_TYPE_VAAPI &&
                (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
                av_hwdevice_ctx_create(&decoder->context->hw_device_ctx,
                                      AV_HWDEVICE_TYPE_VAAPI, NULL, NULL, 0) == 0) {
                decoder->context->get_format = choose_format;
                break;
            }
        }
    }
#else
    (void)hardware;
    (void)choose_format;
#endif
    if (avcodec_open2(decoder->context, codec, NULL) < 0) goto fail;
    return decoder;

fail:
    qd_decoder_free(decoder);
    return NULL;
}

int qd_decoder_using_device(const Decoder *decoder) {
    return decoder->context->hw_device_ctx != NULL;
}

int qd_decoder_send(Decoder *decoder, const uint8_t *bytes, int length, int64_t sequence) {
    int result = av_new_packet(decoder->packet, length);
    if (result < 0) return result;
    memcpy(decoder->packet->data, bytes, length);
    decoder->packet->pts = sequence;
    result = avcodec_send_packet(decoder->context, decoder->packet);
    av_packet_unref(decoder->packet);
    return result;
}

int qd_decoder_receive(Decoder *decoder, Picture *picture) {
    av_frame_unref(decoder->decoded);
    av_frame_unref(decoder->download);
    int result = avcodec_receive_frame(decoder->context, decoder->decoded);
    if (result == AVERROR(EAGAIN)) return 0;
    if (result < 0) return result;

    AVFrame *frame = decoder->decoded;
    int edge = (int)(intptr_t)decoder->context->opaque;
    if (frame->width <= 0 || frame->width > edge ||
        frame->height <= 0 || frame->height > edge ||
        frame->pts < 0 || frame->pts > UINT32_MAX ||
        (frame->flags & AV_FRAME_FLAG_CORRUPT)) return AVERROR_INVALIDDATA;
    int hardware = frame->format == AV_PIX_FMT_VAAPI;
    if (hardware) {
        result = av_hwframe_transfer_data(decoder->download, frame, 0);
        if (result < 0) return result;
        frame = decoder->download;
    }
    AVFrame *rgba = decoder->rgba;
    if (rgba->width != frame->width || rgba->height != frame->height) {
        av_frame_unref(rgba);
        rgba->format = AV_PIX_FMT_RGBA;
        rgba->width = frame->width;
        rgba->height = frame->height;
        result = av_frame_get_buffer(rgba, 32);
        if (result < 0) return result;
    }
    decoder->scale = sws_getCachedContext(decoder->scale, frame->width, frame->height, frame->format,
        rgba->width, rgba->height, rgba->format, SWS_BILINEAR, NULL, NULL, NULL);
    if (!decoder->scale) return AVERROR(EINVAL);
    result = sws_scale(decoder->scale, (const uint8_t * const *)frame->data, frame->linesize,
                       0, frame->height, rgba->data, rgba->linesize);
    if (result != rgba->height) return AVERROR_INVALIDDATA;
    *picture = (Picture){rgba->data[0], rgba->width, rgba->height, rgba->linesize[0],
                         hardware, decoder->decoded->pts};
    return 1;
}

/* The session validates JPEG marker bounds and its camera stream ID.
 * Decode as JPEG exclusively and match the header again before writing. */
int qd_decode_camera(const uint8_t *data, int length, int width, int height, uint8_t *rgba, int stride) {
    if (!data || !rgba || length < 1 || length > 96 * 1024 || width < 1 || height < 1 ||
        width > 640 || height > 640 || stride < width * 4) return 0;
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_MJPEG);
    if (!codec) return 0;
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    AVPacket *packet = av_packet_alloc();
    AVFrame *picture = av_frame_alloc();
    struct SwsContext *scale = NULL;
    int success = 0;
    if (!ctx || !packet || !picture) goto done;
    ctx->max_pixels = 640 * 640;
    ctx->thread_count = 1;
    if (avcodec_open2(ctx, codec, NULL) < 0 || av_new_packet(packet, length) < 0) goto done;
    memcpy(packet->data, data, length);
    if (avcodec_send_packet(ctx, packet) < 0 || avcodec_receive_frame(ctx, picture) < 0 ||
        picture->width != width || picture->height != height) goto done;
    scale = sws_getContext(width, height, picture->format, width, height, AV_PIX_FMT_RGBA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!scale) goto done;
    uint8_t *dst[] = {rgba, NULL, NULL, NULL};
    int steps[] = {stride, 0, 0, 0};
    success = sws_scale(scale, (const uint8_t *const *)picture->data, picture->linesize, 0, height, dst, steps) == height;
done:
    sws_freeContext(scale);
    av_frame_free(&picture);
    av_packet_free(&packet);
    avcodec_free_context(&ctx);
    return success;
}
