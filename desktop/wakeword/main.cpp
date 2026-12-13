// jawnos-wakeword -- the desktop's always-on gate.
//
// It reads 16 kHz mono s16le PCM from stdin and runs the same microWakeWord
// model the watch and deck run, through the same micro_features front-end
// (~/jawnos-fw/watch-libs/micro_features). Only the mic feed differs, which is
// exactly the split docs/voice-inputs.md describes: the gate is cheap and
// always on; whisper runs only on the utterance that follows a wake.
//
// The protocol is one line per event on stdout, so a reader never needs a
// Python audio stack or a TFLite binding:
//
//   READY <mode> <cutoff>       the model loaded; audio may be fed now
//   PROB <0-255>                every inference (10 a second), for status/test
//   WAKE <0-255>                the sliding window crossed the cutoff
//   ERROR <text>                a fatal setup problem; the process exits 2
//
// Build it with desktop/wakeword/build.sh (or `jawnosctl voice build`). It is
// deliberately not built by the installer: a compiler and the ~/jawnos-fw
// checkout are only needed by someone who turns the listener on.
#include <cmath>
#include <cstdint>
#include <ctime>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "jawn_micro_features.h"
#include "tensorflow/lite/micro/micro_allocator.h"
#include "tensorflow/lite/micro/micro_interpreter.h"
#include "tensorflow/lite/micro/micro_mutable_op_resolver.h"
#include "tensorflow/lite/micro/micro_resource_variable.h"
#include "tensorflow/lite/schema/schema_generated.h"

#include "hey_jawn_model.h"
#include "jawn_do_model.h"
#include "vad_model.h"

namespace {

// The window the watch uses: five consecutive logits must all be over the
// cutoff, which is what makes a stray frame unlikely to open a capture.
constexpr int kWindow = 5;
constexpr int kTensorArena = 32768;
constexpr int kVarArena = 8192;
constexpr int kResourceVariables = 20;
constexpr int kFrameSamples = 160;  // 10 ms at 16 kHz

constexpr const char *kUsage =
    "usage: jawnos-wakeword [--mode hey_jawn|jawn_do|vad] [--cutoff 0.55]\n"
    "                        [--quiet] [--list]\n";

struct Word {
  const char *mode;
  const unsigned char *bytes;
  unsigned int len;
  float cutoff;
};

const Word kWords[] = {
    {"vad", vad_model, vad_model_len, 0.30f},
    {"hey_jawn", hey_jawn_model, hey_jawn_model_len, 0.55f},
    // jawn_do is the same trained bytes as hey_jawn today (see
    // docs/voice-wake-words.md); the setting exists, the phrase does not yet.
    {"jawn_do", jawn_do_model, jawn_do_model_len, 0.55f},
};

const Word *word_for(const std::string &mode) {
  for (const auto &w : kWords) {
    if (mode == w.mode) {
      return &w;
    }
  }
  return nullptr;
}

struct Detector {
  tflite::MicroMutableOpResolver<20> resolver;
  tflite::MicroInterpreter *interp = nullptr;
  TfLiteTensor *in = nullptr;
  TfLiteTensor *out = nullptr;
  unsigned char *tensor_arena = nullptr;
  unsigned char *var_arena = nullptr;
  unsigned char stride = 1;
  unsigned char step = 0;
  unsigned char probs[kWindow] = {0};
  int idx = 0;
  unsigned char cutoff_q = 127;
  bool ready = false;

