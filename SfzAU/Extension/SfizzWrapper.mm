#import "SfizzWrapper.h"
#include <sfizz.h>
#include <mach/mach.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>

extern "C" int sfzauLoadPermille();          // added by patch_sfizz.cmake
extern "C" void sfzauResetLoadProgress();

// Held notes for the on-screen keyboard (shared by all instances in this process).
static std::atomic<uint64_t> gNotes[2];
static void setNote(int note, bool down) {
    const uint64_t bit = 1ull << (note & 63);
    if (down) gNotes[note >> 6].fetch_or(bit, std::memory_order_relaxed);
    else gNotes[note >> 6].fetch_and(~bit, std::memory_order_relaxed);
}
static void clearNotes() { gNotes[0] = 0; gNotes[1] = 0; }
extern "C" bool sfzauNoteDown(int note) {
    if (note < 0 || note > 127) return false;
    return gNotes[note >> 6].load(std::memory_order_relaxed) >> (note & 63) & 1;
}

enum { kVolume, kWidth, kCurve, kTuning, kQuality, kParams };

struct Kernel {
    sfizz_synth_t *synth = sfizz_create_synth();
    std::atomic<bool> gate{false};      // audio thread never waits on it
    std::atomic<bool> panic{false};
    std::atomic<int> active{0};
    std::atomic<int> samples{0};        // cached: the pool can't be read during a load
    std::atomic<float> param[kParams];
    float applied[kParams];
    std::vector<float> left, right;
    // UI MIDI: one writer (main thread), one reader (audio thread)
    std::atomic<uint32_t> uiQueue[256];
    std::atomic<uint32_t> uiHead{0}, uiTail{0};
    void pushUI(uint32_t message) {
        const uint32_t head = uiHead.load(std::memory_order_relaxed);
        if (head - uiTail.load(std::memory_order_acquire) >= 256) return;
        uiQueue[head % 256].store(message, std::memory_order_relaxed);
        uiHead.store(head + 1, std::memory_order_release);
    }
    void drainUI() {
        uint32_t tail = uiTail.load(std::memory_order_relaxed);
        const uint32_t head = uiHead.load(std::memory_order_acquire);
        for (; tail != head; ++tail) {
            const uint32_t m = uiQueue[tail % 256].load(std::memory_order_relaxed);
            const uint8_t d[3] = {uint8_t(m >> 16), uint8_t(m >> 8), uint8_t(m)};
            midi(0, d);
        }
        uiTail.store(tail, std::memory_order_release);
    }
    ~Kernel() { sfizz_free(synth); }

    // Control threads only. sfizz forbids reconfiguring while rendering.
    template <class F> void exclusive(F f) {
        while (gate.exchange(true, std::memory_order_acquire)) usleep(500);
        f();
        gate.store(false, std::memory_order_release);
    }
    void midi(int delay, const uint8_t *d) {
        const int type = d[0] & 0xF0, a = d[1] & 127, b = d[2] & 127;
        if (type == 0x90 && b > 0) {
            float v = std::pow(b / 127.f, param[kCurve].load(std::memory_order_relaxed));
            setNote(a, true);
            sfizz_send_hd_note_on(synth, delay, a, v);
        } else if (type == 0x80 || type == 0x90) {
            setNote(a, false);
            sfizz_send_hd_note_off(synth, delay, a, b / 127.f);
        } else if (type == 0xB0) {
            if (a == 120 || a == 123) { clearNotes(); sfizz_all_sound_off(synth); }
            else sfizz_send_hdcc(synth, delay, a, b / 127.f);
        } else if (type == 0xE0) {
            sfizz_send_pitch_wheel(synth, delay, ((b << 7) | a) - 8192);
        } else if (type == 0xD0) {
            sfizz_send_channel_aftertouch(synth, delay, a);
        } else if (type == 0xA0) {
            sfizz_send_poly_aftertouch(synth, delay, a, b);
        }
    }
    void applyParams() {
        for (int i = 0; i < kParams; ++i) {
            float v = param[i].load(std::memory_order_relaxed);
            if (v == applied[i]) continue;
            applied[i] = v;
            if (i == kVolume) sfizz_set_volume(synth, v);
            if (i == kTuning) sfizz_set_tuning_frequency(synth, v);
            if (i == kQuality) sfizz_set_sample_quality(synth, SFIZZ_PROCESS_LIVE, (int)v);
        }
    }
};

