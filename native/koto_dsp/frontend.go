// Copyright 2026 Jingtao Wang
// Licensed under the Apache License, Version 2.0.
//
// Original pure-Go streaming audio front-end for KotoTalk:
//   1. 4th-order Butterworth high-pass filter (two cascaded RBJ biquads)
//   2. Lazy SNR-gated causal GTCRN neural speech enhancement (bypassed at zero
//      CPU in quiet rooms and whispers)
//   3. Sliding speech-gated soft gain normalizer (never boosts silence/noise)
//   4. Memoryless -1 dBFS peak limiter with smooth exponential release
package koto_dsp

import (
	"encoding/binary"
	"math"
	"slices"

	"github.com/jt-wang/kototalk/native/koto_dsp/gtcrn"
)

const (
	DefaultSampleRate = gtcrn.SampleRate // 16000 Hz mono PCM16 LE
	frameDurationMs   = 20
	minDBFS           = -120.0
)

// biquad implements a single 2nd-order transposed direct-form II IIR filter.
type biquad struct {
	b0, b1, b2 float64
	a1, a2     float64
	z1, z2     float64
}

func newHighPassBiquad(sampleRate, cutoffHz, q float64) biquad {
	omega := 2.0 * math.Pi * cutoffHz / sampleRate
	cosW := math.Cos(omega)
	alpha := math.Sin(omega) / (2.0 * q)
	a0 := 1.0 + alpha
	return biquad{
		b0: ((1.0 + cosW) * 0.5) / a0,
		b1: -(1.0 + cosW) / a0,
		b2: ((1.0 + cosW) * 0.5) / a0,
		a1: (-2.0 * cosW) / a0,
		a2: (1.0 - alpha) / a0,
	}
}

func (b *biquad) step(x float64) float64 {
	y := b.b0*x + b.z1
	b.z1 = b.b1*x - b.a1*y + b.z2
	b.z2 = b.b2*x - b.a2*y
	return y
}

func (b *biquad) reset() {
	b.z1 = 0
	b.z2 = 0
}

// ButterworthHighPass is a stateful 4th-order (-24 dB/oct) high-pass filter.
type ButterworthHighPass struct {
	s1, s2 biquad
}

// NewButterworthHighPass builds a 4th-order Butterworth HPF for PCM16 mono.
func NewButterworthHighPass(sampleRate int, cutoffHz float64) *ButterworthHighPass {
	if sampleRate <= 0 {
		sampleRate = DefaultSampleRate
	}
	if cutoffHz <= 0 {
		cutoffHz = 90.0
	}
	sr := float64(sampleRate)
	// Standard 4th-order Butterworth pole Q values.
	return &ButterworthHighPass{
		s1: newHighPassBiquad(sr, cutoffHz, 0.541196100146197),
		s2: newHighPassBiquad(sr, cutoffHz, 1.3065629648763766),
	}
}

// Reset clears internal filter delay state.
func (h *ButterworthHighPass) Reset() {
	h.s1.reset()
	h.s2.reset()
}

// Process filters little-endian PCM16 mono samples and returns a new slice.
func (h *ButterworthHighPass) Process(pcm []byte) []byte {
	n := len(pcm) / 2
	out := make([]byte, n*2)
	for i := range n {
		x := float64(int16(binary.LittleEndian.Uint16(pcm[i*2:])))
		y := h.s2.step(h.s1.step(x))
		binary.LittleEndian.PutUint16(out[i*2:], clampPCM16(y))
	}
	return out
}

// PeakLimiter prevents output samples from exceeding ceilingDB.
type PeakLimiter struct {
	ceiling float64
	release float64
	gain    float64
}

// NewPeakLimiter builds a zero-lookahead peak limiter.
func NewPeakLimiter(sampleRate int, ceilingDB, releaseMs float64) *PeakLimiter {
	if sampleRate <= 0 {
		sampleRate = DefaultSampleRate
	}
	if releaseMs <= 0 {
		releaseMs = 50.0
	}
	return &PeakLimiter{
		ceiling: math.Pow(10.0, ceilingDB/20.0) * 32768.0,
		release: 1.0 - math.Exp(-1000.0/(releaseMs*float64(sampleRate))),
		gain:    1.0,
	}
}

