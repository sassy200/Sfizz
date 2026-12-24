#import "../SfizzWrapper.h"

NS_ASSUME_NONNULL_BEGIN
/// Watches notes and output level for the home visual. Never changes the audio.
@interface SfizzVisualAU : SfizzKernelAU
/// Pitch classes (bit 0 = C) struck since the last call.
- (uint32_t)takeStruckNotes;
@property (nonatomic, readonly) float bandLow, bandMid, bandHigh;  // RMS of the last block
@end
NS_ASSUME_NONNULL_END
