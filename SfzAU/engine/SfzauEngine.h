// SfzAU engine: up to four layered or split instruments, four stereo outputs,
// MPE, MIDI Learn, and instrument switching that lets the old notes ring out.
// Portable C++ so that it can be tested off the device.
#pragma once
#include <sfizz.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace sfzau {

constexpr int kLayers = 4;
constexpr int kBuses = 4;
constexpr int kTailSeconds = 20; // longest a replaced instrument may ring

struct LayerMix {
    std::atomic<int> lo { 0 }, hi { 127 }, transpose { 0 }, bus { 0 };
    std::atomic<float> gainDb { 0.0f }, pan { 0.0f }; // pan -1...1
};

struct Report {
    bool ok { false };
    std::string unknownOpcodes;
};

class Engine {
public:
    LayerMix mix[kLayers];
    std::atomic<float> volume { 0.0f }, width { 1.0f }, curve { 1.0f }, tuning { 440.0f };
    std::atomic<int> quality { 2 };
    std::atomic<bool> mpe { false };
    std::atomic<int> bendRange { 48 };      // semitones, MPE member channels
    std::atomic<int> learnTarget { -1 };    // the next controller drives this CC
    std::atomic<int> program { -1 };        // last program change, for setlists

    Engine()
    {
        for (int i = 0; i < 128; ++i) {
            cc_[i] = -1.0f;
            pending_[i] = -1.0f;
            map_[i] = -1;
        }
        std::memset(sent_, 0, sizeof(sent_));
        std::memset(channelOf_, 0, sizeof(channelOf_));
    }

    ~Engine()
    {
        for (auto& l : layers_) {
            if (l.synth) sfizz_free(l.synth);
            if (l.old) sfizz_free(l.old);
        }
    }

    // ---- Control threads ----

    void configure(double rate, int frames)
    {
        exclusive([&] {
            std::lock_guard<std::mutex> lock(settings_);
            rate_ = rate;
            frames_ = frames;
            for (auto& b : buffers_) b.assign(frames, 0.0f);
            for (auto& s : scratch_) s.assign(frames, 0.0f);
            forEach([&](sfizz_synth_t* s) {
                sfizz_set_sample_rate(s, static_cast<float>(rate));
                sfizz_set_samples_per_block(s, frames);
            });
        });
    }

    /// Parses on the calling thread while the current instrument keeps playing.
    Report load(int layer, const std::string& path)
    {
        Report report;
        if (layer < 0 || layer >= kLayers) return report;
        std::lock_guard<std::mutex> one(loading_);
        sfizz_synth_t* next = create();
        report.ok = sfizz_load_file(next, path.c_str());
        if (!report.ok) {
            sfizz_free(next);
            return report;
        }
        if (char* unknown = sfizz_get_unknown_opcodes(next)) {
            report.unknownOpcodes = unknown;
            std::free(unknown);
        }
        sfizz_synth_t* dead = nullptr;
        exclusive([&] {
            // Settings that changed while the file was parsed
            prepare(next);
            applyCC(next);
            Layer& l = layers_[layer];
            dead = l.old;
            l.old = l.synth;
            l.oldAge = 0;
            l.finished = false;
            l.synth = next;
            l.samples = static_cast<int>(sfizz_get_num_preloaded_samples(next));
        });
        if (dead) sfizz_free(dead);
        return report;
    }

    void clear(int layer)
    {
        if (layer < 0 || layer >= kLayers) return;
        std::lock_guard<std::mutex> one(loading_);
        sfizz_synth_t *a = nullptr, *b = nullptr;
        exclusive([&] {
            Layer& l = layers_[layer];
            a = l.synth;
            b = l.old;
            l.synth = l.old = nullptr;
            l.samples = 0;
        });
        if (a) sfizz_free(a);
        if (b) sfizz_free(b);
    }

    /// Frees replaced instruments that have gone quiet. Call now and then.
    void collect()
    {
        std::unique_lock<std::mutex> one(loading_, std::try_to_lock);
        if (!one) return;
        for (auto& l : layers_) {
            if (!l.finished.load()) continue;
            sfizz_synth_t* dead = nullptr;
            exclusive([&] {
                dead = l.old;
                l.old = nullptr;
                l.finished = false;
            });
            if (dead) sfizz_free(dead);
        }
    }

    void setPreload(uint32_t size)
    {
        preload_ = std::min(65536u, std::max(4096u, size));
        exclusive([&] { forEach([&](sfizz_synth_t* s) { sfizz_set_preload_size(s, preload_); }); });
    }
    uint32_t preload() const { return preload_; }

