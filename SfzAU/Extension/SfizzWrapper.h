#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
/// AUAudioUnit base class. The render path is pure C++, so no Swift runs on the audio thread.
@interface SfizzKernelAU : AUAudioUnit
@property (nonatomic) uint32_t preloadSize;   // 4096...65536
@property (nonatomic) int maxVoices;          // 32...256
@property (nonatomic, readonly) double loadProgress;  // 0...1, safe to poll while loading
@property (nonatomic, readonly) int activeVoices;
@property (nonatomic, readonly) int sampleCount;
@property (nonatomic, readonly) double footprintMB;
/// Blocks while parsing; call off the main thread.
- (BOOL)loadSFZ:(NSString *)path;
- (void)panic;
@end
NS_ASSUME_NONNULL_END
