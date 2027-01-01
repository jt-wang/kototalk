package koto_dsp

import (
	"encoding/binary"
	"math"
	"math/rand"
	"testing"
)

func makeSinePCM(freqHz, amp float64, samples int) []byte {
	out := make([]byte, samples*2)
	for i := range samples {
		v := amp * math.Sin(2*math.Pi*freqHz*float64(i)/DefaultSampleRate) * 32767.0
		binary.LittleEndian.PutUint16(out[i*2:], clampPCM16(v))
	}
	return out
}

func rmsDB(pcm []byte) float64 {
	return frameLevelDB(pcm)
}

func TestButterworthHighPassAttenuatesRumbleAndPreservesSpeech(t *testing.T) {
	hp := NewButterworthHighPass(DefaultSampleRate, 90.0)
	rumble := makeSinePCM(35.0, 0.5, DefaultSampleRate)
	filteredRumble := hp.Process(rumble)
	if got, orig := rmsDB(filteredRumble[len(filteredRumble)/2:]), rmsDB(rumble); got > orig-20.0 {
		t.Fatalf("expected >= 20 dB attenuation at 35 Hz, got orig=%.1f dB filtered=%.1f dB", orig, got)
	}

	hp.Reset()
	speech := makeSinePCM(1000.0, 0.5, DefaultSampleRate)
	filteredSpeech := hp.Process(speech)
	if got, orig := rmsDB(filteredSpeech[len(filteredSpeech)/2:]), rmsDB(speech); math.Abs(got-orig) > 0.5 {
		t.Fatalf("expected <= 0.5 dB change at 1 kHz, got orig=%.1f dB filtered=%.1f dB", orig, got)
	}
}

func TestAdaptiveFrontEndBypassesGTCRNInQuietSpeechAndEngagesOnNoise(t *testing.T) {
	fe := NewAdaptiveFrontEnd(DefaultSampleRate, DefaultConfig())
	// Quiet room: alternating 200ms silence (-70 dBFS floor) and 200ms speech.
	quietChunk := make([]byte, DefaultSampleRate*2)
	for i := 0; i < DefaultSampleRate; i++ {
		if (i/3200)%2 == 1 {
			v := 0.25 * math.Sin(2*math.Pi*440*float64(i)/DefaultSampleRate) * 32767.0
			binary.LittleEndian.PutUint16(quietChunk[i*2:], clampPCM16(v))
		}
	}
	if _, err := fe.Process(quietChunk); err != nil {
		t.Fatalf("quiet Process failed: %v", err)
	}
	if !fe.LastReport().Bypassed {
		t.Fatalf("expected GTCRN bypassed in quiet room, got report=%+v", fe.LastReport())
	}

	// Loud stationary noise (~ -24 dBFS white noise).
	rng := rand.New(rand.NewSource(42))
	noisy := make([]byte, DefaultSampleRate*2*2)
	for i := 0; i < len(noisy)/2; i++ {
		v := (rng.Float64()*2 - 1) * 0.12 * 32767.0
		binary.LittleEndian.PutUint16(noisy[i*2:], clampPCM16(v))
	}
	out, err := fe.Process(noisy)
	if err != nil {
		t.Fatalf("noisy Process failed: %v", err)
	}
	if len(out) != len(noisy) {
		t.Fatalf("length mismatch: got %d want %d", len(out), len(noisy))
	}
	if fe.LastReport().Bypassed || fe.LastReport().WetMix <= 0 {
		t.Fatalf("expected GTCRN engaged on loud stationary noise, got report=%+v", fe.LastReport())
	}
}

func TestPeakLimiterNeverExceedsCeiling(t *testing.T) {
	lim := NewPeakLimiter(DefaultSampleRate, -1.0, 50.0)
	maxAllowed := math.Pow(10.0, -1.0/20.0)*32768.0 + 1e-6
	for range 2000 {
		out := math.Abs(lim.apply(32767.0))
		if out > maxAllowed {
			t.Fatalf("peak limiter exceeded ceiling: got %.2f > %.2f", out, maxAllowed)
		}
	}
}