    void setVoices(int voices)
    {
        voices_ = std::min(256, std::max(16, voices));
        exclusive([&] { forEach([&](sfizz_synth_t* s) { sfizz_set_num_voices(s, voices_); }); });
    }
    int voices() const { return voices_; }

    void setOffline(bool offline)
    {
        offline_ = offline;
        exclusive([&] { forEach([&](sfizz_synth_t* s) { setFreewheel(s); }); });
    }

    /// Scala tuning file text; empty restores equal temperament.
    bool setScale(const std::string& text)
    {
        static const char equal[] = "12 tone equal\n12\n100.0\n200.0\n300.0\n400.0\n500.0\n600.0\n"
                                    "700.0\n800.0\n900.0\n1000.0\n1100.0\n2/1\n";
        bool ok = true;
        exclusive([&] {
            std::lock_guard<std::mutex> lock(settings_);
            scale_ = text;
            forEach([&](sfizz_synth_t* s) {
                ok = sfizz_load_scala_string(s, text.empty() ? equal : text.c_str()) && ok;
            });
        });
        return ok;
    }

    /// A controller value from the host or the saved project, 0...1.
    void setCC(int cc, float value)
    {
        if (cc < 0 || cc > 127) return;
        cc_[cc] = value;
        pending_[cc] = value;
    }
    float cc(int n) const { return n >= 0 && n < 128 ? cc_[n].load() : -1.0f; }
    void forgetCC()
    {
        for (int i = 0; i < 128; ++i) cc_[i] = pending_[i] = -1.0f;
    }

    void setMapping(int source, int target)
    {
        if (source >= 0 && source < 128) map_[source] = target;
    }
    int mapping(int source) const { return map_[source & 127].load(); }

    int activeVoices() const { return active_.load(); }
    int samples() const
    {
        int n = 0;
        for (auto& l : layers_) n += l.samples.load();
        return n;
    }
    bool noteDown(int note) const
    {
        return note >= 0 && note < 128 && (keys_[note >> 6].load() >> (note & 63) & 1);
    }
    void panic() { panic_ = true; }

    // ---- Audio thread, between begin() and end() ----

    bool begin() { return !gate_.exchange(true, std::memory_order_acquire); }
    void end() { gate_.store(false, std::memory_order_release); }

    void midi(int delay, const uint8_t* d)
    {
        const int type = d[0] & 0xF0, ch = d[0] & 15, a = d[1] & 127, b = d[2] & 127;
        const bool member = mpe.load(std::memory_order_relaxed) && ch != 0;
        if (type == 0x90 && b > 0) {
            noteOn(delay, member ? ch : 0, a, b);
        } else if (type == 0x80 || type == 0x90) {
            noteOff(delay, a, b);
        } else if (type == 0xB0) {
            controller(delay, a, b / 127.0f, true);
        } else if (type == 0xE0) {
            const int bend = ((b << 7) | a) - 8192;
            if (member) {
                bend_[ch] = bend / 8192.0f;
                const float cents = bend_[ch] * bendRange.load() * 100.0f;
                forHeld(ch, [&](sfizz_synth_t* s, int note) { sfizz_set_note_tune(s, note, cents); });
            } else {
                forEach([&](sfizz_synth_t* s) { sfizz_send_pitch_wheel(s, delay, bend); });
            }
        } else if (type == 0xD0) {
            if (member)
                forHeld(ch, [&](sfizz_synth_t* s, int note) { sfizz_send_poly_aftertouch(s, delay, note, a); });
            else
                forEach([&](sfizz_synth_t* s) { sfizz_send_channel_aftertouch(s, delay, a); });
        } else if (type == 0xA0) {
            for (int i = 0; i < kLayers; ++i) {
                const int note = sent_[i][a] - 1;
                if (note >= 0)
                    forLayer(i, [&](sfizz_synth_t* s) { sfizz_send_poly_aftertouch(s, delay, note, b); });
            }
        } else if (type == 0xC0) {
            program = a;
        }
    }

    void tempo(double bpm, int beatsPerBar, int beatUnit, int bar, double barBeat, bool playing)
    {
        forEach([&](sfizz_synth_t* s) {
            sfizz_send_bpm_tempo(s, 0, static_cast<float>(bpm));
            sfizz_send_time_signature(s, 0, beatsPerBar, beatUnit);
            sfizz_send_time_position(s, 0, bar, barBeat);
            sfizz_send_playback_state(s, 0, playing);
        });
    }