@implementation SfizzKernelAU {
    Kernel _k;
    AUAudioUnitBus *_bus;
    AUAudioUnitBusArray *_busArray;
    AUParameterTree *_tree;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)desc
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)error {
    if (!(self = [super initWithComponentDescription:desc options:options error:error])) return nil;
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    _bus = [[AUAudioUnitBus alloc] initWithFormat:fmt error:error];
    if (!_bus) return nil;
    _busArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self
                    busType:AUAudioUnitBusTypeOutput busses:@[_bus]];

    struct Spec { NSString *ident, *name; float lo, hi, def; };
    const Spec specs[kParams] = {
        {@"volume", @"Master Volume (dB)", -60, 6, 0},
        {@"width", @"Stereo Width", 0, 2, 1},
        {@"curve", @"Velocity Curve", 0.25f, 4, 1},
        {@"tuning", @"A4 Tuning (Hz)", 415, 466, 440},
        {@"quality", @"Sample Quality", 0, 10, 2}};
    NSMutableArray<AUParameter *> *params = [NSMutableArray array];
    for (int i = 0; i < kParams; ++i) {
        const Spec &s = specs[i];
        AUParameter *p = [AUParameterTree createParameterWithIdentifier:s.ident name:s.name
            address:i min:s.lo max:s.hi unit:kAudioUnitParameterUnit_Generic unitName:nil
            flags:kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable
            valueStrings:nil dependentParameters:nil];
        p.value = s.def;
        _k.param[i] = s.def;
        _k.applied[i] = NAN;
        [params addObject:p];
    }
    _tree = [AUParameterTree createTreeWithChildren:params];
    Kernel *k = &_k;
    _tree.implementorValueObserver = ^(AUParameter *p, AUValue v) { k->param[p.address] = v; };
    _tree.implementorValueProvider = ^AUValue(AUParameter *p) { return k->param[p.address].load(); };

    _preloadSize = 16384;
    _maxVoices = 64;
    sfizz_set_preload_size(_k.synth, _preloadSize);
    sfizz_set_num_voices(_k.synth, _maxVoices);
    self.maximumFramesToRender = 4096;
    return self;
}

- (AUParameterTree *)parameterTree { return _tree; }
- (AUAudioUnitBusArray *)outputBusses { return _busArray; }
- (NSArray<NSNumber *> *)channelCapabilities { return @[@0, @2]; }
- (BOOL)isMusicDeviceOrEffect { return YES; }
- (NSInteger)virtualMIDICableCount { return 1; }

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)error {
    if (![super allocateRenderResourcesAndReturnError:error]) return NO;
    const double rate = _bus.format.sampleRate;
    const uint32_t frames = self.maximumFramesToRender;
    _k.exclusive([&] {
        _k.left.assign(frames, 0);
        _k.right.assign(frames, 0);
        sfizz_set_sample_rate(_k.synth, (float)rate);
        sfizz_set_samples_per_block(_k.synth, (int)frames);
    });
    return YES;
}

