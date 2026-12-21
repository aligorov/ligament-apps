package linkagent

import (
	"encoding/binary"
	"testing"
	"time"
)

func TestLogonIdentitySurvivesInputAndLock(t *testing.T) {
	raw := make([]byte, 232)
	want := time.Date(2026, 12, 21, 6, 11, 0, 123456700, time.UTC)
	ticks := uint64(want.UnixNano()/100) + 116444736000000000
	binary.LittleEndian.PutUint32(raw, 1)
	binary.LittleEndian.PutUint32(raw[8:], 7)
	binary.LittleEndian.PutUint64(raw[168:], ticks)
	for i, flags := range []uint32{1, 0, 1, 0xffffffff} {
		binary.LittleEndian.PutUint32(raw[16:], flags)
		binary.LittleEndian.PutUint64(raw[184:], ticks+uint64(i)*10000000)
		binary.LittleEndian.PutUint64(raw[192:], ticks+uint64(i+1)*20000000)
		locked, at := decodeSessionInfo(raw, 7)
		if locked != (flags != 1) || !at.Equal(want) {
			t.Fatalf("flags %x: locked=%v login=%s", flags, locked, at)
		}
	}
	binary.LittleEndian.PutUint32(raw[16:], 1)
	if locked, at := decodeSessionInfo(raw, 8); !locked || !at.IsZero() {
		t.Fatal("accepted another WTS session")
	}
	for _, invalid := range []uint64{0, 116444736000000000, 2650467744000000000, ^uint64(0)} {
		binary.LittleEndian.PutUint64(raw[168:], invalid)
		if locked, at := decodeSessionInfo(raw, 7); !locked || !at.IsZero() {
			t.Fatal("accepted an invalid logon time", invalid)
		}
	}
	for _, invalid := range [][]byte{nil, raw[:175], make([]byte, 232)} {
		if locked, at := decodeSessionInfo(invalid, 7); !locked || !at.IsZero() {
			t.Fatal("unknown desktop treated as unlocked")
		}
	}
}
