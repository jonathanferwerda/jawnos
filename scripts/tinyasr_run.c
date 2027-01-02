/* tinyasr_run: the JawnOS command-line wrapper around tinyasr.
 *
 * tinyasr (dkaraush/tinyasr, Apache-2.0) is a Rust library with a C API and a
 * set of quantised INT4 language packs covering 75 languages. scripts/
 * tinyasr_build.pl compiles libtinyasr.a and this runner into
 * ~/.local/share/jawnos/tinyasr, and stages the packs named by the project's
 * models.json (the language map and the installer live there too).
 *
 *   tinyasr-run --version
 *   tinyasr-run --model PACK.tzf --vad silero_vad.onnx [--para tinypar.tpar]
 *               --lang CODE [--threads N] [--beam N] [--context TEXT]
 *               (--file CLIP.wav | --stdin)
 *
 * Audio is 16 kHz mono PCM16 WAV (the caller converts with ffmpeg). stdin may
 * be a streaming WAV whose RIFF/data sizes are 0xFFFFFFFF, as ffmpeg writes
 * when its output is a pipe. stdout is one JSON object on success:
 *   {"ok":1,"version":10,"audio_s":6.26,"pieces":[[{"text":"There",...}]],
 *    "wall_s":0.25}
 * pieces holds the word arrays tinyasr_file_next returned; each word has text,
 * start and end (seconds) and join=true attaches it without a space. Errors
 * print one line to stderr and exit non-zero.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include "tinyasr.h"
#include "tinylid.h"

static const size_t MAX_AUDIO_BYTES = 256u * 1024u * 1024u;

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

typedef struct {
    float *pcm;
    size_t n;
} Audio;

static uint32_t rd32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t rd16(const unsigned char *p) {
    return (uint16_t)(p[0] | (p[1] << 8));
}

static int skip_bytes(FILE *f, size_t n) {
    unsigned char buf[4096];
    while (n > 0) {
        size_t want = n < sizeof buf ? n : sizeof buf;
        if (fread(buf, 1, want, f) != want) return 0;
        n -= want;
    }
    return 1;
}

static int read_audio_data(FILE *f, uint32_t declared, unsigned char **out,
                           size_t *out_len, char *err, size_t errlen) {
    int streaming = (declared == 0xFFFFFFFFu);
    if (!streaming) {
        /* Reject a crafted header asking for an unusable allocation. */
        if (declared == 0 || (declared & 1) || declared > MAX_AUDIO_BYTES) {
            snprintf(err, errlen, "the WAV data chunk is not a usable size");
            return 0;
        }
        unsigned char *buf = (unsigned char *)malloc(declared);
        if (!buf) {
            snprintf(err, errlen, "out of memory");
            return 0;
        }
        if (fread(buf, 1, declared, f) != declared) {
            snprintf(err, errlen, "short audio data in the WAV");
            free(buf);
            return 0;
        }
        *out = buf;
        *out_len = declared;
        return 1;
    }
    size_t cap = 1u << 20, len = 0;
    unsigned char *buf = (unsigned char *)malloc(cap);
    if (!buf) {
        snprintf(err, errlen, "out of memory");
        return 0;
    }
    for (;;) {
        if (len == cap) {
            if (cap >= MAX_AUDIO_BYTES) {
                snprintf(err, errlen, "the WAV audio is too long");
                free(buf);
                return 0;
            }
            size_t next = cap * 2;
            if (next > MAX_AUDIO_BYTES) next = MAX_AUDIO_BYTES;
            unsigned char *grown = (unsigned char *)realloc(buf, next);
            if (!grown) {
                snprintf(err, errlen, "out of memory");
                free(buf);
                return 0;
            }
            buf = grown;
            cap = next;
        }
        size_t got = fread(buf + len, 1, cap - len, f);
        len += got;
        if (got == 0) break;
    }
    if (len == 0 || (len & 1)) {
        snprintf(err, errlen, "the WAV audio data is empty or odd");
        free(buf);
        return 0;
    }
    *out = buf;
    *out_len = len;
    return 1;
}