- (void)setPreloadSize:(uint32_t)size {
    _preloadSize = std::min(65536u, std::max(4096u, size));
    _k.exclusive([&] { sfizz_set_preload_size(_k.synth, _preloadSize); });
}
- (void)setMaxVoices:(int)voices {
    _maxVoices = std::min(64, std::max(32, voices));
    _k.exclusive([&] { sfizz_set_num_voices(_k.synth, _maxVoices); });
}
- (BOOL)loadSFZ:(NSString *)path {
    bool ok = false;
    _k.exclusive([&] {
        clearNotes();
        sfzauResetLoadProgress();
        ok = sfizz_load_file(_k.synth, path.fileSystemRepresentation);
        _k.samples = (int)sfizz_get_num_preloaded_samples(_k.synth);
    });
    return ok;
}
- (void)panic { clearNotes(); _k.panic = true; }
- (void)playMIDI:(uint8_t)status data1:(uint8_t)data1 data2:(uint8_t)data2 {
    _k.pushUI(uint32_t(status) << 16 | uint32_t(data1) << 8 | data2);
}
// Offline mixdown runs faster than the disk: let sfizz wait for the samples.
- (void)setRenderingOffline:(BOOL)offline {
    [super setRenderingOffline:offline];
    _k.exclusive([&] {
        if (offline) sfizz_enable_freewheeling(_k.synth);
        else sfizz_disable_freewheeling(_k.synth);
    });
}
- (int)activeVoices { return _k.active.load(); }
- (int)sampleCount { return _k.samples.load(); }
- (double)loadProgress { return sfzauLoadPermille() / 1000.0; }
- (double)footprintMB {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint / 1048576.0;
}

- (AUInternalRenderBlock)internalRenderBlock {
    Kernel *k = &_k;
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                              AUAudioFrameCount frames, NSInteger bus, AudioBufferList *out,
                              const AURenderEvent *event, AURenderPullInputBlock pull) {
        if (frames > k->left.size()) return kAudioUnitErr_TooManyFramesToProcess;
        if (out->mNumberBuffers < 2) return kAudioUnitErr_FormatNotSupported;
        float *ch[2];
        for (int c = 0; c < 2; ++c) {
            if (!out->mBuffers[c].mData)
                out->mBuffers[c].mData = c ? k->right.data() : k->left.data();
            out->mBuffers[c].mDataByteSize = frames * sizeof(float);
            ch[c] = (float *)out->mBuffers[c].mData;
            std::memset(ch[c], 0, frames * sizeof(float));
        }
        // Loading or reconfiguring: output silence instead of blocking.
        if (k->gate.exchange(true, std::memory_order_acquire)) return noErr;
        k->applyParams();
        if (k->panic.exchange(false)) sfizz_all_sound_off(k->synth);
        k->drainUI();
        for (; event; event = event->head.next) {
            const AUEventSampleTime offset = event->head.eventSampleTime - (AUEventSampleTime)time->mSampleTime;
            const int delay = (int)std::max<AUEventSampleTime>(0, std::min<AUEventSampleTime>(offset, frames - 1));
            if (event->head.eventType == AURenderEventMIDI) {
                uint8_t d[3] = {0, 0, 0};
                for (int i = 0; i < event->MIDI.length && i < 3; ++i) d[i] = event->MIDI.data[i];
                k->midi(delay, d);
            } else if ((event->head.eventType == AURenderEventParameter ||
                        event->head.eventType == AURenderEventParameterRamp) &&
                       event->parameter.parameterAddress < kParams) {
                k->param[event->parameter.parameterAddress] = event->parameter.value;
            }
        }
        sfizz_render_block(k->synth, ch, 2, (int)frames);
        const float width = k->param[kWidth].load(std::memory_order_relaxed);
        for (AUAudioFrameCount i = 0; i < frames; ++i) {
            const float mid = 0.5f * (ch[0][i] + ch[1][i]);
            const float side = 0.5f * (ch[0][i] - ch[1][i]) * width;
            ch[0][i] = mid + side;
            ch[1][i] = mid - side;
        }
        k->active.store(sfizz_get_num_active_voices(k->synth), std::memory_order_relaxed);
        k->gate.store(false, std::memory_order_release);
        return noErr;
    };
}
@end
