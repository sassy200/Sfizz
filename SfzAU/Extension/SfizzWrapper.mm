#import "SfizzWrapper.h"
#include "../engine/SfzauEngine.h"
#include "../engine/SfzauZip.h"
#include <mach/mach.h>
#include <memory>

extern "C" int sfzauLoadPermille();          // added by patch_sfizz.cmake
extern "C" void sfzauResetLoadProgress();

int sfzauUnzip(NSString *archive, NSString *destination) {
    return sfzau::unzip(archive.fileSystemRepresentation, destination.fileSystemRepresentation);
}

enum { kVolume, kWidth, kCurve, kTuning, kQuality, kParams };
static const AUParameterAddress kCCBase = 100;   // 100...227 are MIDI CC 0...127

struct Kernel {
    sfzau::Engine engine;
    AUHostMusicalContextBlock context = nil;
    AUHostTransportStateBlock transport = nil;
    double renderedAt = -1;
    uint32_t renderedFrames = 0;
    uint32_t maxFrames = 0;
    std::vector<float> silence;
    bool silent = false;           // the last time slice was skipped
    uint8_t deferred[256][3];      // MIDI that arrived while the engine was busy
    int deferredCount = 0;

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
            engine.midi(0, d);
        }
        uiTail.store(tail, std::memory_order_release);
    }
    void set(AUParameterAddress address, float v) {
        if (address >= kCCBase) { engine.setCC(int(address - kCCBase), v); return; }
        if (address == kVolume) engine.volume = v;
        if (address == kWidth) engine.width = v;
        if (address == kCurve) engine.curve = v;
        if (address == kTuning) engine.tuning = v;
        if (address == kQuality) engine.quality = int(v);
    }
    float get(AUParameterAddress address) {
        if (address >= kCCBase) {
            const int cc = int(address - kCCBase);
            const float v = engine.cc(cc);
            if (v >= 0) return v;
            return cc == 7 ? 100.0f / 127 : cc == 10 ? 0.5f : cc == 11 ? 1.0f : 0.0f;
        }
        switch (address) {
            case kVolume: return engine.volume.load();
            case kWidth: return engine.width.load();
            case kCurve: return engine.curve.load();
            case kTuning: return engine.tuning.load();
            default: return float(engine.quality.load());
        }
    }
    void hostTime() {
        if (!context) return;
        double bpm = 120, beat = 0, barStart = 0;
        double numerator = 4;
        NSInteger denominator = 4, offset = 0;
        if (!context(&bpm, &numerator, &denominator, &beat, &offset, &barStart)) return;
        AUHostTransportStateFlags state = 0;
        if (transport) transport(&state, NULL, NULL, NULL);
        const int perBar = numerator > 0 ? int(numerator) : 4;
        const int unit = denominator > 0 ? int(denominator) : 4;
        const double quarters = perBar * 4.0 / unit;
        engine.tempo(bpm, perBar, unit, int(barStart / quarters), (beat - barStart) * unit / 4.0,
                     (state & AUHostTransportStateMoving) != 0);
    }
};

