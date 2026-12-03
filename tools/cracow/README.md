# Cracow converter

Scoped to Piotr Grabowski's Cracow, St. John Cantius v1.03 package (organ ID 697). The original RAR is required and is not included. This workflow imports 28 original stops: manuals I and II plus pedals, with duration-selected recorded releases per pipe. The player adds independent pedal copies of the lower-manual stops at load time.

Requirements: Python 3, C++17 compiler and a 7-Zip command-line executable (`7zz`). Run from the repository root. Replace `ARCHIVE` and `7zz` with your local paths. Working/output directories must have sufficient free space (about 4 GB for converted samples).

```sh
mkdir -p work/cracow-metadata work/cracow
7zz l -slt "$ARCHIVE" > work/cracow-list.txt
7zz x -y -owork/cracow-metadata "$ARCHIVE" 'OrganDefinitions/*'
python3 tools/cracow/prepare-cracow.py \
  --xml 'work/cracow-metadata/OrganDefinitions/Cracov, St John Cantius.Organ_Hauptwerk_xml' \
  --listing work/cracow-list.txt --work work/cracow
clang++ -std=c++17 -O3 tools/cracow/pcm-import.cpp -o work/pcm-import
set -o pipefail
7zz x -so -bsp0 -bso0 "$ARCHIVE" @work/cracow/cracow-selected.txt \
  | work/pcm-import work/cracow/cracow-stream-list.tsv Organs/Cracow
python3 tools/cracow/finalize-cracow.py --work work/cracow --output Organs/Cracow
'build/Quiet Organ.app/Contents/MacOS/QuietOrgan' --validate-organ Organs/Cracow/organ.json
```

The stream converter reads selected files in archive-list order. It validates PCM WAV framing, converts 24-bit samples to 16-bit without resampling, normalizes sustain-loop repeat flags and applies a 5 ms loop crossfade. Finalization reads source pitch metadata and creates playback tuning ratios and 100 ms release transitions. The source archive is never modified. The conversion is deliberately specific to this package, not an arbitrary-archive unpacker.

The output includes the publisher's original manual and original stop graphics. Keep those private according to your sample license. Wind model, alternate short/medium releases, tremulants, mechanical noises, couplers and acoustic swell filtering are not reproduced.