func (l *PeakLimiter) apply(x float64) float64 {
	if l.gain < 1.0 {
		l.gain += l.release * (1.0 - l.gain)
		if l.gain > 1.0 {
			l.gain = 1.0
		}
	}
	ax := math.Abs(x)
	if ax*l.gain > l.ceiling && ax > 0 {
		l.gain = l.ceiling / ax
	}
	return x * l.gain
}

// Config configures the streaming AdaptiveFrontEnd.
type Config struct {
	HighPassHz  float64
	TargetDBFS  float64
	MaxGainDB   float64
	MaxCutDB    float64
	NoiseCeilDB float64
	CeilingDB   float64
	DisableGTCRN bool
	GTCRN       gtcrn.AdaptiveConfig
}

// DefaultConfig returns balanced defaults for speech recognition & live translation.
func DefaultConfig() Config {
	return Config{
		HighPassHz:  90.0,
		TargetDBFS:  -22.0,
		MaxGainDB:   12.0,
		MaxCutDB:    6.0,
		NoiseCeilDB: -48.0,
		CeilingDB:   -1.0,
		GTCRN:       gtcrn.DefaultAdaptiveConfig(),
	}
}

// AmbientConfig returns conservative far-field settings so distant speakers
// in face-to-face meetings are preserved cleanly.
func AmbientConfig() Config {
	cfg := DefaultConfig()
	cfg.HighPassHz = 80.0
	cfg.GTCRN.MaxWet = 0.20
	return cfg
}

// Report summarizes what the front-end applied to the most recent chunk.
type Report struct {
	FloorDB  float64 `json:"floorDB"`
	SNRDB    float64 `json:"snrDB"`
	WetMix   float64 `json:"wetMix"`
	GainDB   float64 `json:"gainDB"`
	Bypassed bool    `json:"bypassed"`
	Trigger  string  `json:"trigger"`
}

// AdaptiveFrontEnd processes streaming 16 kHz mono PCM16 chunks in real time.
type AdaptiveFrontEnd struct {
	cfg        Config
	sampleRate int
	frameBytes int
	maxFrames  int
	hp         *ButterworthHighPass
	limiter    *PeakLimiter
	pending    []byte
	frameDBs   []float64
	gainLin    float64
	riseCoeff  float64
	fallCoeff  float64
	lastReport Report
}

// NewAdaptiveFrontEnd builds a stateful streaming front-end.
func NewAdaptiveFrontEnd(sampleRate int, cfg Config) *AdaptiveFrontEnd {
	if sampleRate <= 0 {
		sampleRate = DefaultSampleRate
	}
	if cfg.HighPassHz <= 0 {
		cfg.HighPassHz = 90.0
	}
	if cfg.CeilingDB == 0 {
		cfg.CeilingDB = -1.0
	}
	if cfg.MaxGainDB <= 0 {
		cfg.MaxGainDB = 12.0
	}
	if cfg.MaxCutDB <= 0 {
		cfg.MaxCutDB = 6.0
	}
	cfg.GTCRN = cfg.GTCRN.Resolved()
	frameSamples := max(sampleRate*frameDurationMs/1000, 1)
	coef := func(ms float64) float64 { return 1.0 - math.Exp(-1000.0/(ms*float64(sampleRate))) }
	return &AdaptiveFrontEnd{
		cfg:        cfg,
		sampleRate: sampleRate,
		frameBytes: frameSamples * 2,
		maxFrames:  60, // 1.2s rolling window of 20ms frames
		hp:         NewButterworthHighPass(sampleRate, cfg.HighPassHz),
		limiter:    NewPeakLimiter(sampleRate, cfg.CeilingDB, 50.0),
		gainLin:    1.0,
		riseCoeff:  coef(400.0),
		fallCoeff:  coef(100.0),
		lastReport: Report{
			FloorDB:  minDBFS,
			Bypassed: true,
			Trigger:  "bypass",
		},
	}
}

// LastReport returns the diagnostics from the most recent Process call.
func (f *AdaptiveFrontEnd) LastReport() Report {
	return f.lastReport
}

// Reset clears streaming filter and estimator state.
func (f *AdaptiveFrontEnd) Reset() {
	f.hp.Reset()
	f.pending = nil
	f.frameDBs = f.frameDBs[:0]
	f.gainLin = 1.0
	f.lastReport = Report{FloorDB: minDBFS, Bypassed: true, Trigger: "bypass"}
}

