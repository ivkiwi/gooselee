#include <algorithm>
#include <array>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "onnxruntime_cxx_api.h"

namespace {

struct WavData {
  std::vector<float> samples;
  int sample_rate = 0;
};

uint16_t read_u16(std::istream& stream) {
  uint8_t bytes[2]{};
  stream.read(reinterpret_cast<char*>(bytes), sizeof(bytes));
  if (!stream) throw std::runtime_error("truncated WAV");
  return static_cast<uint16_t>(bytes[0] | (bytes[1] << 8));
}

uint32_t read_u32(std::istream& stream) {
  uint8_t bytes[4]{};
  stream.read(reinterpret_cast<char*>(bytes), sizeof(bytes));
  if (!stream) throw std::runtime_error("truncated WAV");
  return static_cast<uint32_t>(bytes[0]) |
         (static_cast<uint32_t>(bytes[1]) << 8) |
         (static_cast<uint32_t>(bytes[2]) << 16) |
         (static_cast<uint32_t>(bytes[3]) << 24);
}

std::string read_tag(std::istream& stream) {
  char value[4]{};
  stream.read(value, sizeof(value));
  if (!stream) throw std::runtime_error("truncated WAV");
  return std::string(value, sizeof(value));
}

WavData read_wav(const std::string& path) {
  std::ifstream stream(path, std::ios::binary);
  if (!stream) throw std::runtime_error("cannot open WAV: " + path);
  if (read_tag(stream) != "RIFF") throw std::runtime_error("WAV is not RIFF");
  (void)read_u32(stream);
  if (read_tag(stream) != "WAVE") throw std::runtime_error("WAV is not WAVE");

  uint16_t format = 0;
  uint16_t channels = 0;
  uint16_t bits = 0;
  uint32_t sample_rate = 0;
  std::vector<uint8_t> pcm;

  while (stream && pcm.empty()) {
    const std::string tag = read_tag(stream);
    const uint32_t size = read_u32(stream);
    if (tag == "fmt ") {
      format = read_u16(stream);
      channels = read_u16(stream);
      sample_rate = read_u32(stream);
      (void)read_u32(stream);
      (void)read_u16(stream);
      bits = read_u16(stream);
      if (size < 16) throw std::runtime_error("invalid WAV fmt chunk");
      stream.seekg(size - 16, std::ios::cur);
    } else if (tag == "data") {
      pcm.resize(size);
      stream.read(reinterpret_cast<char*>(pcm.data()), size);
      if (!stream) throw std::runtime_error("truncated WAV data");
    } else {
      stream.seekg(size, std::ios::cur);
    }
    if ((size & 1U) != 0) stream.seekg(1, std::ios::cur);
  }

  if (format != 1 || channels != 1 || bits != 16 || sample_rate != 16000) {
    throw std::runtime_error("expected mono 16-bit PCM WAV at 16 kHz");
  }
  if ((pcm.size() & 1U) != 0) throw std::runtime_error("odd PCM byte count");

  WavData result;
  result.sample_rate = static_cast<int>(sample_rate);
  result.samples.resize(pcm.size() / 2);
  for (size_t index = 0; index < result.samples.size(); ++index) {
    const uint16_t raw = static_cast<uint16_t>(pcm[index * 2]) |
                         (static_cast<uint16_t>(pcm[index * 2 + 1]) << 8);
    result.samples[index] = static_cast<float>(static_cast<int16_t>(raw)) / 32768.0F;
  }
  return result;
}

std::string json_escape(const std::string& value) {
  static constexpr char hex[] = "0123456789abcdef";
  std::string result;
  result.reserve(value.size() + 16);
  for (const unsigned char byte : value) {
    switch (byte) {
      case '\\': result += "\\\\"; break;
      case '"': result += "\\\""; break;
      case '\n': result += "\\n"; break;
      case '\r': result += "\\r"; break;
      case '\t': result += "\\t"; break;
      default:
        if (byte < 0x20) {
          result += "\\u00";
          result += hex[byte >> 4];
          result += hex[byte & 0x0f];
        } else {
          result.push_back(static_cast<char>(byte));
        }
    }
  }
  return result;
}

std::vector<std::string> load_vocab(const std::string& path, int* blank_id) {
  std::ifstream stream(path);
  if (!stream) throw std::runtime_error("cannot open vocabulary: " + path);
  std::unordered_map<int, std::string> entries;
  std::string line;
  int maximum_id = -1;
  while (std::getline(stream, line)) {
    const size_t separator = line.rfind(' ');
    if (separator == std::string::npos) continue;
    const int id = std::stoi(line.substr(separator + 1));
    std::string token = line.substr(0, separator);
    if (token == "<blk>") *blank_id = id;
    entries[id] = std::move(token);
    maximum_id = std::max(maximum_id, id);
  }
  if (maximum_id < 0 || *blank_id < 0) throw std::runtime_error("invalid vocabulary");
  std::vector<std::string> vocab(static_cast<size_t>(maximum_id + 1));
  for (auto& [id, token] : entries) vocab[static_cast<size_t>(id)] = std::move(token);
  return vocab;
}

void replace_all(std::string* value, const std::string& from, const std::string& to) {
  size_t position = 0;
  while ((position = value->find(from, position)) != std::string::npos) {
    value->replace(position, from.size(), to);
    position += to.size();
  }
}

std::string normalize_text(std::string value) {
  replace_all(&value, "\xE2\x96\x81", " ");  // SentencePiece word marker U+2581.
  std::string compact;
  compact.reserve(value.size());
  bool previous_space = true;
  for (const char byte : value) {
    const bool space = byte == ' ' || byte == '\t' || byte == '\n' || byte == '\r';
    if (space) {
      if (!previous_space) compact.push_back(' ');
    } else {
      compact.push_back(byte);
    }
    previous_space = space;
  }
  while (!compact.empty() && compact.back() == ' ') compact.pop_back();
  for (const std::string punctuation : {".", ",", "!", "?", ":", ";"}) {
    replace_all(&compact, " " + punctuation, punctuation);
  }
  return compact;
}

// Language slots arrive as "1,2"; GigaAM Multilingual v2 conditions on their mean one-hot vector.
std::vector<float> language_vector(const std::string& slots) {
  constexpr size_t kLanguageSlots = 32;
  std::vector<float> vector(kLanguageSlots, 0.0F);
  std::vector<size_t> indices;
  size_t start = 0;
  while (start <= slots.size()) {
    const size_t end = std::min(slots.find(',', start), slots.size());
    const int slot = std::stoi(slots.substr(start, end - start));
    if (slot < 0 || static_cast<size_t>(slot) >= kLanguageSlots) throw std::runtime_error("invalid language slot");
    indices.push_back(static_cast<size_t>(slot));
    start = end + 1;
  }
  for (const size_t index : indices) vector[index] += 1.0F / static_cast<float>(indices.size());
  return vector;
}

class Recognizer {
 public:
  // Without a decoder the model is GigaAM v3 E2E CTC; with one it is the GigaAM v4 RNNT encoder
  // plus its `advance` graph; with a decoder and a joint it is GigaAM Multilingual v2 RNNT.
  Recognizer(const std::string& model_path,
             const std::string& decoder_path,
             const std::string& joint_path,
             const std::string& preprocessor_path,
             const std::string& vocab_path)
      : env_(make_env()),
        preprocessor_(env_, preprocessor_path.c_str(), preprocessor_options()),
        model_(env_, model_path.c_str(), model_options(decoder_path.empty())),
        memory_(Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault)),
        vocab_(load_vocab(vocab_path, &blank_id_)) {
    if (!decoder_path.empty()) decoder_.emplace(env_, decoder_path.c_str(), preprocessor_options());
    if (!joint_path.empty()) joint_.emplace(env_, joint_path.c_str(), preprocessor_options());
  }

