#import "VisualTap.h"
#include <atomic>
#include <cmath>

namespace {
struct Tap {
    std::atomic<uint32_t> struck{0};
    std::atomic<float> low{0}, mid{0}, high{0};
    std::atomic<float> lowCoef{0.033f}, highCoef{0.28f};
    float lp1 = 0, lp2 = 0;   // audio thread only
    void note(uint8_t status, uint8_t note, uint8_t velocity) {
        if ((status & 0xF0) == 0x90 && velocity > 0)
            struck.fetch_or(1u << (note % 12), std::memory_order_relaxed);
    }
};
}

@implementation SfizzVisualAU {
    Tap _tap;
}

- (uint32_t)takeStruckNotes { return _tap.struck.exchange(0, std::memory_order_relaxed); }
- (float)bandLow { return _tap.low.load(std::memory_order_relaxed); }
- (float)bandMid { return _tap.mid.load(std::memory_order_relaxed); }
- (float)bandHigh { return _tap.high.load(std::memory_order_relaxed); }

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)error {
    if (![super allocateRenderResourcesAndReturnError:error]) return NO;
    const double rate = self.outputBusses[0].format.sampleRate;
    _tap.lowCoef = (float)(1.0 - std::exp(-2.0 * M_PI * 250.0 / rate));
    _tap.highCoef = (float)(1.0 - std::exp(-2.0 * M_PI * 2500.0 / rate));
    return YES;
}

- (void)playMIDI:(uint8_t)status data1:(uint8_t)data1 data2:(uint8_t)data2 {
    _tap.note(status, data1, data2);
    [super playMIDI:status data1:data1 data2:data2];
}

- (AUInternalRenderBlock)internalRenderBlock {
    AUInternalRenderBlock engine = [super internalRenderBlock];
    Tap *tap = &_tap;
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                              AUAudioFrameCount frames, NSInteger bus, AudioBufferList *out,
                              const AURenderEvent *events, AURenderPullInputBlock pull) {
        for (const AURenderEvent *e = events; e; e = e->head.next)
            if (e->head.eventType == AURenderEventMIDI && e->MIDI.length >= 3)
                tap->note(e->MIDI.data[0], e->MIDI.data[1], e->MIDI.data[2]);
        const AUAudioUnitStatus result = engine(flags, time, frames, bus, out, events, pull);
        if (result != noErr || frames == 0 || out->mNumberBuffers < 2) return result;
        const float *l = (const float *)out->mBuffers[0].mData;
        const float *r = (const float *)out->mBuffers[1].mData;
        const float a = tap->lowCoef.load(std::memory_order_relaxed);
        const float b = tap->highCoef.load(std::memory_order_relaxed);
        float low = 0, mid = 0, high = 0;
        for (AUAudioFrameCount i = 0; i < frames; ++i) {
            const float x = 0.5f * (l[i] + r[i]);
            tap->lp1 += a * (x - tap->lp1) + 1e-20f;   // offset avoids denormals
            tap->lp2 += b * (x - tap->lp2) + 1e-20f;
            const float m = tap->lp2 - tap->lp1, h = x - tap->lp2;
            low += tap->lp1 * tap->lp1;
            mid += m * m;
            high += h * h;
        }
        tap->low.store(std::sqrt(low / frames), std::memory_order_relaxed);
        tap->mid.store(std::sqrt(mid / frames), std::memory_order_relaxed);
        tap->high.store(std::sqrt(high / frames), std::memory_order_relaxed);
        return result;
    };
}
@end
