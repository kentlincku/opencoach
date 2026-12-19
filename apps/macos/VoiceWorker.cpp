// One model per process. Local pipes carry little-endian [bytes, voice, speed%]
// followed by mono Float32 (16 kHz) or UTF-8. Replies: [bytes] + UTF-8 or
// mono Float32 (24 kHz). A zero length is a recoverable inference failure.
#include <sherpa-onnx/c-api/c-api.h>
#include <sandbox.h>
#include <unistd.h>
#include <poll.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static bool isolate() {
    char cwd[4096];
    if (!getcwd(cwd, sizeof cwd) || strpbrk(cwd, "\"\\\n\r")) return false;
    const auto profile = std::string("(version 1)(deny default)(allow sysctl-read)"
        "(allow file-read* (subpath \"/System\")(subpath \"/usr/lib\")"
        "(literal \"/dev/urandom\")(subpath \"") + cwd + "\"))";
    char *reason = nullptr;
    const bool ok = sandbox_init(profile.c_str(), 0, &reason) == 0;
    if (reason) sandbox_free_error(reason);
    return ok;
}

static bool send(const void *data, uint32_t n) {
    return fwrite(&n, sizeof n, 1, stdout) == 1 &&
        (!n || fwrite(data, 1, n, stdout) == n) && fflush(stdout) == 0;
}

static const SherpaOnnxOfflineRecognizer *whisper(const char *kind) {
    const char *name = !strcmp(kind, "whisper") ? "tiny.en" :
        !strcmp(kind, "base") ? "base.en" : !strcmp(kind, "small") ? "small.en" :
        !strcmp(kind, "turbo") ? "turbo" : nullptr;
    if (!name) return nullptr;
    const std::string prefix(name);
    const auto enc = prefix + "-encoder.int8.onnx";
    const auto dec = prefix + "-decoder.int8.onnx";
    const auto tokens = prefix + "-tokens.txt";
    SherpaOnnxOfflineRecognizerConfig c{};
    c.feat_config.sample_rate = 16000;
    c.feat_config.feature_dim = prefix == "turbo" ? 128 : 80;
    auto &m = c.model_config;
    m.whisper.encoder = enc.c_str();
    m.whisper.decoder = dec.c_str();
    m.whisper.language = "en";
    m.whisper.task = "transcribe";
    m.tokens = tokens.c_str();
    m.num_threads = 3;
    m.provider = "cpu";
    c.decoding_method = "greedy_search";
    return SherpaOnnxCreateOfflineRecognizer(&c);
}

static const SherpaOnnxOfflineTts *kokoro() {
    SherpaOnnxOfflineTtsConfig c{};
    c.model.kokoro.model = "model.int8.onnx";
    c.model.kokoro.voices = "voices.bin";
    c.model.kokoro.tokens = "tokens.txt";
    c.model.kokoro.lang = "en-us";
    c.model.kokoro.data_dir = "espeak-ng-data";
    c.model.kokoro.length_scale = 1;
    c.model.provider = "cpu";
    // The short-segment benchmark favored five threads for CPU cost.
    const long cpus = sysconf(_SC_NPROCESSORS_ONLN);
    c.model.num_threads = cpus > 0 ? int(std::min(5L, (cpus + 1) / 2)) : 3;
    c.max_num_sentences = 1;
    c.silence_scale = 1;
    return SherpaOnnxCreateOfflineTts(&c);
}

int main(int argc, char **argv) {
    if (argc != 2 || !isolate()) return 2;
    const auto *asr = whisper(argv[1]);
    const bool timing = !strcmp(argv[1], "kokoro-timing");
    const auto *tts = (timing || !strcmp(argv[1], "kokoro")) ? kokoro() : nullptr;
    if (!asr && !tts) return 3;
    if (timing) std::fputs("ready\n", stderr);
    pollfd input{STDIN_FILENO, POLLIN, 0};
    while (poll(&input, 1, 60000) > 0) {
        uint32_t h[3];
        if (fread(h, sizeof h, 1, stdin) != 1 || h[0] == 0) break;
        if (asr) {
            if (h[0] % 4 || h[0] > 16000*30*4) return 4;
            std::vector<float> x(h[0]/4);
            if (fread(x.data(),1,h[0],stdin) != h[0]) break;
            for (float f : x) if (!std::isfinite(f)) return 4;
            auto *s = SherpaOnnxCreateOfflineStream(asr);
            if (!s) return 5;
            SherpaOnnxAcceptWaveformOffline(s,16000,x.data(),int(x.size()));
            SherpaOnnxDecodeOfflineStream(asr,s);
            auto *r = SherpaOnnxGetOfflineStreamResult(s);
            const char *text = r && r->text ? r->text : "";
            bool ok = send(text, uint32_t(strlen(text)));
            if (r) SherpaOnnxDestroyOfflineRecognizerResult(r);
            SherpaOnnxDestroyOfflineStream(s);
            if (!ok) break;
        } else {
            if (h[0] > 2400 || h[1] > 19 || h[2] < 80 || h[2] > 120) return 4;
            std::string text(h[0],'\0');
            if (fread(text.data(),1,h[0],stdin) != h[0]) break;
            auto *a = SherpaOnnxOfflineTtsGenerate(tts,text.c_str(),h[1],h[2]/100.f);
            bool ok = a && a->sample_rate == 24000 && a->n > 0 && a->n <= 24000*120
                ? send(a->samples,a->n*4) : send(nullptr,0);
            if (a) SherpaOnnxDestroyOfflineTtsGeneratedAudio(a);
            if (!ok) break;
        }
    }
    if (asr) SherpaOnnxDestroyOfflineRecognizer(asr);
    if (tts) SherpaOnnxDestroyOfflineTts(tts);
}
