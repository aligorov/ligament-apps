package linkagent

import (
	"image"
	"image/color"
	"testing"
	"time"
)

func TestConsoleCaptureDeadlineAndRDPIndicatorPolicy(t *testing.T) {
	now := time.Now()
	console := CaptureWorkerOptions{Username: "alice", LogonTime: now.Add(-time.Hour), ExpiresAt: now.Add(time.Minute)}
	if err := console.validate(now); err != nil {
		t.Fatalf("authorized console without indicator rejected: %v", err)
	}
	for _, change := range []func(*CaptureWorkerOptions){
		func(o *CaptureWorkerOptions) { o.LogonTime = time.Time{} },
		func(o *CaptureWorkerOptions) { o.Username = "" },
		func(o *CaptureWorkerOptions) { o.ExpiresAt = time.Time{} },
		func(o *CaptureWorkerOptions) { o.ExpiresAt = now.Add(-time.Second) },
		func(o *CaptureWorkerOptions) { o.ExpiresAt = now.Add(2 * time.Hour) },
	} {
		invalid := console
		change(&invalid)
		if err := invalid.validate(now); err == nil {
			t.Fatalf("invalid console accepted: %+v", invalid)
		}
	}
	rdp := console
	rdp.RDP = true
	if err := rdp.validate(now); err == nil {
		t.Fatal("RDP without its visible stop control accepted")
	}
	rdp.ShowIndicator = true
	rdp.ExpiresAt = time.Time{}
	if err := rdp.validate(now); err != nil {
		t.Fatalf("RDP with visible stop control rejected: %v", err)
	}
}

func TestIdleSamplingNeverDelaysFirstFrameOrResumedInput(t *testing.T) {
	now := time.Now()
	if idleSamplePending(30, time.Time{}, now) || idleSamplePending(0, now, now) {
		t.Fatal("delayed first frame or new user input")
	}
	if !idleSamplePending(30, now.Add(-time.Second), now) || idleSamplePending(30, now.Add(-10*time.Second), now) {
		t.Fatal("unexpected idle sampling cadence")
	}
}

func TestDHash64(t *testing.T) {
	// Create uniform image 100x100
	img1 := image.NewRGBA(image.Rect(0, 0, 100, 100))
	for y := 0; y < 100; y++ {
		for x := 0; x < 100; x++ {
			img1.Set(x, y, color.RGBA{R: uint8(x * 2), G: 100, B: 50, A: 255})
		}
	}

	hash1 := ComputeDHash64(img1)
	hash1Copy := ComputeDHash64(img1)

	if hash1 != hash1Copy {
		t.Fatalf("hash non-deterministic: %x vs %x", hash1, hash1Copy)
	}

	if dist := DHashDistance(hash1, hash1Copy); dist != 0 {
		t.Fatalf("distance between identical images: %d, want 0", dist)
	}

	// Create inverted gradient image
	img2 := image.NewRGBA(image.Rect(0, 0, 100, 100))
	for y := 0; y < 100; y++ {
		for x := 0; x < 100; x++ {
			img2.Set(x, y, color.RGBA{R: uint8((100 - x) * 2), G: 100, B: 50, A: 255})
		}
	}

	hash2 := ComputeDHash64(img2)
	dist := DHashDistance(hash1, hash2)
	if dist == 0 {
		t.Fatalf("distance between different images: %d, want > 0", dist)
	}
}
