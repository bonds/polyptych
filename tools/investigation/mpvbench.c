// mpvbench — replicate polyptych's libmpv configuration + software render path
// and measure decode+scale+copy throughput. Non-GUI: no windows are opened.
//
// Mirrors Sources/polyptych/MPVController.swift:
//   vo=libmpv, hwdec=no, video-sync=audio, keepaspect=yes, cache/cache-secs=60,
//   demuxer-max-bytes=500M, demuxer-readahead-secs=60, cache-pause=yes
//   render context: MPV_RENDER_API_TYPE_SW, BGRA, size <rw>x<rh>
// and AppDelegate.renderFrame(): per-display slice row-copy into a fresh buffer
// (and, with --cgimage, the same CGImage wrap the app does).
//
// usage:
//   mpvbench <file> <renderW> <renderH> <nScreens> <screenWpt> <screenHpt> <bezel> [options]
//
// options:
//   -o key=value      set an mpv option (repeatable). e.g. -o untimed=yes
//   --untimed         shorthand for -o untimed=yes (peak-throughput mode)
//   --no-fanout       skip the per-display slice copies (isolates render cost)
//   --fanout-only     skip mpv_render_context_render (isolates copy cost)
//   --reuse           reuse per-display buffers instead of malloc/free per frame
//                     (the app allocates per frame; default here matches the app)
//   --cgimage         wrap each slice in a CGImage (macOS) like the app does
//   --duration N      stop after N seconds of wall clock
//   --json            emit one machine-readable JSON line on stdout at exit
//
// The render target is whatever rw/rh you pass: 1920x1080 (app default),
// 3840x2160 (4K landscape, 1:1 with a 4K source), or 2160x3840 (4K portrait).
#include <mpv/client.h>
#include <mpv/render.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#ifdef __APPLE__
#include <CoreGraphics/CoreGraphics.h>
#include <CoreFoundation/CoreFoundation.h>
#endif

static mpv_handle *g_mpv;
static mpv_render_context *g_rctx;
static volatile int g_needs_render = 0;

#define MAX_OPTS 16
static const char *g_opt_k[MAX_OPTS];
static const char *g_opt_v[MAX_OPTS];
static int g_nopts = 0;