@implementation SfizzKernelAU {
    std::unique_ptr<Kernel> _k;
    NSMutableArray<AUAudioUnitBus *> *_buses;
    AUAudioUnitBusArray *_busArray;
    AUParameterTree *_tree;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)desc
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)error {
    if (!(self = [super initWithComponentDescription:desc options:options error:error])) return nil;
    _k = std::make_unique<Kernel>();
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    _buses = [NSMutableArray array];
    for (int i = 0; i < sfzau::kBuses; ++i) {
        AUAudioUnitBus *bus = [[AUAudioUnitBus alloc] initWithFormat:fmt error:error];
        if (!bus) return nil;
        bus.name = i == 0 ? @"Main" : [NSString stringWithFormat:@"Output %d", i + 1];
        [_buses addObject:bus];
    }
    _busArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self
                    busType:AUAudioUnitBusTypeOutput busses:_buses];

    struct Spec { NSString *ident, *name; float lo, hi, def; };
    const Spec specs[kParams] = {
        {@"volume", @"Master Volume (dB)", -60, 6, 0},
        {@"width", @"Stereo Width", 0, 2, 1},
        {@"curve", @"Velocity Curve", 0.25f, 4, 1},
        {@"tuning", @"A4 Tuning (Hz)", 415, 466, 440},
        {@"quality", @"Sample Quality", 0, 10, 2}};
    const AudioUnitParameterOptions flags =
        kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable;
    NSMutableArray<AUParameter *> *params = [NSMutableArray array];
    for (int i = 0; i < kParams; ++i) {
        const Spec &s = specs[i];
        AUParameter *p = [AUParameterTree createParameterWithIdentifier:s.ident name:s.name
            address:i min:s.lo max:s.hi unit:kAudioUnitParameterUnit_Generic unitName:nil
            flags:flags valueStrings:nil dependentParameters:nil];
        p.value = s.def;
        [params addObject:p];
    }
    for (int cc = 0; cc < 128; ++cc) {
        [params addObject:[AUParameterTree createParameterWithIdentifier:[NSString stringWithFormat:@"cc%d", cc]
            name:[NSString stringWithFormat:@"CC %d", cc] address:kCCBase + cc min:0 max:1
            unit:kAudioUnitParameterUnit_Generic unitName:nil flags:flags
            valueStrings:nil dependentParameters:nil]];
    }
    _tree = [AUParameterTree createTreeWithChildren:params];
    Kernel *k = _k.get();
    _tree.implementorValueObserver = ^(AUParameter *p, AUValue v) { k->set(p.address, v); };
    _tree.implementorValueProvider = ^AUValue(AUParameter *p) { return k->get(p.address); };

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
    _k->context = self.musicalContextBlock;
    _k->transport = self.transportStateBlock;
    _k->renderedAt = -1;
    _k->maxFrames = self.maximumFramesToRender;
    _k->silence.assign(self.maximumFramesToRender, 0);
    _k->engine.configure(_buses[0].format.sampleRate, int(self.maximumFramesToRender));
    return YES;
}

- (uint32_t)preloadSize { return _k->engine.preload(); }
- (void)setPreloadSize:(uint32_t)size { _k->engine.setPreload(size); }
- (int)maxVoices { return _k->engine.voices(); }
- (void)setMaxVoices:(int)voices { _k->engine.setVoices(voices); }
- (BOOL)mpe { return _k->engine.mpe.load(); }
- (void)setMpe:(BOOL)mpe { _k->engine.mpe = mpe; }
- (int)bendRange { return _k->engine.bendRange.load(); }
- (void)setBendRange:(int)range { _k->engine.bendRange = std::min(96, std::max(1, range)); }

- (BOOL)loadSFZ:(NSString *)path layer:(int)layer unknown:(NSString **)unknown {
    sfzauResetLoadProgress();
    const sfzau::Report report = _k->engine.load(layer, path.fileSystemRepresentation);
    if (unknown) *unknown = @(report.unknownOpcodes.c_str()) ?: @"";
    return report.ok;
}
- (void)clearLayer:(int)layer { _k->engine.clear(layer); }
- (SfzauMix)mixForLayer:(int)layer {
    const sfzau::LayerMix &m = _k->engine.mix[layer & 3];
    return SfzauMix{m.lo.load(), m.hi.load(), m.transpose.load(), m.bus.load(), m.gainDb.load(), m.pan.load()};
}
- (void)setMix:(SfzauMix)v layer:(int)layer {
    sfzau::LayerMix &m = _k->engine.mix[layer & 3];
    m.lo = std::min(127, std::max(0, v.lo));
    m.hi = std::min(127, std::max(0, v.hi));
    m.transpose = std::min(48, std::max(-48, v.transpose));
    m.bus = std::min(sfzau::kBuses - 1, std::max(0, v.bus));
    m.gainDb = v.gainDb;
    m.pan = v.pan;
}
- (float)ccValue:(int)cc { return _k->engine.cc(cc); }
- (void)setCCValue:(float)value cc:(int)cc { _k->engine.setCC(cc, value); }
- (void)forgetCC { _k->engine.forgetCC(); }
- (void)learnCC:(int)cc { _k->engine.learnTarget = cc; }
- (NSDictionary<NSString *, NSNumber *> *)mappings {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (int i = 0; i < 128; ++i)
        if (_k->engine.mapping(i) >= 0) result[@(i).stringValue] = @(_k->engine.mapping(i));
    return result;
}
- (void)setMappings:(NSDictionary<NSString *, NSNumber *> *)mappings {
    for (int i = 0; i < 128; ++i) {
        NSNumber *target = mappings[@(i).stringValue];
        const int t = target ? target.intValue : -1;
        _k->engine.setMapping(i, t >= 0 && t < 128 ? t : -1);
    }
}
- (int)takeProgramChange { return _k->engine.program.exchange(-1); }
- (BOOL)setScale:(NSString *)text { return _k->engine.setScale(text.UTF8String); }
- (void)collect { _k->engine.collect(); }
- (BOOL)noteDown:(int)note { return _k->engine.noteDown(note); }
- (void)panic { _k->engine.panic(); }
- (void)playMIDI:(uint8_t)status data1:(uint8_t)data1 data2:(uint8_t)data2 {
    _k->pushUI(uint32_t(status) << 16 | uint32_t(data1) << 8 | data2);
}
// Offline mixdown runs faster than the disk: let sfizz wait for the samples.
- (void)setRenderingOffline:(BOOL)offline {
    [super setRenderingOffline:offline];
    _k->engine.setOffline(offline);
}
- (int)activeVoices { return _k->engine.activeVoices(); }
- (int)sampleCount { return _k->engine.samples(); }
- (double)loadProgress { return sfzauLoadPermille() / 1000.0; }
- (double)footprintMB {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint / 1048576.0;
}