  std::string recognize(const std::string& wav_path, const std::string& language_slots) {
    WavData wav = read_wav(wav_path);
    if (wav.samples.size() < 320) return "";

    std::array<int64_t, 2> waveform_shape{1, static_cast<int64_t>(wav.samples.size())};
    std::array<int64_t, 1> length_shape{1};
    std::array<int64_t, 1> waveform_length{static_cast<int64_t>(wav.samples.size())};
    std::vector<Ort::Value> preprocessor_inputs;
    preprocessor_inputs.emplace_back(Ort::Value::CreateTensor<float>(
        memory_, wav.samples.data(), wav.samples.size(), waveform_shape.data(), waveform_shape.size()));
    preprocessor_inputs.emplace_back(Ort::Value::CreateTensor<int64_t>(
        memory_, waveform_length.data(), waveform_length.size(), length_shape.data(), length_shape.size()));

    const char* preprocessor_input_names[] = {"waveforms", "waveforms_lens"};
    const char* preprocessor_output_names[] = {"features", "features_lens"};
    auto features = preprocessor_.Run(
        Ort::RunOptions{nullptr}, preprocessor_input_names, preprocessor_inputs.data(), preprocessor_inputs.size(),
        preprocessor_output_names, 2);
    if (features.size() != 2) throw std::runtime_error("preprocessor returned unexpected outputs");
    if (joint_) return normalize_text(decode_rnnt_steps(features, language_vector(language_slots)));
    if (decoder_) return normalize_text(decode_rnnt(features));

    const char* model_input_names[] = {"features", "feature_lengths"};
    const char* model_output_names[] = {"log_probs"};
    auto logits = model_.Run(Ort::RunOptions{nullptr}, model_input_names, features.data(), features.size(),
                             model_output_names, 1);
    if (logits.size() != 1) throw std::runtime_error("model returned unexpected outputs");

    const auto shape = logits[0].GetTensorTypeAndShapeInfo().GetShape();
    if (shape.size() != 3 || shape[0] != 1 || shape[2] <= 0) {
      throw std::runtime_error("unexpected log_probs shape");
    }
    const int64_t feature_length = *features[1].GetTensorData<int64_t>();
    const int64_t frame_count = std::min(shape[1], (feature_length - 1) / 4 + 1);
    const int64_t class_count = shape[2];
    if (class_count > static_cast<int64_t>(vocab_.size())) {
      throw std::runtime_error("model output exceeds vocabulary");
    }

    const float* values = logits[0].GetTensorData<float>();
    int previous = blank_id_;
    std::string text;
    for (int64_t frame = 0; frame < frame_count; ++frame) {
      const float* row = values + frame * class_count;
      int token = 0;
      for (int64_t index = 1; index < class_count; ++index) {
        if (row[index] > row[token]) token = static_cast<int>(index);
      }
      if (token != blank_id_ && token != previous) text += vocab_[static_cast<size_t>(token)];
      previous = token;
    }
    return normalize_text(std::move(text));
  }

