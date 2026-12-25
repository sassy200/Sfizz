# Sfizz

An AUv3 SFZ player for iOS (16 or later), built on [sfizz](https://github.com/sfztools/sfizz)
with disk streaming added. Open an AUv3 host and add "Sfizz Player".

## Features
- Streams WAV and FLAC from disk, including looped samples
- Four layers or key splits, with transpose, level, pan and four stereo outputs
- Switching instruments lets held notes ring out
- Setlist, recalled by touch or MIDI program change
- MPE (per-note pitch bend and pressure; timbre, CC 74, is shared by all notes)
- MIDI CC 0 to 127 as automatable parameters, with MIDI Learn
- Scala tuning, host tempo sync, up to 256 voices
- Import files, a ZIP or a whole folder

## Build
`cd SfzAU && TEAM_ID=XXXXXXXXXX ./build.sh`, or push and download the unsigned IPA from
GitHub Actions. Engine tests: `tests/run.sh` (after sfizz is fetched and patched).

Samples used by counted regions (`count=`) and reversed samples load into RAM.
