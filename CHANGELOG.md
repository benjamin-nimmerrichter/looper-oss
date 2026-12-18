# Changelog

All notable changes to Looper OSS. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning: [Semantic Versioning](https://semver.org/spec/v2.0.0.html). The single
source of truth is the [`VERSION`](VERSION) file; `scripts/release.py` reads it.

## [0.4.3] — 2026-12-18

### Fixed

- Prevent metallic artifacts caused by missing samples in recordings and overdubs
  at variable speeds.
- Ignore recording commands with missing or invalid track targets so they
  cannot start a take on Track 1.
- Make Auto Rec follow the track's current input and gain.

## [0.4.2] — 2026-11-21

### Fixed

- **Metallic buzzing when recording with many tracks is gone.** Eliminated four
  compounding causes in the audio engine:
  - Moved buffer writing out of `\ld_track` into a dedicated **`\ld_rec`** synth
    spawned atomically via `Buffer:zero`'s completion message — idle tracks no
    longer run 4 unconditional `BufWr` + 4 write-back `BufRd` UGens every sample,
    cutting CPU and memory bandwidth under multi-track load.
  - Replaced the `commitGlow` / `w0` read-write race at the loop boundary with a
    sample-accurate wrap stop (`FreeSelf.kr`) in `\ld_rec` paired with a matching
    audio-rate unmute in `\ld_track` — zero simultaneous read/write overlap and
    zero overwritten downbeat.
  - Added 2–4 sample gap interpolation in `\ld_rec` so recording while BPM rises,
    track varispeed is `> 1`, or Ableton Link nudges the rate no longer skips
    buffer frames and leaves metallic zero-holes.
  - Fixed stereo VST multichannel expansion in `engine/vst.scd` and `\ld_track`
    that previously emitted two `Out.ar` UGens per track (+3 dB gain error and
    broken panning), fixed stereo reverb send and `\ld_rhythm` stereo output,
    cached `\ld_master`'s chain once on 2-channel devices, fixed negative modulo
    wrapping for positive `recordOffset`, fixed `~swapTracks` layer copying, and
    persisted all 4 VST insert slots in `~vstSaveState`.
- **Overdubbing and late punch-outs no longer erase the first kick or create a
  ghost extra layer.**
  - `\ld_rec` now writes **additively** (`(existing + sigR).clip2(0.999)`) with a
    duplicate-index guard, so wrapping past beat 1 and stopping recording late
    preserves what was already recorded instead of overwriting it with silence.
  - Added a pre-roll guard (`needPasses = 2`) when starting a first take in the
    final quarter of the loop so anticipating beat 1 no longer splits a take into
    a tiny stub layer plus a second buffer.
  - Pre-armed the `autoDub` handoff on the exact wrap sample (zero gap at the
    start of layer 2) and automatically drop silent automatic `autoDub` tails so
    punching out slightly late does not consume an extra empty layer slot.
  - The track pad now switches to **amber `OVERDUB`** when recording layers 2–4
    instead of staying red `RECORDING`.

### Changed

- **Redesigned the Track FX and Setup drawers** while keeping the main screen and
  track pads unchanged:
  - The **Track FX** drawer now has color-coded `T1`–`T5` track switcher pills in
    the header and **4 signal-flow tabs** (`Input & Out`, `Loop & Layers`,
    `Filter & FX`, `Plugins`) in a balanced 2-column layout with live toggle
    labels and zero clipped controls.
  - The **Setup** drawer now uses a structured 2-column card layout with distinct
    card headers, dropdown chevrons, wrapping descriptions, live `masterHp` /
    `masterLp` state readouts, side-by-side Master FX slot knobs that refresh
    their labels on type change, a per-track `MIDI Learn` scope switcher, an
    explicit target-track selector for WAV import, and an updated `505 Guide`.

## [0.4.1] — 2026-11-14

### Changed

- **Merge joins two tracks by moving layers, not by summing them.** Tap merge on
  the track that should go away (it lights up as *from*), then on the one it
  lands in (*into*). The old pass summed a whole loop in real time, which pushed
  two normal takes (0.446 + 0.736) to 1.742 — past full scale, so every pass of a
  merged loop clipped; it also left the source playing and cost a loop of
  latency. Different loop lengths are no longer a reason to sum either: the
  destination slot is zeroed and the content copied into it. With no free layer
  slot the merge refuses and says so instead of running a silent pass.
- **The metronome/beat display follows the transport, not a counter of its own**
  (see the clock fixes below). Count-in now defaults to off, so the transport
  button stops lighting itself and a take starts on the press — `CONFIG_VERSION`
  4 migrates an existing `clock.countInBars` once, keeping bpm, tracks, device
  and MIDI map.
- **The DJ filter's right half is a real high pass** (`BHiPass`) instead of "the
  low pass subtracted from the input", and both sides sweep exponentially, 20 Hz
  ↔ 20 kHz in the same number of turns.

### Fixed

- **The bar·beat readout no longer stalls on the last beat of the loop.** It used
  to go `4·4`, hold there, and come back at `1·2`: the loop boundary was treated
  as a boundary instead of as a beat, so the first beat of every pass was
  swallowed and `1·1` was never shown — at 95 bpm the readout sat on `4·4` for
  1.26 s, every loop, which reads as a frozen counter. The transport's own beat
  count is now fed to the readout on the boundary like on any other beat.
- **The loop boundary is counted by the transport, not guessed by the poll.** It
  used to be detected as "the polled position is near zero" — one dropped reply
  inside that window lost a wrap, and a lost wrap is a take that never closes and
  a readout that jumps over the loop point. `\ld_transport` keeps a
  `PulseCount.kr` of the wrap in the polled clock buffer next to the beat count,
  so a boundary cannot be missed. The clock is polled as two buffer frames
  (`/b_getn n 0 2`) and `/ldbeat` carries the loop-relative beat index instead of
  the beat within the bar: both sources hand over the same number, so nothing
  downstream keeps a counter that can drift.
- **A take is audible on the loop point, not 50–150 ms after it.** The wrap used
  to be detected from a 20 Hz poll, so the commit that restores the finished
  layer's gain arrived after the audio had already wrapped — every take was
  complete in its buffer and silently missing its first 50–150 ms on every pass.
  The clock poll runs at 60 Hz and the boundary comes from the transport.
- **No fade-in on a recording, and the gate opens fast enough not to shave it.**
  A 3 ms `LagUD` ramp sat on the way into a take and rounded off the first
  transient; the attack is 0.2 ms now, the 3 ms release is kept for the
  punch-out where it belongs.
- **The state renderer ran again.** `onState` was throwing on an assignment to a
  name that no longer existed, so everything after that line died silently: the
  tempo number, the bars, metro and count-in state, the bus knobs all froze at
  their first values.
- **The settings drawer no longer runs out of its card.** The filter's step
  cells, the loop's 1x/2x/4x row and the plugin slot buttons overflowed their
  cards (the 4x cell was clipped); they wrap now, including at 1024×600 with
  UI scale 1.5.
- **The AppImage picks an interpreter that can actually open the window.** AppRun
  took the first `python3` that matched the version test; a conda python has no
  `gi`, so the packaged app quietly fell back to a browser window that might not
  exist. It asks for `gi` first now and only then settles for headless.

## [0.4.0] — 2026-11-10

### Added

- **Performance FX on the master (#7).** A bipolar **DJ filter** knob on the main
  screen — centre is a hard bypass, left sweeps a low pass down, right a high pass
  up, with resonance — and **two master FX slots** (filter, delay, drive,
  tremolo) with live knobs, saved in the config. Both sit before the limiter, so
  a resonant sweep is caught rather than clipping. The filter is `MoogFF`, not the
  `BLowPass` biquads: those recompute coefficients on every change (a sweep
  changes them every block) and glitch near 0 Hz, both of which their own
  documentation warns about. The `Knob` primitive gained a centre detent and a
  double-tap reset, because a performance control you cannot reset mid-song is a
  trap. Verified at the master meter: bypass 0.0205 → low pass 0.0001, high pass
  0.0122, back to 0.0205; a filter slot at the bottom of its range reads 0.0000
  against its bypass.
- **Ableton Link (#4).** The looper can follow tempo and bar phase from Link
  peers on the local network — Link ships inside SuperCollider 3.14, so this adds
  no dependency. Off is the internal clock; on with no peer keeps our own tempo
  and says so. Link is used as a *reference*, not as the transport (the grid is a
  server-side `Phasor`), and the phase is corrected by nudging the rate rather
  than jumping the play head, so a correction cannot click. Verified against a
  real second SuperCollider peer: 120 → 140 bpm followed within a second, no peer
  120 → 120, and off restores the configured tempo.
- **MERGE LAYERS and MERGE TRACKS by selection (#6).** The four layers of a track
  can be joined into one (`merge` on the track, tap to arm — it is destructive),
  and `svc mergeTracks dst src…` joins only the tracks you name instead of every
  track into one. Both reuse the existing bounce sum, so the audio path is the one
  that was already verified; the sources are freed afterwards and a merge of fewer
  than two layers is refused rather than silently doing nothing. A MIDI pedal can
  reach the layer merge as `t{i}.merge`.
- **The rest of the #3 parity subset, small gaps first.** *Auto Rec* was dead
  code: the detector synth had an `arm` argument that nothing ever set, so the
  feature looked implemented and never armed — it now has a set path, a toggle in
  the fx drawer and a pedal target, and it listens to the same source the
  recorder does. *Per-layer mute* (L1–L4 in the fx drawer), *one-shot playback*,
  *track copy* and *track swap* (`svc copyTrack` / `svc swapTracks`), and a
  *rhythm cue send* so the drums can be monitored without being in the mix.
  A *phrase browser* in setup → session lists every slot on disk (tap one to
  load), and `svc inputEq ch hp lp` gives each input channel its own high
  pass/low pass on its input strip, before any track.

### Fixed

- **The layer model no longer loses sound (#5).** Four ways it could, all fixed:
  REPLACE mode committed a take that recorded nothing and so muted the whole
  track (the reported "sounds get deleted when a silent part overdubs" — such a
  take is now dropped and the muted layers come back); `undo` to zero layers left
  the track "playing", so the next pad tap stopped it instead of recording;
  `redo` could promote a layer while a take was still being written into it, and
  could restore a gain for a buffer a new recording had already zeroed; and dub
  decay walked every track, fading loops nothing was dubbing over. The undo stack
  is now a property of the buffers: recording clears it, redo refuses while a
  take is open, dub decay is per track and skips the recording layer. REPLACE
  also shows a badge on every track header, because a mode that can silence a
  track should not be a drawer-only secret.
- **A resume is only reported fixed when the engine is actually back (#1).** The
  suspend watchdog restarted the engine and said so, but nothing checked the
  result: the process can be alive, the meters moving and no sound coming out.
  The launcher now waits for the engine's own `engine ready` line — from a byte
  offset taken before the restart, so an old line cannot satisfy it — and logs
  how long it took, or that it never arrived. The bridge reports which endpoint
  the engine is really feeding and warns when it is not the one asked for, or
  when nothing feeds an output at all. A named device that will not open is
  cleared once and retried: the engine re-reads the config and tries again.
  Measured here: `could not open the audio device` → `retrying the audio device,
  asking for default` → `engine ready (5 tracks, device default)`.
- **`&&` guards in the engine did nothing, and two threads died for it.** `a && b`
  evaluates `b` in sclang even when `a` is false, so
  `x.notNil && (Main.elapsedTime - x)` subtracted from nil: the clock-poll routine
  threw on its first tick and stopped, and a double tap on a MIDI pedal threw in
  the note-off handler. Both now use the lazy form (`&& { … }`) or nested `if`s,
  and the engine log has no `ERROR` line at boot.
- **The bar ruler is painted above the playhead again, not behind it.** The beat
  and bar marks are children of the playhead bar, and among positioned siblings
  with `z-index: auto` the later one wins — so the accent fill covered every mark
  it had passed. The ruler was legible only *ahead* of the playhead, which is the
  half you cannot read, and erased behind it, which is the half that tells you
  where you are. Both layers now state their order explicitly. Measured in WebKit
  at 50 % fill: before, 0 of the first seven beat marks were visible inside the
  filled part; after, 7 of 7. `scripts/uicheck.mjs` compares the two computed
  `z-index` values, so it cannot come back quietly.
- **A config carried over from an older version is now completed, not just
  copied.** `stage()` has kept `ui/config.json` across updates since 0.2.0 --
  which is what a musician wants — their bpm, interface and MIDI map — but a
  file written by 0.1.0 predates the rhythm section, the VST banks and
  `loop.overdubMode`. Every reader had to be defensive or the engine booted
  against a missing key, and only the machines that had been running the
  longest could hit it. `migrate_config` now fills any key the installed
  build expects from its own shipped defaults; values the user owns always
  win.
- **A half-written `ui/config.json` no longer refuses to start.** The bridge
  copies the file to `config.json.bak` before every write, so the launcher
  falls back to that copy and says so, instead of stopping at the only
  failure a musician cannot debug.

## [0.3.0] — 2026-11-08

**Windows 10 is supported.** Verified on a real machine, not only in Wine: the
packaged installer runs the looper with its bundled SuperCollider, opens the
device, records and plays, and the metronome keeps time. The path there found
about a dozen defects that Wine could not show -- see below.

### Fixed on real Windows

- **Module scripts were served as `text/plain`**, so the browser refused to run
  `app.js` and the page never opened its socket. `mimetypes` reads the Windows
  registry, where `.js` is often `text/plain`; the UI files now have a fixed
  table of content types.
- **The install path had a space.** SuperCollider assembles the server command as
  a plain string, so `Programs\Looper OSS` split at the space and `scsynth` never
  started ("'C:\...\Programs\Looper' is not recognized"). The installer now
  targets `Programs\LooperOSS`.
- **PipeWire buffer settings were forced onto Windows.** MME reported a 64-frame
  driver block while the config asked for 256; the server underran, the audio
  granulated and the transport -- which advances per *sample* -- stretched in wall
  time. Windows now keeps SC's own block size and leaves the buffer to the driver.
- **SuperCollider was bundled beside the exe, not in `_internal/`**, so the staged
  copy never had it and the app reported "Missing: sc" with an empty engine log.
- **The single-instance guard checked the wrong port** (8181) after the UI moved to
  the bridge (8182), so a second launch started a second engine and lost the audio
  device to the first.
- **Readiness was pushed as an event**, so a window that opened late waited for
  ever on the boot screen; the bridge now replays it to every new client.
- **A browser process was treated as the window.** Edge/Chrome hand the URL to a
  running instance and exit at once, which the app read as "the user closed the
  window" -- it shut down a fraction of a second after opening, and the fallback
  chain opened more windows on the way out.
- **The page and its socket are on one origin.** Chromium 142+/Edge 143+ ask
  permission before a page may reach a local destination; a socket on a second
  port was silently blocked.
- **Driver choices now follow the platform** (WASAPI/ASIO/MME on Windows,
  jack/alsa elsewhere) and are sent by the bridge instead of inferred by the UI.
- The clock is **polled one request at a time** (queued `/b_getn` replies starved
  sclang), and the UI-disconnect grace is 15 s so a browser repaint cannot restart
  the engine.


Windows support and the release tooling. Nothing here is released yet; the tag
comes after the build has run on a real Windows 10 machine.

### Added

- **`scripts/build.py`** — one command builds everything: the Linux AppImage and
  source archives, and the whole Windows pipeline through Wine (PyInstaller
  onedir, an `.ico` from the SVG, the portable zip, the Inno Setup installer with
  the version passed in). Signing is wired but off: set `LOOPER_OSS_SIGNTOOL`,
  `LOOPER_OSS_PFX` and `LOOPER_OSS_PFX_PASS` and the artefacts are signed.
- **`scripts/wincheck.py`** — a functional pass for slow platforms. The smoke
  suite assumes native timings and fails on Wine while the features work; this
  asks the functional questions with generous timeouts (12/12 under Wine).
- **`scripts/seamprobe.py`** — measures the loop seam from an exported WAV:
  5-15 kHz band energy per 100 ms window against the take, with `--repeat` for a
  median. Fixed three ways before it was believed (see below).

### Fixed

- **The engine can start on Windows.** `Server.program` is set from the
  SuperCollider install directory (scsynth is not on `PATH`, and SC boots the
  server by bare name), and the compiled-SynthDef cache directory is created —
  it does not exist on a fresh install.
- **MIDI can no longer stop the engine.** `MIDIIn.connectAll` throws when
  PortMidi cannot open an input (no interface attached, or Wine), and the
  primitive unwound the whole boot routine: the app was silent for a MIDI
  reason. The connect now runs in its own thread behind `protect`.
- **The clock is polled, not pushed.** Where the server's `SendReply` never
  reaches sclang (nothing arrives but `/b_setn` and `/status.reply`), the
  playhead froze and takes never closed. The transport writes its beat into a
  buffer and sclang polls it at 25 Hz, the mechanism the meters already use.
  Replies still win when they work, and the choice is sticky.
- **The mixdown export had a third cause of silence.** `Buffer.alloc` is
  asynchronous and the capture synth was created in the same message, so
  `BufDur.kr` read 0, `Done` fired on the first block and the file was written
  with ~100 ms of audio. It now allocates, waits, then starts.
- **JSON is written with LF**, not the platform newline: a Windows run was
  rewriting `ui/config.json` with CRLF.
- **Device selection reports what was opened.** Without `pw-dump` (Windows) the
  bridge reads the engine's boot log for `In:`/`Out:` and offers that in the
  picker, instead of showing an empty list.
- **The installer targets `%LOCALAPPDATA%\Programs\Looper OSS`**, not the
  per-version staging directory that also holds `sessions/` — an uninstall could
  have taken the music with it.
- **`scripts/sweep.py` kills stale `app.main` and packaged `LooperOSS.exe`
  processes.** It only ever swept sclang/scsynth/bridge, so forgotten runs kept
  holding :8181 and made the next run look broken.

## [0.2.0] — 2026-11-08

The RC-505mkII round (issue #3) plus the tooling that keeps the docs honest.

- **D1** per-track varispeed 0.25–4× (`speed`, grid-locked at 1)
- **D2** Mark Back, replace-overdub, Bounce In
- **D3** four VST insert slots, four recallable banks, an eight-step sequencer
  on the low pass, toggle or momentary per slot
- **D4** per-track input compressor, a mixer strip per input channel (gain +
  HP/LP on a shared bus), three stereo output buses with per-track routing that
  fold down to the device, cue send, a level per bus
- **D5** a synthesised drum engine: 16 kits, 200 patterns, no samples
- **D6** MIDI note gestures (press / hold / double), learned by performing them
- **D7** 99 memories, one-file backup/restore, WAV import
- **D8** audited rather than rebuilt — per-track playback settings, stems and
  the master mixdown already existed
- `scripts/shots.py` regenerates the documentation screenshots through WebKit's
  own snapshot: no browser, no interaction, starts and stops the stack itself

### Fixed

- **The mixdown export wrote silence, and always had.** Audio buses are cleared
  at the start of every block, so a synth in an earlier group reading a bus
  written by a later one sees zeros for ever; `\ld_capture` ran in `~grpClock`
  while the master writes in `~grpMaster`. It now runs there, after the master.
  The suite had only ever asserted that the file existed.
- **The layer being recorded is no longer played back.** The write head is
  derived from the read head, so during a take the play path read the very
  sample being written — a one-sample mismatch, audible as HF distortion at the
  seam. The recording layer stays silent until it joins the loop on commit.
- The playhead is a **ruler**: beat marks faint, bar marks stronger, driven from
  `bars` / `beatsPerBar` instead of just a line travelling across the grid.
- `stage()` no longer wipes `ui/config.json`; a version bump keeps the music.

### Known issues

- **A short metallic buzz at the auto-dub hand-off** (around 10 kHz, ~100 ms).
  The recording layer no longer plays back while it records, which removes the
  most likely cause; if it persists it is scheduled for 0.3.0.
- **The first take can lose its opening ~100 ms** when it rolls straight into an
  overdub, which eats a drum downbeat. Same neighbourhood, same milestone.
- Windows: the packaging recipes ship, but nothing has been built, installed or
  run on Windows. Support is claimed in 0.3.0, not here.

### Added

- **The application.** `app/main.py` + `app/window.py`: one process that owns the
  UI server, the OSC bridge, the SuperCollider engine and the window. Second
  launch raises the running window; closing it stops everything and releases the
  audio device; SIGTERM follows the same cleanup path, so no orphaned `scsynth`.
- **Linux AppImage**, plus PyInstaller and Inno Setup recipes for a Windows
  portable build and installer (`packaging/windows/`). Those recipes have **never
  been built, installed or run on Windows** — there was no Windows host — so
  Windows support is not claimed here; it is the 0.3.0 milestone.
- `install.sh` for source check-outs: prompts for the right package command when
  sclang is missing instead of failing with an import error.
- `docs/img/` — real screenshots of the main screen, the fx drawer and all seven
  setup tabs.
- **CLEAR ALL** in the transport bar: tap once to arm (`sure?`), tap again to
  wipe every track — layers, undo stacks and playback — and drop the autosave
  with it, so a reset cannot reappear on the next start. `act clearAll`.
- `--deps` and `--install-deps`. The AppImage carries all of Python, but
  SuperCollider, `sc3-plugins`, GTK 3/WebKit2GTK and PyGObject remain the
  operating system's. Instead of making anyone collect package names, the app
  reports exactly what is missing and installs the lot for your distribution
  (pacman / apt / dnf / zypper) behind a single polkit prompt. `install.sh` uses
  the same code.
- **Position in bars and beats.** The transport shows `bar·beat` (`3·2`), eased
  along the same position as the blue playhead so the two cannot disagree, and
  only touching the DOM when the beat changes. Derived from `phase`, `bars` and
  `beatsPerBar` — no protocol change.
- **Every input channel is a record source.** `~inputChannels` builds the list
  from `audio.in` at SynthDef compile time: `0` is the stereo sum, `1..n` are the
  mono channels, `n+1` the internal test bus. A 2-in interface offers
  `stereo / L / R`, so a mic and a guitar are two tracks from one box; an 8-in
  interface offers eight. The track header shows `IN L` / `IN R` / `IN ST`, so the
  choice is visible without opening the FX drawer.
- `scripts/shots.py` — regenerates every documentation screenshot without
  Playwright, by driving the cached Chromium over the DevTools protocol with the
  `websockets` client the bridge already has.

### Next

- **Windows support is the 0.3.0 milestone.** 0.2.0 contains the PyInstaller and
  Inno Setup *files* and the `driver = asio` branch, and nothing else: no Windows
  build has been produced, installed or run, so Windows is not a supported
  platform and no Windows artefact is published. The build pipeline exists so
  0.3.0 has somewhere to start: `.github/workflows/windows-experimental.yml`
  produces `-experimental` artefacts on demand and attaches them to an existing
  release without ever creating one. 0.3.0 is
  WASAPI/ASIO device handling, the engine's Windows paths, a verified installer,
  and the same test evidence the Linux build has.

### Changed — docs

- README gained an **About** section, first person and short: why it exists (a
  hardware looper costs too much just to find out whether you like looping), how
  it was made (vibecoded, with the audio side measured rather than guessed), what
  it is not, and the Beardyman/Beardytron reference.

- README now states plainly what was only implicit before: the track count is
  **parametric (1–16)** rather than a fixed layout, audio in/out are likewise
  1–16 channels, and the UI is built for touch (48 px floor, pointer events,
  long-press guards, `--kiosk` for a bare panel), on any screen from 1024×600
  to 4K.
- README documents **every setting** in plain language — what it does, when to
  touch it, and a sane starting value — once per setup tab.

### Fixed

- **Settings numbers no longer scatter across four columns.** The readout sat at
  `labelWidth + gap` because `.ctl` grew from wherever the label ended and its
  content was left-aligned; rows carrying a hint were shifted again by the
  hint's width. The control now hugs the right edge of a growing cell and the
  hint lives under the label, so every readout in a card shares one x position
  (verified across all seven tabs at 1280×800, 1024×600, 800×1280, 1920×1080).
- The `input monitor` readout said `off (loop only)`, which is wider than the
  readout column and pushed that one row out of line; the explanation moved to
  the hint and the value is `off`.
- The RC-505 tab reused the numeric readout class for whole sentences; it is now
  a two-column reference table.

### Fixed — first take now carries into overdub

- **A take no longer stops recording at the bar.** The RC-505 behaviour was
  already in the state machine (`/ldwrap`: commit the first layer, then
  `~startRec` the next one), but the shipped `ui/config.json` said
  `"autoDub": 0`, which sent the track to playback at the loop boundary instead
  of continuing to record. The engine's own fallback was `(? 1)` -- on when
  unspecified -- so the config was contradicting both the engine and
  `docs/CONTROLS.md`, which documents the default as on. Default is now 1: tap to
  start a take, it closes at the bar and keeps recording as an overdub until you
  tap again. The end-to-end suite follows the same behaviour: `press` starts a
  take, the bar closes it into an overdub (state stays *recording*), and `press`
  again commits it to playback; the old `state == 2` assertion was checking the
  bug. 36/36.

### Fixed — an update no longer resets the app

- **Installing a new build wiped every setting.** `stage()` copies the payload
  into `~/.local/share/looper-oss/app/<version>/` and preserved `sessions/` but
  not `ui/config.json` — so bpm, track count, audio device, MIDI map and every
  loop setting went back to the shipped defaults on each update. The config is
  now carried across, together with `sessions/`. Because keeping a *wrong*
  shipped default forever is the other half of that promise, old configs are
  migrated by version: a config older than 3 gets `loop.autoDub = 1` (0.1.0
  shipped it off, which stopped a take at the bar) and is bumped to 3. Your own
  values are untouched. Covered by `update keeps settings and music`.

### Fixed — audio after sleep (issue #1)

- **Coming back from suspend left the app silent.** `scsynth` survives a sleep
  but the audio device does not: PipeWire tears the node down and rebuilds it,
  and the running server keeps its dead connection, so every meter moves and no
  sound comes out. The process never exits, so the exit-code watchdog never
  fired. The launcher now watches the one signal a resume gives for free —
  `CLOCK_MONOTONIC` stops during suspend while `CLOCK_REALTIME` keeps running,
  so the difference between the two clocks *is* the sleep duration. On more than
  5 s it restarts the engine (after giving PipeWire 4 s to rebuild the graph).
  `logs/app.log` records `resume detected (…s asleep)`. No D-Bus client, no new
  dependency; Windows' QPC behaves the same way. The session is restored from
  autosave **stopped**, so nothing blasts when the lid opens.

### Fixed — AppImage window

- **The packaged app opened no window at all.** `AppRun` pointed `PYTHONPATH` at
the bundled libraries only, so the bundled CPython could not import the host's
PyGObject: `import gi` failed, `_native()` returned False, and the launcher fell
through to a browser without saying so. The AppImage now prefers the host
`python3` (which has gi) and keeps the bundled interpreter as a fallback, adding
any host site-packages that actually contain gi. `open_window()` also logs the
path it chose, so a silent fallback can never happen again.

### Changed — settings readouts

- **The numbers in setup were small, and sat in the top corner of the −/+ group.**
  The readout is a plain `div` between two 48 px buttons: with no rule of its
  own it stretched to the full row height and its text stayed on the top edge,
  right-aligned. It is now its own centred cell on the same plate as the
  buttons, at 1.35 rem and 600 weight instead of 0.85 rem — the value reads as
  the thing you are changing, not a stray label.

### Fixed — text that turned to garbage without a GPU

- Two full-screen layers were enough to make **every label render as the wrong
  glyphs** when Chromium rasterises in software (remote sessions, VMs,
  `--disable-gpu`): the invisible `.boot` overlay (`opacity: 0`, `inset: 0`) and
  the drawers (`position: fixed` + `backdrop-filter: blur(6px)` + a slide
  transform). The overlay is now `visibility: hidden` when done, and the drawer
  is opaque with no blur — 0.97 alpha bought a barely-visible effect and cost a
  composited layer over the whole app. Legible beats blurry.

### Fixed — a source check-out never opened its window

- A virtualenv is created with `include-system-site-packages = false`, so
  `python3 looper_oss.py` could not import the distro's PyGObject and silently
  fell back to a browser tab even with `python3-gi` installed. `_native()` now
  puts the distribution's site-packages back on `sys.path`, `install.sh` creates
  the venv with `--system-site-packages`, and `--deps` agrees with the window
  instead of reporting a false miss.

### Removed

- `run.sh` and `run.ps1`. There is no shell launcher to remember: the app is the
  entry point, and `install.sh` replaces `--setup`.

## [0.1.0] — 2025-11-06

First release. A working touchscreen loop station: record, overdub, undo, save.

### Added — audio engine (`engine/looper.scd`)

- Per-track looper: record → auto-close at the bar → overdub on top → undo/redo
  from a layer stack (up to `maxLayers`, default 4).
- One global `Phasor` clock; every track derives its own phase, so layers cannot
  drift and a track can run at half or a quarter of the master loop length.
- `contentLen` frozen per track at first record, which makes a tempo change a
  free varispeed re-pitch instead of a re-record.
- Configurable seam crossfade (0.1–50 ms, default 2 ms) and `~lerpRead`, which
  reads modulo `contentLen` so a fractional position near the loop end cannot
  interpolate against a zero past the buffer.
- Per-track input trim, smoothed noise gate, HP/LP filter (`BLowPass`/`BHiPass`),
  tempo-synced delay (`CombN`, 0.05–8 s), shared `FreeVerb2` reverb bus with
  per-track send, reverse playback, fade in/out, overdub decay ("dub mode").
- Master bus: `Compander` limiter + `clip2(0.98)`.
- Metering through 64-frame buffers written with `BufWr.kr` and polled by sclang
  at 10 Hz — deliberately *not* `SendReply` inside the big SynthDefs.
- Boot watchdog: retries the server twice, then reports
  `could not open the audio device` to the UI instead of throwing on every
  command; handlers are no-ops until `~tracks` exists.
- Clean shutdown: `s.quit` → wait → exit 42, so `run.sh` can restart the engine
  after an audio-device change without the new `scsynth` failing to open audio.

### Added — sessions

- Save/load a slot to `sessions/slotN/`: one WAV per layer, `session.json` with
  the whole UI state, `vst.txt` + `vst_*.bin` for plugin state.
- Autosave whenever the layer structure changes and nothing is recording; a cold
  start recovers it, restored **stopped** so opening the app never plays.
- Export: 30 s of the master bus to `sessions/exports/`.

### Added — bridge (`bridge/bridge.py`)

- OSC ⇄ WebSocket JSON, the only place that knows the positional `/ldstate`
  layout (`GLOBAL_FIELDS` 23 + `TRACK_FIELDS` 24).
- Settings write-back to `ui/config.json` plus regeneration of
  `engine/_config.scd`; audio-device enumeration; `/b_getn` fan-in for meters.
- Generic per-track setter: `/ld/set "t2.hp" 300` → `synth.set(\hp, 300)`, so a
  new knob needs no new OSC path.

### Added — UI (`ui/`)

- Touch UI with no build step and no framework: track pads, FX drawer, setup
  drawer, tap tempo, count-in, keypad, boot screen, bar playhead.
- Every dimension in `rem` off `calc(clamp(9px, min(1.62vh, 1.05vw), 26px) * --scale)`,
  so 1024×600 → 4K works in portrait or landscape; scale slider 0.75–1.75.
- 48 px (`--tap`) floor on interactive targets with an audit overlay (`d`) that
  outlines and counts offenders.
- Long-press (0.8 s) guard on clear; websocket reconnect without a reload.
- Keyboard: `1`–`8`, `u`, `s`, `space`, `esc`, `d`.

### Added — packaging

- **A desktop application, not a script.** `app/main.py` owns the static UI
  server, the bridge thread, the engine process and the window; `app/window.py`
  opens it with GTK+WebKit2, falls back to an Edge/Chromium `--app` window, then
  to the default browser. Closing the window stops the engine and releases the
  audio device; a second launch raises the running window instead of fighting
  over ports.
- **Linux: AppImage** (`packaging/linux/build-appimage.sh`) carrying its own
  CPython, stdlib and the two pinned packages — 12 MB, no install step.
- **Windows: portable build + installer** (`packaging/windows/`), PyInstaller for
  the executable and Inno Setup for a per-user install with no admin prompt.
- `requirements.txt` with exact pins (`websockets==17.4`, `python-osc==1.10.2`);
  `install.sh` installs from it, checks Python ≥ 3.9 and sclang, and refuses to
  fake an engine.
- `scripts/release.py` builds `dist/looper-oss-<version>.tar.gz` and `.zip` plus
  `SHA256SUMS`, excluding `sessions/`, `logs/`, `.venv/` and caches.
- `docs/LICENSING.md` (third-party audit) and `ACKNOWLEDGEMENTS.md`.
- Tests: `scripts/smoke.py` (drives the real protocol), `scripts/uicheck.mjs`
  (Playwright: layout fit, 48 px floor, engine round-trip), `scripts/wavcheck.py`
  (offline seam/step analysis of exported takes), `scripts/sweep.py`.

### Known limitations

- Loop length comes from **bars + BPM**, never from the first take (no AUTO mode).
- 4 layers per track instead of the RC-505's single loop + Mark Back.
- No time-stretch: a tempo change re-pitches.
- No Windows build is shipped or claimed: `packaging/windows/` holds the
  recipe, and it has never been built, installed or run on Windows.
- VST inserts need the `VSTPlugin` extension; without it the slots are absent.

[0.4.3]: https://github.com/benjamin-nimmerrichter/looper-oss/compare/v0.4.2...v0.4.3
[0.2.0]: https://github.com/benjamin-nimmerrichter/looper-oss/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/benjamin-nimmerrichter/looper-oss/releases/tag/v0.1.0
