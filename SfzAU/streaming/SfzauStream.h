// SfzAU: low-RAM disk streaming for WAV and FLAC samples.
//
// sfizz reads a sample through one planar float pointer. Each stream reserves
// address space for the whole sample, but a reader thread only fills the chunks
// just ahead of the playing voices and returns the ones behind them to the OS,
// so resident memory follows the number of voices, not the size of the file.
// The audio thread never touches the file. WAV is read with pread(), FLAC is
// decoded by the dr_flac that sfizz already links (one decoder per playing sample).
//
// Audio thread: acquire(), release(), setPosition(), view(). No locks, no I/O.
#pragma once
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <pthread.h>
#endif

namespace sfzau {

// dr_flac entry points under private names, so this header does not clash with
// (or need the include path of) dr_flac.h.
#define SFZAU_STR2(x) #x
#define SFZAU_STR(x) SFZAU_STR2(x)
#define SFZAU_SYM(name) __asm__(SFZAU_STR(__USER_LABEL_PREFIX__) name)
void* flacOpen(const char* path, const void* alloc) SFZAU_SYM("drflac_open_file");
void flacClose(void* flac) SFZAU_SYM("drflac_close");
uint64_t flacRead(void* flac, uint64_t frames, float* out) SFZAU_SYM("drflac_read_pcm_frames_f32");
uint32_t flacSeek(void* flac, uint64_t frame) SFZAU_SYM("drflac_seek_to_pcm_frame");

constexpr size_t kChunkFrames = 16384;   // 64 KiB per channel: a whole number of pages
constexpr size_t kChunkBytes = kChunkFrames * sizeof(float);
constexpr int kSlots = 128;              // voices reading one sample at once
constexpr int kAheadChunks = 4;          // about 1.5 s at 44.1 kHz
constexpr int kIdleMs = 1000;

struct Layout {
    uint64_t dataOffset { 0 };
    uint64_t frames { 0 };
    int channels { 0 };
    int bytes { 0 };      // WAV only, per sample: 2, 3 or 4
    bool isFloat { false };
    bool isFlac { false };
};

inline uint32_t le32(const unsigned char* p) { return p[0] | p[1] << 8 | p[2] << 16 | uint32_t(p[3]) << 24; }
inline uint16_t le16(const unsigned char* p) { return uint16_t(p[0] | p[1] << 8); }

/// Native FLAC (not Ogg), mono or stereo, with its length in STREAMINFO.
inline bool parseFlac(int fd, Layout& out)
{
    unsigned char h[26];
    if (pread(fd, h, 26, 0) != 26 || std::memcmp(h, "fLaC", 4) != 0 || (h[4] & 0x7F) != 0)
        return false;
    out.isFlac = true;
    out.channels = ((h[20] >> 1) & 7) + 1;
    out.frames = uint64_t(h[21] & 0x0F) << 32 | uint64_t(h[22]) << 24
        | uint64_t(h[23]) << 16 | uint64_t(h[24]) << 8 | h[25];
    return out.channels <= 2 && out.frames > 0;
}

/// PCM 16/24/32 or float32 WAV (RIFF or RF64), mono or stereo. False for anything else.
inline bool parseWav(int fd, Layout& out)
{
    struct stat st;
    if (fstat(fd, &st) != 0)
        return false;
    const uint64_t fileSize = static_cast<uint64_t>(st.st_size);

    unsigned char h[12];
    if (pread(fd, h, 12, 0) != 12 || std::memcmp(h + 8, "WAVE", 4) != 0)
        return false;
    const bool rf64 = std::memcmp(h, "RF64", 4) == 0;
    if (!rf64 && std::memcmp(h, "RIFF", 4) != 0)
        return false;

    uint64_t at = 12, dataSize64 = 0, dataSize = 0;
    int format = 0, bits = 0, align = 0;
    while (at + 8 <= fileSize) {
        unsigned char c[8];
        if (pread(fd, c, 8, static_cast<off_t>(at)) != 8)
            return false;
        const uint64_t size = le32(c + 4);
        if (std::memcmp(c, "ds64", 4) == 0 && size >= 16) {
            unsigned char d[16];
            if (pread(fd, d, 16, static_cast<off_t>(at + 8)) != 16)
                return false;
            dataSize64 = le32(d + 8) | uint64_t(le32(d + 12)) << 32;
        } else if (std::memcmp(c, "fmt ", 4) == 0 && size >= 16) {
            unsigned char f[40] = {};
            const size_t n = static_cast<size_t>(std::min<uint64_t>(size, 40));
            if (pread(fd, f, n, static_cast<off_t>(at + 8)) != static_cast<ssize_t>(n))
                return false;
            format = le16(f);
            out.channels = le16(f + 2);
            align = le16(f + 12);
            bits = le16(f + 14);
            if (format == 0xFFFE && n >= 26)
                format = le16(f + 24); // WAVE_FORMAT_EXTENSIBLE subformat
        } else if (std::memcmp(c, "data", 4) == 0) {
            out.dataOffset = at + 8;
            dataSize = (rf64 && size == 0xFFFFFFFFu) ? dataSize64 : size;
            if (format != 0)
                break;
        }
        const uint64_t skip = (std::memcmp(c, "data", 4) == 0) ? dataSize : size;
        at += 8 + skip + (skip & 1);
    }

    const bool pcm = format == 1 && (bits == 16 || bits == 24 || bits == 32);
    out.isFloat = format == 3 && bits == 32;
    if ((!pcm && !out.isFloat) || (out.channels != 1 && out.channels != 2) || out.dataOffset == 0)
        return false;
    out.bytes = bits / 8;
    if (align != out.bytes * out.channels || out.dataOffset > fileSize)
        return false;
    out.frames = std::min(dataSize, fileSize - out.dataOffset) / align;
    return out.frames > 0;
}

class Stream;

/// One reader thread for the whole process.
class Hub {
public:
    static Hub& get()
    {
        static Hub* hub = new Hub; // never destroyed: the thread uses it until exit
        return *hub;
    }
    inline void add(Stream* s);
    inline void remove(Stream* s);
    /// Fill everything the voices need now, on the calling thread (offline render).
    inline void pump();

private:
    Hub() { std::thread([this] { run(); }).detach(); }
    inline void run();
    inline bool pass();