 private:
  static Ort::Env make_env() {
    Ort::Env environment(ORT_LOGGING_LEVEL_WARNING, "guesli-onnx-gigaam");
    environment.DisableTelemetryEvents();
    return environment;
  }

  static Ort::SessionOptions preprocessor_options() {
    Ort::SessionOptions options;
    options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
    options.SetIntraOpNumThreads(2);
    return options;
  }

  // GigaAM v4 runs faster on CPU: CoreML splits its encoder into 185 partitions.
  static Ort::SessionOptions model_options(bool use_coreml) {
    Ort::SessionOptions options;
    options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
    if (use_coreml) {
      options.AppendExecutionProvider(
          "CoreML", {{"MLComputeUnits", "CPUAndGPU"}, {"RequireStaticInputShapes", "1"}});
    }
    return options;
  }

  // The v4 encoder emits both heads' joint projections; the exported `advance` graph runs greedy RNNT.
  std::string decode_rnnt(std::vector<Ort::Value>& features) {
    const char* model_input_names[] = {"audio_signal", "length"};
    const char* model_output_names[] = {"encoded_len", "head_outputs"};
    auto encoded = model_.Run(Ort::RunOptions{nullptr}, model_input_names, features.data(), features.size(),
                              model_output_names, 2);
    if (encoded.size() != 2) throw std::runtime_error("model returned unexpected outputs");

    const char* decoder_input_names[] = {"projected", "lengths"};
    const char* decoder_output_names[] = {"tokens"};
    std::array<Ort::Value, 2> decoder_inputs{std::move(encoded[1]), std::move(encoded[0])};
    auto decoded = decoder_->Run(Ort::RunOptions{nullptr}, decoder_input_names, decoder_inputs.data(),
                                 decoder_inputs.size(), decoder_output_names, 1);
    if (decoded.size() != 1) throw std::runtime_error("decoder returned unexpected outputs");

    // tokens: [steps, heads, batch]; head 0 is the formatted e2e transcript, -1 marks no emission.
    const auto shape = decoded[0].GetTensorTypeAndShapeInfo().GetShape();
    if (shape.size() != 3 || shape[1] < 1 || shape[2] != 1) throw std::runtime_error("unexpected tokens shape");
    const int64_t* tokens = decoded[0].GetTensorData<int64_t>();
    std::string text;
    for (int64_t step = 0; step < shape[0]; ++step) {
      const int64_t token = tokens[step * shape[1]];
      if (token < 0 || token == blank_id_) continue;
      if (token >= static_cast<int64_t>(vocab_.size())) throw std::runtime_error("token exceeds vocabulary");
      if (vocab_[static_cast<size_t>(token)] != "<unk>") text += vocab_[static_cast<size_t>(token)];
    }
    return text;
  }