static int parse_wav(FILE *f, Audio *out, char *err, size_t errlen) {
    unsigned char hdr[12];
    if (fread(hdr, 1, 12, f) != 12 || memcmp(hdr, "RIFF", 4)
        || memcmp(hdr + 8, "WAVE", 4)) {
        snprintf(err, errlen, "input is not a WAV");
        return 0;
    }
    int fmt = 0, chans = 0, bits = 0, rate = 0;
    unsigned char *data = NULL;
    size_t dlen = 0;
    for (;;) {
        unsigned char chdr[8];
        if (fread(chdr, 1, 8, f) != 8) break;
        uint32_t sz = rd32(chdr + 4);
        if (!memcmp(chdr, "fmt ", 4)) {
            unsigned char fb[40];
            memset(fb, 0, sizeof fb);
            size_t rd = sz < sizeof fb ? sz : sizeof fb;
            if (sz < 16 || fread(fb, 1, rd, f) != rd) {
                snprintf(err, errlen, "the WAV fmt chunk is too short");
                return 0;
            }
            fmt = rd16(fb);
            chans = rd16(fb + 2);
            rate = (int)rd32(fb + 4);
            bits = rd16(fb + 14);
            if (sz > rd && !skip_bytes(f, sz - rd)) {
                snprintf(err, errlen, "the WAV is truncated");
                return 0;
            }
        } else if (!memcmp(chdr, "data", 4)) {
            if (!read_audio_data(f, sz, &data, &dlen, err, errlen)) return 0;
            break;
        } else {
            /* Chunks are skipped by reading, so stdin pipes work without seeking. */
            if (!skip_bytes(f, (size_t)sz + (size_t)(sz & 1))) {
                snprintf(err, errlen, "the WAV is truncated");
                return 0;
            }
        }
    }
    if (!data) {
        snprintf(err, errlen, "the WAV has no audio data chunk");
        return 0;
    }
    if (fmt != 1 || chans != 1 || bits != 16 || rate != 16000) {
        snprintf(err, errlen,
                 "audio is not 16 kHz mono PCM16 (fmt=%d ch=%d bits=%d rate=%d)",
                 fmt, chans, bits, rate);
        free(data);
        return 0;
    }
    size_t n = dlen / 2;
    float *pcm = (float *)malloc((n ? n : 1) * sizeof(float));
    if (!pcm) {
        snprintf(err, errlen, "out of memory");
        free(data);
        return 0;
    }
    for (size_t i = 0; i < n; i++) {
        int16_t s = (int16_t)(data[2 * i] | (data[2 * i + 1] << 8));
        pcm[i] = (float)s / 32768.0f;
    }
    free(data);
    out->pcm = pcm;
    out->n = n;
    return 1;
}

static int read_audio(const char *path, Audio *out, char *err, size_t errlen) {
    if (!path || !strcmp(path, "-")) {
        return parse_wav(stdin, out, err, errlen);
    }
    FILE *f = fopen(path, "rb");
    if (!f) {
        snprintf(err, errlen, "cannot open %s", path);
        return 0;
    }
    int ok = parse_wav(f, out, err, errlen);
    fclose(f);
    return ok;
}

static int read_bytes(const char *path, unsigned char **out, size_t *len) {
    if (!path || !*path) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz > 512L * 1024L * 1024L) { fclose(f); return 0; }
    unsigned char *buf = (unsigned char *)malloc((size_t)sz);
    if (!buf) { fclose(f); return 0; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return 0; }
    fclose(f);
    *out = buf;
    *len = (size_t)sz;
    return 1;
}

static int run_detect(const Audio *a, const char *lid_path, const char *vad_path,
                      const char *candidates) {
    unsigned char *lid_bytes = NULL, *vad_bytes = NULL;
    size_t lid_len = 0, vad_len = 0;
    if (!lid_path || !read_bytes(lid_path, &lid_bytes, &lid_len)) {
        fprintf(stderr, "cannot read the tinylid model: %s\n",
                lid_path ? lid_path : "(none given)");
        return 1;
    }
    TinylidModel *lid = tinylid_load(lid_bytes, lid_len);
    free(lid_bytes);
    if (!lid) {
        fprintf(stderr, "tinylid_load failed\n");
        return 1;
    }
    if (vad_path && read_bytes(vad_path, &vad_bytes, &vad_len)) {
        tinylid_set_vad(lid, vad_bytes, vad_len);
    }
    free(vad_bytes);
    char lang[32] = {0};
    float p = 0.0f;
    int rc = tinylid_detect(lid, a->pcm, a->n, candidates, lang, sizeof lang, &p);
    tinylid_free(lid);
    if (rc != 1 || !lang[0]) {
        printf("{\"ok\":0,\"error\":\"no speech to detect a language\"}\n");
        return 1;
    }
    printf("{\"ok\":1,\"lang\":\"%s\",\"p\":%.4f}\n", lang, p);
    return 0;
}