// Process runs high-pass filtering, lazy SNR-gated GTCRN denoising, soft
// speech-gated gain leveling, and peak limiting on one PCM16 mono chunk.
func (f *AdaptiveFrontEnd) Process(chunk []byte) ([]byte, error) {
	if len(chunk) < 2 {
		return nil, nil
	}
	filtered := f.hp.Process(chunk)

	// Track rolling 20ms frame RMS levels.
	f.pending = append(f.pending, filtered...)
	off := 0
	for ; off+f.frameBytes <= len(f.pending); off += f.frameBytes {
		db := frameLevelDB(f.pending[off : off+f.frameBytes])
		f.frameDBs = append(f.frameDBs, db)
		if len(f.frameDBs) > f.maxFrames {
			f.frameDBs = f.frameDBs[len(f.frameDBs)-f.maxFrames:]
		}
	}
	if off > 0 {
		f.pending = append(f.pending[:0], f.pending[off:]...)
	}

	floorDB, p90DB, snrDB := f.stats()
	effectiveSNR := snrDB
	if p90DB <= -55.0 {
		effectiveSNR = f.cfg.GTCRN.BypassSNRDB
	}

	work := filtered
	wet := 0.0
	trigger := "bypass"
	if !f.cfg.DisableGTCRN {
		wet, trigger = f.cfg.GTCRN.WetAndTrigger(floorDB, effectiveSNR)
		if wet > 0 {
			denoised, _, err := gtcrn.ProcessAdaptivePCM16(filtered, f.cfg.GTCRN)
			if err != nil {
				return nil, err
			}
			work = denoised
		}
	} else {
		trigger = "disabled"
	}

	targetGainLin := f.computeTargetGain(floorDB, p90DB)
	n := len(work) / 2
	out := make([]byte, n*2)
	for i := range n {
		if targetGainLin > f.gainLin {
			f.gainLin += f.riseCoeff * (targetGainLin - f.gainLin)
		} else {
			f.gainLin += f.fallCoeff * (targetGainLin - f.gainLin)
		}
		x := float64(int16(binary.LittleEndian.Uint16(work[i*2:]))) * f.gainLin
		y := f.limiter.apply(x)
		binary.LittleEndian.PutUint16(out[i*2:], clampPCM16(y))
	}

	f.lastReport = Report{
		FloorDB:  floorDB,
		SNRDB:    snrDB,
		WetMix:   wet,
		GainDB:   20.0 * math.Log10(max(f.gainLin, 1e-6)),
		Bypassed: wet == 0,
		Trigger:  trigger,
	}
	return out, nil
}

func (f *AdaptiveFrontEnd) stats() (floorDB, p90DB, snrDB float64) {
	if len(f.frameDBs) == 0 {
		return minDBFS, minDBFS, 0
	}
	sorted := make([]float64, len(f.frameDBs))
	copy(sorted, f.frameDBs)
	slices.Sort(sorted)
	last := len(sorted) - 1
	p10 := sorted[int(math.Round(float64(last)*0.10))]
	p90 := sorted[int(math.Round(float64(last)*0.90))]
	return p10, p90, max(0, p90-p10)
}

func (f *AdaptiveFrontEnd) computeTargetGain(floorDB, speechDB float64) float64 {
	// Hold unity gain when there is no speech above -50 dBFS.
	if speechDB < -50.0 {
		return 1.0
	}
	delta := f.cfg.TargetDBFS - speechDB
	if math.Abs(delta) < 0.5 {
		return 1.0
	}
	if delta > 0 {
		maxLiftForNoise := max(0.0, f.cfg.NoiseCeilDB-floorDB)
		delta = min(delta, f.cfg.MaxGainDB, maxLiftForNoise)
	} else {
		delta = max(delta, -f.cfg.MaxCutDB)
	}
	return math.Pow(10.0, delta/20.0)
}

func frameLevelDB(frame []byte) float64 {
	n := len(frame) / 2
	if n == 0 {
		return minDBFS
	}
	var sum float64
	for i := range n {
		v := float64(int16(binary.LittleEndian.Uint16(frame[i*2:]))) / 32768.0
		sum += v * v
	}
	rms := math.Sqrt(sum / float64(n))
	if rms <= 0 {
		return minDBFS
	}
	return max(20.0*math.Log10(rms), minDBFS)
}

func clampPCM16(v float64) uint16 {
	r := math.Round(v)
	if r > math.MaxInt16 {
		r = math.MaxInt16
	} else if r < math.MinInt16 {
		r = math.MinInt16
	}
	return uint16(int16(r))
}