  // Multilingual v2 (onnx-asr export): greedy RNNT over separate LSTM decoder and joint graphs, batch 1.
  std::string decode_rnnt_steps(std::vector<Ort::Value>& features, std::vector<float> language) {
    std::array<int64_t, 2> language_shape{1, static_cast<int64_t>(language.size())};
    features.emplace_back(Ort::Value::CreateTensor<float>(
        memory_, language.data(), language.size(), language_shape.data(), language_shape.size()));
    const char* model_input_names[] = {"audio_signal", "length", "language_vector"};
    const char* model_output_names[] = {"encoded", "encoded_len"};
    auto encoded = model_.Run(Ort::RunOptions{nullptr}, model_input_names, features.data(), features.size(),
                              model_output_names, 2);
    if (encoded.size() != 2) throw std::runtime_error("model returned unexpected outputs");
    const auto shape = encoded[0].GetTensorTypeAndShapeInfo().GetShape();  // [1, dim, frames]
    if (shape.size() != 3 || shape[0] != 1) throw std::runtime_error("unexpected encoded shape");
    const int64_t dim = shape[1];
    const int64_t frames = std::min<int64_t>(shape[2], *encoded[1].GetTensorData<int32_t>());
    const float* encoder_out = encoded[0].GetTensorData<float>();

    constexpr int64_t kPredHidden = 320;
    constexpr int kMaxSymbolsPerStep = 3;
    std::vector<float> state_h(kPredHidden, 0.0F), state_c(kPredHidden, 0.0F), prediction(kPredHidden, 0.0F);
    std::vector<float> frame(static_cast<size_t>(dim));
    int64_t last_token = blank_id_;
    std::array<int64_t, 2> token_shape{1, 1};
    std::array<int64_t, 3> state_shape{1, 1, kPredHidden};
    std::array<int64_t, 3> prediction_shape{1, kPredHidden, 1};
    std::array<int64_t, 3> frame_shape{1, dim, 1};

    const auto predict = [&] {
      std::array<Ort::Value, 3> inputs{
          Ort::Value::CreateTensor<int64_t>(memory_, &last_token, 1, token_shape.data(), token_shape.size()),
          Ort::Value::CreateTensor<float>(memory_, state_h.data(), state_h.size(), state_shape.data(), 3),
          Ort::Value::CreateTensor<float>(memory_, state_c.data(), state_c.size(), state_shape.data(), 3)};
      const char* input_names[] = {"x", "h.1", "c.1"};
      const char* output_names[] = {"dec", "h", "c"};
      auto outputs = decoder_->Run(Ort::RunOptions{nullptr}, input_names, inputs.data(), inputs.size(),
                                   output_names, 3);
      if (outputs.size() != 3) throw std::runtime_error("decoder returned unexpected outputs");
      // dec is [1, 1, 320]; with batch 1 it has the same layout as the joint's [1, 320, 1] input.
      std::copy_n(outputs[0].GetTensorData<float>(), kPredHidden, prediction.begin());
      std::copy_n(outputs[1].GetTensorData<float>(), kPredHidden, state_h.begin());
      std::copy_n(outputs[2].GetTensorData<float>(), kPredHidden, state_c.begin());
    };

    predict();
    std::string text;
    for (int64_t t = 0; t < frames; ++t) {
      for (int64_t index = 0; index < dim; ++index) frame[static_cast<size_t>(index)] = encoder_out[index * shape[2] + t];
      for (int emitted = 0; emitted < kMaxSymbolsPerStep; ++emitted) {
        std::array<Ort::Value, 2> inputs{
            Ort::Value::CreateTensor<float>(memory_, frame.data(), frame.size(), frame_shape.data(), 3),
            Ort::Value::CreateTensor<float>(memory_, prediction.data(), prediction.size(), prediction_shape.data(), 3)};
        const char* input_names[] = {"enc", "dec"};
        const char* output_names[] = {"joint"};
        auto joint = joint_->Run(Ort::RunOptions{nullptr}, input_names, inputs.data(), inputs.size(), output_names, 1);
        if (joint.size() != 1) throw std::runtime_error("joint returned unexpected outputs");
        const int64_t classes = joint[0].GetTensorTypeAndShapeInfo().GetElementCount();
        if (classes > static_cast<int64_t>(vocab_.size())) throw std::runtime_error("joint output exceeds vocabulary");
        const float* scores = joint[0].GetTensorData<float>();
        const int64_t token = std::max_element(scores, scores + classes) - scores;
        if (token == blank_id_) break;
        if (vocab_[static_cast<size_t>(token)] != "<unk>") text += vocab_[static_cast<size_t>(token)];
        last_token = token;
        predict();
      }
    }
    return text;
  }