static void emit_events(const char *events) {
    if (!events) return;
    const char *p = events;
    while (*p && *p != '[') p++;
    if (*p != '[') return;
    p++;
    while (*p) {
        while (*p == ' ' || *p == '\n' || *p == '\r' || *p == '\t' || *p == ',') p++;
        if (!*p || *p == ']') break;
        if (*p != '{') { p++; continue; }
        const char *start = p;
        int depth = 0, in_str = 0, esc = 0;
        for (; *p; p++) {
            char c = *p;
            if (in_str) {
                if (esc) esc = 0;
                else if (c == '\\') esc = 1;
                else if (c == '"') in_str = 0;
                continue;
            }
            if (c == '"') { in_str = 1; continue; }
            if (c == '{') depth++;
            else if (c == '}') {
                depth--;
                if (depth == 0) { p++; break; }
            }
        }
        if (p > start) {
            fwrite(start, 1, (size_t)(p - start), stdout);
            fputc('\n', stdout);
        }
    }
    fflush(stdout);
}

static int stream_detect(const float *pcm, size_t n, const char *lid_path,
                         const char *vad_path, const char *candidates,
                         char *lang_out, size_t lang_len) {
    unsigned char *lid_bytes = NULL, *vad_bytes = NULL;
    size_t lid_len = 0, vad_len = 0;
    if (!lid_path || !read_bytes(lid_path, &lid_bytes, &lid_len)) return 0;
    TinylidModel *lid = tinylid_load(lid_bytes, lid_len);
    free(lid_bytes);
    if (!lid) return 0;
    if (vad_path && read_bytes(vad_path, &vad_bytes, &vad_len)) {
        tinylid_set_vad(lid, vad_bytes, vad_len);
    }
    free(vad_bytes);
    float p = 0.0f;
    int rc = tinylid_detect(lid, pcm, n, candidates, lang_out, lang_len, &p);
    tinylid_free(lid);
    return rc == 1 && lang_out[0] ? 1 : 0;
}

static int run_stream_mode(const tinyasr_models *m, const char *lang,
                           const char *context, const char *lid_path,
                           const char *candidates, const char *vad_path,
                           uint32_t beam, int rate) {
    if (rate != 8000 && rate != 16000) {
        fprintf(stderr, "--rate wants 8000 or 16000\n");
        return 2;
    }
    int auto_lang = !strcmp(lang, "auto");
    if (auto_lang && (!lid_path || !candidates || !*candidates)) {
        fprintf(stderr, "--lang auto in stream mode needs --lid and --candidates\n");
        return 2;
    }
    char err[512] = {0};
    tinyasr_session *s = NULL;
    float auto_buf[3 * 16000];
    size_t auto_n = 0;
    float pend[700];
    size_t pend_n = 0;
    unsigned char raw[4096];
    size_t carry = 0;
    const size_t frame_floats = 320; /* 20 ms at 16 kHz */
    const size_t want_bytes = (size_t)rate / 50 * 2;
    char chosen[32] = {0};
    int rc = 0;
    while (!feof(stdin)) {
        if (carry < want_bytes) {
            size_t got = fread(raw + carry, 1, want_bytes - carry, stdin);
            if (got == 0) break;
            carry += got;
            if (carry < want_bytes) continue;
        }
        size_t frames = want_bytes / 2;
        pend_n = 0;
        for (size_t i = 0; i < frames; i++) {
            int16_t smp = (int16_t)(raw[2 * i] | (raw[2 * i + 1] << 8));
            float f = (float)smp / 32768.0f;
            if (rate == 8000) {
                float next = (i + 1 < frames)
                    ? (float)(int16_t)(raw[2 * (i + 1)] | (raw[2 * (i + 1) + 1] << 8)) / 32768.0f
                    : f;
                pend[2 * i] = f;
                pend[2 * i + 1] = (f + next) * 0.5f;
            } else {
                pend[i] = f;
            }
        }
        pend_n = (rate == 8000) ? frames * 2 : frames;
        carry = 0;
        if (auto_lang) {
            size_t room = sizeof auto_buf / sizeof auto_buf[0];
            size_t take = pend_n < room - auto_n ? pend_n : room - auto_n;
            if (take > 0) {
                memcpy(auto_buf + auto_n, pend, take * sizeof(float));
                auto_n += take;
            }
            if (auto_n < 3 * 16000) continue;
            if (!stream_detect(auto_buf, auto_n, lid_path, vad_path, candidates,
                               chosen, sizeof chosen)) {
                fprintf(stderr, "tinyasr could not detect the stream language\n");
                return 1;
            }
            s = tinyasr_session_new(m, chosen, now_s, beam, 0, err, sizeof err);
            if (!s) {
                fprintf(stderr, "tinyasr_session_new: %s\n", err);
                return 1;
            }
            if (context && *context) tinyasr_session_set_context(s, context, NULL, NULL, 0);
            emit_events(tinyasr_session_push(s, auto_buf, auto_n));
            auto_lang = 0;
            auto_n = 0;
            continue;
        }
        if (!s) {
            s = tinyasr_session_new(m, lang, now_s, beam, 0, err, sizeof err);
            if (!s) {
                fprintf(stderr, "tinyasr_session_new: %s\n", err);
                return 1;
            }
            if (context && *context) tinyasr_session_set_context(s, context, NULL, NULL, 0);
        }
        emit_events(tinyasr_session_push(s, pend, pend_n));
    }
    if (auto_lang) {
        if (auto_n < 8000) {
            fprintf(stderr, "tinyasr heard too little audio to detect a language\n");
            return 1;
        }
        if (!stream_detect(auto_buf, auto_n, lid_path, vad_path, candidates,
                           chosen, sizeof chosen)) {
            fprintf(stderr, "tinyasr could not detect the stream language\n");
            return 1;
        }
        s = tinyasr_session_new(m, chosen, now_s, beam, 0, err, sizeof err);
        if (!s) {
            fprintf(stderr, "tinyasr_session_new: %s\n", err);
            return 1;
        }
        if (context && *context) tinyasr_session_set_context(s, context, NULL, NULL, 0);
        emit_events(tinyasr_session_push(s, auto_buf, auto_n));
    }
    if (s) {
        emit_events(tinyasr_session_finish(s));
        tinyasr_session_free(s);
    }
    return rc;
}