    std::mutex mutex_;
    std::vector<Stream*> streams_;
    std::vector<unsigned char> scratch_;
};

class Stream {
public:
    struct View {
        const float* channels[2] { nullptr, nullptr };
        size_t frames { 0 };
    };

    /// Null if the file is not a WAV or FLAC this class can stream.
    static std::shared_ptr<Stream> open(const std::string& path, size_t headFrames)
    {
        const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return {};
        Layout layout;
        bool ok = parseFlac(fd, layout);
        if (!ok) {
            layout = Layout {};
            ok = parseWav(fd, layout);
        }
        ::close(fd); // reopened while playing: iOS allows only a few hundred open files
        if (!ok)
            return {};
        std::shared_ptr<Stream> s(new Stream(path, layout, headFrames));
        Hub::get().add(s.get());
        return s;
    }

    ~Stream()
    {
        Hub::get().remove(this);
        unmap();
    }

    void setHead(size_t frames) noexcept { head_.store(frames); }

    int acquire() noexcept
    {
        for (int i = 0; i < kSlots; ++i) {
            int64_t expected = -1;
            if (slots_[i].compare_exchange_strong(expected, 0)) {
                loopLo_[i].store(-1);
                users_.fetch_add(1);
                return i;
            }
        }
        return -1;
    }

    void release(int slot) noexcept
    {
        if (slot < 0)
            return;
        slots_[slot].store(-1);
        users_.fetch_sub(1);
    }

    /// `loopLo` is the earliest frame a looping voice reads (loop start less
    /// the crossfade), or -1 for a voice that does not loop.
    void setPosition(int slot, int64_t frame, int64_t loopLo = -1, int64_t loopEnd = -1,
        int64_t fadeBack = 0) noexcept
    {
        if (slot < 0)
            return;
        slots_[slot].store(std::max<int64_t>(0, frame));
        loopEnd_[slot].store(loopEnd);
        fadeBack_[slot].store(fadeBack);
        loopLo_[slot].store(loopLo >= 0 && loopEnd >= loopLo ? loopLo : -1);
    }

