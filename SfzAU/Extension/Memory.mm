#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <mach/mach.h>
#include <malloc/malloc.h>

// Diagnostics only: lets this file read the stream counters without changing their layout.
#define private public
#include "../streaming/SfzauStream.h"
#undef private

static double footprint() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint / 1048576.0;
}

extern "C" void sfzauTrimMemory(void) { malloc_zone_pressure_relief(nullptr, 0); }

extern "C" void sfzauMemoryReport(char *out, int size) {
    size_t total = 0, mapped = 0, playing = 0, bytes = 0;
    {
        sfzau::Hub &hub = sfzau::Hub::get();
        std::lock_guard<std::mutex> lock(hub.mutex_);
        for (sfzau::Stream *s : hub.streams_) {
            ++total;
            if (s->users_.load() > 0) ++playing;
            if (!s->base_.load()) continue;
            ++mapped;
            for (size_t c = 0; c < s->chunks_; ++c)
                if (s->ready_[c].load()) bytes += sfzau::kChunkBytes * s->layout_.channels;
        }
    }
    const double before = footprint();
    sfzauTrimMemory();
    malloc_statistics_t heap;
    malloc_zone_statistics(nullptr, &heap);
    snprintf(out, size,
             "Streaming samples: %zu (in buffers %zu, playing %zu)\n"
             "Stream buffers: %.0f MB\n"
             "Heap in use: %.0f MB, reserved: %.0f MB\n"
             "Total: %.0f MB, after cleanup: %.0f MB",
             total, mapped, playing, bytes / 1048576.0,
             heap.size_in_use / 1048576.0, heap.size_allocated / 1048576.0,
             before, footprint());
}
