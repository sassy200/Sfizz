// Engine tests; run with tests/run.sh
#include "../engine/SfzauEngine.h"
#include "../engine/SfzauZip.h"
#include <cstdio>
#include <string>

static int failures = 0;
#define CHECK(x) do { if (!(x)) { std::printf("FAIL line %d: %s\n", __LINE__, #x); ++failures; } } while (0)

static void write(const char* path, const std::string& text)
{
    FILE* f = std::fopen(path, "wb");
    std::fwrite(text.data(), 1, text.size(), f);
    std::fclose(f);
}

struct Result { float peak[sfzau::kBuses]; int crossings; };

static Result run(sfzau::Engine& e, int blocks)
{
    Result r {};
    float last = 0;
    for (int n = 0; n < blocks; ++n) {
        e.begin();
        e.render(512);
        for (int b = 0; b < sfzau::kBuses; ++b)
            for (int i = 0; i < 512; ++i)
                r.peak[b] = std::max(r.peak[b], std::fabs(e.bus(b, 0)[i]));
        for (int i = 0; i < 512; ++i) {
            const float x = e.bus(0, 0)[i];
            if ((x > 0) != (last > 0)) ++r.crossings;
            last = x;
        }
        e.end();
    }
    return r;
}

static void send(sfzau::Engine& e, int status, int a, int b)
{
    const uint8_t d[3] = { uint8_t(status), uint8_t(a), uint8_t(b) };
    e.begin();
    e.midi(0, d);
    e.end();
}

int main()
{
    write("a.sfz", "<region> sample=*sine ampeg_release=0.3\n");
    write("b.sfz", "<region> sample=*saw ampeg_release=0.3 bogus_opcode=1\n");

    sfzau::Engine e;
    e.configure(48000, 512);
    CHECK(e.load(0, "a.sfz").ok);
    CHECK(!e.load(0, "missing.sfz").ok);

    send(e, 0x90, 69, 100);
    const Result plain = run(e, 40);
    CHECK(plain.peak[0] > 0.01f && plain.peak[1] == 0.0f);
    CHECK(e.noteDown(69));

    // Switching keeps the held note sounding until it is released
    const auto report = e.load(0, "b.sfz");
    CHECK(report.ok && report.unknownOpcodes.find("bogus") != std::string::npos);
    CHECK(run(e, 20).peak[0] > 0.01f);
    send(e, 0x80, 69, 0);
    run(e, 200);
    CHECK(e.activeVoices() == 0);
    e.collect();

    // Split and output routing
    e.load(1, "a.sfz");
    e.mix[0].hi = 59;
    e.mix[1].lo = 60;
    e.mix[1].bus = 2;
    send(e, 0x90, 72, 100);
    Result r = run(e, 10);
    CHECK(r.peak[0] == 0.0f && r.peak[2] > 0.01f);
    send(e, 0x80, 72, 0);
    run(e, 200);
    e.clear(1);
    e.mix[0].hi = 127;

    // MPE: a bend on the note's own channel moves it an octave
    e.load(0, "a.sfz");
    run(e, 1);
    e.collect();
    e.mpe = true;
    e.bendRange = 12;
    send(e, 0x91, 57, 100);
    const int before = run(e, 90).crossings;
    send(e, 0xE1, 127, 127);
    run(e, 2);
    const int after = run(e, 90).crossings;
    CHECK(after > before * 1.9 && after < before * 2.1);
    send(e, 0x81, 57, 0);
    run(e, 200);
    e.mpe = false;

    // MIDI Learn and saved controllers
    e.learnTarget = 74;
    send(e, 0xB0, 20, 127);
    CHECK(e.mapping(20) == 74 && e.cc(74) == 1.0f && e.cc(20) < 0);
    e.setCC(7, 0.0f);
    send(e, 0x90, 60, 100);
    run(e, 40);
    CHECK(run(e, 10).peak[0] < 0.001f);
    CHECK(e.load(0, "a.sfz").ok); // the value is applied to the new instrument
    send(e, 0x80, 60, 0);
    run(e, 200);
    send(e, 0x90, 62, 100);
    run(e, 40);
    CHECK(run(e, 10).peak[0] < 0.001f);

    e.setVoices(1000);
    CHECK(e.voices() == 256);
    CHECK(e.setScale(""));

    // ZIP import keeps folders and refuses to escape
    CHECK(sfzau::unzip("good.zip", "out") == 2);
    FILE* f = std::fopen("out/kit/samples/a.txt", "rb");
    CHECK(f);
    if (f) std::fclose(f);
    CHECK(sfzau::unzip("bad.zip", "out") == -1);
    CHECK(sfzau::unzip("a.sfz", "out") == -1);

    std::printf(failures ? "%d failures\n" : "All engine tests passed\n", failures);
    return failures != 0;
}
