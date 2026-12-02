# Quiet Organ

A native macOS pipe-organ sampler with a C++17 audio engine, AppKit UI, Core Audio and CoreMIDI. Built for simple everyday playing on older Intel Macs, with Apple Silicon support too.

This is a development prototype, not a complete Hauptwerk replacement. No organ recordings or third-party graphics are distributed in this repository.

## Build and test

Requires macOS and Xcode Command Line Tools. No third-party runtime libraries are required.

```sh
bash scripts/build.sh
bash scripts/test.sh
python3 tests/lan_transfer_tests.py
open "build/Quiet Organ.app"
```

The build produces a universal Intel/Apple Silicon app targeting macOS 12 or newer. It is ad-hoc signed, not notarized. Python 3 is needed only for optional conversion/transfer tools, not to play an organ.

## Playing

- Learn each USB MIDI keyboard/pedalboard by pressing its lowest and highest notes.
- Learn an expression pedal, select an audio output, and adjust separate lower, upper and pedal volume levels.
- Large stop buttons, optional sample-set graphics, eight saved stop registrations per organ and an organ picker.
- Pedal buttons prefixed **Lower:** independently play lower-manual sounds from the pedalboard. These share sample storage and use the pedal volume.
- Optional computer-keyboard testing: A S D F G H J K are white notes; W E T Y U are black notes.
- Expression at 0% mutes sound even when voices are active. Its level is visible and adjustable.
- Settings are saved atomically to `~/Library/Application Support/QuietOrgan/settings.json`, with a backup.

The audio host rebuilds device connections after sleep and falls back to built-in output when a preferred USB interface disappears. Real hardware sleep/wake testing is still required; this is not yet a verified unattended instrument.

## Engine

Resident stereo PCM16 sample storage, bounded voice pools and event queues, allocation-free audio rendering, sample-rate conversion, sustain loops, release tails and crossfades, per-pipe tuning, smoothed expression and division volumes. Samples load off the audio thread; previous organs unload before replacements to bound peak RAM. The loader limits decoded sample memory to 8 GiB.

Forward WAV loops and one release per pipe are supported. General Hauptwerk/GrandOrgue import, encrypted samples, wind simulation, tremulants, acoustic swell filters, full couplers and alternate short-note release selection are not implemented. Recorded room reverb remains in the samples.

Tests cover routing, overlapping notes, borrowing lower stops on pedals, tuning, release termination, independent levels, device selection, event overflow, concurrent producers, repeated configuration, WAV bounds and allocation-free rendering. Benchmarks printed by the test executable describe the machine running them; they do not certify performance on older Macs.

## Sample imports

Use your own licensed samples. The app loads a `version: 1` JSON manifest; see `src/manifest.mm` for validation and field names. Sample and image paths are relative to the manifest. `--validate-organ path/to/organ.json` validates a bank without starting audio.

Two narrowly scoped conversion tools are included:

- `scripts/import-stiehr.py EXTRACTED_ARCHIVE OUTPUT_FOLDER`: Jeux d'orgues 2 / Stiehr-Mockers, organ ID 801131. Preserves sample files, embedded release cues, images and the included personal-use license.
- `tools/cracow/`: Piotr Grabowski's Cracow / St. John Cantius package, organ ID 697. See its README for the conversion workflow. Imports manuals I and II plus pedals into 16-bit stereo; the third manual is intentionally excluded.

Recordings, graphics, original definitions and manuals remain the property of their creators. Obtain them from [Jeux d'orgues](https://jeuxdorgues.com/) or [Piotr Grabowski](https://piotrgrabowski.pl/) and follow their terms. The converters are not affiliated with those publishers or Hauptwerk.

## Local Wi-Fi transfer

Pack your private app/sample folder into a ZIP, then run:

```sh
python3 scripts/lan-transfer.py /path/to/Quiet-Organ-Transfer.zip --bind 192.168.1.10
```

Use your sending computer's actual LAN address. Open the printed URL on the other computer on the same Wi-Fi. Only the chosen ZIP is served, behind a randomly generated URL; byte-range requests allow resumed downloads. The server stops after two hours or Ctrl+C. Keep the sender awake during transfer. This is plain HTTP intended for a trusted private LAN, with no cloud upload or router configuration.