  bool load(const Word *w, float cutoff) {
    if (!jawn_features_init()) {
      return false;
    }
    auto &r = resolver;
    r.AddCallOnce();
    r.AddVarHandle();
    r.AddReshape();
    r.AddReadVariable();
    r.AddStridedSlice();
    r.AddConcatenation();
    r.AddAssignVariable();
    r.AddConv2D();
    r.AddMul();
    r.AddAdd();
    r.AddMean();
    r.AddFullyConnected();
    r.AddLogistic();
    r.AddQuantize();
    r.AddDepthwiseConv2D();
    r.AddAveragePool2D();
    r.AddMaxPool2D();
    r.AddPad();
    r.AddPack();
    r.AddSplitV();

    var_arena = static_cast<unsigned char *>(std::malloc(kVarArena));
    tensor_arena = static_cast<unsigned char *>(std::malloc(kTensorArena));
    if (!var_arena || !tensor_arena) {
      return false;
    }
    auto *ma = tflite::MicroAllocator::Create(var_arena, kVarArena);
    if (!ma) {
      return false;
    }
    auto *mrv = tflite::MicroResourceVariables::Create(ma, kResourceVariables);
    if (!mrv) {
      return false;
    }
    const tflite::Model *model = tflite::GetModel(w->bytes);
    if (!model) {
      return false;
    }
    interp = new tflite::MicroInterpreter(model, r, tensor_arena, kTensorArena, mrv);
    if (interp->AllocateTensors() != kTfLiteOk) {
      return false;
    }
    in = interp->input(0);
    out = interp->output(0);
    if (!in || !out || in->dims->size < 2) {
      return false;
    }
    stride = static_cast<unsigned char>(in->dims->data[1]);
    if (stride == 0) {
      stride = 1;
    }
    if (stride > 16) {
      std::fprintf(stderr, "jawnos-wakeword: input stride %u is not a streaming window\n",
                   static_cast<unsigned>(stride));
      return false;
    }
    cutoff_q = static_cast<unsigned char>(cutoff * 255.0f);
    for (int i = 0; i < kWindow; i++) {
      probs[i] = 0;
    }
    idx = 0;
    step = 0;
    ready = true;
    return true;
  }

  // Feed one 10 ms feature slice. Returns the model probability (0-255), or -1
  // when the stride is still filling its input window.
  int feed(const uint16_t *features) {
    if (!ready) {
      return -1;
    }
    int8_t f[JAWN_FEATURE_SIZE];
    for (int i = 0; i < JAWN_FEATURE_SIZE; i++) {
      // the microWakeWord int8 mapping: (((f / 25.6) / 26.0) * 256) - 128
      int32_t v = (static_cast<int32_t>(features[i]) * 256 + 333) / 666;
      v += -128;
      if (v < -128) {
        v = -128;
      }
      if (v > 127) {
        v = 127;
      }
      f[i] = static_cast<int8_t>(v);
    }

    if (in->type == kTfLiteInt8) {
      std::memcpy(in->data.int8 + JAWN_FEATURE_SIZE * step, f,
                  JAWN_FEATURE_SIZE);
    }
    else if (in->type == kTfLiteUInt8) {
      unsigned char *dst = in->data.uint8 + JAWN_FEATURE_SIZE * step;
      for (int i = 0; i < JAWN_FEATURE_SIZE; i++) {
        dst[i] = static_cast<unsigned char>(f[i] + 128);
      }
    }
    else {
      std::fprintf(stderr, "jawnos-wakeword: model input is not int8/uint8\n");
      ready = false;
      return -1;
    }
    step++;
    if (step < stride) {
      return -1;
    }
    step = 0;
    if (interp->Invoke() != kTfLiteOk) {
      return -1;
    }

    int p = 0;
    if (out->type == kTfLiteUInt8) {
      p = out->data.uint8[0];
    }
    else if (out->type == kTfLiteInt8) {
      p = static_cast<int>(out->data.int8[0]) + 128;
    }
    else if (out->type == kTfLiteFloat32) {
      p = static_cast<int>(out->data.f[0] * 255.0f);
    }
    if (p < 0) {
      p = 0;
    }
    if (p > 255) {
      p = 255;
    }
    probs[idx] = static_cast<unsigned char>(p);
    idx = (idx + 1) % kWindow;
    return p;
  }

