#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#define PCM_LIMIT (1920 * 4)

enum { MIC_FAILED = -1, MIC_SOURCE_BUSY = -2 };

typedef struct {
    struct pw_thread_loop *loop;
    struct pw_stream *stream;
    struct pw_context *context;
    struct pw_core *core;
    struct spa_hook core_listener;
    struct spa_hook stream_listener;
    int lease_fd;
    int failure;
    bool capture;
    bool published;
    char source_serial[21];
    size_t length;
    unsigned char pcm[PCM_LIMIT];
} Microphone;

static void append(Microphone *mic, const void *bytes, size_t count) {
    const unsigned char *samples = bytes;
    if (count > PCM_LIMIT) {
        samples += count - PCM_LIMIT;
        count = PCM_LIMIT;
    }
    if (mic->length + count > PCM_LIMIT) {
        size_t discard = mic->length + count - PCM_LIMIT;
        mic->length -= discard;
        memmove(mic->pcm, mic->pcm + discard, mic->length);
    }
    memcpy(mic->pcm + mic->length, samples, count);
    mic->length += count;
}

static void take(Microphone *mic, void *output, size_t count) {
    memcpy(output, mic->pcm, count);
    mic->length -= count;
    memmove(mic->pcm, mic->pcm + count, mic->length);
}

static void process(void *data) {
    Microphone *mic = data;
    struct pw_buffer *buffer = pw_stream_dequeue_buffer(mic->stream);
    if (!buffer) return;
    if (!buffer->buffer->n_datas) {
        pw_stream_queue_buffer(mic->stream, buffer);
        return;
    }
    struct spa_data *samples = &buffer->buffer->datas[0];
    if (samples->data && samples->maxsize && samples->chunk) {
        struct spa_chunk *chunk = samples->chunk;
        if (mic->capture) {
            size_t offset = chunk->offset % samples->maxsize;
            size_t count = SPA_MIN(chunk->size, samples->maxsize - offset) & ~(size_t)1;
            if (chunk->flags & SPA_CHUNK_FLAG_EMPTY) {
                static const unsigned char silence[PCM_LIMIT] = {0};
                append(mic, silence, SPA_MIN(count, sizeof(silence)));
            } else if (!(chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) {
                append(mic, (const unsigned char *)samples->data + offset, count);
            }
        } else {
            size_t capacity = samples->maxsize / 2;
            size_t frames = buffer->requested ? SPA_MIN(buffer->requested, capacity) : capacity;
            size_t bytes = frames * 2;
            size_t ready = SPA_MIN(mic->length, bytes);
            take(mic, samples->data, ready);
            memset((unsigned char *)samples->data + ready, 0, bytes - ready);
            chunk->offset = 0;
            chunk->stride = 2;
            chunk->size = bytes;
        }
    }
    pw_stream_queue_buffer(mic->stream, buffer);
}

static void state_changed(void *data, enum pw_stream_state previous,
                          enum pw_stream_state state, const char *error) {
    (void)previous;
    (void)error;
    Microphone *mic = data;
    if (state >= PW_STREAM_STATE_PAUSED) mic->published = true;
}

static const struct pw_stream_events events = {
    PW_VERSION_STREAM_EVENTS,
    .process = process,
    .state_changed = state_changed,
};

static struct pw_properties *stream_properties(const char *source_serial,
                                               const char *virtual_name) {
    return source_serial
        ? pw_properties_new(PW_KEY_MEDIA_CLASS, "Stream/Input/Audio",
                            PW_KEY_TARGET_OBJECT, source_serial,
                            PW_KEY_NODE_DONT_RECONNECT, "true",
                            "node.dont-fallback", "true",
                            "node.dont-move", "true", NULL)
        : pw_properties_new(PW_KEY_MEDIA_CLASS, "Audio/Source",
                            PW_KEY_NODE_NAME, virtual_name,
                            PW_KEY_NODE_DESCRIPTION, "QuietDesk Session Microphone",
                            PW_KEY_NODE_VIRTUAL, "true",
                            PW_KEY_PRIORITY_SESSION, "0", NULL);
}

static int connect_stream(Microphone *mic) {
    unsigned char pod[256];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(pod, sizeof(pod));
    const struct spa_pod *format = spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat,
        &SPA_AUDIO_INFO_RAW_INIT(.format = SPA_AUDIO_FORMAT_S16_LE, .rate = 48000,
                                .channels = 1, .position = { SPA_AUDIO_CHANNEL_MONO }));
    enum pw_stream_flags flags = PW_STREAM_FLAG_MAP_BUFFERS;
    if (mic->capture) flags |= PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_INACTIVE;
    return pw_stream_connect(mic->stream, mic->capture ? PW_DIRECTION_INPUT : PW_DIRECTION_OUTPUT,
                             PW_ID_ANY, flags, &format, 1);
}