static int parse_uint(const char *s, unsigned long min, unsigned long max,
                      uint32_t *out) {
    if (!s || !*s) return 0;
    char *end = NULL;
    unsigned long v = strtoul(s, &end, 10);
    if (!end || *end || end == s || v < min || v > max) return 0;
    *out = (uint32_t)v;
    return 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        printf("%u\n", tinyasr_version());
        return 0;
    }
    const char *model = NULL, *vad = NULL, *para = NULL, *lang = NULL;
    const char *context = NULL, *file = NULL, *lid = NULL, *candidates = NULL;
    uint32_t threads = 1, beam = 0;
    int use_stdin = 0, detect = 0, progress = 0, stream = 0;
    uint32_t rate = 16000;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--model") && i + 1 < argc) model = argv[++i];
        else if (!strcmp(a, "--vad") && i + 1 < argc) vad = argv[++i];
        else if (!strcmp(a, "--para") && i + 1 < argc) para = argv[++i];
        else if (!strcmp(a, "--lang") && i + 1 < argc) lang = argv[++i];
        else if (!strcmp(a, "--context") && i + 1 < argc) context = argv[++i];
        else if (!strcmp(a, "--threads") && i + 1 < argc) {
            if (!parse_uint(argv[++i], 1, 64, &threads)) {
                fprintf(stderr, "--threads wants 1..64\n");
                return 2;
            }
        }
        else if (!strcmp(a, "--beam") && i + 1 < argc) {
            if (!parse_uint(argv[++i], 0, 32, &beam)) {
                fprintf(stderr, "--beam wants 0..32\n");
                return 2;
            }
        }
        else if (!strcmp(a, "--file") && i + 1 < argc) file = argv[++i];
        else if (!strcmp(a, "--lid") && i + 1 < argc) lid = argv[++i];
        else if (!strcmp(a, "--candidates") && i + 1 < argc) candidates = argv[++i];
        else if (!strcmp(a, "--detect")) detect = 1;
        else if (!strcmp(a, "--stream")) stream = 1;
        else if (!strcmp(a, "--progress")) progress = 1;
        else if (!strcmp(a, "--rate") && i + 1 < argc) {
            if (!parse_uint(argv[++i], 8000, 16000, &rate)) {
                fprintf(stderr, "--rate wants 8000 or 16000\n");
                return 2;
            }
        }
        else if (!strcmp(a, "--stdin")) use_stdin = 1;
        else if (!strcmp(a, "--help")) {
            fprintf(stderr, "usage: tinyasr-run --version\n"
                    "       tinyasr-run --model PACK --vad VAD [--para TPAR] --lang CODE\n"
                    "                   [--threads N] [--beam N] [--context TEXT] [--progress]\n"
                    "                   (--file CLIP.wav | --stdin)\n"
                    "       tinyasr-run --detect --lid TINYLID.bin [--vad VAD]\n"
                    "                   [--candidates en,fr] (--file CLIP.wav | --stdin)\n"
                    "       tinyasr-run --stream --model PACK --vad VAD [--para TPAR]\n"
                    "                   --lang CODE|auto [--lid TINYLID.bin --candidates en,fr]\n"
                    "                   [--rate 8000|16000] [--threads N] [--beam N]\n"
                    "                   [--context TEXT] --stdin\n");
            return 0;
        } else {
            fprintf(stderr, "unknown argument: %s\n", a);
            return 2;
        }
    }
    if (use_stdin && file) {
        fprintf(stderr, "give --file or --stdin, not both\n");
        return 2;
    }
    if (!use_stdin && !file) {
        fprintf(stderr, "tinyasr-run needs --file or --stdin\n");
        return 2;
    }
    if (detect) {
        if (!lid) {
            fprintf(stderr, "tinyasr-run --detect needs --lid\n");
            return 2;
        }
        Audio d = {0};
        char derr[512] = {0};
        if (!read_audio(use_stdin ? "-" : file, &d, derr, sizeof derr)) {
            fprintf(stderr, "%s\n", derr);
            return 4;
        }
        int rc = run_detect(&d, lid, vad, candidates);
        free(d.pcm);
        return rc;
    }
    if (!model || !vad || !lang) {
        fprintf(stderr, "tinyasr-run needs --model, --vad and --lang\n");
        return 2;
    }
    char err[512] = {0};
    tinyasr_models *m = tinyasr_load_file(model, vad, err, sizeof err);
    if (!m) {
        fprintf(stderr, "tinyasr_load_file: %s\n", err);
        return 3;
    }
    if (para && *para && !tinyasr_set_para_file(m, para, err, sizeof err)) {
        fprintf(stderr, "tinyasr_set_para_file: %s\n", err);
        tinyasr_free(m);
        return 3;
    }
    if (threads > 1) tinyasr_set_threads(m, threads);
    if (stream) {
        if (!use_stdin) {
            fprintf(stderr, "--stream reads raw PCM on stdin (--stdin)\n");
            tinyasr_free(m);
            return 2;
        }
        int src = run_stream_mode(m, lang, context, lid, candidates, vad, beam, (int)rate);
        tinyasr_free(m);
        return src;
    }
    Audio a = {0};
    if (!read_audio(use_stdin ? "-" : file, &a, err, sizeof err)) {
        fprintf(stderr, "%s\n", err);
        tinyasr_free(m);
        return 4;
    }
    double t0 = now_s();
    tinyasr_file *f = tinyasr_file_new(m, lang, beam, err, sizeof err);
    if (!f) {
        fprintf(stderr, "tinyasr_file_new: %s\n", err);
        free(a.pcm);
        tinyasr_free(m);
        return 5;
    }
    if (context && *context) tinyasr_file_set_context(f, context, NULL, NULL, 0);
    printf("{\"ok\":1,\"version\":%u,\"audio_s\":%.3f,\"pieces\":[",
           tinyasr_version(), (double)a.n / 16000.0);
    int pieces = 0;
    int last_pct = -1;
    const char *j;
    const size_t chunk = 1600;
    for (size_t off = 0; off < a.n; off += chunk) {
        size_t len = a.n - off < chunk ? a.n - off : chunk;
        tinyasr_file_push(f, a.pcm + off, len);
        while ((j = tinyasr_file_next(f))) {
            if (pieces++) fputc(',', stdout);
            fputs(j, stdout);
        }
        if (progress) {
            float pf = tinyasr_file_progress(f);
            if (pf >= 0.0f) {
                int pct = (int)(pf * 100.0f + 0.5f);
                if (pct > 100) pct = 100;
                if (pct > last_pct) {
                    last_pct = pct;
                    fprintf(stderr, "tinyasr progress = %d%%\n", pct);
                    fflush(stderr);
                }
            }
        }
    }
    tinyasr_file_finish(f);
    while ((j = tinyasr_file_next(f))) {
        if (pieces++) fputc(',', stdout);
        fputs(j, stdout);
    }
    if (progress && last_pct < 100) {
        fprintf(stderr, "tinyasr progress = 100%%\n");
        fflush(stderr);
    }
    printf("],\"wall_s\":%.4f}\n", now_s() - t0);
    tinyasr_file_free(f);
    free(a.pcm);
    tinyasr_free(m);
    return 0;
}
