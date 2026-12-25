// Minimal ZIP extractor (stored and deflate) for importing instrument folders.
#pragma once
#include <zlib.h>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>
#include <sys/stat.h>

namespace sfzau {

/// Extracts into `dest`, keeping subfolders. Returns the file count, or -1.
/// Entries that would land outside `dest` are refused. No ZIP64 or encryption.
inline int unzip(const std::string& archive, const std::string& dest)
{
    FILE* f = std::fopen(archive.c_str(), "rb");
    if (!f) return -1;
    struct Closer { FILE* f; ~Closer() { std::fclose(f); } } closer { f };
    auto u16 = [](const unsigned char* p) { return uint32_t(p[0] | p[1] << 8); };
    auto u32 = [&](const unsigned char* p) { return u16(p) | u16(p + 2) << 16; };

    if (fseeko(f, 0, SEEK_END) != 0) return -1;
    const off_t size = ftello(f);
    const off_t tail = size < 65557 ? size : 65557;
    std::vector<unsigned char> end(static_cast<size_t>(tail));
    fseeko(f, size - tail, SEEK_SET);
    if (tail < 22 || std::fread(end.data(), 1, end.size(), f) != end.size()) return -1;
    long at = static_cast<long>(end.size()) - 22;
    while (at >= 0 && u32(&end[at]) != 0x06054b50) --at;
    if (at < 0) return -1;
    const uint32_t count = u16(&end[at + 10]);
    off_t entry = u32(&end[at + 16]);
    if (count == 0xFFFF || entry == 0xFFFFFFFF) return -1;

    int written = 0;
    std::vector<unsigned char> in(1 << 16), out(1 << 16);
    for (uint32_t i = 0; i < count; ++i) {
        unsigned char c[46], l[30];
        fseeko(f, entry, SEEK_SET);
        if (std::fread(c, 1, 46, f) != 46 || u32(c) != 0x02014b50) return -1;
        const uint32_t method = u16(c + 10), packed = u32(c + 20), nameLength = u16(c + 28);
        const off_t local = u32(c + 42);
        std::string name(nameLength, 0);
        if (std::fread(&name[0], 1, nameLength, f) != nameLength) return -1;
        entry += 46 + nameLength + u16(c + 30) + u16(c + 32);

        for (char& ch : name) if (ch == '\\') ch = '/';
        if (name.empty() || name.back() == '/' || name.rfind("__MACOSX", 0) == 0) continue;
        if (name[0] == '/' || ("/" + name + "/").find("/../") != std::string::npos) return -1;
        if ((u16(c + 8) & 1) || (method != 0 && method != 8)) return -1;

        const std::string path = dest + "/" + name;
        for (size_t s = dest.size() + 1; (s = path.find('/', s)) != std::string::npos; ++s)
            mkdir(path.substr(0, s).c_str(), 0755);

        fseeko(f, local, SEEK_SET);
        if (std::fread(l, 1, 30, f) != 30 || u32(l) != 0x04034b50) return -1;
        fseeko(f, u16(l + 26) + u16(l + 28), SEEK_CUR);
        FILE* o = std::fopen(path.c_str(), "wb");
        if (!o) return -1;

        bool ok = true;
        z_stream z {};
        if (method == 8 && inflateInit2(&z, -MAX_WBITS) != Z_OK) ok = false;
        uint32_t left = packed;
        int state = Z_OK;
        while (ok && left > 0) {
            const size_t n = left < in.size() ? left : in.size();
            if (std::fread(in.data(), 1, n, f) != n) { ok = false; break; }
            left -= static_cast<uint32_t>(n);
            if (method == 0) {
                ok = std::fwrite(in.data(), 1, n, o) == n;
                continue;
            }
            z.next_in = in.data();
            z.avail_in = static_cast<uInt>(n);
            do {
                z.next_out = out.data();
                z.avail_out = static_cast<uInt>(out.size());
                state = inflate(&z, Z_NO_FLUSH);
                if (state != Z_OK && state != Z_STREAM_END && state != Z_BUF_ERROR) { ok = false; break; }
                const size_t got = out.size() - z.avail_out;
                ok = std::fwrite(out.data(), 1, got, o) == got;
            } while (ok && state != Z_STREAM_END && z.avail_out == 0);
        }
        if (method == 8) {
            ok = ok && state == Z_STREAM_END;
            inflateEnd(&z);
        }
        ok = std::fclose(o) == 0 && ok;
        if (!ok) return -1;
        ++written;
    }
    return written;
}

} // namespace sfzau