    /// The frames readable without a gap from `position`. Call only while holding a slot.
    View view(int64_t position, int64_t loopLo = -1, int64_t loopEnd = -1,
        int64_t fadeBack = 0) const noexcept
    {
        View v;
        const float* base = base_.load();
        const size_t first = static_cast<size_t>(std::max<int64_t>(0, position)) / kChunkFrames;
        if (!base || first >= chunks_)
            return v;
        if (loopLo >= 0 && loopEnd >= loopLo && loopReady(first, loopLo, loopEnd)
            && fadeReady(position, loopLo, fadeBack)) {
            // The loop seam and everything just ahead are resident: publish
            // the whole sample so that the voice can wrap around.
            v.frames = layout_.frames;
            for (int ch = 0; ch < layout_.channels; ++ch)
                v.channels[ch] = base + ch * stride_ + kChunkFrames;
            return v;
        }
        size_t c = first;
        while (c < chunks_ && ready_[c].load())
            ++c;
        if (c == first)
            return v;
        v.frames = std::min<uint64_t>(c * kChunkFrames, layout_.frames);
        for (int ch = 0; ch < layout_.channels; ++ch)
            v.channels[ch] = base + ch * stride_ + kChunkFrames; // skip the guard chunk
        return v;
    }

private:
    friend class Hub;

    /// The chunk `k` chunks ahead of `at`, wrapping around the loop.
    static size_t ahead(size_t at, int k, size_t loopFirst, size_t loopLast) noexcept
    {
        const size_t c = at + k;
        if (at > loopLast || c <= loopLast)
            return c;
        return loopFirst + (c - loopLast - 1) % (loopLast - loopFirst + 1);
    }

    /// A crossfade also reads `fadeBack` frames (one loop length) behind.
    bool fadeReady(int64_t position, int64_t loopLo, int64_t fadeBack) const noexcept
    {
        if (fadeBack <= 0)
            return true;
        for (int k = 0; k <= 1; ++k) {
            const int64_t at = position - fadeBack + k * static_cast<int64_t>(kChunkFrames);
            if (at >= loopLo && at >= 0 && static_cast<size_t>(at) / kChunkFrames < chunks_
                && !ready_[static_cast<size_t>(at) / kChunkFrames].load())
                return false;
        }
        return true;
    }

    bool loopReady(size_t at, int64_t loopLo, int64_t loopEnd) const noexcept
    {
        const size_t lo = static_cast<size_t>(loopLo) / kChunkFrames;
        const size_t hi = static_cast<size_t>(loopEnd) / kChunkFrames;
        if (hi >= chunks_)
            return false;
        for (int k = 0; k <= 2; ++k) {
            const size_t c = ahead(at, k, lo, hi);
            if (c < chunks_ && !ready_[c].load())
                return false;
        }
        return ready_[lo].load() && (lo + 1 > hi || ready_[lo + 1].load());
    }

    Stream(const std::string& path, const Layout& layout, size_t head)
        : path_(path), layout_(layout)
        , chunks_(static_cast<size_t>((layout.frames + kChunkFrames - 1) / kChunkFrames))
        , stride_((chunks_ + 2) * kChunkFrames) // a zero guard chunk on both sides
        , ready_(new std::atomic<bool>[chunks_])
        , wanted_(chunks_, 0)
        , head_(head)
    {
        for (size_t c = 0; c < chunks_; ++c)
            ready_[c].store(false);
        for (int i = 0; i < kSlots; ++i) {
            slots_[i].store(-1);
            loopLo_[i].store(-1);
            loopEnd_[i].store(-1);
            fadeBack_[i].store(0);
        }
    }

    // Everything below runs with the hub's mutex held.

    size_t mapBytes() const { return stride_ * layout_.channels * sizeof(float); }

    bool openSource()
    {
        if (layout_.isFlac) {
            flac_ = flacOpen(path_.c_str(), nullptr);
            flacAt_ = 0;
            return flac_ != nullptr;
        }
        fd_ = ::open(path_.c_str(), O_RDONLY | O_CLOEXEC);
        return fd_ >= 0;
    }

    void closeSource()
    {
        if (flac_)
            flacClose(flac_);
        flac_ = nullptr;
        if (fd_ >= 0)
            ::close(fd_);
        fd_ = -1;
    }

    bool map()
    {
        if (!openSource())
            return false;
        void* p = mmap(nullptr, mapBytes(), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) {
            closeSource();
            return false;
        }
        base_.store(static_cast<float*>(p));
        return true;
    }

