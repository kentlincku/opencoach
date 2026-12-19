// Only signed, bundled model data and the existing bounded PCM protocol.
// No caller-supplied paths, command strings or network entitlements.
#import <Foundation/Foundation.h>
#include "whisper.h"
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <poll.h>
#include <unistd.h>
#include <string>
#include <vector>

static std::atomic<bool> coreLoaded{false}, metalLoaded{false}, backendFailed{false};
static void observe(ggml_log_level, const char *line, void *) {
    if (strstr(line, "Core ML model loaded")) coreLoaded = true;
    if (strstr(line, "using MTL")) metalLoaded = true;
    if (strstr(line, "failed to initialize MTL")) backendFailed = true;
}

static int infer(whisper_context *ctx, uint32_t bytes) {
    if (!bytes || bytes % 4 || bytes > 16000*30*4) return 4;
    std::vector<float> audio(bytes / 4);
    if (fread(audio.data(), 1, bytes, stdin) != bytes) return 4;
    for (float f : audio) if (!std::isfinite(f)) return 4;
    auto p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = 3;
    p.language = "en";
    p.print_progress = p.print_realtime = p.print_timestamps = p.print_special = false;
    p.no_context = true;
    p.no_timestamps = true;
    p.temperature_inc = 0;
    p.greedy.best_of = 1;
    whisper_reset_timings(ctx);
    if (whisper_full(ctx, p, audio.data(), int(audio.size()))) return 5;
    std::string text;
    for (int i = 0; i < whisper_full_n_segments(ctx); ++i)
        text += whisper_full_get_segment_text(ctx, i);
    if (text.size() > 16384) return 6;
    const uint32_t len = uint32_t(text.size());
    if (fwrite(&len, 4, 1, stdout) != 1 || fwrite(text.data(), 1, len, stdout) != len ||
        fflush(stdout)) return 7;
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        const std::string mode(argv[1]);
        if (mode != "cpu" && mode != "coreml" && mode != "metal" && mode != "both") return 2;
        const bool core = mode == "coreml" || mode == "both";
        const bool gpu = mode == "metal" || mode == "both";
        // whisper.cpp derives the encoder path from the model basename.
        // The CPU and Metal-only path is an in-bundle alias of the same file.
        NSString *name = core ? @"ggml-tiny.en-q8_0" : @"baseline";
        NSString *path = [NSBundle.mainBundle pathForResource:name ofType:@"bin"];
        if (!path) return 3;
        whisper_log_set(observe, nullptr);
        auto params = whisper_context_default_params();
        params.use_gpu = gpu;
        auto *ctx = whisper_init_from_file_with_params(path.fileSystemRepresentation, params);
        if (!ctx || core != coreLoaded.load() || gpu != metalLoaded.load() || backendFailed.load()) {
            fprintf(stderr, "Backend unavailable (CoreML=%d Metal=%d)\n", int(coreLoaded), int(metalLoaded));
            return 3;
        }
        fprintf(stderr, "Whisper ready CoreML=%d Metal=%d\n", int(coreLoaded), int(metalLoaded));
        pollfd in{STDIN_FILENO, POLLIN, 0};
        while (poll(&in, 1, 60000) > 0) {
            uint32_t header[3];
            if (fread(header, sizeof header, 1, stdin) != 1) break;
            @autoreleasepool {
                int rc = infer(ctx,header[0]);
                if (rc) return rc;
            }
        }
        whisper_free(ctx);
    }
    return 0;
}