- (AUInternalRenderBlock)internalRenderBlock {
    Kernel *k = _k.get();
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                              AUAudioFrameCount frames, NSInteger bus, AudioBufferList *out,
                              const AURenderEvent *event, AURenderPullInputBlock pull) {
        if (frames > k->maxFrames) return kAudioUnitErr_TooManyFramesToProcess;
        if (out->mNumberBuffers < 2 || bus < 0 || bus >= sfzau::kBuses)
            return kAudioUnitErr_FormatNotSupported;
        const bool fresh = time->mSampleTime != k->renderedAt || frames != k->renderedFrames;
        const bool busy = fresh ? !k->engine.begin() : (k->silent || !k->engine.begin());
        if (busy) {
            // Reconfiguring: output silence instead of blocking, and keep the events.
            if (fresh) {
                k->renderedAt = time->mSampleTime;
                k->renderedFrames = frames;
                k->silent = true;
                for (; event; event = event->head.next) {
                    if (event->head.eventType == AURenderEventMIDI) {
                        if (k->deferredCount >= 256) continue;
                        uint8_t *d = k->deferred[k->deferredCount++];
                        for (int i = 0; i < 3; ++i) d[i] = i < event->MIDI.length ? event->MIDI.data[i] : 0;
                    } else if (event->head.eventType == AURenderEventParameter ||
                               event->head.eventType == AURenderEventParameterRamp) {
                        k->set(event->parameter.parameterAddress, event->parameter.value);
                    }
                }
            }
            for (int c = 0; c < 2; ++c) {
                if (!out->mBuffers[c].mData) out->mBuffers[c].mData = k->silence.data();
                std::memset(out->mBuffers[c].mData, 0, frames * sizeof(float));
                out->mBuffers[c].mDataByteSize = frames * sizeof(float);
            }
            return noErr;
        }
        // The host pulls each output separately: render once per time slice.
        if (fresh) {
            k->renderedAt = time->mSampleTime;
            k->renderedFrames = frames;
            k->silent = false;
            k->hostTime();
            for (int i = 0; i < k->deferredCount; ++i) k->engine.midi(0, k->deferred[i]);
            k->deferredCount = 0;
            k->drainUI();
            for (; event; event = event->head.next) {
                const AUEventSampleTime offset = event->head.eventSampleTime - (AUEventSampleTime)time->mSampleTime;
                const int delay = (int)std::max<AUEventSampleTime>(0, std::min<AUEventSampleTime>(offset, frames - 1));
                if (event->head.eventType == AURenderEventMIDI) {
                    uint8_t d[3] = {0, 0, 0};
                    for (int i = 0; i < event->MIDI.length && i < 3; ++i) d[i] = event->MIDI.data[i];
                    k->engine.midi(delay, d);
                } else if (event->head.eventType == AURenderEventParameter ||
                           event->head.eventType == AURenderEventParameterRamp) {
                    k->set(event->parameter.parameterAddress, event->parameter.value);
                }
            }
            k->engine.render(int(frames));
        }
        for (int c = 0; c < 2; ++c) {
            float *source = const_cast<float *>(k->engine.bus(int(bus), c));
            if (!out->mBuffers[c].mData) out->mBuffers[c].mData = source;
            else std::memcpy(out->mBuffers[c].mData, source, frames * sizeof(float));
            out->mBuffers[c].mDataByteSize = frames * sizeof(float);
        }
        k->engine.end();
        return noErr;
    };
}
@end