    /// Renders all buses; read them with bus().
    void render(int frames)
    {
        if (frames > frames_) return;
        applyChanges();
        for (auto& b : buffers_) std::fill_n(b.begin(), frames, 0.0f);
        int active = 0;
        for (int i = 0; i < kLayers; ++i) {
            Layer& l = layers_[i];
            if (l.synth) {
                renderSynth(l.synth, mix[i], frames);
                active += sfizz_get_num_active_voices(l.synth);
            }
            if (l.old && !l.finished.load()) {
                renderSynth(l.old, mix[i], frames);
                const int ringing = sfizz_get_num_active_voices(l.old);
                active += ringing;
                l.oldAge += frames;
                if (ringing == 0 || l.oldAge > rate_ * kTailSeconds)
                    l.finished = true;
            }
        }
        const float w = width.load(std::memory_order_relaxed);
        for (int b = 0; b < kBuses; ++b) {
            float *left = buffers_[2 * b].data(), *right = buffers_[2 * b + 1].data();
            for (int i = 0; i < frames; ++i) {
                const float m = 0.5f * (left[i] + right[i]), s = 0.5f * (left[i] - right[i]) * w;
                left[i] = m + s;
                right[i] = m - s;
            }
        }
        active_.store(active, std::memory_order_relaxed);
    }
    const float* bus(int b, int channel) const { return buffers_[2 * b + channel].data(); }

private:
    struct Layer {
        sfizz_synth_t* synth { nullptr };
        sfizz_synth_t* old { nullptr };
        int64_t oldAge { 0 };
        std::atomic<bool> finished { false };
        std::atomic<int> samples { 0 };
    };

    /// sfizz forbids reconfiguring while rendering.
    template <class F> void exclusive(F f)
    {
        while (gate_.exchange(true, std::memory_order_acquire))
            std::this_thread::sleep_for(std::chrono::microseconds(500));
        f();
        gate_.store(false, std::memory_order_release);
    }
    template <class F> void forLayer(int i, F f)
    {
        if (layers_[i].synth) f(layers_[i].synth);
        if (layers_[i].old) f(layers_[i].old);
    }
    template <class F> void forEach(F f)
    {
        for (int i = 0; i < kLayers; ++i) forLayer(i, f);
    }
    template <class F> void forHeld(int channel, F f)
    {
        for (int key = 0; key < 128; ++key) {
            if (!noteDown(key) || channelOf_[key] != channel) continue;
            for (int i = 0; i < kLayers; ++i) {
                const int note = sent_[i][key] - 1;
                if (note >= 0) forLayer(i, [&](sfizz_synth_t* s) { f(s, note); });
            }
        }
    }

    void setFreewheel(sfizz_synth_t* s)
    {
        if (offline_) sfizz_enable_freewheeling(s);
        else sfizz_disable_freewheeling(s);
    }
    /// Everything a synth needs apart from its file.
    void prepare(sfizz_synth_t* s)
    {
        std::lock_guard<std::mutex> lock(settings_);
        sfizz_set_sample_rate(s, static_cast<float>(rate_));
        sfizz_set_samples_per_block(s, frames_);
        sfizz_set_preload_size(s, preload_);
        sfizz_set_num_voices(s, voices_);
        sfizz_set_volume(s, volume.load());
        sfizz_set_tuning_frequency(s, tuning.load());
        sfizz_set_sample_quality(s, SFIZZ_PROCESS_LIVE, quality.load());
        if (!scale_.empty()) sfizz_load_scala_string(s, scale_.c_str());
        setFreewheel(s);
    }
    sfizz_synth_t* create()
    {
        sfizz_synth_t* s = sfizz_create_synth();
        prepare(s);
        return s;
    }
    void applyCC(sfizz_synth_t* s)
    {
        for (int i = 0; i < 128; ++i) {
            const float v = cc_[i].load();
            if (v >= 0.0f && i != 64) sfizz_send_hdcc(s, 0, i, v);
        }
    }