static int source_lease(uint32_t cookie, const char *serial) {
    uid_t uid = geteuid();
    char directory[64];
    snprintf(directory, sizeof(directory), "/tmp/quietdesk-microphone-%lu", (unsigned long)uid);
    if (mkdir(directory, 0700) < 0 && errno != EEXIST) return MIC_FAILED;
    int dir = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir < 0) return MIC_FAILED;

    // A per-user directory shared even by clients connecting via different socket aliases.
    struct stat st;
    int fd = MIC_FAILED;
    if (fstat(dir, &st) == 0 && st.st_uid == uid && (st.st_mode & 0777) == 0700) {
        char name[64];
        snprintf(name, sizeof(name), "%08x-%s", cookie, serial);
        fd = openat(dir, name, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    }
    close(dir);
    if (fd < 0) return MIC_FAILED;

    // Keep lock files in place so all contenders lock the same inode across handoffs.
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    int failure = errno == EWOULDBLOCK ? MIC_SOURCE_BUSY : MIC_FAILED;
    close(fd);
    return failure;
}

static void capture_core_info(void *data, const struct pw_core_info *info) {
    Microphone *mic = data;
    // Core properties can change after the initial identity event.
    if (mic->lease_fd >= 0 || mic->failure) return;
    int lease = source_lease(info->cookie, mic->source_serial);
    if (lease < 0) {
        mic->failure = lease;
        return;
    }
    mic->lease_fd = lease;
    if (connect_stream(mic) < 0) {
        mic->failure = MIC_FAILED;
        return;
    }
    // libpipewire applies local target overrides during connect, while capture is inactive.
    const char *target = pw_properties_get(pw_stream_get_properties(mic->stream),
                                           PW_KEY_TARGET_OBJECT);
    if (!target || strcmp(target, mic->source_serial) != 0 ||
        pw_stream_set_active(mic->stream, true) < 0) {
        mic->failure = MIC_FAILED;
    }
}

static const struct pw_core_events capture_core_events = {
    PW_VERSION_CORE_EVENTS,
    .info = capture_core_info,
};

void qd_microphone_close(Microphone *mic) {
    pw_thread_loop_stop(mic->loop);
    if (mic->stream) pw_stream_destroy(mic->stream);
    if (mic->core) pw_core_disconnect(mic->core);
    if (mic->context) pw_context_destroy(mic->context);
    pw_thread_loop_destroy(mic->loop);
    if (mic->lease_fd >= 0) close(mic->lease_fd);
    free(mic);
}

Microphone *qd_microphone_open(const char *source_serial, const char *virtual_name) {
    pw_init(NULL, NULL);
    Microphone *mic = calloc(1, sizeof(*mic));
    if (!mic) return NULL;
    mic->capture = source_serial != NULL;
    mic->lease_fd = -1;
    mic->loop = pw_thread_loop_new("quietdesk-microphone", NULL);
    if (!mic->loop) {
        free(mic);
        return NULL;
    }
    struct pw_loop *loop = pw_thread_loop_get_loop(mic->loop);
    if (mic->capture) {
        // Rust passes the canonical decimal representation of a nonzero u64.
        snprintf(mic->source_serial, sizeof(mic->source_serial), "%s", source_serial);
        mic->context = pw_context_new(loop, NULL, 0);
        if (!mic->context) goto fail;
        mic->core = pw_context_connect(mic->context, NULL, 0);
        if (!mic->core) goto fail;
    }
    struct pw_properties *props = stream_properties(source_serial, virtual_name);
    if (!props) goto fail;
    if (mic->capture) {
        mic->stream = pw_stream_new(mic->core, "QuietDesk Session Microphone", props);
        if (!mic->stream) goto fail;
        pw_stream_add_listener(mic->stream, &mic->stream_listener, &events, mic);
        pw_core_add_listener(mic->core, &mic->core_listener, &capture_core_events, mic);
    } else {
        mic->stream = pw_stream_new_simple(loop, "QuietDesk Session Microphone", props, &events, mic);
        if (!mic->stream || connect_stream(mic) < 0) goto fail;
    }
    if (pw_thread_loop_start(mic->loop) < 0) goto fail;
    return mic;

fail:
    qd_microphone_close(mic);
    return NULL;
}

int qd_microphone_status(Microphone *mic) {
    pw_thread_loop_lock(mic->loop);
    enum pw_stream_state state = pw_stream_get_state(mic->stream, NULL);
    int status = mic->failure;
    if (!status) {
        status = state == PW_STREAM_STATE_ERROR ||
            (mic->published && state == PW_STREAM_STATE_UNCONNECTED) ? MIC_FAILED :
            state >= PW_STREAM_STATE_PAUSED ? 1 : 0;
    }
    pw_thread_loop_unlock(mic->loop);
    return status;
}

bool qd_microphone_read(Microphone *mic, void *bytes, size_t count) {
    pw_thread_loop_lock(mic->loop);
    bool available = mic->length >= count;
    if (available) take(mic, bytes, count);
    pw_thread_loop_unlock(mic->loop);
    return available;
}

void qd_microphone_write(Microphone *mic, const void *bytes, size_t count) {
    pw_thread_loop_lock(mic->loop);
    append(mic, bytes, count);
    pw_thread_loop_unlock(mic->loop);
}

void qd_microphone_clear(Microphone *mic) {
    pw_thread_loop_lock(mic->loop);
    mic->length = 0;
    pw_thread_loop_unlock(mic->loop);
}
