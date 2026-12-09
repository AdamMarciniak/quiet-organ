# Quiet Organ

A native macOS pipe-organ sampler with a C++17 audio engine, AppKit UI, Core Audio and CoreMIDI. Built for simple everyday playing on older Intel Macs, with Apple Silicon support too.

This is a development prototype, not a complete Hauptwerk replacement. No organ recordings or third-party graphics are distributed in this repository.

## Download for Mac

**[Download Quiet Organ 0.2.13 for Mac (ZIP)](https://github.com/AdamMarciniak/quiet-organ/releases/download/v0.2.13/Quiet-Organ-0.2.13-20.zip)**

To update an existing copy, quit Quiet Organ and open the ZIP. Drag **Quiet Organ.app** into the folder containing your current copy, choose **Replace**, then reopen the app. For future releases, use **Settings → Check for Updates…**.

## Build and test

Requires macOS and Xcode Command Line Tools. No third-party runtime libraries are required.

```sh
bash scripts/build.sh
bash scripts/test.sh
python3 tests/lan_transfer_tests.py
open "build/Quiet Organ.app"
```

The build produces a universal Intel/Apple Silicon app targeting macOS 10.15 or newer on Intel. It is ad-hoc signed, not notarized. Python 3 is needed only for optional conversion/transfer tools, not to play an organ.

## Playing

- Click **MIDI Setup** beside **Settings** on the Mac console, plug in your MIDI keyboard, and click **Next**. Play the lowest and highest keys on Great, Swell and Pedals in turn. Move the expression pedal, then click **Done** to save and return to the organ. This hides the shortcut. You can run setup again from **Settings → Setup MIDI**.
- Learn an expression pedal, select an audio output, and adjust separate lower, upper and pedal volume levels.
- Large stop buttons, optional sample-set graphics, eight settings memories per organ and an organ picker.
- On Quiet Organ Remote, tap the organ name at the top left to choose from the connected Mac’s organ library. The current organ is checked. The tablet shows loading progress and switches to the new stops when the Mac is ready.
- On the Mac, **Settings → Organ & MIDI → Stop artwork** lets you choose plain buttons, the organ’s supplied artwork, or Glass Stops. A newly opened sample library uses Glass Stops by default unless supplied artwork is already selected. Lubin and Ermelo have English and Polish labels and individual instrument-family icons.
- On the tablet, **Settings → Stop theme** offers Classic, Illustrated (Cracow), Glass Stops, and Rocker Stops. Every theme uses the English or Polish stop names for the selected language. Rocker Stops puts ivory tablets in a walnut console and lights them amber when drawn. Tap a stop to switch it silently, or hold it to edit its voicing.
- **Swell to Great** adds the active Swell stops when you play the Great keyboard. **Great to Pedal** adds the active Great stops when you play the pedals. Both play at the same pitch as the key. Hold either coupler (or right-click it on the Mac) to set a separate volume for the stops it adds. An existing tablet’s **Swell to Pedal** button controls **Swell to Great** after the Mac update.
- Optional computer-keyboard testing: A S D F G H J K are white notes; W E T Y U are black notes.
- Expression at 0% mutes sound even when voices are active. Its level is visible and adjustable.
- Settings are saved atomically to `~/Library/Application Support/QuietOrgan/settings.json`, with a backup.

The audio host rebuilds device connections after sleep and falls back to built-in output when a preferred USB interface disappears. Real hardware sleep/wake testing is still required; this is not yet a verified unattended instrument.

In **Advanced…**, enable **Load stop samples on demand** to reduce memory use with imported organs. Quiet Organ loads your saved active stops when the organ opens, then loads any additional stop the first time you enable it or recall a registration that uses it. Other stops keep playing while the new samples load. Loaded samples stay cached until you switch organs or restart, so release tails can finish and reused stops respond immediately.

## Organ sound

Open **Advanced… → Organ sound…**. Each organ remembers its settings. Wind response starts at 35% and uses a shared pressure estimate per division. Tremulant depth starts at zero and applies pitch and amplitude modulation to the upper manual. Its rate ranges from 2 to 9 Hz. Enable upper swell shutters to route expression to upper-manual gain and brightness. The stop picker provides individual level and brightness adjustments in dB.

Note-length-aware releases start enabled. The player selects a recorded release by held duration when a pipe supplies alternate layers. For a pipe with one recorded release, short notes blend into a quieter tail. Reimporting the original Cracow package includes its alternate recordings. These layers share the stop’s on-demand loading policy and increase its decoded footprint.

## Measuring playback performance

Open **Performance…** on the Mac you want to test. Load the organ you expect to use, click **Reset measurement**, and play with your usual stops, MIDI equipment, and audio output. Leave the panel open while testing. Use **Focus organ** to play from the Mac keyboard with the panel still visible.

- **Memory** shows decoded sample size, the app’s memory footprint and its sampled peak, installed RAM, and system swap used. Compare swap before and during the session to see if it grows.
- **CPU and thermals** show app CPU (100% is one logical CPU), system CPU across all logical CPUs, and macOS thermal state.
- **Audio rendering** shows the actual buffer size and time budget, the peak fraction of that budget used by the sample engine, and a count of renders that exceeded it. A render near 100% leaves little time for the rest of the audio path. The count measures render time and does not measure device underruns.
- **Voices and engine counters** show current and peak polyphony, dropped input events, voice steals, and clipped audio frames since reset.

## Engine

Resident stereo PCM16 sample storage, bounded voice pools and event queues, allocation-free audio rendering, sample-rate conversion, sustain loops, release tails and crossfades, per-pipe tuning, smoothed expression and division volumes. Samples load off the audio thread; previous organs unload before replacements to bound peak RAM. The loader limits decoded sample memory to 8 GiB.

Forward WAV loops and duration-selected releases are supported. General Hauptwerk/GrandOrgue import, encrypted samples and full couplers remain unsupported. Recorded room reverb remains in the samples.

Tests cover routing, overlapping notes, both couplers and their independent levels, tuning, release termination, device selection, event overflow, concurrent producers, repeated configuration, WAV bounds and allocation-free rendering. Benchmarks printed by the test executable describe the machine running them; they do not certify performance on older Macs.

## Sample imports

Use your own licensed samples. The app loads a `version: 1` JSON manifest; see `src/manifest.mm` for validation and field names. Sample and image paths are relative to the manifest. `--validate-organ path/to/organ.json` validates a bank without starting audio.

Two narrowly scoped conversion tools are included:

- `scripts/import-stiehr.py EXTRACTED_ARCHIVE OUTPUT_FOLDER`: Jeux d'orgues 2 / Stiehr-Mockers, organ ID 801131. Preserves sample files, embedded release cues, images and the included personal-use license.
- `tools/cracow/`: Piotr Grabowski's Cracow / St. John Cantius package, organ ID 697. See its README for the conversion workflow. Imports manuals I and II plus pedals into 16-bit stereo; the third manual is intentionally excluded.

Recordings, graphics, original definitions and manuals remain the property of their creators. Obtain them from [Jeux d'orgues](https://jeuxdorgues.com/) or [Piotr Grabowski](https://piotrgrabowski.pl/) and follow their terms. The converters are not affiliated with those publishers or Hauptwerk.

## Local Wi-Fi transfer

Open **Settings → Console → Wi-Fi organ transfer…** on both Macs. On the Mac with the samples, click **Start sharing**. Keep its lid open. Quiet Organ lists playable libraries saved in its picker, in the adjacent `Organs` folder, or under `~/Music/Quiet Organ/Organs`.

On the receiving Mac, select the sharing Mac or type the address and port displayed on it. Enter its six-digit code and click **Connect**. Choose an organ and **Download and install**. When it finishes, select the organ in the normal picker. The app verifies each file and installs into your Music folder without switching the instrument you are playing. Retrying an interrupted download reuses completed files. Sharing is off at startup and stops when you quit or choose **Stop sharing**. Use this feature on a trusted local network.

For a browser download, you can also pack your private app/sample folder into a ZIP, then run:

```sh
python3 scripts/lan-transfer.py /path/to/Quiet-Organ-Transfer.zip --bind 192.168.1.10
```

Use your sending computer's actual LAN address. Open the printed URL on the other computer on the same Wi-Fi. Only the chosen ZIP is served, behind a randomly generated URL; byte-range requests allow resumed downloads. The server stops after two hours or Ctrl+C. Keep the sender awake during transfer. This is plain HTTP intended for a trusted private LAN, with no cloud upload or router configuration.


On the Mac, choose **Settings → Console → Language** and confirm **Reopen**. On the tablet, choose **Settings → Language**. Each device remembers its choice of **English** or **Polski**. You can set the tablet language while disconnected.

### Native Android tablet console

Install Quiet Organ Remote on Android 4.1 or later. Open both apps on the same trusted Wi-Fi network. Quiet Organ advertises its local service and the tablet discovers it automatically. Both apps share a built-in connection identifier. Each launch also tries the last working address. The Mac handles MIDI and audio. Tap stops to register them, hold a stop for voicing, or open Settings for the mix and registration recall. To disable the remote, use Quiet Organ → Tablet Remote on the Mac.

For USB, enable USB debugging on the tablet and approve the Mac once. With Tablet Remote enabled and both apps open, the Mac automatically connects over a USB data cable, including on Android 4.4.4. The Mac bundle includes Android platform-tools for this connection. When connected, the green light identifies the active route. A working USB connection takes over automatically, even during a Wi-Fi session. If USB disconnects, the tablet reconnects over available Wi-Fi.

For a dedicated Nexus console, press Home after installation, choose Quiet Organ Remote, and tap Always. On builds with a Home settings page, you can also choose it in Android Settings → Home. To wake straight into the console, set Android Settings → Security → Screen lock to None (confirm the current credential if prompted), then press Home before putting the tablet to sleep. Android resumes the last foreground app on wake. Choosing None lets anyone with physical access use the tablet.

## Mac app updates

Version 0.2.13 introduces a new update-signing key. If you have 0.2.12 or earlier, follow the [one-time Mac installation steps](#download-for-mac).

On the receiving Mac, install the updater-enabled app once in a writable folder beside the existing Organs folder. Open **Settings → Check for Updates…** to look for a release. This button starts the updater and checks the local publisher first, then GitHub when the local feed is unavailable. The player can accept or dismiss the offer. Installing relaunches the app through its normal save and restore path. Sample libraries and player settings live outside the app bundle.

From the checkout on the development Mac, sign in to GitHub CLI with release access to `AdamMarciniak/quiet-organ`. Pick a new version and an increasing integer build number. Build, sign, and publish in one command:

```sh
./scripts/publish-release.sh 0.2.1 8
```

The command builds the universal app locally, signs the update with the `local.quietorgan.player.v2` key in the login keychain, and uploads the ZIP and both feeds to GitHub as the latest release. Version 0.2.13 and later read `appcast-v2.xml`. The original `appcast.xml` still serves the signed 0.2.12 update for older installations. The script prints the local artifact directory and keeps the files if the upload fails.

To prepare signed files without publishing, run `bash scripts/prepare-release.sh 0.2.1 8 build/releases/0.2.1`.

* **Local network.** On the development Mac, run `python3 -m http.server 48179 --directory build/releases/0.2.1/lan` while the receiving Mac checks and installs. Both Macs must be on the same LAN. The embedded local publisher address is `Adams-MacBook-Pro-2.local`; the release generator reads that address from the built app.

### Paired Wi-Fi performance logging

On the receiving Mac, run `python3 scripts/install-performance-receiver.py receiver.qoperf` with Python 3 and OpenSSL 3 installed. It registers a per-user login service and writes a private pairing file. Transfer that file to the playing Mac, open **Performance… → Start Wi-Fi logging…**, and select it. The setting persists across launches. **Stop Wi-Fi logging** pauses recording and transfers. Select the same file to resume.

Quiet Organ takes a reading about once a second while running, including when the panel is closed. It saves batches of 30 readings off the audio thread, also saving a partial batch on normal quit. Pending batches survive restarts. The queue keeps the latest 2,880 batches (about 24 hours at the normal rate). The paired Mac must be awake and reachable by its Bonjour hostname on TCP 48180. The player uses HTTPS with the receiver's private certificate authority and an upload-only credential. Keep the pairing file with the two Macs.

The receiver commits readings to `~/Library/Application Support/QuietOrganReceiver/performance.sqlite3` before acknowledging them. It deduplicates retries. Use `python3 scripts/export-performance.py readings.csv` for a timestamped row per measurement. Render peak and over-budget counts apply to each sampling interval. Dropped events, voice steals and clipped frames are cumulative for the app process. The last-note latency is the latest available scheduled-output estimate in microseconds, with −1 for unavailable. Timing an over-budget render does not establish a device underrun. Logs contain performance measurements and organ IDs. Audio and played notes are excluded.