    void unmap()
    {
        for (size_t c = 0; c < chunks_; ++c)
            ready_[c].store(false);
        float* p = base_.exchange(nullptr);
        if (p)
            munmap(p, mapBytes());
        closeSource();
    }

    void evictIfIdle(std::chrono::steady_clock::time_point now)
    {
        float* p = base_.load();
        if (!p || std::chrono::duration_cast<std::chrono::milliseconds>(now - lastUsed_).count() < kIdleMs)
            return;
        // A voice adds itself to users_ before it reads base_: hide the buffer,
        // then free it only if nobody arrived in between.
        base_.store(nullptr);
        if (users_.load() != 0) {
            base_.store(p);
            return;
        }
        for (size_t c = 0; c < chunks_; ++c)
            ready_[c].store(false);
        munmap(p, mapBytes());
        closeSource();
    }

    /// Mark the chunks the voices need and give the others back.
    void plan()
    {
        std::fill(wanted_.begin(), wanted_.end(), 0);
        auto want = [this](size_t c, int urgency) {
            if (c < chunks_ && (wanted_[c] == 0 || wanted_[c] > urgency))
                wanted_[c] = static_cast<uint8_t>(urgency);
        };
        // The start stays resident so a new note never races with a release
        const size_t headChunks = head_.load() / kChunkFrames + 2;
        for (size_t c = 0; c < headChunks; ++c)
            want(c, 2);
        for (int i = 0; i < kSlots; ++i) {
            const int64_t pos = slots_[i].load();
            if (pos < 0)
                continue;
            const size_t at = static_cast<size_t>(pos) / kChunkFrames;
            if (at > 0)
                want(at - 1, 1);
            for (int k = 0; k <= kAheadChunks; ++k)
                want(at + k, k + 1);
            const int64_t loopLo = loopLo_[i].load();
            const int64_t loopEnd = loopEnd_[i].load();
            if (loopLo < 0 || loopEnd < loopLo)
                continue;
            const size_t lo = static_cast<size_t>(loopLo) / kChunkFrames;
            const size_t hi = static_cast<size_t>(loopEnd) / kChunkFrames;
            want(lo, 2);
            want(lo + 1, 2);
            for (int k = 0; k <= kAheadChunks; ++k)
                want(ahead(at, k, lo, hi), k + 1);
            const int64_t fadeBack = fadeBack_[i].load();
            for (int k = 0; fadeBack > 0 && k <= kAheadChunks; ++k) {
                const int64_t from = pos - fadeBack + k * static_cast<int64_t>(kChunkFrames);
                if (from >= loopLo)
                    want(static_cast<size_t>(from) / kChunkFrames, k + 1);
            }
        }
        float* base = base_.load();
        for (size_t c = 0; c < chunks_; ++c) {
            if (wanted_[c] || !ready_[c].load())
                continue;
            ready_[c].store(false);
            for (int ch = 0; ch < layout_.channels; ++ch) {
                // Fresh zero pages in place of the old ones
                mmap(base + ch * stride_ + (c + 1) * kChunkFrames, kChunkBytes,
                    PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
            }
        }
    }

    void fill(size_t c, std::vector<unsigned char>& scratch)
    {
        const uint64_t first = uint64_t(c) * kChunkFrames;
        const size_t frames = static_cast<size_t>(std::min<uint64_t>(kChunkFrames, layout_.frames - first));
        if (layout_.isFlac ? fillFlac(c, first, frames, scratch) : fillWav(c, first, frames, scratch))
            ready_[c].store(true);
    }

    float* chunkData(int ch, size_t c) const { return base_.load() + ch * stride_ + (c + 1) * kChunkFrames; }

    bool fillFlac(size_t c, uint64_t first, size_t frames, std::vector<unsigned char>& scratch)
    {
        if (!flac_ && !openSource())
            return false;
        scratch.resize(frames * layout_.channels * sizeof(float));
        float* in = reinterpret_cast<float*>(scratch.data());
        // Sequential reads cost no seek; a voice elsewhere in the file does
        if ((flacAt_ != first && !flacSeek(flac_, first)) || flacRead(flac_, frames, in) != frames) {
            closeSource(); // decoder state is unknown: start clean next time
            return false;
        }
        flacAt_ = first + frames;
        for (int ch = 0; ch < layout_.channels; ++ch) {
            float* out = chunkData(ch, c);
            for (size_t i = 0; i < frames; ++i)
                out[i] = in[i * layout_.channels + ch];
        }
        return true;
    }

    bool fillWav(size_t c, uint64_t first, size_t frames, std::vector<unsigned char>& scratch)
    {
        const size_t frameBytes = static_cast<size_t>(layout_.bytes) * layout_.channels;
        scratch.resize(frames * frameBytes);
        size_t got = 0;
        while (got < scratch.size()) {
            const ssize_t n = pread(fd_, scratch.data() + got, scratch.size() - got,
                static_cast<off_t>(layout_.dataOffset + first * frameBytes + got));
            if (n <= 0)
                return false; // drive gone: the voice stops at the last chunk that was read
            got += static_cast<size_t>(n);
        }
        for (int ch = 0; ch < layout_.channels; ++ch) {
            float* out = chunkData(ch, c);
            const unsigned char* in = scratch.data() + ch * layout_.bytes;
            if (layout_.isFloat) {
                for (size_t i = 0; i < frames; ++i, in += frameBytes)
                    std::memcpy(out + i, in, 4);
            } else if (layout_.bytes == 2) {
                for (size_t i = 0; i < frames; ++i, in += frameBytes)
                    out[i] = static_cast<int16_t>(le16(in)) * (1.0f / 32768.0f);
            } else if (layout_.bytes == 3) {
                for (size_t i = 0; i < frames; ++i, in += frameBytes)
                    out[i] = static_cast<int32_t>(uint32_t(in[0]) << 8 | uint32_t(in[1]) << 16 | uint32_t(in[2]) << 24)
                        * (1.0f / 2147483648.0f);
            } else {
                for (size_t i = 0; i < frames; ++i, in += frameBytes)
                    out[i] = static_cast<int32_t>(le32(in)) * (1.0f / 2147483648.0f);
            }
        }
        return true;
    }

    const std::string path_;
    const Layout layout_;
    const size_t chunks_;
    const size_t stride_;
    std::unique_ptr<std::atomic<bool>[]> ready_;
    std::vector<uint8_t> wanted_; // 0 = not needed, else urgency (1 first)
    std::atomic<size_t> head_;
    std::atomic<float*> base_ { nullptr };
    std::atomic<int64_t> slots_[kSlots];
    std::atomic<int64_t> loopLo_[kSlots];
    std::atomic<int64_t> loopEnd_[kSlots];
    std::atomic<int64_t> fadeBack_[kSlots];
    std::atomic<int> users_ { 0 };
    std::chrono::steady_clock::time_point lastUsed_ {};
    int fd_ { -1 };
    void* flac_ { nullptr };
    uint64_t flacAt_ { 0 };
};

inline void Hub::add(Stream* s)
{
    std::lock_guard<std::mutex> lock(mutex_);
    streams_.push_back(s);
}

inline void Hub::remove(Stream* s)
{
    std::lock_guard<std::mutex> lock(mutex_);
    streams_.erase(std::remove(streams_.begin(), streams_.end(), s), streams_.end());
}

inline void Hub::pump()
{
    std::lock_guard<std::mutex> lock(mutex_);
    pass();
}

/// One round: the most urgent chunks of every stream first. True if any voice is playing.
inline bool Hub::pass()
{
    const auto now = std::chrono::steady_clock::now();
    std::vector<Stream*> active;
    for (Stream* s : streams_) {
        if (s->users_.load() == 0) {
            s->evictIfIdle(now);
            continue;
        }
        s->lastUsed_ = now;
        if (!s->base_.load() && !s->map())
            continue;
        s->plan();
        active.push_back(s);
    }
    for (int urgency = 1; urgency <= kAheadChunks + 1; ++urgency) {
        for (Stream* s : active) {
            for (size_t c = 0; c < s->chunks_; ++c) {
                if (s->wanted_[c] == urgency && !s->ready_[c].load())
                    s->fill(c, scratch_);
            }
        }
    }
    return !active.empty();
}

inline void Hub::run()
{
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    for (;;) {
        bool busy;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            busy = pass();
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(busy ? 3 : 10));
    }
}

} // namespace sfzau