  bool over_cutoff() const {
    int sum = 0;
    for (int i = 0; i < kWindow; i++) {
      sum += probs[i];
    }
    return sum > static_cast<int>(cutoff_q) * kWindow;
  }
};

// The watch's one-pole high pass (~13 Hz at 16 kHz). A laptop codec usually
// centres its samples already, but the same filter costs nothing and makes a
// board-like pedestal harmless to the model's log-mel front-end.
void high_pass(int16_t *samples, size_t count, float *x1, float *y1,
               bool *primed) {
  const float r = 0.995f;
  for (size_t i = 0; i < count; i++) {
    float x = static_cast<float>(samples[i]);
    if (!*primed) {
      *x1 = x;
      *y1 = 0.0f;
      *primed = true;
    }
    float y = x - *x1 + r * *y1;
    *x1 = x;
    *y1 = y;
    if (y > 32767.0f) {
      y = 32767.0f;
    }
    else if (y < -32768.0f) {
      y = -32768.0f;
    }
    samples[i] = static_cast<int16_t>(y);
  }
}

// Wall-clock milliseconds, only for the duplicate-fire guard.
long long now_ms() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<long long>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

}  // namespace

int main(int argc, char **argv) {
  std::string mode = "hey_jawn";
  float cutoff = -1.0f;
  bool quiet = false;

  for (int i = 1; i < argc; i++) {
    std::string arg = argv[i];
    if (arg == "--help" || arg == "-h") {
      std::fputs(kUsage, stdout);
      return 0;
    }
    if (arg == "--list") {
      for (const auto &w : kWords) {
        std::printf("%s\n", w.mode);
      }
      return 0;
    }
    if (arg == "--quiet") {
      quiet = true;
      continue;
    }
    if (arg == "--mode" && i + 1 < argc) {
      mode = argv[++i];
      continue;
    }
    if (arg == "--cutoff" && i + 1 < argc) {
      cutoff = std::strtof(argv[++i], nullptr);
      continue;
    }
    std::fprintf(stderr, "jawnos-wakeword: unknown argument %s\n%s", arg.c_str(), kUsage);
    return 2;
  }

  const Word *word = word_for(mode);
  if (!word) {
    std::printf("ERROR no model for mode '%s'\n", mode.c_str());
    std::fflush(stdout);
    return 2;
  }
  if (!(cutoff > 0.0f && cutoff < 1.0f)) {
    cutoff = word->cutoff;
  }

  Detector detector;
  if (!detector.load(word, cutoff)) {
    std::printf("ERROR could not load the %s model\n", mode.c_str());
    std::fflush(stdout);
    return 2;
  }
  std::printf("READY %s %.3f\n", mode.c_str(), cutoff);
  std::fflush(stdout);

  int16_t samples[kFrameSamples];
  uint16_t features[JAWN_FEATURE_SIZE * 4];
  long long last_wake = 0;
  float dc_x1 = 0.0f, dc_y1 = 0.0f;
  bool dc_primed = false;

  while (true) {
    size_t got = std::fread(samples, sizeof(int16_t), kFrameSamples, stdin);
    if (got != kFrameSamples) {
      break;
    }
    high_pass(samples, got, &dc_x1, &dc_y1, &dc_primed);
    size_t offset = 0;
    while (offset < got) {
      size_t consumed = 0;
      size_t produced = jawn_features_process(samples + offset, got - offset,
                                              features, 4, &consumed);
      offset += consumed;
      if (consumed == 0) {
        break;
      }
      for (size_t s = 0; s < produced; s++) {
        int p = detector.feed(features + s * JAWN_FEATURE_SIZE);
        if (p < 0) {
          continue;
        }
        if (!quiet) {
          std::printf("PROB %d\n", p);
          std::fflush(stdout);
        }
        if (detector.over_cutoff()) {
          long long at = now_ms();
          // A phrase can stay over the cutoff for several windows. One fire
          // per 1.5 s is enough for the daemon, which is busy capturing.
          if (at - last_wake >= 1500) {
            last_wake = at;
            std::printf("WAKE %d\n", p);
            std::fflush(stdout);
          }
        }
      }
    }
  }
  return 0;
}