    void noteOn(int delay, int channel, int key, int velocity)
    {
        const float v = std::pow(velocity / 127.0f, curve.load(std::memory_order_relaxed));
        keys_[key >> 6].fetch_or(1ull << (key & 63));
        channelOf_[key] = static_cast<uint8_t>(channel);
        const float cents = channel ? bend_[channel] * bendRange.load() * 100.0f : 0.0f;
        for (int i = 0; i < kLayers; ++i) {
            const int note = key + mix[i].transpose.load();
            if (!layers_[i].synth || key < mix[i].lo.load() || key > mix[i].hi.load() || note < 0 || note > 127)
                continue;
            // Release on the old pitch if the transpose moved under a held key
            if (sent_[i][key] && sent_[i][key] != note + 1) {
                const int held = sent_[i][key] - 1;
                forLayer(i, [&](sfizz_synth_t* s) { sfizz_send_hd_note_off(s, delay, held, 0.0f); });
            }
            sent_[i][key] = static_cast<uint8_t>(note + 1);
            sfizz_set_note_tune(layers_[i].synth, note, cents);
            sfizz_send_hd_note_on(layers_[i].synth, delay, note, v);
        }
    }
    void noteOff(int delay, int key, int velocity)
    {
        keys_[key >> 6].fetch_and(~(1ull << (key & 63)));
        for (int i = 0; i < kLayers; ++i) {
            const int note = sent_[i][key] - 1;
            if (note < 0) continue;
            sent_[i][key] = 0;
            forLayer(i, [&](sfizz_synth_t* s) { sfizz_send_hd_note_off(s, delay, note, velocity / 127.0f); });
        }
    }
    void controller(int delay, int source, float value, bool fromMidi)
    {
        if (source == 120 || source == 123) {
            allOff();
            return;
        }
        int target = source;
        if (fromMidi && source != 64) {
            const int learn = learnTarget.exchange(-1);
            if (learn >= 0) map_[source] = learn;
            const int mapped = map_[source].load(std::memory_order_relaxed);
            if (mapped >= 0) target = mapped;
        }
        cc_[target] = value;
        forEach([&](sfizz_synth_t* s) { sfizz_send_hdcc(s, delay, target, value); });
    }
    void allOff()
    {
        keys_[0] = keys_[1] = 0;
        std::memset(sent_, 0, sizeof(sent_));
        forEach([](sfizz_synth_t* s) { sfizz_all_sound_off(s); });
    }
    void applyChanges()
    {
        if (panic_.exchange(false)) allOff();
        const float vol = volume.load(), tune = tuning.load();
        const int q = quality.load();
        if (vol != appliedVolume_) forEach([&](sfizz_synth_t* s) { sfizz_set_volume(s, vol); });
        if (tune != appliedTuning_) forEach([&](sfizz_synth_t* s) { sfizz_set_tuning_frequency(s, tune); });
        if (q != appliedQuality_)
            forEach([&](sfizz_synth_t* s) { sfizz_set_sample_quality(s, SFIZZ_PROCESS_LIVE, q); });
        appliedVolume_ = vol;
        appliedTuning_ = tune;
        appliedQuality_ = q;
        for (int i = 0; i < 128; ++i) {
            const float v = pending_[i].exchange(-1.0f);
            if (v >= 0.0f) controller(0, i, v, false);
        }
    }
    void renderSynth(sfizz_synth_t* s, const LayerMix& m, int frames)
    {
        float* channels[2 * kBuses];
        for (int c = 0; c < 2 * kBuses; ++c) {
            channels[c] = scratch_[c].data();
            std::fill_n(channels[c], frames, 0.0f);
        }
        sfizz_render_block(s, channels, 2 * kBuses, frames);
        const float gain = std::pow(10.0f, m.gainDb.load() / 20.0f);
        const float pan = std::max(-1.0f, std::min(1.0f, m.pan.load()));
        const float side[2] = { gain * std::min(1.0f, 1.0f - pan), gain * std::min(1.0f, 1.0f + pan) };
        for (int pair = 0; pair < kBuses; ++pair) {
            const int to = (m.bus.load() + pair) % kBuses;
            for (int c = 0; c < 2; ++c) {
                float* out = buffers_[2 * to + c].data();
                for (int i = 0; i < frames; ++i)
                    out[i] += scratch_[2 * pair + c][i] * side[c];
            }
        }
    }

    Layer layers_[kLayers];
    std::atomic<bool> gate_ { false };
    std::mutex loading_, settings_;
    std::vector<float> buffers_[2 * kBuses], scratch_[2 * kBuses];
    double rate_ { 48000 };
    int frames_ { 1024 };
    std::atomic<uint32_t> preload_ { 16384 };
    std::atomic<int> voices_ { 64 };
    std::atomic<bool> offline_ { false }, panic_ { false };
    std::string scale_;
    std::atomic<float> cc_[128], pending_[128];
    std::atomic<int> map_[128];
    std::atomic<uint64_t> keys_[2] {};
    uint8_t sent_[kLayers][128]; // note + 1 sent to each layer for a held key
    uint8_t channelOf_[128];
    float bend_[16] {};
    float appliedVolume_ { 0 }, appliedTuning_ { 440 };
    int appliedQuality_ { 2 };
    std::atomic<int> active_ { 0 };
};

} // namespace sfzau
