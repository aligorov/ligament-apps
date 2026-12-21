package linkagent

import (
	"encoding/binary"
	"time"
)

// WTSINFOEXW.Level is followed by 4 bytes of alignment and the level 1
// union. WTSINFOEX_LEVEL1_W.LogonTime is aligned after the three WCHAR
// arrays. DisconnectTime and LastInputTime are unrelated to login identity.
func decodeSessionInfo(raw []byte, id uint32) (locked bool, logon time.Time) {
	const filetimeEpoch = 116_444_736_000_000_000
	const lastRFC3339Tick = 2_650_467_743_999_999_999 // 9999-12-31T23:59:59.9999999Z
	if id == 0 || len(raw) < 176 || binary.LittleEndian.Uint32(raw[:4]) != 1 || binary.LittleEndian.Uint32(raw[8:12]) != id {
		return true, time.Time{}
	}
	stamp := binary.LittleEndian.Uint64(raw[168:176])
	if stamp <= filetimeEpoch || stamp > lastRFC3339Tick {
		return true, time.Time{}
	}
	ticks := int64(stamp - filetimeEpoch)
	return binary.LittleEndian.Uint32(raw[16:20]) != 1, time.Unix(ticks/10_000_000, ticks%10_000_000*100).UTC()
}
