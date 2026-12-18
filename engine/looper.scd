// =============================================================================
//  Looper OSS engine  --  glue only, no DSP written by hand.
//
//  Per track:
//    SoundIn -> gain -> gate -> highpass -> lowpass -> soft clip ------+
//        (input FX, before the write head)                             |
//                                                                      v
//    +--> layers (BufRd x maxLayers, seam fade, reverse) ----+      BufWr (record)
//    |                                                       |
//    +------------------- derived from the shared phase <----+
//                                                            |
//        -> VST slots -> delay -> fade in/out -> pan/vol ---------> mix bus
//                                                                  `-> reverb send
//  Master: mix + reverb + click -> master HP/LP -> Compander -> clip -> out
//
//  contentLen (frozen per track when it first records) vs loopLen (live grid)
//  is what makes a tempo change free varispeed: the same samples are read
//  across a different loop duration. No resampling, no buffer maths.
// =============================================================================
(
~cfg = (
	version: 2, tracks: 5, maxLayers: 4,
	bpm: 120.0, bars: 4, beatsPerBar: 4,
	audio: (blockSize: 64, hardwareBufferSize: 256, in: 2, out: 2,
		device: nil, driver: "auto", sampleRate: nil),
	loop: (maxSeconds: 16, crossfadeMs: 1.3, recordOffset: 0, autoClose: 1,
		autoDub: 1,
		dubDecay: 0.0, revMix: 0.6, room: 0.8, quantizeStart: 0),
	clock: (clickVol: 0.3, countInBars: 1, accentHz: 1580, clickHz: 1050),
	midi: (device: nil, map: []),
	vst: (dirs: nil),
	osc: (enginePort: 9000, statePort: 9001),
	ui: (port: 8181, wsPort: 8182, scale: 1.0, holdMs: 800, fullscreen: false, showMaster: true),
	colours: ["#e05a4f"]
);

~cfgFile = "engine/_config.scd".standardizePath;
if (File.exists(~cfgFile)) { ~cfgFile.load };

~maxTracks  = 16;
~nTracks    = ~cfg[\tracks].asInteger.clip(1, ~maxTracks);
~maxLayers  = ~cfg[\maxLayers].asInteger.clip(1, 4);
~maxSeconds = (~cfg[\loop][\maxSeconds] ? 16).asFloat.clip(4, 120);

// ------------------------------------------------------------- server setup --
~audio = ~cfg[\audio];
~inGain = (~cfg[\audio][\inputGain] ? []);
s = Server.default;
s.options.numInputBusChannels  = ~audio[\in].asInteger.max(2);
s.options.numOutputBusChannels = ~audio[\out].asInteger.max(2);
// The config's buffer numbers are tuned for PipeWire, where the quantum *is* the
// hardware buffer (128) and a 64-frame block is normal. On Windows the driver
// dictates the callback size -- MME reported "driver's block size = 64" while we
// asked for 256 -- and the mismatch makes the server underrun: the audio sounds
// granulated and, because the transport advances per SAMPLE, wall-clock timing
// stretches by the same factor. That is the 20x-slow metronome.
~isWindows = File.exists(Platform.resourceDir +/+ "scsynth.exe");
s.options.blockSize = if (~isWindows) {
	64                                  // SC's own default; safe with MME/WASAPI
} {
	~audio[\blockSize].asInteger.clip(16, 2048)
};
if (~isWindows.not) {
	s.options.hardwareBufferSize = ~audio[\hardwareBufferSize].asInteger.clip(32, 8192);
};
if (~audio[\sampleRate].notNil) { s.options.sampleRate = ~audio[\sampleRate] };
// "device" is an ALSA hardware name (scsynth -H). JACK/PipeWire has no device:
// scsynth is simply a node in the graph. So: jack ignores it, alsa requires it.
// A function, because a boot failure may mean the interface went away over a
// suspend: the bridge then clears the bad name, and the retry has to re-read it.
~applyAudioDevice = {
	~driver = (~audio[\driver] ? "auto").asString.toLower;
	switch (~driver,
		"alsa", {
			s.options.device = if (~audio[\device].notNil && ~audio[\device].asString.contains("hw:"),
				{ ~audio[\device] }, { "default" });
		},
		"jack", {
			s.options.device = nil;
		},
		"wasapi", { if (~audio[\device].notNil) { s.options.device = ~audio[\device] } },
		"mme",    { if (~audio[\device].notNil) { s.options.device = ~audio[\device] } },
		"asio", {
			// Windows: PortAudio picks the backend from the device string's prefix.
			// "ASIO : <name>" is the low-latency path (hardwareBufferSize becomes the
			// ASIO buffer); MME/WASAPI go through the Windows mixer at 20-40 ms.
			var d = ~audio[\device];
			s.options.device = if (d.notNil && d.asString.beginsWith("ASIO"),
				{ d }, { "ASIO : " ++ (d ? "default") });
		},
		{
			if (~audio[\device].notNil) { s.options.device = ~audio[\device] };
		}
	);
};
~applyAudioDevice.value;
// scsynth is not on PATH on Windows and SC boots the server by its bare name --
// inside Wine that became "Can't recognize 'scsynth.exe'" and the engine died
// three times. If an scsynth sits beside the class library, that is the server:
// no OS test needed (Platform.os does not exist in 3.13), and on Linux
// /usr/share/SuperCollider has no such file, so PATH keeps working.
// The compiled-SynthDef cache is also missing on a fresh Windows install.
block {
	["scsynth.exe", "scsynth"].do { |name|
		var p = Platform.resourceDir +/+ name;
		// SC assembles the server command as a plain string, so a path with a
		// space in it -- "C:\...\Programs\Looper OSS\..." -- was split at the
		// space and cmd answered "'C:\...\Programs\Looper' is not recognized".
		// Quote it; on Linux this is the same no-op it always was.
		if (File.exists(p)) { Server.program = "\"" ++ p ++ "\"" };
	};
	if (File.exists(Platform.userAppSupportDir +/+ "synthdefs").not) {
		File.mkdir(Platform.userAppSupportDir +/+ "synthdefs");
	};
};

s.options.numWireBufs = 512;
s.options.memSize     = 8192 * 8;
s.options.numBuffers  = 2048;
s.options.maxLogins   = 1;
s.latency = 0.02;

// ----------------------------------------------------------------- state ----
~state = (
	bpm: ~cfg[\bpm].asFloat, bars: ~cfg[\bars].asInteger,
	beatsPerBar: ~cfg[\beatsPerBar].asInteger,
	// metronome defaults OFF: it is a click in your ears until you ask for it
	metro: 0, countIn: ~cfg[\clock][\countInBars].asInteger,
	masterVol: 0.8, clickVol: ~cfg[\clock][\clickVol].asFloat,
	// #7 performance controls: the DJ knob starts centred (bypass), the
	// two master FX slots come from the config, because they are setup
	dj: 0.0, djRes: ((~cfg[\master] ? ())[\djRes] ? 0.35).asFloat,
	// output mixer: one level per stereo bus
	busA: 1, busB: 1, busC: 1,
	sel: 0, revMix: ~cfg[\loop][\revMix].asFloat, room: ~cfg[\loop][\room].asFloat,
	xfadeMs: (~cfg[\loop][\crossfadeMs] ? 2.0).asFloat,
	recordOffset: ~cfg[\loop][\recordOffset].asInteger,
	dubDecay: ~cfg[\loop][\dubDecay].asFloat,
	autoDub: (~cfg[\loop][\autoDub] ? 1).asInteger,
	// 0 = a new take adds itself on top; 1 = it replaces what it covered
	overdubMode: (~cfg[\loop][\overdubMode] ? 0).asInteger,
	// rhythm engine: 16 synthesised kits, 200 patterns generated from rows
	// a stale generated _config.scd may not have this section at all
	rhythmOn: ((~cfg[\rhythm] ? ())[\on] ? 0).asInteger,
	rhythmCue: ((~cfg[\rhythm] ? ())[\cue] ? 0).asFloat,
	rhythmKit: ((~cfg[\rhythm] ? ())[\kit] ? 0).asInteger,
	rhythmPattern: ((~cfg[\rhythm] ? ())[\pattern] ? 0).asInteger,
	// 0 = hear only the loop: most interfaces monitor directly, and mixing our
	// delayed copy on top of that is comb filtering
	monitor: (~cfg[\loop][\monitor] ? 0).asFloat,
	autoClose: ~cfg[\loop][\autoClose].asInteger,
	quantizeStart: ~cfg[\loop][\quantizeStart].asInteger,
	masterHp: 0.0, masterLp: 18000.0,
	cpu: 0.0, version: 2,
	inL: 0.0, inR: 0.0, masterL: 0.0, masterR: 0.0, phase: 0.0
);

~loopSeconds = { ~state[\bars] * ~state[\beatsPerBar] * 60 / ~state[\bpm] };
~beatSeconds = { 60 / ~state[\bpm] };
~loopFrames  = { (~loopSeconds.value * s.sampleRate).round.asInteger.max(2) };
~phaseRate   = { 1 / (~loopSeconds.value * s.sampleRate) };
// rate is applied through here so a parked clock survives tempo changes
~applyRate   = {
// `~linkCorrection` is 1 unless Ableton Link is nudging the grid: that is the
// soft correction, so a phase fix is a rate change and never a jump in the
// play head (a jump would click).
~transport.set(\rate, if ((~state[\gridOn] ? 1) == 1,
	{ ~phaseRate.value * (~linkCorrection ? 1) }, { 0 }));
// the rhythm clock follows bpm, so it has to hear about a tempo change
if (~rhythmSynth.notNil) { ~rhythmSynth.set(\bpm, ~state[\bpm]) };
};
~trackFrames = { |ratio| (~loopFrames.value / ratio.asFloat.max(1)).round.asInteger.max(2) };
~xfadeFrames = { (~state[\xfadeMs] * 0.001 * s.sampleRate).round.asInteger.clip(1, 8192) };

~layerKeys = [\b0, \b1, \b2, \b3];
~gainKeys  = [\g0, \g1, \g2, \g3];
~vstIds    = [\fx0, \fx1, \fx2, \fx3];
~hasVST    = \VSTPlugin.asClass.notNil;
if (~hasVST) {
	~vstFile = "engine/vst.scd".standardizePath;
	if (File.exists(~vstFile)) { ~vstFile.load };
};
// Ableton Link ships inside SuperCollider 3.14, but it is still optional: probe
// it and keep every reference in its own file (invariant 15).
~hasLink   = \LinkClock.asClass.notNil;
if (~hasLink) {
	~linkFile = "engine/link.scd".standardizePath;
	// the flag means "the file loaded", not "the class exists": the state loop
	// calls ~linkTick, and a nil there would take the whole loop down
	if (File.exists(~linkFile)) { ~linkFile.load } { ~hasLink = false };
};

// ------------------------------------------------------------------ defs ----
~addDefs = {

	// ---- master clock: the shared grid -------------------------------------
	SynthDef(\ld_transport, { |clockBuf = 0, phaseBus, clickBus, rate = 0.001,
			beatsPerBar = 4, bars = 4, metro = 1, countIn = 0,
			clickAmp = 0.3, accentHz = 1580, clickHz = 1050, reportRate = 15|
		var ph, phKr, beats, beatTr, isBarTop, freq, click, wrap, wraps, playClick;
		ph    = Phasor.ar(0, rate, 0, 1, 0);
		phKr  = A2K.kr(ph);
		beats = phKr * (beatsPerBar * bars).max(1);
		beatTr   = Changed.kr(beats.floor);
		isBarTop = Select.kr((beats.floor % beatsPerBar) < 0.5, [0, 1]);
		freq     = Select.kr(isBarTop, [clickHz, accentHz]);
		click    = SinOsc.ar(freq) * EnvGen.ar(Env.perc(0.0005, 0.05), beatTr);
		wrap     = Changed.kr(phKr < 0.5) * (phKr < 0.5);
		wraps    = PulseCount.kr(wrap);
		playClick = (metro + countIn).clip(0, 1) * clickAmp;
		Out.ar(phaseBus, ph);
		// The pollable copy of the clock: SendReply is not delivered everywhere.
		// Frame 0 is the beat count as a Float, frame 1 how often the loop has
		// wrapped. The wrap is COUNTED here, not guessed at the other end: "did I
		// sample beats < 0.5?" loses a wrap with one dropped reply, and a lost
		// wrap is a take that never closes. A counter cannot be missed.
		BufWr.kr(beats, clockBuf, 0);
		BufWr.kr(wraps, clockBuf, 1);
		Out.ar(clickBus, (click * playClick) ! 2);

		// the loop-relative beat index (0 .. bars*beatsPerBar-1), so the receiver
		// does arithmetic on the transport's own count and keeps no counter
		SendReply.kr(beatTr, '/ldbeat', [beats.floor]);
		SendReply.kr(wrap, '/ldwrap');
	}).add;

	// ---- one track ----------------------------------------------------------
	~trackDef = { |postFx = nil|
		// BufRd's `loop` flag wraps at the buffer size, not at our loop length, so a
	// fractional position just under contentLen used to interpolate against zero.
	// This reads floor/ceil explicitly with a modulo on the loop length, which makes
	// the seam interpolate between the last and the first sample -- continuous.
	~lerpRead = { |buf, pos, loopLen|
		var i0 = pos.floor;
		var f  = pos - i0;
		var a  = BufRd.ar(1, buf, i0 % loopLen, 0, 1);
		var c  = BufRd.ar(1, buf, (i0 + 1) % loopLen, 0, 1);
		a + ((c - a) * f)
	};

	// Every source the track can record from: index 0 is the stereo sum, then
	// one mono entry per input channel (1 = L, 2 = R on a two-input interface,
	// 3.. = the rest of an 8-in box). Built from audio.in when the SynthDef is
	// compiled, so a wider interface is a config change and not a code change.
	~inputChannels = {
		var n   = (~audio[\in] ? 2).asInteger.clip(1, 16);
		var ins = In.ar(~inBus.index + (0 .. (n - 1)), 1).asArray;
		var sum = if (n > 1) { (ins[0] + ins[1]) * 0.7071 } { ins[0] };
		[sum] ++ ins
	};

	SynthDef(\ld_track, { |outBus, revBus, phaseBus, recBus = 0, idx = 0,
				b0 = 0, b1 = 0, b2 = 0, b3 = 0,
				g0 = 0, g1 = 0, g2 = 0, g3 = 0,
				testBus = 0, scratch = 0, recOn = 0, playing = 0,
				recL0 = 0, needPasses = 1, t_recTrig = 0,
				loopLen = 48000, contentLen = 48000, loopRatio = 1, speed = 1,
				xfade = 64, recordOffset = 0, reverse = 0,
				vol = 0.8, pan = 0, muted = 0, monitor = 0.8,
				input = 0, gain = 1.0, recGain = 1.0,
				gateOn = 1, gateThr = 0.02, autoArm = 0, autoThresh = 0.02,
				compOn = 0, compThr = 0.6, compRatio = 0.4,
				cueBus = 0, cueOn = 0, cueSend = 0.6, seqBuf = 0, seqOn = 0,
				hp = 40, lp = 16000,
				delayOn = 0, delayBeats = 0.75, delayDecay = 0.4, delayMix = 0.25,
				revSend = 0.0, beatLen = 0.5, loopSec = 8,
				fadeIn = 0, fadeOut = 0, vB0 = 0, vB1 = 0, vB2 = 0, vB3 = 0,
				peakBuf = 0, autoClose = 0|

			var tph, tphFree, pos, wpos, raw, gateEnv, gate, sig, sigR, layers, src,
			    wrapAr, passCount, l0Done, g0Eff,
			    seqStep, seqVal,
			    dl, wet, dst, fades, st, panSm, pL, pR, seam, xfd, rpos, playGain;

			// track phase. At speed 1 the position comes straight from the master
			// phase, so every track stays locked to the same grid and cannot drift.
			// Anything else is varispeed: a *slower* loop cannot be derived from a
			// phase that only goes 0..1 once per master loop (`phase * 0.5 % 1`
			// plays the first half over and over), so the track free-runs its own
			// phasor, reset whenever it starts playing. Speed changes pitch, like
			// the hardware's SPEED knob -- time-stretch stays a non-goal.
			tphFree = Phasor.ar(playing * Changed.kr(playing),
				playing * speed / contentLen.max(2), 0, 1, 0);
			tph  = Select.ar(K2A.ar((speed - 1).abs > 0.001),
				[(In.ar(phaseBus, 1) * loopRatio) % 1, tphFree]);
			// pos spans the WHOLE loop, [0, contentLen). Using (contentLen - 1) here
			// left the final frame unwritten -- it kept the buffer's zero, so every
			// take ended in a full-amplitude step at the loop point.
			pos  = tph * contentLen.max(2);
			xfd  = xfade.clip(1, (contentLen / 2).max(1));
			// seam fade: zero at both ends of the loop, so a wrap cannot click
			seam = ((pos + 1) / xfd).min((contentLen - pos) / xfd).clip(0, 1);
			// raised cosine: a linear ramp has a kink at each end and that kink is
			// broadband energy, audible as a buzz at the loop point
			seam = 0.5 - (0.5 * (pi * seam).cos);
			rpos = Select.ar(K2A.ar(reverse), [pos, (contentLen - 1) - pos]);
			rpos = rpos.clip(0, (contentLen - 1).max(1));
			// Round before applying the integer offset. Adding a full loop
			// length to a fractional index can round it across a frame boundary.
			wpos = (rpos.round(1) - recordOffset) % contentLen;

			// ---- input FX (before the write head) ----
			// index n + 1 is the internal test bus (the record path can be verified
			// with a known signal instead of a microphone); the UI never offers it
			raw     = Select.ar(input,
				~inputChannels.value ++ [In.ar(testBus, 1)]) * gain;
			gateEnv = Amplitude.kr(raw, 0.002, 0.05);
			// 0.2 ms open (was 3 ms): the gate's job is to close on silence, not to
			// round off the attack of the first note in a take
			gate    = Select.kr(gateOn, [1, LagUD.kr((gateEnv > gateThr), 0.0002, 0.06)]);
			sig     = BHiPass.ar(raw, hp.clip(10, 20000), 0.707);
			// step sequence: eight eighth-notes stepping the low pass upward, so a
			// static filter can move with the loop. One buffer of 8 values per track.
			seqStep = Stepper.kr(Impulse.kr((2 / beatLen).clip(0.2, 40)), 0, 0, 7);
			seqVal  = BufRd.kr(1, seqBuf, seqStep, 0, 0) * seqOn;
			sig     = BLowPass.ar(sig,
				(lp + (seqVal * 9000)).clip(200, 19000), 0.707) * gate;
			// input compressor: the mic'ed channel can be tamed before the write head
			sig     = Select.ar(K2A.ar(compOn),
				[sig, Compander.ar(sig, sig, compThr.clip(0.05, 0.95),
					1, compRatio.clip(0.05, 1), 0.01, 0.12)]);
			sig     = (sig * recGain).tanh;

			// Publish processed input + write index + phase for \ld_rec (which ONLY
			// exists while this track is actively recording -- zero idle BufWr/RAM thrash).
			Out.ar(recBus, [sig, wpos, tph]);

			// Peak of what the write head is being fed, polled at 20 Hz by sclang:
			// a take is judged silent at commit from this.
			sigR = sig * LagUD.kr(recOn, 0.0002, 0.003);
			BufWr.kr(Amplitude.kr(sigR, 0.002, 0.08), peakBuf, idx);

			// Sample-accurate loop-point unmute for Layer 0: matches \ld_rec's exact
			// sample-accurate wrap stop, so b0 stops writing and starts playing on the
			// same sample with zero simultaneous read/write metallic buzz and zero
			// muted downbeat while waiting for sclang's commit.
			wrapAr    = (Delay1.ar(tph) - tph) > 0.5;
			passCount = PulseCount.ar(wrapAr, K2A.ar(t_recTrig));
			l0Done    = (passCount >= needPasses) * K2A.ar(recL0 * autoClose);
			g0Eff     = K2A.ar(LagUD.kr(g0, 0.01, 0.01)).max(l0Done);

			// ---- layers ----
			layers =
				(~lerpRead.value(b0, rpos, contentLen) * g0Eff) +
				(~lerpRead.value(b1, rpos, contentLen) * LagUD.kr(g1, 0.01, 0.01)) +
				(~lerpRead.value(b2, rpos, contentLen) * LagUD.kr(g2, 0.01, 0.01)) +
				(~lerpRead.value(b3, rpos, contentLen) * LagUD.kr(g3, 0.01, 0.01));

			src = (layers * seam) + (sig * monitor * LagUD.kr(recOn, 0.01, 0.01));

			// ---- plugin inserts (engine/vst.scd draws them) ----
			src = if (postFx.notNil, { postFx.value(src, [vB0, vB1, vB2, vB3]) }, { src });

			dl  = (delayBeats * beatLen).clip(0.01, 1.9);
			wet = CombN.ar(src, 2.0, dl, delayDecay.clip(0.02, 8));
			dst = Select.ar(K2A.ar(delayOn), [src, (src * (1 - delayMix)) + (wet * delayMix)]);

			fades = (tph * loopSec / fadeIn.max(0.001))
				.min(((1 - tph) * loopSec / fadeOut.max(0.001)))
				.min(1).clip(0, 1);
			dst = dst * Select.ar(K2A.ar((fadeIn + fadeOut) > 0), [DC.ar(1.0), fades]);

			playGain = LagUD.kr(playing, 0.005, 0.005) * (1 - LagUD.kr(muted, 0.01, 0.01));
			dst = dst * playGain * LagUD.kr(vol, 0.01, 0.01);
			panSm = LagUD.kr(pan, 0.01, 0.01);
			pL = ((1 - panSm) * 0.5).sqrt;
			pR = ((1 + panSm) * 0.5).sqrt;
			// Handle both stereo (when VST inserts are compiled in) and mono cleanly:
			// nesting [dst * pL, dst * pR] when dst is already [L, R] caused double
			// Out.ar (+3 dB) and broke panning.
			st = if (dst.isArray && { dst.size == 2 }) {
				[dst[0] * (pL * 1.41421356).min(1.0), dst[1] * (pR * 1.41421356).min(1.0)]
			} {
				[dst * pL, dst * pR]
			};

			Out.ar(outBus, st);
			Out.ar(revBus, st * LagUD.kr(revSend, 0.02, 0.02));
			// cue: an independent send to the cue bus (output C), so a track
			// can be monitored without being in the main mix
			Out.ar(cueBus, st * LagUD.kr(cueOn * cueSend, 0.02, 0.02));
		}).add;
	};
	~trackDef.value(~vstPost);

	// ---- dedicated per-take recorder ---------------------------------------
	// Spawned ONLY while a track is recording (zero idle BufWr/RAM thrash across
	// tracks, zero write-back clobbering on import/copy/merge).
	//
	// Three key guarantees:
	//  1. Additive overdub: adds sigR onto the existing sample (on pass 1 the
	//     buffer was zeroed so existing == 0; on pass 2+ turning off recording
	//     late adds silence onto your first kick instead of erasing it!).
	//  2. Gap-fill: if BPM increase / speed > 1 / Link nudge steps wpos by 2..4
	//     samples, fills the skipped sample(s) instead of leaving metallic 0-holes.
	//  3. Sample-accurate auto-close / auto-dub handoff: stops writing b0 and
	//     frees itself on the exact wrap sample (zero read/write race with b0),
	//     while an armed next-layer \ld_rec starts on that exact same sample.
	SynthDef(\ld_rec, { |recBus = 0, buf = 0, contentLen = 48000,
			recOn = 1, stopAtWrap = 0, waitWraps = 0, needPasses = 1,
			freeNow = 0, killNow = 0|
		var busIn   = In.ar(recBus, 3);
		var sig     = busIn[0];
		var wpos    = busIn[1];
		var tph     = busIn[2];
		var wrapAr  = (Delay1.ar(tph) - tph) > 0.5;
		var passes  = PulseCount.ar(wrapAr);
		var stopped = (passes >= needPasses) * stopAtWrap;
		var active  = (passes >= waitWraps) * (1 - stopped) * (1 - K2A.ar(killNow));
		var env     = LagUD.ar(K2A.ar(recOn), 0.0002, 0.003);
		var sigR    = sig * env * active;
		var prevPos = Delay1.ar(wpos);
		var prevSig = Delay1.ar(sigR);
		var wasActive = Delay1.ar(active);
		var fStep = (wpos - prevPos) % contentLen;
		var bStep = (prevPos - wpos) % contentLen;
		var forward = (fStep >= 2) * (fStep <= 4);
		var backward = (bStep >= 2) * (bStep <= 4) * (1 - forward);
		var step = (fStep * forward) + (bStep * backward);
		var discard = BufFrames.kr(buf) - 1;
		var existing = BufRd.ar(1, buf, wpos, 1, 1);
		var write = active * (((wpos - prevPos).abs > 0.5) + (1 - wasActive)).clip(0, 1);

		// BufRd reads the entire block before BufWr writes it. Sending a
		// duplicate or inactive write back to its original position can
		// overwrite a sample just recorded earlier in the same block.
		// Direct skipped writes to the reserved frame outside the loop.
		3.do { |i|
			var distance = i + 1;
			var fill = active * wasActive * (step > distance);
			var gapPos = (prevPos + (distance * (forward - backward))) % contentLen;
			var old = BufRd.ar(1, buf, gapPos, 1, 1);
			var blend = distance / step.max(1);
			var interp = prevSig + ((sigR - prevSig) * blend);
			BufWr.ar((old + interp).clip2(0.999), buf,
				Select.ar(fill, [K2A.ar(discard), gapPos]));
		};
		BufWr.ar((existing + sigR).clip2(0.999), buf,
			Select.ar(write, [K2A.ar(discard), wpos]));

		FreeSelf.kr(A2K.kr(stopped) + TDelay.kr(freeNow, 0.02) + killNow);
	}).add;

	// ---- meters -------------------------------------------------------------
	// These are separate tiny defs on purpose: the same SendReply inside the big
	// track def produced 1- and 2-value messages at ~120 Hz per track instead of
	// one 4-value message at 15 Hz. Small defs behave exactly.
	SynthDef(\ld_meter, { |bus = 0, idx = 0, meterBuf = 0|
		var sig = In.ar(bus, 2);
		var base = idx * 4;
		BufWr.kr(Amplitude.kr(sig[0], 0.001, 0.08), meterBuf, base);
		BufWr.kr(Amplitude.kr(sig[1], 0.001, 0.08), meterBuf, base + 1);
		BufWr.kr(Amplitude.kr(sig.sum, 0.001, 0.25), meterBuf, base + 2);
	}).add;

	// threshold recorder trigger (its own tiny def, like the meters)
	SynthDef(\ld_autodetect, { |idx = 0, arm = 0, thresh = 0.02, input = 0, gain = 1,
			testBus = 0|
		// the same source list the recorder uses, test bus included -- without it
		// the detector could never hear what a take would have recorded, which is
		// why Auto Rec was untestable as well as unreachable
		var raw = Select.ar(input,
			~inputChannels.value ++ [In.ar(testBus, 1)]) * gain;
		var env = Amplitude.kr(raw, 0.002, 0.05);
		var trig = Trig1.kr((env > thresh) * LagUD.kr(arm, 0.001, 0.001), 0.02);
		SendReply.kr(trig, '/ldauto', [idx]);
	}).add;

	// BOUNCE IN: sum committed layers into one buffer in a single pass. It runs
	// on its own Line (not the master phase) and frees itself when the pass ends.
	// The destination track's synth is stopped before this runs -- it writes its
	// own buffers back every sample and would overwrite the sum.
	// Layer 0 is both a source and the destination on purpose: BufRd reads the
	// old sample before BufWr replaces it, so nothing is zeroed beforehand.
	SynthDef(\ld_bounce, { |dst = 0, len = 48000, secs = 8, sources = 1,
				b0 = 0, b1 = 0, b2 = 0, b3 = 0,
				b4 = 0, b5 = 0, b6 = 0, b7 = 0,
				g0 = 1, g1 = 1, g2 = 1, g3 = 1,
				g4 = 1, g5 = 1, g6 = 1, g7 = 1|
		var ph  = Line.ar(0, 1, secs.max(0.05), doneAction: 2);
		var pos = ((ph * len).floor).clip(0, (len - 1).max(0));
		var sig = (BufRd.ar(1, b0, pos) * g0) + (BufRd.ar(1, b1, pos) * g1)
			+ (BufRd.ar(1, b2, pos) * g2) + (BufRd.ar(1, b3, pos) * g3)
			+ (BufRd.ar(1, b4, pos) * g4) + (BufRd.ar(1, b5, pos) * g5)
			+ (BufRd.ar(1, b6, pos) * g6) + (BufRd.ar(1, b7, pos) * g7);
		// The sum of N layers is N times as loud as one, and at 4 layers that is
		// well past full scale -- writing it raw made every pass of the merged
		// loop clip at the master, which sounds like loud digital noise. Scaling
		// by the number of sources keeps it inside the rails with no dynamics at
		// all: a Compander here was audible as pumping, and a bounce should be a
		// gain change and nothing else.
		// 1/sqrt(N), not 1/N: this is a realtime looper, not a mastering chain --
		// a bounce should keep most of its level and spend a little headroom, and
		// the input is gain staged anyway
		BufWr.ar((sig * (1 / sources.max(1).sqrt)).clip2(0.999), dst, pos);
	}).add;

	// master out + hardware in, in the same buffer (slots 60..63)
	SynthDef(\ld_global_meter, { |meterBuf = 0, slot = 60|
		BufWr.kr(Amplitude.kr(In.ar(0, 1), 0.001, 0.08), meterBuf, slot);
		BufWr.kr(Amplitude.kr(In.ar(1, 1), 0.001, 0.08), meterBuf, slot + 1);
		BufWr.kr(Amplitude.kr(SoundIn.ar(0), 0.001, 0.08), meterBuf, slot + 2);
		BufWr.kr(Amplitude.kr(SoundIn.ar(1), 0.001, 0.08), meterBuf, slot + 3);
	}).add;

	// ---- master: mix + reverb + click, master FX, limiter ------------------
	SynthDef(\ld_master, { |busA, busB, busC, gA = 1, gB = 1, gC = 1,
			revBus, clickBus, masterBus, rhythmBus = 0,
			vol = 0.8, revMix = 0.6, room = 0.8, damp = 0.3, clickVol = 0.3,
			masterHp = 0, masterLp = 18000,
			// #7: a performance filter and two master FX slots. The static HP/LP
			// above is a setup control; these are the ones a hand is on.
			dj = 0, djRes = 0.35,
			fx1Type = 0, fx1A = 0.5, fx1B = 0.5,
			fx2Type = 0, fx2A = 0.5, fx2B = 0.5|
		// Three stereo output buses. Reverb, click and rhythm belong to the main
		// (A) mix; B and C are dry groups a player routes tracks into.
		// The device decides how they reach hardware: 6+ outputs get a pair each,
		// 4 gets A and (B+C), anything less folds all three into 0/1.
		var a, b, c, rv, wet, click, rhy, mfx, lim, outA, outB, nOut;
		var djLpFreq, djHpFreq, djGain, djRq, perfFn, slotFn;
		nOut  = (~audio[\out] ? 2).asInteger;
		a     = In.ar(busA, 32).clump(2).sum * gA;
		b     = In.ar(busB, 32).clump(2).sum * gB;
		c     = In.ar(busC, 32).clump(2).sum * gC;
		rv    = In.ar(revBus, 2);
		wet   = FreeVerb2.ar(rv[0], rv[1], 1, room, damp) * revMix;
		click = In.ar(clickBus, 2) * clickVol;
		rhy   = In.ar(rhythmBus, 2);
		a     = a + wet + click + rhy;
		mfx   = ((masterHp > 1) + (masterLp < 19999)).clip(0, 1);

		// ---- performance filters (issue #7) ---------------------------------
		// One bipolar knob. Centre is a HARD bypass -- the filter branch is not
		// selected at all -- left sweeps a low pass down, right sweeps a high
		// pass up. MoogFF rather than BLowPass/BHiPass: those biquads recompute
		// coefficients whenever a parameter changes (a sweep changes it every
		// block), which their own help file warns about, and their frequency
		// must never reach 0 or the output glitches and can go very loud.
		// MoogFF is a state-variable design made for sweeping; its gain is the
		// resonance, 0..4.
		// Exponential travel both ways -- 20 Hz to 20 kHz and back in the same
		// number of turns -- which is what makes a DJ filter feel even; a squared
		// curve spends most of its travel near the top and does nothing at the end.
		djLpFreq = (20 * (1000 ** (1 + dj))).clip(20, 20000);   // dj 0 -> -1
		djHpFreq = (20 * (1000 ** dj)).clip(20, 20000);         // dj 0 -> +1
		djGain   = djRes.clip(0, 1).linexp(0, 1, 1, 3.6);       // MoogFF resonance
		djRq     = djRes.clip(0, 1).linlin(0, 1, 0.9, 0.25);    // BHiPass 1/Q
		perfFn   = { |x|
			var lp   = MoogFF.ar(x, LagUD.kr(djLpFreq, 0.02, 0.06), djGain);
			// a real high pass, not "the low pass subtracted from the input":
			// that trick has a weak slope and a phase-reversed bump, so the right
			// half of the knob barely did anything
			var hp   = BHiPass.ar(x, LagUD.kr(djHpFreq, 0.02, 0.06), djRq);
			var pick = Select.ar(K2A.ar(dj < 0), [hp, lp]);
			Select.ar(K2A.ar(dj.abs > 0.001), [x, pick])
		};

		// Two master FX slots, each one of four stock-UGens effects. Every branch
		// is computed -- Select does not short-circuit a UGen graph -- but the
		// unused ones are one filter and one comb, cheap next to five tracks of
		// BufRd/BufWr, and it means a slot can be switched while it plays.
		slotFn = { |x, type, ak, bk|
			var tremRate = ak.linexp(0, 1, 0.3, 12);
			Select.ar(K2A.ar(type.clip(0, 4)), [
				x,                                                    // 0 off
				MoogFF.ar(x, ak.linexp(0, 1, 40, 18000),
					bk.linexp(0, 1, 1, 3.6)),                         // 1 filter
				CombN.ar(x, 1.0, ak.linexp(0, 1, 0.02, 0.5),
					bk.linexp(0, 1, 0.05, 6)),                        // 2 delay
				LeakDC.ar(Fold.ar(x * (1 + (ak * 8)), -1, 1)) * 0.7,  // 3 drive
				x * (1 - (bk * (0.5 + (0.5 * SinOsc.kr(tremRate)))))  // 4 tremolo
			])
		};

		lim   = { |x|
			x = Select.ar(K2A.ar(mfx), [
				x,
				BLowPass.ar(BHiPass.ar(x, masterHp.clip(20, 2000), 0.707),
					masterLp.clip(1000, 19000), 0.707)
			]);
			x = perfFn.(x);                       // performance filter, pre-limiter
			x = slotFn.(x, fx1Type, fx1A, fx1B);
			x = slotFn.(x, fx2Type, fx2A, fx2B);
			Compander.ar(x, x, 0.9, 1, 0.1, 0.001, 0.1).clip2(0.98) * vol
		};
		outA = a + (if (nOut < 4) { b } { DC.ar(0) })
			+ (if (nOut < 6) { c } { DC.ar(0) });
		outB = b + (if (nOut < 6) { c } { DC.ar(0) });
		// On a 2-channel device outA IS (a + b + c): run the master FX/limiter
		// chain once instead of instantiating every master UGen twice.
		if (nOut < 4) {
			var mainOut = lim.(outA);
			Out.ar(0, mainOut);
			Out.ar(masterBus, mainOut);
		} {
			Out.ar(0, lim.(outA));
			Out.ar(2, lim.(outB));
			if (nOut >= 6) { Out.ar(4, lim.(c)) };
			Out.ar(masterBus, lim.(a + b + c));
		};
	}).add;

	// ---- rhythm engine ------------------------------------------------------
	// Four synthesised voices stepped by a 16th-note clock derived from bpm: kick,
	// snare, hat, perc. No samples -- a shipped drum kit would drag a licence
	// along, and every voice here is a stock UGen. The pattern lives in a
	// 64-frame buffer (4 voices x 16 steps), so changing it is one buffer write.
	SynthDef(\ld_rhythm, { |outBus = 0, cueBus = 0, cueOn = 0, patBuf = 0, amp = 0.0, bpm = 120,
			kickHz = 55, kickDecay = 0.22, snareHz = 180, hatDecay = 0.05, drive = 0|
		var stepRate = (bpm / 60) * 4;
		var imp  = Impulse.kr(stepRate);
		var step = Stepper.kr(imp, 0, 0, 15);
		var hit  = { |voice| imp * BufRd.kr(1, patBuf, step + (voice * 16), 0, 0) };
		var kick = SinOsc.ar(kickHz.clip(30, 120))
			* EnvGen.kr(Env.perc(0.001, kickDecay.clip(0.05, 1.2)), hit.value(0));
		var snare = ((WhiteNoise.ar * 0.7) + (SinOsc.ar(snareHz.clip(90, 400)) * 0.3))
			* EnvGen.kr(Env.perc(0.001, 0.12), hit.value(1));
		var hat = BHiPass.ar(WhiteNoise.ar, 7000, 0.7)
			* EnvGen.kr(Env.perc(0.001, hatDecay.clip(0.01, 0.3)), hit.value(2));
		var perc = SinOsc.ar(420) * EnvGen.kr(Env.perc(0.001, 0.07), hit.value(3));
		var sig = (kick * 0.9) + (snare * 0.6) + (hat * 0.32) + (perc * 0.4);
		sig = (sig * (1 + drive)).tanh;
		Out.ar(outBus, (sig * amp) ! 2);
		// cue: the drums can be monitored without being in the main mix (#3).
		// Bus C's last pair, so it does not take a track's slot.
		Out.ar(cueBus, (sig * amp * LagUD.kr(cueOn, 0.02, 0.05)) ! 2);
	}).add;

	// ---- input mixer --------------------------------------------------------
	// One strip per input channel, before any track: gain, high pass, low pass.
	// Tracks read this bus instead of SoundIn, so the settings are shared by every
	// track that selects the channel -- a microphone is trimmed once, not per track.
	SynthDef(\ld_input, { |outBus = 0, inCh = 0, gain = 1, hp = 20, lp = 19000|
		var sig = SoundIn.ar(inCh) * gain;
		sig = BLowPass.ar(BHiPass.ar(sig, hp.clip(20, 2000), 0.707),
			lp.clip(1000, 19000), 0.707);
		Out.ar(outBus, sig);
	}).add;

	// ---- diagnostics: a known signal in the record path ---------------------
	// The test bus exists so the recording chain can be *measured*: a track with
	// `input` = n+1 records this tone, and the exported WAV then says whether the
	// pitch, the routing and the bounce are right. Never offered in the UI.
	SynthDef(\ld_testtone, { |bus = 0, freq = 220, amp = 0.25, secs = 8|
		var env = EnvGen.kr(Env([0, 1, 1, 0], [0.01, (secs - 0.02).max(0.02), 0.01]),
			doneAction: 2);
		Out.ar(bus, SinOsc.ar(freq) * amp * env);
	}).add;

	// ---- session capture ---------------------------------------------------
	// The capture must run AFTER the master writes its bus -- see the note in
	// ~exportMix. RecordBuf interleaves channels for us, so the index is frames.
	// `secs` is passed explicitly: BufDur.kr on a buffer the server has only just
	// been asked to allocate reads 0, so Line.kr(0, 1, 0) completed on the first
	// block and the capture was reported (and written) almost empty.
	SynthDef(\ld_capture, { |masterBus, buf, doneId = -1, secs = 1|
		var sig = In.ar(masterBus, 2);
		RecordBuf.ar(sig, buf, loop: 0, doneAction: 2);
		SendReply.kr(Done.kr(Line.kr(0, 1, secs)), '/ldcaptured', [doneId]);
	}).add;
};

// ---------------------------------------------------------------- helpers ----
~anyLoops = { ~tracks.any { |t| t[\layerCount] > 0 } };

~contentLenNow = { |t| ~trackFrames.value(t[\loopRatio]) };

~pushTrack = { |t, key, v|
	var control = key.asSymbol;
	t[control] = v;
	t[\synth].set(control, v);
	// Auto Rec follows input changes made after the detector was created.
	if (t[\autoSynth].notNil) {
		switch (control,
			\input, { t[\autoSynth].set(\input, v) },
			\gain, { t[\autoSynth].set(\gain, v) },
			\autoThresh, { t[\autoSynth].set(\thresh, v) }
		);
	};
};

// which output bus a track writes into: 0 = A (main), 1 = B, 2 = C
~busGains = [1, 1, 1];
~busFor = { |route| [~busA, ~busB, ~busC][route.asInteger.clip(0, 2)].index };

// master FX slots are configuration, not state: read them from the generated
// config so a restart restores what the player set up
~mfxc = { |slot| ((~cfg[\master] ? ())[("fx" ++ (slot + 1) ++ "Type").asSymbol] ? 0).asInteger };
~mfxa = { |slot| ((~cfg[\master] ? ())[("fx" ++ (slot + 1) ++ "A").asSymbol] ? 0.5).asFloat };
~mfxb = { |slot| ((~cfg[\master] ? ())[("fx" ++ (slot + 1) ++ "B").asSymbol] ? 0.5).asFloat };

// input mixer: one gain per physical input channel, shared by the tracks
~setInputGain = { |ch, v|
	var i = ch.asInteger;
	if ((i >= 0) && (i < (~inGain ? []).size + 16)) {
		~inGain = (~inGain ? []).extend(i + 1, 1);
		~inGain[i] = v.asFloat;
		if (~inputSynths.notNil) { ~inputSynths[i] !? { |sy| sy.set(\gain, v) } };
	};
};

~pushAll = { |t, keys|
	keys.do { |k| t[\synth].set(k.asSymbol, t[k.asSymbol]) };
};

// ------------------------------------------------------------------ boot ----
	// One place builds a track's three synths, so a bounce can stop the
	// destination and put it back exactly as it was.
	~makeTrackSynth = { |t, i|
		var args = [
			\outBus, ~busFor.value(t[\route]) + (i * 2), \revBus, ~revBus,
			\recBus, ~recBus.index + (i * 3),
			\cueBus, ~busC.index + (i * 2), \cueOn, t[\cueOn], \cueSend, t[\cueSend],
			\seqBuf, ~seqBufs[i].bufnum, \seqOn, t[\seqOn],
			\phaseBus, ~phaseBus, \idx, i, \testBus, ~testBus,
			\scratch, ~scratch.bufnum,
			\loopLen, ~loopFrames.value, \loopRatio, t[\loopRatio],
			\speed, t[\speed],
			\contentLen, ~contentLenNow.value(t),
			\xfade, ~xfadeFrames.value, \recordOffset, ~state[\recordOffset],
			\beatLen, ~beatSeconds.value, \loopSec, ~loopSeconds.value,
			\vol, t[\vol], \pan, t[\pan], \gateOn, t[\gateOn],
			\gateThr, t[\gateThr], \hp, t[\hp], \lp, t[\lp],
			\input, t[\input], \delayDecay, t[\delayDecay], \playing, 0,
			\monitor, ~state[\monitor], \peakBuf, ~peakBuf.bufnum,
			\autoClose, (~state[\autoClose] ? 1)
		];
		4.do { |li|
			var b = if (li < ~maxLayers, { t[\bufs][li].bufnum }, { ~scratch.bufnum });
			args = args ++ [~layerKeys[li], b, ~gainKeys[li], 0];
		};
		t[\synth] = Synth(\ld_track, args, ~grpTracks, \addToTail);
		t[\meterSynth] = Synth(\ld_meter,
			[\bus, ~busFor.value(t[\route]) + (i * 2), \idx, i, \meterBuf, ~meterBuf],
			~grpTracks, \addToTail);
		t[\autoSynth] = Synth(\ld_autodetect,
			[\idx, i, \arm, t[\autoArm] ? 0, \thresh, t[\autoThresh],
			 \input, t[\input], \gain, t[\gain], \testBus, ~testBus],
			~grpTracks, \addToTail);
		// the args above carry the static setup; live state is pushed back on top
		~maxLayers.do { |k| t[\synth].set(~gainKeys[k], t[\gains][k]) };
		t[\synth].set(\playing, t[\playing], \recOn, 0, \recL0, 0);
	};

	// ---- rhythm engine: kits and patterns ----------------------------------
	// 16 kits are parameter sets, not samples. 200 patterns are 5 kick x 5 snare
	// x 4 hat x 2 perc rows combined by index, so the whole library is data.
	~rhythmKits = {
		Array.fill(16, { |k| (
			kickHz: 45 + (k * 4),
			kickDecay: 0.16 + ((k % 4) * 0.07),
			snareHz: 150 + (k * 9),
			hatDecay: 0.03 + ((k % 5) * 0.02),
			drive: (k % 3) * 0.15) });
	};

	~rhythmRows = (
		kick: [[0, 4, 8, 12], [0, 4, 6, 8, 12], [0, 3, 8, 11], [0, 8, 10], [0, 2, 6, 8, 12]],
		snare: [[4, 12], [4, 7, 12], [4, 12, 14], [2, 6, 10, 14], [4, 11, 12]],
		hat: [[0, 2, 4, 6, 8, 10, 12, 14],
			[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
			[0, 2, 3, 4, 6, 8, 10, 12, 14], [2, 6, 10, 14]],
		perc: [[7, 15], [3, 11]]
	);

	~rhythmRow = { |hits| Array.fill(16, { |i| if (hits.includes(i), { 1 }, { 0 }) }) };

	~rhythmWrite = { |p|
		var rows = ~rhythmRows;
		var steps = ~rhythmRow.value(rows[\kick][p % 5])
			++ ~rhythmRow.value(rows[\snare][(p / 5).floor % 5])
			++ ~rhythmRow.value(rows[\hat][(p / 25).floor % 4])
			++ ~rhythmRow.value(rows[\perc][(p / 100).floor % 2]);
		~patternBuf.setn(0, steps);
	};

	~rhythmSet = { |on, kit, pat|
		var k;
		~state[\rhythmOn] = on.asInteger.clip(0, 1);
		~state[\rhythmKit] = kit.asInteger.clip(0, 15);
		~state[\rhythmPattern] = pat.asInteger.clip(0, 199);
		~rhythmWrite.value(~state[\rhythmPattern]);
		if (~rhythmSynth.notNil) {
			k = ~rhythmKits.value[~state[\rhythmKit]];
			~rhythmSynth.set(\kickHz, k[\kickHz], \kickDecay, k[\kickDecay],
				\snareHz, k[\snareHz], \hatDecay, k[\hatDecay], \drive, k[\drive],
				\bpm, ~state[\bpm],
				\amp, if (~state[\rhythmOn] == 1, { 0.5 }, { 0 }));
		};
	};

	~boot = {
		// the track SynthDefs read this bus, so it must exist before they compile
		~inCount = (~cfg[\audio][\in] ? 2).asInteger.clip(1, 16);
		~inGain  = Array.fill(~inCount, { |ch| ((~cfg[\audio][\inputGain] ? [])[ch]) ? 1 });
		~inBus   = Bus.audio(s, ~inCount);
		~addDefs.value;
		s.sync;

	~phaseBus  = Bus.audio(s, 1);
	// per-track internal record bus: [sig, wpos, tph] feeding \ld_rec
	~recBus    = Bus.audio(s, ~maxTracks * 3);
	// three stereo output buses, each wide enough for every track's pair
	~busA      = Bus.audio(s, ~maxTracks * 2);
	~busB      = Bus.audio(s, ~maxTracks * 2);
	~busC      = Bus.audio(s, ~maxTracks * 2);
	~mixBus    = ~busA;   // A is the main mix: reverb, click and rhythm
	~revBus    = Bus.audio(s, 2);
	~clickBus  = Bus.audio(s, 2);
	~testBus   = Bus.audio(s, 1);      // diagnostics only
	~rhythmBus = Bus.audio(s, 2);
	~masterBus = Bus.audio(s, 2);
	~maxFrames = (~maxSeconds * s.sampleRate).round.asInteger;
	~scratch   = Buffer.alloc(s, ~maxFrames, 1);
	~meterBuf  = Buffer.alloc(s, 64, 1);
	// one slot per track: the level going into the write head, so a take can be
	// judged silent at commit without streaming the layer buffer back
	~peakBuf   = Buffer.alloc(s, ~maxTracks, 1);
	~peakVals  = Array.fill(~maxTracks, 0);
	~clockBuf  = Buffer.alloc(s, 8, 1);
	~patternBuf = Buffer.alloc(s, 64, 1);   // 4 voices x 16 steps
	// Buffer.alloc is asynchronous: without this the transport and the tracks were
	// created against buffers the server had not allocated yet, which is the
	// "Buffer UGen: no buffer data" burst on a slower (Windows) start.
	s.sync;
	// explicit order: clock -> tracks -> master. Synth() defaults to \addToHead,
	// so a group target alone would run the master BEFORE the tracks it sums.
	~grpClock  = Group.new;
	~grpTracks = Group.after(~grpClock);
	~grpMaster = Group.after(~grpTracks);

	~transport = Synth(\ld_transport, [
		\phaseBus, ~phaseBus, \clickBus, ~clickBus,
		\rate, ~phaseRate.value,
		\beatsPerBar, ~state[\beatsPerBar], \bars, ~state[\bars],
		\metro, ~state[\metro], \countIn, 0, \clickAmp, 1,
		\accentHz, ~cfg[\clock][\accentHz], \clickHz, ~cfg[\clock][\clickHz],
		\clockBuf, ~clockBuf
	], ~grpClock, \addToTail);

	// poll the clock only once the transport exists: polling from file load sent
	// /b_getn at a booting server and stalled the state loop
	~clockWatch !? { ~clockWatch.play };
	// The clock's own numbers, in every engine.log. Guessing at a rate that is
	// 18x off cost several rounds; this line ends that.
	("CLOCK rate=% sr=% loopSec=% loopFrames=% bars=% bpb=% bpm=% grid=% "
		++ "block=% hwbuf=% win=%").format(
		~phaseRate.value, s.sampleRate, ~loopSeconds.value, ~loopFrames.value,
		~state[\bars], ~state[\beatsPerBar], ~state[\bpm], ~state[\gridOn] ?? 1,
		s.options.blockSize, s.options.hardwareBufferSize, ~isWindows
	).postln;

	~rhythmSynth = Synth(\ld_rhythm, [
		\outBus, ~rhythmBus, \patBuf, ~patternBuf.bufnum,
		\amp, 0, \bpm, ~state[\bpm],
		\cueBus, ~busC.index + 30, \cueOn, ~state[\rhythmCue] ? 0
	], ~grpTracks, \addToTail);
	~rhythmSet.value(~state[\rhythmOn], ~state[\rhythmKit], ~state[\rhythmPattern]);

	~master = Synth(\ld_master, [
		\busA, ~busA, \busB, ~busB, \busC, ~busC,
		\gA, ~busGains[0], \gB, ~busGains[1], \gC, ~busGains[2],
		\revBus, ~revBus, \clickBus, ~clickBus,
		\rhythmBus, ~rhythmBus,
		\masterBus, ~masterBus, \vol, ~state[\masterVol],
		\revMix, ~state[\revMix], \room, ~state[\room],
		\clickVol, ~state[\clickVol],
		\masterHp, ~state[\masterHp], \masterLp, ~state[\masterLp],
		\dj, ~state[\dj], \djRes, ~state[\djRes],
		\fx1Type, ~mfxc.value(0), \fx1A, ~mfxa.value(0), \fx1B, ~mfxb.value(0),
		\fx2Type, ~mfxc.value(1), \fx2A, ~mfxa.value(1), \fx2B, ~mfxb.value(1)
	], ~grpMaster, \addToTail);
	Synth(\ld_global_meter, [\meterBuf, ~meterBuf, \slot, 60], ~grpMaster, \addToTail);
	s.sync;

	~tracks = Array.fill(~nTracks, { |i|
		(
			idx: i,
			bufs: [], gains: Array.fill(~maxLayers, 0),
			layerCount: 0, undone: 0, passes: 0, needPasses: 1,
			autoDubTake: false, recSynth: nil, nextRecSynth: nil,
			state: 0, playing: 0, recOn: 0,
			vol: 0.8, pan: 0.0, muted: 0, input: 0, gain: 1.0, recGain: 1.0,
			gateOn: 1, gateThr: 0.02, autoArm: 0, autoThresh: 0.02, oneshot: 0,
			recPeak: 0, oneshotPass: 0,
			compOn: 0, compThr: 0.6, compRatio: 0.4,
			hp: 40, lp: 16000,
			delayOn: 0, delayBeats: 0.75, delayDecay: 0.4, delayMix: 0.25,
			revSend: 0.0, reverse: 0, fadeIn: 0, fadeOut: 0,
			route: 0, cueOn: 0, cueSend: 0.6, seqOn: 0,
			loopRatio: 1, speed: 1, mark: 1, contentLen: 0,
			meterL: 0, meterR: 0, layerPeak: 0, meterPeak: 0, meterSum: 0, cpu: 0,
			// sized from ~vstIds so adding an insert slot cannot leave these short
			vst: Array.fill(~vstIds.size, nil),
			vstNames: Array.fill(~vstIds.size, ""),
			vstBypass: Array.fill(~vstIds.size, 0),
			vstMode: Array.fill(~vstIds.size, 0),   // 0 = toggle, 1 = momentary
			vstGui: Array.fill(~vstIds.size, nil),
			synth: nil
		)
	});

	~makeBuffers = {
		~tracks.do { |t|
			t[\bufs].do { |b| b.free };
			t[\bufs] = Array.fill(~maxLayers, { Buffer.alloc(s, ~maxFrames + 1, 1) });
		};
		s.sync;
	};

	~makeBuffers.value;

	~seqBufs = Array.fill(~nTracks, { Buffer.alloc(s, 8, 1) });   // step sequence
	s.sync;                                                      // see above
	~cfgIn = (~cfg[\audio] ? ())[\inputEq];
	~inputSynths = Array.fill(~inCount, { |ch|
		Synth(\ld_input, [\outBus, ~inBus.index + ch, \inCh, ch,
			\gain, (~inGain ? [])[ch] ? 1,
			// per-channel EQ lives on the input strip, before any track (#3)
			\hp, (~cfgIn ? ())[("hp" ++ ch).asSymbol] ? 20,
			\lp, (~cfgIn ? ())[("lp" ++ ch).asSymbol] ? 19000],
			~grpTracks, \addToTail)
	});
	~tracks.do { |t, i| ~makeTrackSynth.value(t, i) };
	s.sync;

	~initVST.value;
	if (~hasVST) { ~vstBanksInit.value };   // four FX banks per track
	// MIDI must never be able to stop the engine: PortMidi fails to OPEN inputs on
	// Wine ("Host error") and on a Windows machine with no interface attached, and
	// the primitive unwinds the boot routine with it. The app then had no audio at
	// all because MIDI was unhappy.
	protect { ~initMIDI.value };

	"--- Looper OSS ------------------------------------------".postln;
	"tracks % | layers % | loop % s | max % s | VST %".format(
		~nTracks, ~maxLayers, ~loopSeconds.value.round(0.01), ~maxSeconds,
		if (~hasVST, "yes", "no")).postln;
};

// ------------------------------------------------------------- actions ------
(
	~stopRecSynths = { |t, fade = false|
		if (t[\nextRecSynth].notNil) {
			t[\nextRecSynth].set(\recOn, 0, \killNow, 1);
			t[\nextRecSynth] = nil;
		};
		if (t[\recSynth].notNil) {
			if (fade) {
				// 3 ms punch-out ramp into the buffer, then self-free 20 ms later
				t[\recSynth].set(\recOn, 0, \freeNow, 1);
			} {
				t[\recSynth].set(\recOn, 0, \killNow, 1);
			};
			t[\recSynth] = nil;
		};
	};

	~startRec = { |t, fromWrap = false, isAutoDub = false|
		~state[\gridOn] = 1; ~applyRate.value;     // a take needs the clock
		if (t[\layerCount] < ~maxLayers) {
			var li  = t[\layerCount];
			var buf = t[\bufs][li];
			var ph  = ((~state[\phase] ? 0) * t[\loopRatio]) % 1;
			var needPasses = 1;
			var stopAtWrap = 0;
			var rec0, rec1, nextBuf;
			~stopRecSynths.value(t, false);
			if (li == 0) {
				// first layer freezes this track's sample length => varispeed later
				t[\contentLen] = ~contentLenNow.value(t);
				t[\synth].set(\contentLen, t[\contentLen]);
				stopAtWrap = (~state[\autoClose] ? 1);
				// Pre-roll guard: tapping REC in the final quarter of the loop
				// (anticipating beat 1) must not auto-close 0.2 s later and split
				// the take across two buffers.
				if (fromWrap.not && { (~state[\quantizeStart] ? 0) == 0 } && { ph > 0.75 }) {
					needPasses = 2;
				};
			};
			// Erasing this layer invalidates every redo above it: the content those
			// layers pointed at is gone, so a later REDO would restore a gain for an
			// empty buffer and the track would look like it lost a take. The undo
			// stack is a property of the buffers, not a counter.
			t[\undone] = 0;
			t[\gains][li] = 0;
			t[\needPasses] = needPasses;
			t[\autoDubTake] = isAutoDub;
			t[\synth].set(
				~gainKeys[li], 0,
				\recOn, 1, \playing, 1,
				\recL0, if (li == 0, 1, 0),
				\needPasses, needPasses,
				\t_recTrig, 1
			);
			// Spawn \ld_rec atomically via buf.zero's completionMessage so /b_zero
			// on the NRT thread can never race and erase the start of the take.
			rec0 = Synth.basicNew(\ld_rec, s);
			buf.zero(rec0.newMsg(t[\synth], [
				\recBus, ~recBus.index + (t[\idx] * 3),
				\buf, buf.bufnum,
				\contentLen, t[\contentLen],
				\recOn, 1,
				\stopAtWrap, stopAtWrap,
				\waitWraps, 0,
				\needPasses, needPasses
			], \addAfter));
			t[\recSynth] = rec0;
			// Seamless autoDub handoff: pre-zero layer 1 and arm a second \ld_rec
			// that starts writing on the exact wrap sample rec0 stops, eliminating
			// both the 256-sample gap at the start of layer 1 and any read/write race.
			if ((li == 0) && { stopAtWrap == 1 } && { (~state[\autoDub] ? 1) == 1 }
				&& { (li + 1) < ~maxLayers }) {
				nextBuf = t[\bufs][li + 1];
				rec1 = Synth.basicNew(\ld_rec, s);
				nextBuf.zero(rec1.newMsg(t[\synth], [
					\recBus, ~recBus.index + (t[\idx] * 3),
					\buf, nextBuf.bufnum,
					\contentLen, t[\contentLen],
					\recOn, 1,
					\stopAtWrap, 0,
					\waitWraps, needPasses,
					\needPasses, 999999
				], \addAfter));
				t[\nextRecSynth] = rec1;
			};
			t[\recOn] = 1; t[\playing] = 1; t[\state] = 1;
			t[\passes] = 0;
			t[\recPeak] = 0;
		};
	};

	~commit = { |t, atBoundary = false|
		var li = t[\layerCount];
		var dropSilentAuto = false;
		if (t[\recOn] == 1) {
			if (atBoundary) {
				// rec0 already stopped and freed itself on the exact wrap sample
				t[\recSynth] = nil;
				t[\synth].set(\recOn, 0, \recL0, 0);
			} {
				// punch-out mid-pass: 3 ms fade-out into buffer, then self-free
				~stopRecSynths.value(t, true);
				t[\synth].set(\recOn, 0, \recL0, 0);
			};
			t[\recOn] = 0;
			// If autoDub automatically rolled into an extra layer and the user
			// tapped stop slightly late without playing anything into it, drop
			// that silent extra layer instead of wasting a layer slot.
			dropSilentAuto = atBoundary.not && { t[\autoDubTake] == true }
				&& { li > 0 } && { (t[\recPeak] ? 0) < 0.005 };
			t[\autoDubTake] = false;
			if (dropSilentAuto) {
				t[\gains][li] = 0;
				t[\synth].set(~gainKeys[li], 0);
				t[\state] = 2;
			} {
				t[\layerCount] = li + 1;
				t[\undone] = 0;
				t[\gains][li] = 1;
				t[\synth].set(~gainKeys[li], 1);
				if ((~state[\overdubMode] ? 0) == 1) {
					// REPLACE: this take covers the ones below it. The content stays in
					// the buffers, so undo puts it back.
					~maxLayers.do { |k|
						if (k < li) { t[\gains][k] = 0; t[\synth].set(~gainKeys[k], 0) };
					};
					// ... but a take that recorded NOTHING must not silence the track.
					if ((li > 0) && { (t[\recPeak] ? 0) < 0.01 }) {
						t[\layerCount] = li;
						t[\gains][li] = 0;
						t[\synth].set(~gainKeys[li], 0);
						~maxLayers.do { |k|
							if (k < li) {
								t[\gains][k] = 1;
								t[\synth].set(~gainKeys[k], 1);
							};
						};
						t[\state] = if (li > 0, 2, 0);
						~bridge.sendMsg('/ldsilent', t[\idx] ? 0, li);
					};
				};
				t[\state] = 2;
			};
		};
	};

	// MARK BACK: jump straight to a bookmarked layer count instead of stepping
	// down one layer at a time. Everything above the mark is gated but kept, so
	// redo still walks it back.
	// MARK BACK bookmarks the current layer count; the layers above the
	// mark are gated but kept, so redo still walks them back.
	~setMark = { |t| t[\mark] = t[\layerCount].max(1) };

	// step-sequence pattern: eight values 0..1, written as one setn
	~setSeq = { |i, csv|
		var vals = csv.asString.split($,).collect { |v| v.asFloat.clip(0, 1) };
		if (~seqBufs.notNil && (i >= 0) && (i < ~seqBufs.size)) {
			~seqBufs[i].setn(0, vals.keep(8));
		};
	};

	~markBack = { |t|
		var m = (t[\mark] ? 1).clip(0, ~maxLayers);
		~commit.value(t);
		if (t[\layerCount] > m) {
			~maxLayers.do { |k|
				if (k >= m) { t[\gains][k] = 0; t[\synth].set(~gainKeys[k], 0) };
			};
			t[\undone] = t[\undone] + (t[\layerCount] - m);
			t[\layerCount] = m;
			t[\state] = if (m > 0, 2, 0);
		};
	};

	~stopTrack = { |t|
		~commit.value(t);          // also clears recOn, so the dry input goes away
		t[\synth].set(\playing, 0);
		t[\playing] = 0;
		t[\state] = if (t[\layerCount] > 0, 3, 0);
	};

	// The track button plays and stops. It does NOT start an overdub: on the
	// hardware that is a separate DUB action, and pressing a playing track to make
	// a transition must stop it, not silently start recording.
	~press = { |t|
		if (t[\recOn] == 1) {
			~commit.value(t);
		} {
			if (t[\playing] == 1) {
				~stopTrack.value(t);
			} {
				if (t[\layerCount] > 0) {
					t[\playing] = 1; t[\synth].set(\playing, 1); t[\state] = 2;
				} {
					~startRec.value(t);
				};
			};
		};
	};

	// explicit overdub
	~dub = { |t|
		if (t[\recOn] == 1) { ~commit.value(t) } { ~startRec.value(t) };
	};

	~clearTrack = { |t|
		~stopRecSynths.value(t, false);
		t[\synth].set(\recOn, 0, \recL0, 0, \playing, 0);
		~maxLayers.do { |li| t[\synth].set(~gainKeys[li], 0) };
		t[\gains] = Array.fill(~maxLayers, 0);
		t[\layerCount] = 0; t[\undone] = 0; t[\passes] = 0;
		t[\autoDubTake] = false;
		t[\recOn] = 0; t[\playing] = 0; t[\state] = 0;
		t[\contentLen] = ~contentLenNow.value(t);
		t[\synth].set(\contentLen, t[\contentLen]);
		// the user erased the last material: drop the autosave with it, so a
		// stopped session cannot come back
		if (~anyLoops.value.not && ((~loading ? false) != true)) {
			~clearAutosave.value;
		};
	};

	~undo = { |t|
		~commit.value(t);
		if (t[\layerCount] > 0) {
			var li = t[\layerCount] - 1;
			t[\layerCount] = li;
			t[\gains][li] = 0;
			t[\synth].set(~gainKeys[li], 0);
					t[\undone] = t[\undone] + 1;
					// REPLACE mode mutes the layers a new take covered; undo brings
					// them straight back, because the content was never erased.
					~maxLayers.do { |k|
						if (k < li) { t[\gains][k] = 1; t[\synth].set(~gainKeys[k], 1) };
					};
					t[\state] = if (li > 0, 2, 0);
					// An empty stack is a stopped track. Leaving `playing` on made the
					// next press STOP instead of record, while the state said "empty".
					if (li == 0) {
						t[\playing] = 0;
						t[\synth].set(\playing, 0);
					};
		};
	};

	~redo = { |t|
		// Never while a take is open: the write head is on layer `layerCount`,
		// so promoting it would commit the take into the wrong buffer.
		if ((t[\recOn] == 0) && (t[\layerCount] < ~maxLayers) && (t[\undone] > 0)) {
			var li = t[\layerCount];
			t[\gains][li] = 1;
			t[\synth].set(~gainKeys[li], 1);
			t[\layerCount] = li + 1;
			t[\undone] = t[\undone] - 1;
			t[\state] = 2;
		};
	};

	// BOUNCE IN: merge tracks that have layers into one, as a single layer.
	// `srcIdx` nil = every track (the hardware's Bounce In); a list = only those,
	// so two of five can be joined and the other three left alone (#6).
	~bounce = { |dstIdx, srcIdx|
		var dst = ~tracks[dstIdx];
		var srcs, bufs = [], gains = [], secs, args, synth, nSrc = 1;
		// No `^` anywhere here: this runs from an OSC responder, and a non-local
		// return unwinds that thread without an error (AGENTS.md rule 8).
		if (dst.notNil) {
		srcs = if (srcIdx.notNil) {
			srcIdx.collect { |k| ~tracks[k.asInteger] }.select { |t|
				t.notNil && (t[\layerCount] > 0)
			};
		} {
			~tracks.select { |t| t[\layerCount] > 0 };
		};
		if (srcs.notEmpty) {
		secs = ~loopSeconds.value;
		srcs.do { |t|
			t[\bufs].do { |b, li|
				if (li < t[\layerCount]) {
					bufs = bufs ++ [b.bufnum];
					gains = gains ++ [t[\gains][li]];
				};
			};
		};
		nSrc = bufs.size;
		while { bufs.size < 8 } { bufs = bufs ++ [0]; gains = gains ++ [0] };
		bufs = bufs.keep(8); gains = gains.keep(8);
		// stop the destination: its unconditional write-back would clobber the sum
		dst[\synth].free; dst[\meterSynth].free; dst[\autoSynth].free;
		dst[\playing] = 0; dst[\recOn] = 0;
		args = [\dst, dst[\bufs][0].bufnum, \len, dst[\contentLen], \secs, secs,
			\sources, nSrc];
		8.do { |k|
			args = args ++ [("b" ++ k).asSymbol, bufs[k], ("g" ++ k).asSymbol, gains[k]];
		};
		synth = Synth(\ld_bounce, args, ~grpTracks, \addToTail);
		fork {
			(secs + 0.4).wait;
			synth.free;
			// the destination is now exactly one layer: the sum
			dst[\bufs].do { |b, li| if (li > 0) { b.zero } };
			dst[\gains] = Array.fill(~maxLayers, 0);
			dst[\gains][0] = 1;
			dst[\layerCount] = 1; dst[\undone] = 0;
			dst[\recOn] = 0; dst[\playing] = 1; dst[\state] = 2;
			dst[\contentLen] = ~contentLenNow.value(dst);
			srcs.do { |t|
				if (t !== dst) {
					if (t[\synth].notNil) {
						~stopRecSynths.value(t, false);
						~maxLayers.do { |li|
							t[\synth].set(~gainKeys[li], 0);
						};
						t[\synth].set(\playing, 0, \recOn, 0, \recL0, 0);
					};
					t[\gains] = Array.fill(~maxLayers, 0);
					t[\layerCount] = 0; t[\undone] = 0;
					t[\recOn] = 0; t[\playing] = 0; t[\state] = 0;
				};
			};
			~makeTrackSynth.value(dst, dstIdx);
			~bridge.sendMsg('/ldbounce', dstIdx);
		};
		};
		};
	};

	// MERGE LAYERS (#6): the four layers of one track become one. Same sum the
	// bounce uses, with the track's own buffers as the sources; the destination is
	// b0, which is also a source, and the read is a dependency of the write so the
	// pass is safe. DESTRUCTIVE -- b1..b3 are zeroed when it finishes -- because the
	// layer stack has no spare slot to keep the originals in; the UI asks first.
	~mergeLayers = { |i|
		var t = ~tracks[i];
		var bufs = [], gains = [], secs, args, synth, wasPlaying;
		if ((t.notNil) && (t[\layerCount] > 1) && (t[\recOn] == 0)) {
			secs = ~loopSeconds.value;
			wasPlaying = t[\playing];
			t[\bufs].do { |b, li|
				bufs = bufs ++ [b.bufnum];
				gains = gains ++ [if (li < t[\layerCount], { t[\gains][li] }, { 0 })];
			};
			while { bufs.size < 8 } { bufs = bufs ++ [0]; gains = gains ++ [0] };
			bufs = bufs.keep(8); gains = gains.keep(8);
			// stop the track first: its unconditional write-back would clobber the sum
			t[\synth].free; t[\meterSynth].free; t[\autoSynth].free;
			t[\playing] = 0; t[\recOn] = 0;
			args = [\dst, t[\bufs][0].bufnum, \len, t[\contentLen], \secs, secs,
				\sources, t[\layerCount]];   // headroom: the sum of N layers / N
			8.do { |k|
				args = args ++ [("b" ++ k).asSymbol, bufs[k], ("g" ++ k).asSymbol, gains[k]];
			};
			synth = Synth(\ld_bounce, args, ~grpTracks, \addToTail);
			fork {
				(secs + 0.4).wait;
				synth.free;
				t[\bufs].do { |b, li| if (li > 0) { b.zero } };
				t[\gains] = Array.fill(~maxLayers, 0);
				t[\gains][0] = 1;
				t[\layerCount] = 1; t[\undone] = 0;
				t[\recOn] = 0;
				t[\playing] = wasPlaying;
				t[\state] = if (wasPlaying == 1, 2, 3);
				t[\contentLen] = ~contentLenNow.value(t);
				~makeTrackSynth.value(t, i);
				~bridge.sendMsg('/ldmerged', i, 1);
			};
		} {
			~bridge.sendMsg('/ldmerged', i, 0);
		};
	};

	// MERGE TRACKS (#6): the mix already happens at playback, so joining two
	// tracks needs no arithmetic at all. The source's layers are copied into the
	// destination's free layer slots with a server-side memcpy -- instant,
	// lossless, and it cannot sum past full scale because the layers stay
	// separate. There is no summing fallback any more: a merge must never take a
	// loop pass, and it must never start one behind the player's back.
	//
	// Different loop lengths are not a problem: the destination's slot is zeroed
	// and the source's own content is copied into it, so a shorter take leaves
	// silence after it (exactly what recording it there would do) and a longer
	// one is truncated to the phrase. If there is no free slot, the merge is
	// refused with ok=2 and the UI says "flatten first".
	~mergeTracks = { |dstIdx, srcIdxs|
		var dst = ~tracks[dstIdx];
		if (dst.notNil) {
			var srcs = (srcIdxs ? []).collect { |k| ~tracks[k.asInteger] }
				.select { |t| t.notNil && (t !== dst) && (t[\layerCount] > 0) };
			if (srcs.isEmpty) {
				~bridge.sendMsg('/ldmerged', dstIdx, 0);
			} {
				var need = srcs.inject(0) { |acc, t| acc + t[\layerCount] };
				// no free slot: refuse, do not fall back to a summing pass
				if (dst[\layerCount] + need > ~maxLayers) {
					~bridge.sendMsg('/ldmerged', dstIdx, 2);
				} {
					var li = dst[\layerCount];
					// every writer off for the copy: they write their buffers back
					// every sample and would clobber it
					dst[\synth].free; dst[\meterSynth].free; dst[\autoSynth].free;
					srcs.do { |t|
						t[\synth].free; t[\meterSynth].free; t[\autoSynth].free;
						t[\bufs].do { |b, k|
							if (k < t[\layerCount]) {
								// zero the slot first, then copy the source's own
								// content: a shorter loop leaves silence after it, a
								// longer one is truncated to the phrase (invariant 6:
								// copyData(receiver, dstStart, srcStart, count))
								var n = t[\contentLen].asInteger
									.min(dst[\contentLen].asInteger);
								dst[\bufs][li].zero;
								b.copyData(dst[\bufs][li], 0, 0, n.max(1));
								dst[\gains][li] = t[\gains][k];
								li = li + 1;
							};
						};
						t[\gains] = Array.fill(~maxLayers, 0);
						t[\layerCount] = 0; t[\undone] = 0;
						t[\recOn] = 0; t[\playing] = 0; t[\state] = 0;
					};
					dst[\layerCount] = li;
					dst[\undone] = 0;
					dst[\state] = if (dst[\playing] == 1, 2, 3);
					~makeTrackSynth.value(dst, dstIdx);
					srcs.do { |t| ~makeTrackSynth.value(t, ~tracks.indexOf(t)) };
					~bridge.sendMsg('/ldmerged', dstIdx, 1);
				};
			};
		};
	};

	// TRACK COPY (#3): buffers and layer state, like the bounce, without the sum.
	// Buffer:copyData(buf, dstStartAt, srcStartAt, numSamples) -- receiver is the
	// source, and the arg order is not the obvious one (AGENTS invariant 6).
	~copyTrack = { |src, dstIdx|
		var s = ~tracks[src], d = ~tracks[dstIdx];
		if ((s.notNil) && (d.notNil) && (s !== d) && (s[\layerCount] > 0)) {
			var n = s[\contentLen].asInteger;
			// stop both write-backs for the pass, or they clobber the copy
			d[\synth].free; d[\meterSynth].free; d[\autoSynth].free;
			s[\synth].free; s[\meterSynth].free; s[\autoSynth].free;
			d[\bufs].do { |b, li| b.zero };
			s[\bufs].do { |b, li|
				if (li < s[\layerCount]) { b.copyData(d[\bufs][li], 0, 0, n) };
			};
			d[\layerCount] = s[\layerCount];
			d[\undone] = 0;
			d[\gains] = s[\gains].copy;
			d[\contentLen] = s[\contentLen];
			d[\playing] = s[\playing];
			d[\recOn] = 0;
			d[\state] = if (d[\layerCount] > 0, if (d[\playing] == 1, 2, 3), 0);
			~makeTrackSynth.value(s, src);
			~makeTrackSynth.value(d, dstIdx);
			~bridge.sendMsg('/ldcopied', src, dstIdx);
		};
	};

	// TRACK SWAP (#3): three copies per layer through the spare buffer, state included.
	~swapTracks = { |ia, ib|
		var a = ~tracks[ia], b = ~tracks[ib];
		if ((a.notNil) && (b.notNil) && (a !== b)) {
			var n = a[\contentLen].max(b[\contentLen]).asInteger.min(~maxFrames);
			var la = a[\layerCount], lb = b[\layerCount];
			var ga = a[\gains].copy, gb = b[\gains].copy;
			var pa = a[\playing], pb = b[\playing];
			var ca = a[\contentLen], cb = b[\contentLen];
			~stopRecSynths.value(a, false);
			~stopRecSynths.value(b, false);
			a[\synth].free; a[\meterSynth].free; a[\autoSynth].free;
			b[\synth].free; b[\meterSynth].free; b[\autoSynth].free;
			~maxLayers.do { |li|
				a[\bufs][li].copyData(~scratch, 0, 0, n);          // a[li] -> spare
				b[\bufs][li].copyData(a[\bufs][li], 0, 0, n);      // b[li] -> a[li]
				~scratch.copyData(b[\bufs][li], 0, 0, n);          // spare -> b[li]
			};
			a[\layerCount] = lb; b[\layerCount] = la;
			a[\gains] = gb; b[\gains] = ga;
			a[\playing] = pb; b[\playing] = pa;
			a[\contentLen] = cb; b[\contentLen] = ca;
			a[\recOn] = 0; b[\recOn] = 0;
			a[\state] = if (lb > 0, if (pb == 1, 2, 3), 0);
			b[\state] = if (la > 0, if (pa == 1, 2, 3), 0);
			a[\undone] = 0; b[\undone] = 0;
			~makeTrackSynth.value(a, ia);
			~makeTrackSynth.value(b, ib);
			~bridge.sendMsg('/ldcopied', ia, ib);
		};
	};

	// dub mode: the material being dubbed over loses dubDecay of its gain per
	// loop pass. Per TRACK, and only while that track is playing: this used to
	// walk every track and every layer, so a loop the player was not touching
	// faded on its own, and the layer being recorded faded as it was built.
	~dubPass = {
		if (~state[\dubDecay] > 0.001) {
			var f = 1 - ~state[\dubDecay].clip(0, 0.95);
			~tracks.do { |t|
				if ((t[\playing] == 1) && (t[\layerCount] > 0)) {
					~maxLayers.do { |li|
						// never the layer the write head is on
						if ((li < t[\layerCount]) && (t[\gains][li] > 0.0005)) {
							t[\gains][li] = t[\gains][li] * f;
							t[\synth].set(~gainKeys[li], t[\gains][li]);
						};
					};
				};
			};
		};
	};

	~setGlobal = { |key, v|
		switch (key,
			"bpm", {
				if (v > 0) {
					~state[\bpm] = v;
					~applyRate.value;
					~tracks.do { |t|
						t[\synth].set(\beatLen, ~beatSeconds.value, \loopSec, ~loopSeconds.value);
						if (t[\layerCount] == 0) {
							t[\contentLen] = ~contentLenNow.value(t);
							t[\synth].set(\contentLen, t[\contentLen]);
						};
					};
				};
			},
			"bars", {
				~state[\bars] = v.asInteger.max(1);
				~transport.set(\bars, ~state[\bars]);
				~applyRate.value;
				~tracks.do { |t|
					t[\synth].set(\loopSec, ~loopSeconds.value);
					if (t[\layerCount] == 0) {
						t[\contentLen] = ~contentLenNow.value(t);
						t[\synth].set(\contentLen, t[\contentLen]);
					};
				};
			},
			"beatsPerBar", {
				~state[\beatsPerBar] = v.asInteger.clip(1, 16);
				~transport.set(\beatsPerBar, ~state[\beatsPerBar]);
				~applyRate.value;
				~tracks.do { |t| t[\synth].set(\loopSec, ~loopSeconds.value) };
			},
			"metro",       { ~state[\metro] = v.asInteger; ~transport.set(\metro, ~state[\metro]) },
			"countIn",     { ~state[\countIn] = v.asInteger.clip(0, 8) },
			"masterVol",   { ~state[\masterVol] = v; ~master.set(\vol, v) },
			"clickVol",    { ~state[\clickVol] = v; ~master.set(\clickVol, v) },
			"revMix",      { ~state[\revMix] = v; ~master.set(\revMix, v) },
			"room",        { ~state[\room] = v; ~master.set(\room, v); ~master.set(\damp, 1 - v) },
			"masterHp",    { ~state[\masterHp] = v; ~master.set(\masterHp, v) },
			"masterLp",    { ~state[\masterLp] = v; ~master.set(\masterLp, v) },
			// #7 performance controls. dj is bipolar: 0 is an exact bypass,
			// negative sweeps a low pass down, positive a high pass up.
			"dj",          { ~state[\dj] = v.clip(-1, 1); ~master.set(\dj, ~state[\dj]) },
			"link",        { if (~linkOn.notNil) {
				if (v > 0.5, { ~linkOn.value }, { ~linkOff.value })
			} },
			"djRes",       { ~state[\djRes] = v.clip(0, 1);
				~master.set(\djRes, ~state[\djRes]) },
			"fx1Type",     { ~master.set(\fx1Type, v.asInteger.clip(0, 4)) },
			"fx1A",        { ~master.set(\fx1A, v.clip(0, 1)) },
			"fx1B",        { ~master.set(\fx1B, v.clip(0, 1)) },
			"fx2Type",     { ~master.set(\fx2Type, v.asInteger.clip(0, 4)) },
			"fx2A",        { ~master.set(\fx2A, v.clip(0, 1)) },
			"fx2B",        { ~master.set(\fx2B, v.clip(0, 1)) },
			"xfadeMs",     {
				~state[\xfadeMs] = v.clip(0.1, 50);
				~tracks.do { |t| t[\synth].set(\xfade, ~xfadeFrames.value) };
			},
			"recordOffset", {
				~state[\recordOffset] = v.asInteger.clip(-8192, 8192);
				~tracks.do { |t| t[\synth].set(\recordOffset, ~state[\recordOffset]) };
			},
			"dubDecay",    { ~state[\dubDecay] = v.clip(0, 0.95) },
			"monitor",     {
				// dry input heard while recording: 0 = hear only the loop
				~state[\monitor] = v.clip(0, 1.5);
				~tracks.do { |t| t[\synth].set(\monitor, ~state[\monitor]) };
			},
			"autoClose",   { ~state[\autoClose] = v.asInteger;
				~tracks.do { |t| t[\synth].set(\autoClose, v.asInteger) } },
			"autoDub",     { ~state[\autoDub] = v.asInteger },
			"autosave",    {
				~state[\autosave] = v.asInteger;
				if (v.asInteger == 0) { ~clearAutosave.value };
			},
			"quantizeStart", { ~state[\quantizeStart] = v.asInteger },
			"overdubMode", { ~state[\overdubMode] = v.asInteger.clip(0, 1) },
			"busA", { ~state[\busA] = v; ~busGains[0] = v; ~master !? { |m| m.set(\gA, v) } },
			"busB", { ~state[\busB] = v; ~busGains[1] = v; ~master !? { |m| m.set(\gB, v) } },
			"busC", { ~state[\busC] = v; ~busGains[2] = v; ~master !? { |m| m.set(\gC, v) } },
			"rhythmOn",      { ~rhythmSet.value(v, ~state[\rhythmKit], ~state[\rhythmPattern]) },
			"rhythmCue",    { ~state[\rhythmCue] = v.clip(0, 1);
				~rhythmSynth.set(\cueOn, ~state[\rhythmCue]) },
			"rhythmKit",      { ~rhythmSet.value(~state[\rhythmOn], v, ~state[\rhythmPattern]) },
			"rhythmPattern",  { ~rhythmSet.value(~state[\rhythmOn], ~state[\rhythmKit], v) },
			"sel",         { ~state[\sel] = v.asInteger }
		);
	};

	~setTrack = { |i, key, v|
		var t = ~tracks[i];
		var handled = false;
		if (t.notNil) {
			// #3: keys that need more than "push the arg at the track synth"
			if (key == "autoArm") {
				// the threshold recorder is its own small def, so the arm switch
				// has to go to THAT synth, not the track synth -- nothing set it
				// before, which is why Auto Rec looked implemented but was not
				t[\autoArm] = v.asInteger.clip(0, 1);
				if (t[\autoSynth].notNil) { t[\autoSynth].set(\arm, t[\autoArm]) };
				handled = true;
			};
			if (key == "oneshot") {
				t[\oneshot] = v.asInteger.clip(0, 1);
				handled = true;
			};
			if (key == "lmute") {
				// per-layer mute: the layer gains ARE the mixer, so this uses the
				// same mechanism undo does instead of a second volume stage
				var li = v.asInteger.clip(0, ~maxLayers - 1);
				var on = if (t[\gains][li] > 0.0005, { 0 }, { 1 });
				t[\gains][li] = on;
				t[\synth].set(~gainKeys[li], on);
				handled = true;
			};
			if (handled.not) {
			if (key == "route") {
				var base;
				t[\route] = v.asInteger.clip(0, 2);
				base = ~busFor.value(t[\route]) + (i * 2);
				t[\synth].set(\outBus, base);
				if (t[\meterSynth].notNil) { t[\meterSynth].set(\bus, base) };
			} {
			if (key == "loopRatio") {
				t[\loopRatio] = v.asInteger.clip(1, 8);
				t[\synth].set(\loopRatio, t[\loopRatio]);
				if (t[\layerCount] == 0) {
					t[\contentLen] = ~contentLenNow.value(t);
					t[\synth].set(\contentLen, t[\contentLen]);
				};
			} {
				if (key == "delayBeats") {
					t[\delayBeats] = v;
					t[\synth].set(\delayBeats, v, \beatLen, ~beatSeconds.value);
				} {
					~pushTrack.value(t, key, v);
				};
			};
			};
			};
		};
	};

	~applySet = { |path, v|
		var parts = path.asString.split($.);
		var head  = parts[0];
		if (head == "g") {
			~setGlobal.value(parts[1..].join($.), v);
		} {
			~setTrack.value(head[1..].asInteger, parts[1..].join($.), v);
		};
	};

	~act = { |action, i|
		var t;
		if (i.isKindOf(Integer) && { i >= 0 } && { i < ~tracks.size }) { t = ~tracks[i] };
		switch (action.asString,
			"press",  { if (t.notNil) { ~press.value(t) } },
			"dub",    { if (t.notNil) { ~dub.value(t) } },
			"stop",   { if (t.notNil) { ~stopTrack.value(t) } },
			"clear",  { if (t.notNil) { ~clearTrack.value(t) } },
			"clearAll", {
				// wipe every track in one gesture. ~clearTrack drops the autosave
				// once the last loop is gone, so a reset cannot come back on the
				// next start.
				~tracks.do { |tr| ~clearTrack.value(tr) };
				~state[\gridOn] = 0; ~applyRate.value;
			},
			"undo",   { if (t.notNil) { ~undo.value(t) } },
			"redo",   { if (t.notNil) { ~redo.value(t) } },
			"mark",   { if (t.notNil) { ~setMark.value(t) } },
			"markBack", { if (t.notNil) { ~markBack.value(t) } },
			"bounce", { ~bounce.value(i.asInteger) },
			"mergeLayers", { ~mergeLayers.value(i.asInteger) },
			"stopAll",{
				~tracks.do { |tr| ~stopTrack.value(tr) };
				~state[\gridOn] = 0; ~applyRate.value;    // playhead + click stop
			},
			"shutdown", {
				// asked by the bridge when the UI has gone away
				"Looper OSS: shutting down".postln;
				s.quit;
				0.exit;
			},
			"reboot", {
				// the device must be free before the next scsynth starts, so quit,
				// let the process die, and only then ask the launcher to restart us
				"reboot requested".postln;
				fork { s.quit; 2.5.wait; 42.exit };
			},
			"save",   { ~saveSession.value(i.asInteger) },
			"load",   { ~loadSession.value(i.asInteger) },
			"export", { ~exportMix.value(30) }
		);
	};
);

// ---------------------------------------------------------------- session ---
(
	~sessionRoot = "sessions".standardizePath;
	~exportCount = 0;

	// one writer for slots and the autosave: dir + a tag (negative = autosave)
	~writeSession = { |dir, tag|
		var written = 0;
		File.mkdir(~sessionRoot);
		File.mkdir(dir);
		fork {
			~tracks.do { |t, i|
				var n = t[\layerCount];
				~maxLayers.do { |li|
					var f = dir +/+ ("t%_l%.wav".format(i, li));
					if (li < n) {
						t[\bufs][li].write(f, "WAV", "float", t[\contentLen]);
						written = written + 1;
					} {
						if (File.exists(f)) { File.delete(f) };
					};
				};
			};
			s.sync;
			~vstSaveState.value(dir);
			~bridge.sendMsg('/ldsaved', tag, written, dir);
		};
	};

	~saveSession = { |slot|
		~writeSession.value(~sessionRoot +/+ ("slot" ++ slot), slot.asInteger);
	};

	~autosaveDir = { ~sessionRoot +/+ "autosave" };
	~autosaveSig = nil;

	// A cleared track must clear its autosave too, or a stopped session brings
	// back the layers you just erased on the next start.
	~clearAutosave = {
		var dir = ~autosaveDir.value;
		~tracks.do { |t, i|
			~maxLayers.do { |li|
				var f = dir +/+ ("t%_l%.wav".format(i, li));
				if (File.exists(f)) { File.delete(f) };
			};
		};
		if (File.exists(dir +/+ "session.json")) { File.delete(dir +/+ "session.json") };
		if (File.exists(dir +/+ "vst.txt")) { File.delete(dir +/+ "vst.txt") };
		~autosaveSig = nil;
	};

	// called once a second: save when the layer structure changed and nothing is
	// being recorded, so a crash costs at most one layer
	~autosaveTick = {
		var sig = ~tracks.collect { |t| t[\layerCount] }.join("-");
		// No "is anything recording?" guard: with autoDub a track can be recording
		// continuously, which made autosave never fire. Only *committed* layers are
		// written anyway, so a take in progress is simply not part of the snapshot.
		if (((~state[\autosave] ? 1) == 1) && (sig != ~autosaveSig)) {
			~autosaveSig = sig;
			// save only. Deleting here once wiped an autosave that was still being
			// recovered; clearing is now a consequence of an explicit clear.
			if (~tracks.any { |t| t[\layerCount] > 0 }) {
				~writeSession.value(~autosaveDir.value, -1);
			};
		};
	};

	~loadSessionDir = { |dir, tag|
				if (File.exists(dir).not) {
			~bridge.sendMsg('/ldloaderr', tag, "no session");
		} {
			fork {
				var loaded = 0;
				~loading = true;                 // keep ~clearTrack off the autosave
				~tracks.do { |t, i|
					var frames, n = 0;
					~clearTrack.value(t);
					~maxLayers.do { |li|
						var f = dir +/+ ("t%_l%.wav".format(i, li));
						var tmp;
						if (File.exists(f)) {
							tmp = Buffer.read(s, f);
							s.sync;
							if (tmp.numFrames.isNil || (tmp.numFrames < 1)) {
								// an interrupted save: skip it rather than fail the load
								tmp.free;
								tmp = nil;
							};
						};
						if (tmp.notNil) {
							if (frames.isNil) {
								frames = tmp.numFrames.min(~maxFrames);
							};
							// Wipe the whole layer first. Playback interpolates a few
							// samples past the loop end, and a shorter loop loaded into a
							// buffer that held a longer one leaves real audio there --
							// audible as garbage on the loop point after a restart.
							t[\bufs][li].zero;
							// copyData(dest, dstStart, srcStart, numSamples) -- the
							// arg order is easy to get wrong and silently copies 0
							tmp.copyData(t[\bufs][li], 0, 0, frames.min(tmp.numFrames));
							tmp.free;
							n = li + 1;
							loaded = loaded + 1;
						};
					};
					s.sync;
					if (n > 0) {
						t[\contentLen] = frames;
						t[\layerCount] = n;
						t[\gains] = Array.fill(~maxLayers, { |li| if (li < n, 1, 0) });
						~maxLayers.do { |li| t[\synth].set(~gainKeys[li], t[\gains][li]) };
						// An autosave recovery (tag < 0) restores the layers but does NOT
						// start playing: opening the app must never blast the last session
						// at you. An explicit slot load (tag >= 0) does start playing.
						t[\synth].set(\contentLen, frames, \recOn, 0,
							\playing, if (tag >= 0, 1, 0));
						t[\playing] = if (tag >= 0, 1, 0);
						t[\state] = if (tag >= 0, 2, 3);
					};
				};
				~vstLoadState.value(dir);
				~loading = false;
				~autosaveSig = ~tracks.collect { |t| t[\layerCount] }.join("-");
				~bridge.sendMsg('/ldloaded', tag, loaded, dir);
			};
		};
	};

	// WAV import: drop a file in sessions/import/ and load it into a track as a
	// single layer. Channel 0 only -- a loop track is one channel wide.
	// readChannel's channel argument is an Integer: passing [0] compiles and then
	// silently never calls the action back (cost an afternoon).
	~importWAV = { |idx, name|
		var t = ~tracks[idx];
		var path = ~sessionRoot +/+ "import" +/+ name.asString;
		if (t.isNil) {
			~bridge.sendMsg('/ldimport', idx, name.asString, -1);
		} {
			Buffer.readChannel(s, path, 0, 0, -1, { |src|
				var n = 0;
				// `&&` is eager in sclang, and `nil > 0` throws: a failed read used
				// to kill the action instead of reporting "import failed". A block on
				// the right side is the lazy form (AGENTS invariant 28).
				if (src.notNil && { src.numFrames > 0 }) {
					n = src.numFrames.min(t[\contentLen]).asInteger;
					~stopRecSynths.value(t, false);
					~maxLayers.do { |li|
						t[\synth].set(~gainKeys[li], 0);
						t[\gains][li] = 0;
					};
					t[\bufs][0].zero;
					src.copyData(t[\bufs][0], 0, 0, n);
					t[\gains][0] = 1;
					t[\layerCount] = 1; t[\undone] = 0;
					t[\recOn] = 0; t[\playing] = 1; t[\state] = 2;
					t[\synth].set(~gainKeys[0], 1, \playing, 1, \recOn, 0, \recL0, 0);
				};
				if (src.notNil) { src.free };
				~bridge.sendMsg('/ldimport', idx, name.asString, n);
			});
		};
	};

	~loadSession = { |slot|
		~loadSessionDir.value(~sessionRoot +/+ ("slot" ++ slot), slot.asInteger);
	};
	~exportMix = { |seconds = 30|
		// Buffer.alloc is asynchronous. Creating the capture synth in the same
		// message meant it could run against a buffer the server had not
		// allocated yet -- BufDur read 0, Done fired after one block, and the
		// mixdown was written with a fraction of the audio in it. Allocate, wait
		// for the alloc, then start the capture.
		fork {
			var frames = (seconds * s.sampleRate).round.asInteger;
			File.mkdir(~sessionRoot);
			~captureBuf = Buffer.alloc(s, frames, 2);
			s.sync;
			// The capture must run AFTER the master writes its bus: audio buses
			// are cleared at the start of every block, so a synth in an earlier
			// group reads zeros.
			~captureSynth = Synth(\ld_capture, [\masterBus, ~masterBus,
				\buf, ~captureBuf, \doneId, 1, \secs, seconds],
				~grpMaster, \addToTail);
			~bridge.sendMsg('/ldcapturing', seconds);
		};
	};

	OSCdef(\ldCaptured, { |msg|
		var buf = ~captureBuf;
		if (buf.notNil) {
			var dir = ~sessionRoot +/+ "exports";
			var f;
			~exportCount = ~exportCount + 1;
			File.mkdir(dir);
			f = dir +/+ ("mixdown_%_%.wav".format(Date.getDate.stamp, ~exportCount));
			fork {
				buf.write(f, "WAV", "float");
				s.sync;
				buf.free;
				~captureBuf = nil;
				~bridge.sendMsg('/ldexported', f);
			};
		};
	}, '/ldcaptured');
);

// -------------------------------------------------------------------- vst ---
// Real implementation in engine/vst.scd, loaded only when the extension exists.
// These stubs must NOT overwrite it, hence the guard.
(
	if (~hasVST.not) {
		~vstPost = nil;
		~vstCount = { 0 };
		~initVST = { nil };
		~sendVSTList = { nil };
		~sendVSTCatalog = { nil };
		~vstOpen = { |trackIdx, slot, name| nil };
		~vstClose = { |trackIdx, slot| nil };
		~vstBypass = { |trackIdx, slot, on| nil };
		~vstEditor = { |trackIdx, slot| nil };
		~vstSaveState = { |dir| nil };
		~vstLoadState = { |dir| nil };
	};
);

// ------------------------------------------------------------------- midi ---
(
	~midiMap = [];
	~learnTarget = nil;
	~midiDevice = -1;          // -1 = listen to every source

	// MIDIIn has no `sources` in 3.14; MIDIClient holds the endpoint lists
	~midiSourcesCSV = {
		var out = "";
		protect {
			var srcs = MIDIClient.sources;
			if (srcs.notNil) {
				out = srcs.collect { |ep, i| "%|%".format(i, ep.name) }.join(";").asString;
			};
		};
		out
	};

	~sendMIDIDevices = {
		~bridge.sendMsg('/ldmididevs', ~midiSourcesCSV.value);
	};

	// standard tabletop/footswitch layout: 4 CCs per track + 3 global
	~midiDefault = {
		var m = List.new;
		8.do { |i|
			m.add((type: "cc", num: 20 + i, target: "t%.press".format(i)));
			m.add((type: "cc", num: 30 + i, target: "t%.undo".format(i)));
			m.add((type: "cc", num: 40 + i, target: "t%.stop".format(i)));
			m.add((type: "cc", num: 50 + i, target: "t%.clear".format(i)));
		};
		m.add((type: "cc", num: 60, target: "g.tap"));
		m.add((type: "cc", num: 61, target: "g.stopAll"));
		m.add((type: "cc", num: 62, target: "g.metro"));
		~midiMap = m.asArray;
		~sendMIDIMap.value;
	};

	~midiAccepts = { |src| (~midiDevice ? -1) < 0 or: { src == ~midiDevice } };

	~fireMIDI = { |target, val|
		var parts = target.asString.split($.);
		var head = parts[0];
		var verb = parts[1];
		if (head == "g") {
			switch (verb,
				"tap",     { ~tapTempo.value },
				"stopAll", { ~tracks.do { |t| ~stopTrack.value(t) } },
				"metro",   { ~setGlobal.value("metro", 1 - ~state[\metro]) }
			);
		} {
			var t = ~tracks[head[1..].asInteger];
			if (t.notNil) {
				switch (verb,
					"press", { if (val > 0) { ~press.value(t) } },
					"stop",  { if (val > 0) { ~stopTrack.value(t) } },
					"clear", { if (val > 0) { ~clearTrack.value(t) } },
					"undo",  { if (val > 0) { ~undo.value(t) } },
					"redo",  { if (val > 0) { ~redo.value(t) } },
					// a pedal can flatten a track's layers; the UI asks first
					"merge", { if (val > 0) { ~mergeLayers.value(head[1..].asInteger) } },
					// Auto Rec from a pedal: a note arms (or disarms) the threshold
					// recorder, so the first sound starts the take (documented in
					// CONTROLS as t{i}.auto -- it has to exist for that to be true)
					"auto",  { if (val > 0) {
						var idx = head[1..].asInteger;
						~setTrack.value(idx, "autoArm", 1 - (t[\autoArm] ? 0));
					} }
				);
			};
		};
	};

	~tapTempo = { |now|
		now = now ? Main.elapsedTime;
		~taps = (~taps ? []).select { |t| (now - t) < 2.2 }.add(now);
		if (~taps.size >= 2) {
			var avg = (~taps.last - ~taps.first) / (~taps.size - 1);
			~setGlobal.value("bpm", (60 / avg).round);
		};
	};

	~initMIDI = {
		if (~cfg[\midi].notNil) {
			~midiMap = ~parseMIDIMap.value(~cfg[\midi][\map]);
			~midiDevice = ~cfg[\midi][\device] ? -1;
		};
		// PortMidi can refuse to OPEN an input: inside Wine it is "Host error", and
		// on real Windows when no interface is attached. The primitive unwinds
		// whatever thread it runs in, so connect in its own thread: a dead MIDI
		// thread must not cost the user their audio (it did -- the engine never
		// finished booting and the app was silent with no obvious cause).
		fork {
			protect { MIDIClient.init };
			protect { MIDIIn.connectAll };
			};

MIDIdef.cc(\ldCC, { |val, num, chan, src|
			if (~midiAccepts.value(src)) {
				if (~learnTarget.notNil && (val > 0)) {
					var tgt = ~learnTarget;
					~learnTarget = nil;
					~midiMap = (~midiMap ? []).add((type: "cc", num: num, target: tgt));
					~bridge.sendMsg('/ldmidi', "learned", num.asInteger, tgt);
					~sendMIDIMap.value;
				} {
					(~midiMap ? []).do { |m|
						if ((m[\type] == "cc") && (m[\num] == num)) {
							~fireMIDI.value(m[\target], val);
						};
					};
				};
			};
		});

		// A note carries a gesture, so one pedal can press, hold and double-tap
		// and mean three things. Learning captures whichever you performed, so
		// choosing the gesture needs no extra UI.
		~noteAt = IdentityDictionary.new;
		~noteHold = IdentityDictionary.new;

		~fireGesture = { |num, gesture, val|
			(~midiMap ? []).do { |m|
				if ((m[\type] == "note") && (m[\num] == num)
					&& (((m[\gesture] ? "press") == gesture))) {
					~fireMIDI.value(m[\target], val);
				};
			};
		};

		~learnGesture = { |num, gesture|
			var taken = false;
			if (~learnTarget.notNil && (~learnNum == num)) {
				var tgt = ~learnTarget;
				~learnTarget = nil; ~learnNum = nil;
				~midiMap = (~midiMap ? []).add(
					(type: "note", num: num, target: tgt, gesture: gesture));
				~bridge.sendMsg('/ldmidi', "learned", num.asInteger, tgt, gesture);
				~sendMIDIMap.value;
				taken = true;
			};
			taken
		};

		MIDIdef.noteOn(\ldNote, { |val, num, chan, src|
			if (~midiAccepts.value(src)) {
				var now = Main.elapsedTime;
				var downAt = ~noteAt[num];
				if (~learnTarget.notNil) { ~learnNum = num };
				// `&&` is eager in sclang (AGENTS invariant 28): a double tap clears
				// ~noteAt[num], so the noteOff that follows subtracted from nil and
				// killed the MIDI responder thread for the rest of the run.
				if (downAt.notNil && { (now - downAt) < 0.30 }) {
					// second tap within 300 ms: double
					~noteAt[num] = nil;
					~noteHold[num] !? { |r| r.stop };
					~noteHold[num] = nil;
					if (~learnGesture.value(num, "double").not) {
						~fireGesture.value(num, "double", 1);
					};
				} {
					~noteAt[num] = now;
					~noteHold[num] = fork {
						0.30.wait;
						if (~noteAt[num] == now) {
							~noteAt[num] = nil;
							if (~learnGesture.value(num, "hold").not) {
								~fireGesture.value(num, "hold", 1);
							};
						};
					};
				};
			};
		});

		MIDIdef.noteOff(\ldNoteOff, { |val, num, chan, src|
			if (~midiAccepts.value(src)) {
				var downAt = ~noteAt[num];
				~noteAt[num] = nil;
				~noteHold[num] !? { |r| r.stop };
				~noteHold[num] = nil;
				if (downAt.notNil && { (Main.elapsedTime - downAt) < 0.30 }) {
					if (~learnGesture.value(num, "press").not) {
						~fireGesture.value(num, "press", 1);
					};
				};
			};
		});
	};

	// The bridge persists the learned map as "type|num|target|gesture" strings
	// (that is what /ldmidimap carries), so accept both that and real events --
	// loading the strings verbatim used to leave strings in ~midiMap and every
	// lookup then failed with "Index not an Integer".
	~parseMIDIMap = { |raw|
		var out = [];
		if (raw.isKindOf(Array)) {
			raw.do { |e|
				if (e.isKindOf(String)) {
					var parts = e.split($|);
					if (parts.size >= 3) {
						var g = if (parts.size > 3) { parts[3].asString } { "-" };
						out = out.add((
							type: parts[0].asString,
							num: parts[1].asInteger,
							target: parts[2].asString,
							gesture: if (g == "-", { nil }, { g })));
					};
				} {
					out = out.add(e);
				};
			};
		};
		out
	};

	~sendMIDIMap = {
		var csv = (~midiMap ? []).collect { |m|
			"%|%|%|%".format(m[\type], m[\num], m[\target], m[\gesture] ? "-")
		};
		~bridge.sendMsg('/ldmidimap', csv.join(";").asString);
	};

	// Diagnostics: install a mapping and fire a gesture without hardware. The
	// suite drives these, and they are the only way to test the gesture timing.
	~midiAdd = { |type, num, target, gesture|
		var g = (gesture ? "-").asString;
		~midiMap = (~midiMap ? []).add((
			type: type.asString, num: num.asInteger, target: target.asString,
			gesture: if (g == "-", { nil }, { g })));
		~sendMIDIMap.value;
	};

	~midiSim = { |num, gesture| ~fireGesture.value(num.asInteger, gesture.asString, 1) };

);

// -------------------------------------------------------------- osc wiring ---
(
	~port   = ~cfg[\osc][\enginePort].asInteger;
	~bridge = NetAddr("127.0.0.1", ~cfg[\osc][\statePort].asInteger);
	thisProcess.openUDPPort(~port);

	// ~tracks is created by ~boot: it is the readiness flag. Without these guards
	// a failed boot turns every UI click into a nil error flood.
	OSCdef(\ldSet, { |msg|
		if (~tracks.notNil && (msg.size > 2)) { ~applySet.value(msg[1], msg[2].asFloat) };
	}, '/ld/set', recvPort: ~port);
	OSCdef(\ldAct, { |msg|
		if (~tracks.notNil && (msg.size > 2)) { ~act.value(msg[1], msg[2]) };
	}, '/ld/act', recvPort: ~port);

	// settings / service paths ------------------------------------------------
	OSCdef(\ldSvc, { |msg|
		var what = msg[1].asString;
		// silent no-op while booting: the boot watchdog is what reports failure
		if (~tracks.notNil) {
		switch (what,
			"vstList",     { ~sendVSTList.value },
			"vstCatalog",  { if (~tracks.notNil) { ~sendVSTCatalog.value } },
			"vstOpen",   { ~vstOpen.value(msg[2].asInteger, msg[3].asInteger, msg[4].asString) },
			"vstClose",  { ~vstClose.value(msg[2].asInteger, msg[3].asInteger) },
			"vstBypass", { ~vstBypass.value(msg[2].asInteger, msg[3].asInteger, msg[4].asInteger) },
			"vstMode",   { ~vstModeSet.value(msg[2].asInteger, msg[3].asInteger, msg[4].asInteger) },
			"vstBankSave", { ~vstBankSave.value(msg[2].asInteger, msg[3].asInteger) },
			"vstBankLoad", { ~vstBankLoad.value(msg[2].asInteger, msg[3].asInteger) },
			"vstEditor", { ~vstEditor.value(msg[2].asInteger, msg[3].asInteger) },
			"midiLearn", { ~learnTarget = msg[2].asString },
			"midiMap",   { ~sendMIDIMap.value },
			"midiClear", { ~midiMap = []; ~sendMIDIMap.value },
			"midiDefault", { ~midiDefault.value },
			"midiDevice", { ~midiDevice = (msg[2] ? -1).asInteger },
			"midiDevs", { ~sendMIDIDevices.value },
			"save",      { ~saveSession.value(msg[2].asInteger) },
			"load",      { ~loadSession.value(msg[2].asInteger) },
			"export",    { ~exportMix.value(msg[2] ? 30) },
			"tap",       { ~tapTempo.value },
			"stats",     { ~sendStats.value },
			"probe",     { ~probeTrack.value((msg[2] ? 0).asInteger) },
			// the master meters on request, for a measurement that must not read
			// a websocket frame that was queued before the change it is testing
			"master",    { ~bridge.sendMsg('/ldmaster', ~state[\masterL], ~state[\masterR]) },
			// clock diagnostics: is the transport alive, and is it being told to run
			"diag",      { ~bridge.sendMsg('/lddiag', (~state[\gridOn] ? 1),
				(~beatCount ? 0), (~clockPollMode == true).asInteger, ~pollBeats ? -1,
				if (~hasLink && ~link.notNil, { (~link.tempo * 60) }, { -1 })) },
			// #3: per-channel input EQ -- svc inputEq ch hp lp
			"inputEq", {
				var ch = (msg[2] ? 0).asInteger;
				var hp = msg[3];
				var lp = msg[4];
				if (~inputSynths.notNil && (ch >= 0) && (ch < ~inputSynths.size)) {
					if (hp.notNil) { ~inputSynths[ch].set(\hp, hp.asFloat.clip(10, 20000)) };
					if (lp.notNil) { ~inputSynths[ch].set(\lp, lp.asFloat.clip(200, 20000)) };
				};
			},
			// #3: TRACK COPY / SWAP -- svc copyTrack src dst / svc swapTracks a b
			"copyTrack", { ~copyTrack.value((msg[2] ? 0).asInteger, (msg[3] ? 1).asInteger) },
			"swapTracks", { ~swapTracks.value((msg[2] ? 0).asInteger, (msg[3] ? 1).asInteger) },
			// #6: MERGE TRACKS by selection -- svc mergeTracks dst src1 [src2 ...]
			"mergeTracks", {
				var dstIdx = (msg[2] ? 0).asInteger;
				var srcs = if (msg.size > 3) { msg.copyRange(3, msg.size - 1) } { nil };
				~mergeTracks.value(dstIdx, srcs !? { |a| a.collect(_.asInteger) });
			},
			// mute the hardware output without touching internal buses, so a test
			// can drive a tone through the record path and measure it in silence
			"silence",   { if ((msg[2] ? 1) != 0) { s.mute } { s.unmute } },
			"testTone",  { Synth(\ld_testtone, [\bus, ~testBus,
				\freq, msg[2] ? 220, \amp, msg[3] ? 0.25, \secs, msg[4] ? 8], ~grpClock) },
			"midiAdd",   { ~midiAdd.value(msg[2], msg[3], msg[4], msg[5]) },
			"inputGains", { ~bridge.sendMsg('/ldinputs',
				(~inGain ? []).collect { |g| g ? 1 }.join(",").asString) },
			"rhythm",    { ~bridge.sendMsg('/ldrhythm', ~state[\rhythmOn],
				~state[\rhythmKit], ~state[\rhythmPattern]) },
			"import",    { ~importWAV.value(msg[2].asInteger, msg[3]) },
			"seq",       { ~setSeq.value(msg[2].asInteger, msg[3]) },
			"midiSim",   { ~midiSim.value(msg[2], msg[3]) },
			"clearAutosave", { ~clearAutosave.value }
		);
		};
	}, '/ld/svc', recvPort: ~port);

	// engine -> bridge --------------------------------------------------------
	// SendReply layout is [cmdName, nodeID, replyID, v1, v2, ...]. These only
	// update engine state: everything the UI needs travels in /ldstate, so there
	// is no second forwarding path to get wrong.
		
		

	// meter values: /b_setn is the reply to our /b_getn poll
	OSCdef(\ldMeterData, { |msg|
		if ((msg[1] == ~meterBuf.bufnum) && (msg[2] == 0)) {
			~meterVals = msg.copyToEnd(4);
		};
		if ((msg[1] == ~peakBuf.bufnum) && (msg[2] == 0)) {
			~peakVals = msg.copyToEnd(4);
			// a take's peak is the max over the whole take, not the level at the
			// moment it closed: a take that ends quietly still recorded something
			~tracks.do { |tr, i|
				if (tr[\recOn] == 1) {
					tr[\recPeak] = (tr[\recPeak] ? 0).max(~peakVals[i] ? 0);
				};
			};
		};
	}, '/b_setn');

	// `exactBeats` is the transport's own beat count -- the same number from both
	// sources below: the loop-relative beat index `beats.floor` (0 .. n-1).
	// Everything else is arithmetic on it: the phase is `beats / beatsPerLoop`.
	// There is no counter here to drift or double-step, which is what made a basic
	// "count up by one, modulo four" display wrong at every loop point.
	~fireBeat = { |exactBeats|
		var beatsPerLoop = (~state[\bars] * ~state[\beatsPerBar]).max(1);
		var b = (exactBeats ? 0).asFloat % beatsPerLoop;
		~beatCount = (~beatCount ? 0) + 1;   // diagnostics: is anything arriving?
		~beatInLoop = b.floor.asInteger;
		~state[\phase] = b / beatsPerLoop;
		~bridge.sendMsg('/ldbeat', ~beatInLoop);
		if (~countInLeft.notNil) {
			if (((b.floor % ~state[\beatsPerBar].max(1)) == 0) && (~countInStarted ? false).not) {
				~countInStarted = true;
				~countInLeft = ~state[\countIn] * ~state[\beatsPerBar];
				~transport.set(\countIn, 1);
			} {
				~countInLeft = ~countInLeft - 1;
				if (~countInLeft <= 0) {
					var p = ~pending;
					~countInLeft = nil; ~countInStarted = false; ~pending = nil;
					~transport.set(\countIn, 0);
					if (p.notNil) { ~startRec.value(p, true, false) };
				};
			};
		};
	};
	OSCdef(\ldBeat, { |msg|
		if (~clockPollMode != true) {
			~clockReplies = Main.elapsedTime;
			// SendReply layout is [cmdName, nodeID, replyID, v1, ...]: the first
			// value is msg[3], not msg[4] (AGENTS invariant 1). Reading msg[4] gave
			// nil, so every beat looked like beat 0.
			~fireBeat.value((msg[3] ? 0).asInteger);
		};
	}, '/ldbeat');

	OSCdef(\ldAuto, { |msg|
		var i = msg[3], t;
		if (~tracks.notNil && { i.isNumber } && { i >= 0 } && { i < ~tracks.size }) {
			t = ~tracks[i.asInteger];
			if ((t[\autoArm] == 1) && (t[\recOn] == 0)) {
				~setTrack.value(i.asInteger, "autoArm", 0);
				~pending = t;
				if (~state[\quantizeStart] == 0) {
					~pending = nil;
					~startRec.value(t);
				};
				~bridge.sendMsg('/ldauto', i.asInteger);
			};
		};
	}, '/ldauto');

	~fireWrap = {
		~beatInLoop = -1;
		if (~pending.notNil && ~countInLeft.isNil) {
			var p = ~pending;
			~pending = nil;
			~startRec.value(p, true, false);
		} {
			~tracks.do { |t|
				if (t[\recOn] == 1) {
					t[\passes] = t[\passes] + 1;
					if ((t[\layerCount] == 0) && { t[\passes] >= (t[\needPasses] ? 1) }
						&& { (~state[\autoClose] ? 1) == 1 }) {
						~commit.value(t, true);
						// hardware behaviour: the take closes and recording carries
						// straight on as an overdub, so nothing is lost at the seam
						if (((~state[\autoDub] ? 1) == 1) && { t[\layerCount] < ~maxLayers }) {
							if (t[\nextRecSynth].notNil) {
								// Promote the pre-armed seamless recorder already writing layer 1
								t[\recSynth] = t[\nextRecSynth];
								t[\nextRecSynth] = nil;
								t[\gains][t[\layerCount]] = 0;
								t[\synth].set(~gainKeys[t[\layerCount]], 0, \recOn, 1, \playing, 1);
								t[\recOn] = 1; t[\playing] = 1; t[\state] = 1;
								t[\passes] = 0; t[\recPeak] = 0;
								t[\autoDubTake] = true;
							} {
								~startRec.value(t, true, true);
							};
						} {
							if (t[\nextRecSynth].notNil) {
								t[\nextRecSynth].set(\recOn, 0, \killNow, 1);
								t[\nextRecSynth] = nil;
							};
						};
					};
				};
			};
			~dubPass.value;
			// ONE-SHOT (#3): a track marked `oneshot` plays one complete pass and
			// stops. The first boundary after it starts is a partial pass, so the
			// stop happens at the second -- that way the player always hears a full
			// loop before it ends.
			~tracks.do { |t|
				if ((t[\playing] == 1) && (t[\recOn] == 0)) {
					if (t[\oneshot] == 1) {
						t[\oneshotPass] = (t[\oneshotPass] ? 0) + 1;
						if (t[\oneshotPass] >= 2) {
							t[\oneshotPass] = 0;
							~stopTrack.value(t);
						};
					} {
						t[\oneshotPass] = 0;
					};
				};
			};
		};
		~bridge.sendMsg('/ldwrap');
	};
	OSCdef(\ldWrap, {
		if (~clockPollMode != true) {
			~clockReplies = Main.elapsedTime;
			~fireWrap.value;
		};
	}, '/ldwrap');

	// Clock fallback. On Windows/Wine the server's SendReply never reaches sclang
	// (even /synced is lost) while /b_setn and /status.reply do arrive, which froze
	// the playhead and stopped takes ever closing. The transport writes its beat
	// count into a buffer, so the same /b_getn poll the meters use can carry the
	// clock. Replies win when they exist; this only acts after a second of silence.
	~pollBeats = nil;
	~pollWraps = nil;          // the transport's own wrap count, frame 1
	~clockPollBusy = false;
	~clockPollSent = nil;      // explicit: the timeout guard compares against it
	~clockWatch = Routine {
		loop {
			// 60 Hz, not 20: this poll is the clock's ONLY source when the server's
			// SendReply does not land (windows, and any session that goes 3 s
			// without one), and 50 ms is an eighth of a beat at 95 bpm -- the
			// readout, the metronome's accent and the layer hand-off all inherited
			// that error. One float per poll, so the traffic is irrelevant.
			0.016.wait;
			// the routine starts when the file is read, before the buffers exist
			// Never have more than one poll outstanding: on Windows a round trip
			// takes longer than the interval, and the queued replies starved
			// sclang -- the playhead then crawls while everything looks idle.
			// Lazy form: `x.notNil && expr` is EAGER in sclang, so on the first
			// tick this subtracted from nil and killed the routine -- the clock
			// fallback died silently at every boot (AGENTS invariant 28).
			if (~clockPollSent.notNil && { (Main.elapsedTime - ~clockPollSent) > 0.5 }) {
				~clockPollBusy = false;      // a dropped reply must not freeze the clock
			};
			if (~clockBuf.notNil && (~clockPollBusy != true)) {
				~clockPollBusy = true;
				~clockPollSent = Main.elapsedTime;
				s.sendMsg('/b_getn', ~clockBuf.bufnum, 0, 2);   // beats, wraps
			};
		};
	};   // started with the transport, not at file load

	OSCdef(\ldClockData, { |msg|
		var beats, wraps, settled, wrapped, moved;
		// Any arithmetic error in this responder freezes the clock, so every
		// value it compares is initialised before the routine starts (below).
		if (~clockBuf.notNil && (msg[1] == ~clockBuf.bufnum) && (msg[2] == 0)) {
			// sticky: a stray reply must not switch polling off again mid-take,
			// which made the clock lurch (some replies arrive, most do not)
			settled = (~clockPollMode == true)
				|| ((Main.elapsedTime - (~clockReplies ? -100)) > 3.0);
			~clockPollBusy = false;
			if (settled) {
				~clockPollMode = true;
				beats = (msg[4] ? 0).asFloat;
				wraps = (msg[5] ? 0).asInteger;
				wrapped = false;
				// `&&`/`||` are NOT lazy in sclang (invariant 28): the nil test is a
				// block, or both sides of the next expression get evaluated anyway
				if (~pollBeats.notNil && { ~pollWraps.notNil }) {
					wrapped = wraps != ~pollWraps;
					moved = wrapped || (beats.floor != ~pollBeats.floor);
				} {
					moved = true;      // first reply: publish where we are
				};
				// The wrap first (it resets ~beatInLoop and closes takes), THEN the
				// beat: the pass boundary is itself a beat, and skipping it left the
				// readout stuck on the last beat of the loop -- 1·4, held for a whole
				// beat, then 1·2, with 1·1 never shown.
				if (wrapped) { ~fireWrap.value };
				if (moved) { ~fireBeat.value(beats) };
				~pollBeats = beats;
				~pollWraps = wraps;
			};
		};
	}, '/b_setn');

	// diagnostic: how much audio is actually in a track's first layer buffer?
	~probeTrack = { |i|
		var t = ~tracks[i];
		var peaks, pending;
		if ((t.notNil) && t[\bufs].notEmpty) {
			peaks = Array.newClear(~maxLayers);
			pending = ~maxLayers;
			t[\bufs].do { |buf, li|
				// getToFloatArray(index, count, wait, timeout, action)
				buf.getToFloatArray(0, 48000, 0, 3, { |data|
					peaks[li] = if (data.size > 0, { data.abs.maxItem }, { -1 });
					pending = pending - 1;
					if (pending == 0) {
						// one splat only: build the arg list, then send it as a bundle
						~bridge.sendBundle(nil,
							['/ldprobe'] ++ [i, t[\layerCount], t[\contentLen],
								t[\recOn], t[\playing], t[\meterL], t[\meterR]]
								++ t[\gains] ++ peaks);
					};
				});
			};
		};
	};

	~sendStats = {
		var sr = s.sampleRate;
		var lat;
		if (sr.isNil) { ^this };
		lat = ((~audio[\hardwareBufferSize] ? 256) + (~audio[\blockSize] ? 64)) / sr;
		~bridge.sendMsg('/ldstats',
			s.avgCPU,
			sr,
			(~audio[\blockSize] ? 64).asInteger,
			(~audio[\hardwareBufferSize] ? 256).asInteger,
			lat,
			if (s.serverRunning, 1, 0),
			(~hasVST == true).asInteger,
			~vstCount.value
		);
	};

	// engine -> ui state -----------------------------------------------------
	~sendState = {
		var a;
		if (~tracks.isNil) { ^this };          // not booted yet
		if (~meterVals.notNil) {
			~tracks.do { |t, i|
				t[\meterPeak] = (~meterVals[i * 4] ? 0).max(~meterVals[(i * 4) + 1] ? 0);
				t[\meterSum] = ~meterVals[(i * 4) + 2] ? 0;
			};
			~state[\masterL] = ~meterVals[60] ? 0;
			~state[\masterR] = ~meterVals[61] ? 0;
			~state[\inL] = ~meterVals[62] ? 0;
			~state[\inR] = ~meterVals[63] ? 0;
		};
		~state[\cpu] = s.avgCPU;
		a = [
			~state[\bpm], ~state[\bars], ~state[\beatsPerBar], ~state[\metro],
			~state[\countIn], ~state[\masterVol], ~state[\clickVol], ~state[\sel],
			~state[\cpu], ~state[\revMix], ~state[\room], ~state[\xfadeMs],
			~state[\recordOffset], ~state[\dubDecay], ~state[\autoClose],
			~state[\masterHp], ~state[\masterLp], ~state[\version],
			~state[\inL], ~state[\inR], ~state[\masterL], ~state[\masterR],
			~state[\phase],
			~state[\busA], ~state[\busB], ~state[\busC],
			~state[\dj], ~state[\djRes]
		];
		~tracks.do { |t|
			a = a ++ [
				t[\state], t[\vol], t[\pan], t[\muted],
				t[\meterPeak], t[\input], t[\layerCount],
				t[\gateOn], t[\gateThr], t[\hp], t[\lp],
				t[\compOn], t[\compThr], t[\compRatio], t[\route],
				t[\cueOn], t[\cueSend], t[\seqOn],
				t[\delayOn], t[\delayBeats], t[\delayDecay], t[\delayMix],
				t[\revSend], t[\gain], t[\recGain], t[\reverse],
				t[\fadeIn], t[\fadeOut], t[\loopRatio], t[\speed], t[\meterSum],
				t[\layerCount] + t[\undone]
			];
		};
		~bridge.sendMsg('/ldstate', *a);
	};

	// Link is configuration, so a restart comes back the way it was left
	if ((~linkOn.notNil) && (((~cfg[\clock] ? ())[\link] ? 0) == 1)) { ~linkOn.value };

	~stateLoop = {
		fork {
			var tick = 0;
			loop {
				~sendState.value;
				tick = tick + 1;
				if (tick % 20 == 0) { ~autosaveTick.value };
				if ((tick % 2 == 0) && ~linkTick.notNil) { ~linkTick.value };
				if (tick % 2 == 0) {
					// plain /b_getn: the reply lands in one persistent responder.
					// Buffer:getToFloatArray installs a timeout per call and warns
					// "streamToFloatArray failed" when replies are a beat late --
					// and a second concurrent read of the same buffer corrupts both
					// (it threw _ArrayOverwrite when a probe overlapped a take check).
					s.sendMsg('/b_getn', ~meterBuf.bufnum, 0, 64);
				};
				// every tick: a short take must still register, and Amplitude's
				// 80 ms release is what makes a 10 ms transient visible at all
				s.sendMsg('/b_getn', ~peakBuf.bufnum, 0, ~maxTracks);
				0.05.wait;
			};
		};
	};

	~recoverAutosave = {
		var dir = ~autosaveDir.value;
		// session.json is written last: its presence means the save finished.
		// Without it we would recover half-written WAVs from a killed run.
		if (File.exists(dir +/+ "session.json")) {
			"recovering autosave".postln;
			~loadSessionDir.value(dir, -1);
			fork {
				2.wait;
				~autosaveSig = ~tracks.collect { |t| t[\layerCount] }.join("-");
			};
		};
	};

	// waitForBoot hangs forever when scsynth dies on startup (device busy), which
	// left the engine half-initialised and every UI click threw. Poll instead,
	// retry once, then say so.
	s.boot;
	fork {
		var attempt = 0, waited = 0;
		while { s.serverRunning.not && (waited < 8) } { 0.5.wait; waited = waited + 0.5 };
		while { s.serverRunning.not && (attempt < 2) } {
			attempt = attempt + 1;
			"*** Looper OSS: server did not start, retry %".format(attempt).postln;
			s.boot;
			waited = 0;
			while { s.serverRunning.not && (waited < 8) } { 0.5.wait; waited = waited + 0.5 };
		};
		if (s.serverRunning) {
			~boot.value;
			~recoverAutosave.value;
			~sendState.value;
			~sendMIDIMap.value;
			~stateLoop.value;
			~bridge.sendMsg('/ldready', ~nTracks);
			// The launcher watches this line after a resume: it is the only
			// signal that the engine came all the way back, not just that the
			// process is alive. Name what was asked for; the bridge reports what
			// scsynth actually opened.
			"*** Looper OSS: engine ready (% tracks, device %)".format(
				~nTracks, if (s.options.device.notNil, { s.options.device }, { "default" })
			).postln;
		} {
			"*** Looper OSS: could not open the audio device. Is PipeWire/your interface busy?".postln;
			~bridge.sendMsg('/ldbootfail', "could not open the audio device");
			// The bridge answers a boot failure by clearing a named device that will
			// not open -- the shape of a resume that took the interface away -- and
			// writing a fresh config. Give it a moment, re-read that config and try
			// ONCE more, instead of leaving a half-booted engine behind (invariant 22:
			// the process stays alive, so nothing outside can see the silence).
			fork {
				var waited = 0;
				3.wait;
				if (File.exists(~cfgFile)) {
					// ~cfgFile.load redefines ~cfg, but ~audio is a copy taken at
					// file load -- refresh it, or the retry asks for the same dead
					// device again (which it did).
					~cfgFile.load;
					~audio = ~cfg[\audio];
					~applyAudioDevice.value;
				};
				("*** Looper OSS: retrying the audio device, asking for "
					++ (s.options.device ? "the system default")).postln;
				s.boot;
				while { s.serverRunning.not && (waited < 10) } {
					0.5.wait; waited = waited + 0.5;
				};
				if (s.serverRunning) {
					~boot.value;
					~recoverAutosave.value;
					~sendState.value;
					~sendMIDIMap.value;
					~stateLoop.value;
					~bridge.sendMsg('/ldready', ~nTracks);
					("*** Looper OSS: engine ready (" ++ ~nTracks ++ " tracks, device "
						++ (s.options.device ? "default") ++ ")").postln;
				} {
					"*** Looper OSS: gave up -- no audio device.".postln;
					~bridge.sendMsg('/ldbootfail', "no audio device");
				};
			};
		};
	};
);
)
