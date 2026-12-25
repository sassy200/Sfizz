#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    int lo, hi, transpose, bus;
    float gainDb, pan;
} SfzauMix;

/// AUAudioUnit base class. The render path is pure C++, so no Swift runs on the audio thread.
@interface SfizzKernelAU : AUAudioUnit
@property (nonatomic) uint32_t preloadSize;   // 4096...65536
@property (nonatomic) int maxVoices;          // 16...256
@property (nonatomic) BOOL mpe;
@property (nonatomic) int bendRange;          // semitones per note in MPE
@property (nonatomic, readonly) double loadProgress;  // 0...1, safe to poll while loading
@property (nonatomic, readonly) int activeVoices;
@property (nonatomic, readonly) int sampleCount;
@property (nonatomic, readonly) double footprintMB;
/// Blocks while parsing; call off the main thread. The old instrument keeps ringing.
- (BOOL)loadSFZ:(NSString *)path layer:(int)layer
        unknown:(NSString * _Nullable * _Nullable)unknown;
- (void)clearLayer:(int)layer;
- (SfzauMix)mixForLayer:(int)layer;
- (void)setMix:(SfzauMix)mix layer:(int)layer;
/// Controller value 0...1, or -1 if never set.
- (float)ccValue:(int)cc;
- (void)setCCValue:(float)value cc:(int)cc;
- (void)forgetCC;
/// The next hardware controller will drive `cc`; -1 cancels.
- (void)learnCC:(int)cc;
- (NSDictionary<NSString *, NSNumber *> *)mappings;
- (void)setMappings:(NSDictionary<NSString *, NSNumber *> *)mappings;
/// The last MIDI program change, or -1. Reading clears it.
- (int)takeProgramChange;
/// Scala file text; empty for equal temperament.
- (BOOL)setScale:(NSString *)text;
- (void)collect;
- (BOOL)noteDown:(int)note;
- (void)panic;
/// Notes and controllers from the on-screen keyboard. Call on the main thread only.
- (void)playMIDI:(uint8_t)status data1:(uint8_t)data1 data2:(uint8_t)data2;
@end

/// Extracts a ZIP, keeping its folders. Returns the number of files, or -1.
FOUNDATION_EXTERN int sfzauUnzip(NSString *archive, NSString *destination);

NS_ASSUME_NONNULL_END
