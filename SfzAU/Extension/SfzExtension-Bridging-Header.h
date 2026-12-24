#import "SfizzWrapper.h"
#import "Visual/VisualTap.h"
#include <stdbool.h>

// True while a note is held, from any MIDI source. Implemented in SfizzWrapper.mm.
bool sfzauNoteDown(int note);

// Implemented in Memory.mm.
void sfzauTrimMemory(void);
void sfzauMemoryReport(char *out, int size);