static double now_s(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void on_mpv_render_update(void *ctx) { (void)ctx; g_needs_render = 1; }
static void on_mpv_events(void *ctx) { (void)ctx; }

static void set_opt(const char *k, const char *v) {
    mpv_set_option_string(g_mpv, k, v);
}

// Pure memcpy bandwidth: how fast can this SoC move bytes through memcpy?
// (routed through a volatile function pointer + a volatile read so the
// compiler cannot delete the copy)
static void *(*volatile g_memcpy)(void *, const void *, size_t) = memcpy;
static volatile unsigned char g_sink;

static void memcpy_bench(size_t bytes, int reps) {
    unsigned char *a = malloc(bytes), *b = malloc(bytes);
    if (!a || !b) { fprintf(stderr, "memcpy_bench: alloc failed\n"); return; }
    memset(a, 1, bytes); memset(b, 2, bytes);
    double best = 0;
    for (int i = 0; i < reps; i++) {
        double t0 = now_s();
        g_memcpy(b, a, bytes);
        double dt = now_s() - t0;
        if (dt > 0) { double gbs = (double)bytes / dt / 1e9; if (gbs > best) best = gbs; }
    }
    g_sink = b[bytes - 1];
    fprintf(stderr, "[bench] memcpy %zu bytes: best %.1f GB/s (single thread, %.2f ms/op)\n",
            bytes, best, best > 0 ? (double)bytes / (best * 1e9) * 1000.0 : -1.0);
    free(a); free(b);
}

int main(int argc, char **argv) {
    if (argc < 8) {
        fprintf(stderr, "usage: %s file rw rh nscreens swpt shpt bezel [options]\n", argv[0]);
        fprintf(stderr, "see the header comment for options\n");
        return 2;
    }
    const char *file = argv[1];
    int rw = atoi(argv[2]), rh = atoi(argv[3]);
    int nsc = atoi(argv[4]);
    int swpt = atoi(argv[5]), shpt = atoi(argv[6]);
    double bezel = atof(argv[7]);

    int no_fanout = 0, fanout_only = 0, reuse = 0, want_cgimage = 0, want_json = 0;
    double duration = 0;
    // Back-compat: the old harness took a bare "key value" pair in argv[8]/[9].
    const char *legacy_k = NULL, *legacy_v = NULL;

    for (int i = 8; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "-o") && i + 1 < argc) {
            char *kv = strdup(argv[++i]);
            char *eq = strchr(kv, '=');
            if (eq && g_nopts < MAX_OPTS) { *eq = 0; g_opt_k[g_nopts] = kv; g_opt_v[g_nopts] = eq + 1; g_nopts++; }
        } else if (!strcmp(a, "--untimed")) {
            if (g_nopts < MAX_OPTS) { g_opt_k[g_nopts] = "untimed"; g_opt_v[g_nopts] = "yes"; g_nopts++; }
        } else if (!strcmp(a, "--no-fanout"))   { no_fanout = 1; }
        else if (!strcmp(a, "--fanout-only"))   { fanout_only = 1; }
        else if (!strcmp(a, "--reuse"))         { reuse = 1; }
        else if (!strcmp(a, "--cgimage"))       { want_cgimage = 1; }
        else if (!strcmp(a, "--json"))          { want_json = 1; }
        else if (!strcmp(a, "--duration") && i + 1 < argc) { duration = atof(argv[++i]); }
        else if (i == 8 && i + 1 < argc)        { legacy_k = argv[8]; legacy_v = argv[9]; i++; }
    }

    g_mpv = mpv_create();
    if (!g_mpv) { fprintf(stderr, "mpv_create failed\n"); return 1; }

    set_opt("vo", "libmpv");
    set_opt("hwdec", "no");
    set_opt("keepaspect", "yes");
    set_opt("pause", "yes");
    set_opt("audio-buffer", "0.05");
    set_opt("video-sync", "audio");
    set_opt("cache", "yes");
    set_opt("cache-secs", "60");
    set_opt("demuxer-readahead-secs", "60");
    set_opt("demuxer-max-bytes", "500M");
    set_opt("cache-pause", "yes");
    set_opt("aid", "no");        // measurement only: skip audio device
    set_opt("terminal", "no");
    set_opt("msg-level", "all=no");

    if (legacy_k && legacy_v) set_opt(legacy_k, legacy_v);
    for (int i = 0; i < g_nopts; i++) set_opt(g_opt_k[i], g_opt_v[i]);

    if (mpv_initialize(g_mpv) < 0) { fprintf(stderr, "mpv_initialize failed\n"); return 1; }
    mpv_set_wakeup_callback(g_mpv, on_mpv_events, NULL);

    const char *api = MPV_RENDER_API_TYPE_SW;
    mpv_render_param ip[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)api },
        { MPV_RENDER_PARAM_INVALID, NULL },
    };
    if (mpv_render_context_create(&g_rctx, g_mpv, ip) < 0) { fprintf(stderr, "rctx create failed\n"); return 1; }
    mpv_render_context_set_update_callback(g_rctx, on_mpv_render_update, NULL);

    const char *cmd[] = { "loadfile", file, NULL };
    if (mpv_command(g_mpv, cmd) < 0) { fprintf(stderr, "loadfile failed\n"); return 1; }

    // wait for file to load
    while (1) {
        mpv_event *e = mpv_wait_event(g_mpv, 0.1);
        if (e->event_id == MPV_EVENT_FILE_LOADED) break;
        if (e->event_id == MPV_EVENT_END_FILE) { fprintf(stderr, "load failed\n"); return 1; }
    }

    size_t stride = (size_t)rw * 4;
    size_t bufsz = stride * (size_t)rh;
    unsigned char *buf = malloc(bufsz);
    if (!buf) { fprintf(stderr, "render buffer alloc failed (%.1f MB)\n", bufsz / 1e6); return 1; }
    memset(buf, 0, bufsz);

    // slice geometry, mirroring DisplayLayout + AppDelegate.renderFrame()
    int sliceW = (int)((double)swpt * (double)rw / (double)(swpt * nsc));
    int sliceH = (int)((double)shpt * (double)rh / (double)shpt);
    int crop = (int)((double)sliceW * bezel);
    int cw = sliceW - crop * 2; if (cw < 1) cw = 1;
    unsigned char **dst = calloc(nsc, sizeof(*dst));
    for (int i = 0; i < nsc; i++) dst[i] = malloc((size_t)cw * sliceH * 4);
    double slice_bytes = (double)cw * sliceH * 4;
    fprintf(stderr,
            "render=%dx%d stride=%zu buf=%.1fMB  per-slice copy=%dx%d=%.2fMB x%d => %.2fMB/frame"
            "  mode=%s%s%s%s\n",
            rw, rh, stride, bufsz / 1e6, cw, sliceH, slice_bytes / 1e6, nsc,
            slice_bytes * nsc / 1e6,
            fanout_only ? "fanout-only" : "full",
            no_fanout ? "+no-fanout" : "",
            reuse ? "+reuse" : "+malloc-per-frame",
            want_cgimage ? "+cgimage" : "");

    memcpy_bench(bufsz, 5);   // achieved single-thread memcpy bandwidth
    // one slice's worth of memory: the fan-out copy volume per frame
    memcpy_bench((size_t)slice_bytes * nsc, 5);

    mpv_set_property_string(g_mpv, "pause", "no");

    double t0 = now_s(), win = t0;
    long frames = 0, win_frames = 0;
    double sum_render = 0, max_render = 0, total_sum = 0;
    double sum_copy = 0, max_copy = 0, bytes_copied = 0, sum_cgimg = 0, max_cgimg = 0;
    double total_copy = 0, total_cgimg = 0, total_bytes = 0;

    while (1) {
        double tnow = now_s();
        if (duration > 0 && tnow - t0 >= duration) break;
        int done = 0;
        while (1) {   // drain events without blocking (the app never gates rendering on wait_event)
            mpv_event *e = mpv_wait_event(g_mpv, 0);
            if (e->event_id == MPV_EVENT_NONE) break;
            if (e->event_id == MPV_EVENT_END_FILE || e->event_id == MPV_EVENT_SHUTDOWN) done = 1;
        }
        if (done) break;

        if (!fanout_only) {
            if (!g_needs_render && !mpv_render_context_update(g_rctx)) {
                struct timespec nap = { 0, 200000 }; // 200us
                nanosleep(&nap, NULL);
                continue;
            }
            g_needs_render = 0;
        }

        double r0 = now_s();
        int rc = 0;
        if (!fanout_only) {
            int sz[2] = { rw, rh };
            char fmt[] = "bgra";
            size_t st = stride;
            mpv_render_param params[] = {
                { MPV_RENDER_PARAM_SW_SIZE, sz },
                { MPV_RENDER_PARAM_SW_FORMAT, fmt },
                { MPV_RENDER_PARAM_SW_STRIDE, &st },
                { MPV_RENDER_PARAM_SW_POINTER, buf },
                { MPV_RENDER_PARAM_INVALID, NULL },
            };
            rc = mpv_render_context_render(g_rctx, params);
        }
        double rms = (now_s() - r0) * 1000.0;

        // per-display slice fan-out (AppDelegate.renderFrame copies for every slice)
        double cms = 0, gms = 0;
        if (rc >= 0 && !no_fanout) {
            double c0 = now_s();
            for (int i = 0; i < nsc; i++) {
                unsigned char *d = reuse ? dst[i] : malloc((size_t)cw * sliceH * 4);
                for (int row = 0; row < sliceH; row++) {
                    memcpy(d + (size_t)row * cw * 4,
                           buf + (size_t)row * stride + (size_t)crop * 4,
                           (size_t)cw * 4);
                }
                bytes_copied += slice_bytes;
#ifdef __APPLE__
                if (want_cgimage) {
                    double g0 = now_s();
                    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, d, (size_t)cw * sliceH * 4, NULL);
                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    CGImageRef img = prov ? CGImageCreate(cw, sliceH, 8, 32, (size_t)cw * 4, cs,
                        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little,
                        prov, NULL, true, kCGRenderingIntentDefault) : NULL;
                    if (img) CGImageRelease(img);
                    if (cs) CGColorSpaceRelease(cs);
                    if (prov) CGDataProviderRelease(prov);
                    gms += (now_s() - g0) * 1000.0;
                }
#else
                (void)want_cgimage;
#endif
                if (!reuse) free(d);
            }
            cms = (now_s() - c0) * 1000.0;
        }
        sum_copy += cms; if (cms > max_copy) max_copy = cms;
        sum_cgimg += gms; if (gms > max_cgimg) max_cgimg = gms;
        total_copy += cms; total_cgimg += gms; total_bytes += slice_bytes * nsc;

        sum_render += rms; total_sum += rms; if (rms > max_render) max_render = rms;
        frames++; win_frames++;

        double t = now_s();
        if (t - win >= 1.0) {
            int64_t d = 0;
            mpv_get_property(g_mpv, "frame-drop-count", MPV_FORMAT_INT64, &d);
            fprintf(stderr,
                    "[bench] %2.0f fps  render: avg %.1fms  copy: avg %.1fms  cgimg: avg %.1fms"
                    "  drops:%d  (%.0f MB/s copied)\n",
                    win_frames / (t - win), sum_render / win_frames, sum_copy / win_frames,
                    sum_cgimg / win_frames, (int)d, bytes_copied / (t - win) / 1e6);
            win = t; win_frames = 0; sum_render = 0; max_render = 0; bytes_copied = 0;
            sum_copy = 0; max_copy = 0; sum_cgimg = 0; max_cgimg = 0;
        }
        (void)0;
    }
    double total = now_s() - t0;
    int64_t d = 0;
    mpv_get_property(g_mpv, "frame-drop-count", MPV_FORMAT_INT64, &d);
    double fps = frames / total;
    fprintf(stderr,
            "[bench] TOTAL %ld frames in %.2fs = %.1f fps | overall avg render %.2f ms "
            "(max %.1f) | avg copy %.2f ms (max %.1f) | avg cgimg %.2f ms | drops %d\n",
            frames, total, fps, total_sum / frames, max_render,
            frames ? total_copy / frames : 0.0, max_copy,
            frames ? total_cgimg / frames : 0.0, (int)d);
    if (want_json) {
        printf("{\"render_w\":%d,\"render_h\":%d,\"screens\":%d,\"fanout\":%d,\"reuse\":%d,\"cgimage\":%d,"
               "\"frames\":%ld,\"seconds\":%.3f,\"fps\":%.2f,\"render_ms\":%.3f,"
               "\"render_max_ms\":%.3f,\"copy_ms_per_frame\":%.3f,\"copy_max_ms\":%.3f,"
               "\"cgimg_ms_per_frame\":%.3f,\"drops\":%d,\"copy_MB_per_frame\":%.2f,"
               "\"moved_MBps_at_fps\":%.1f}\n",
               rw, rh, nsc, !no_fanout && !fanout_only, reuse, want_cgimage,
               frames, total, fps, total_sum / frames, max_render,
               frames ? total_copy / frames : 0.0, max_copy,
               frames ? total_cgimg / frames : 0.0, (int)d,
               slice_bytes * nsc / 1e6,
               frames ? total_bytes / total / 1e6 : 0.0);
    }
    return 0;
}