  Ort::Env env_;
  Ort::Session preprocessor_;
  Ort::Session model_;
  std::optional<Ort::Session> decoder_;
  std::optional<Ort::Session> joint_;
  Ort::MemoryInfo memory_;
  int blank_id_ = -1;
  std::vector<std::string> vocab_;
};

std::string optional_argument(int argc, char** argv, const std::string& name) {
  for (int index = 1; index + 1 < argc; ++index) {
    if (argv[index] == name) return argv[index + 1];
  }
  return "";
}

std::string argument(int argc, char** argv, const std::string& name) {
  std::string value = optional_argument(argc, argv, name);
  if (value.empty()) throw std::runtime_error("missing argument " + name);
  return value;
}

}  // namespace

int main(int argc, char** argv) {
  try {
    Recognizer recognizer(argument(argc, argv, "--model"),
                          optional_argument(argc, argv, "--decoder"),
                          optional_argument(argc, argv, "--joint"),
                          argument(argc, argv, "--preprocessor"),
                          argument(argc, argv, "--vocab"));
    std::cout << "{\"ready\":true}" << std::endl;
    std::string line;
    while (std::getline(std::cin, line)) {
      if (line.empty()) continue;
      // Request: "<wav path>" or "<wav path>\t<language slots>"; Multilingual v2 defaults to auto (slot 0).
      const size_t tab = line.find('\t');
      const std::string path = line.substr(0, tab);
      const std::string slots = tab == std::string::npos ? "0" : line.substr(tab + 1);
      try {
        const std::string text = recognizer.recognize(path, slots);
        std::cout << "{\"text\":\"" << json_escape(text) << "\"}" << std::endl;
      } catch (const std::exception& error) {
        std::cout << "{\"error\":\"" << json_escape(error.what()) << "\"}" << std::endl;
      }
    }
    return 0;
  } catch (const std::exception& error) {
    std::cerr << "onnx-gigaam-helper: " << error.what() << std::endl;
    return 1;
  }
}
