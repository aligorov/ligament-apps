//go:build windows

package linkagent

import (
	"errors"
	"testing"
)

func TestResolveInteractiveSession(t *testing.T) {
	original := enumerateInteractiveSessions
	defer func() { enumerateInteractiveSessions = original }()

	t.Run("no active sessions", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return nil, nil
		}
		sess, err := ResolveInteractiveSession()
		if sess != nil || !errors.Is(err, ErrNoActiveInteractiveUser) {
			t.Fatalf("got sess=%v, err=%v, want ErrNoActiveInteractiveUser", sess, err)
		}
		if user := CurrentInteractiveUser(); user != "" {
			t.Fatalf("CurrentInteractiveUser() = %q, want empty", user)
		}
	})

	t.Run("single console or rdp user", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return []InteractiveSession{{SessionID: 2, Username: "alice"}}, nil
		}
		sess, err := ResolveInteractiveSession()
		if err != nil || sess == nil || sess.SessionID != 2 || sess.Username != "alice" {
			t.Fatalf("got sess=%v, err=%v, want SessionID=2, Username=alice", sess, err)
		}
		if user := CurrentInteractiveUser(); user != "alice" {
			t.Fatalf("CurrentInteractiveUser() = %q, want alice", user)
		}
	})

	t.Run("ambiguous multiple users", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return []InteractiveSession{
				{SessionID: 1, Username: "alice"},
				{SessionID: 2, Username: "bob"},
			}, nil
		}
		sess, err := ResolveInteractiveSession()
		if sess != nil || !errors.Is(err, ErrAmbiguousInteractiveSession) {
			t.Fatalf("got sess=%v, err=%v, want ErrAmbiguousInteractiveSession", sess, err)
		}
		if user := CurrentInteractiveUser(); user != "" {
			t.Fatalf("CurrentInteractiveUser() = %q, want empty (must not choose randomly)", user)
		}
	})

	t.Run("missing physical console never selects an RDP user", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return []InteractiveSession{{SessionID: 4, Username: "rdp"}}, nil
		}
		origConsole := getActiveConsoleSessionID
		defer func() { getActiveConsoleSessionID = origConsole }()
		for _, id := range []uint32{0, 0xFFFFFFFF} {
			getActiveConsoleSessionID = func() uint32 { return id }
			if s, _, err := ResolveTargetSession(true); s != nil || !errors.Is(err, ErrNoActiveInteractiveUser) {
				t.Fatalf("console %d selected %v, err=%v", id, s, err)
			}
		}
	})

	t.Run("unattended logon screen fallback", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return nil, nil
		}
		origConsole := getActiveConsoleSessionID
		defer func() { getActiveConsoleSessionID = origConsole }()
		getActiveConsoleSessionID = func() uint32 { return 1 }

		// Attended should fail with no active user
		sess, _, err := ResolveTargetSession(false)
		if sess != nil || !errors.Is(err, ErrNoActiveInteractiveUser) {
			t.Fatalf("attended: got sess=%v, err=%v, want ErrNoActiveInteractiveUser", sess, err)
		}

		// Unattended should resolve console session at default desktop (persistent across logon)
		sess, desktop, err := ResolveTargetSession(true)
		if err != nil || sess == nil || sess.SessionID != 1 || desktop != `winsta0\default` {
			t.Fatalf("unattended: got sess=%v, desktop=%q, err=%v, want SessionID=1, winsta0\\default", sess, desktop, err)
		}
	})

	t.Run("unattended multiple users targets console session", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return []InteractiveSession{
				{SessionID: 1, Username: "alice"},
				{SessionID: 2, Username: "bob"},
			}, nil
		}
		origConsole := getActiveConsoleSessionID
		defer func() { getActiveConsoleSessionID = origConsole }()
		getActiveConsoleSessionID = func() uint32 { return 2 }

		// Attended should fail with ambiguous error
		sess, _, err := ResolveTargetSession(false)
		if sess != nil || !errors.Is(err, ErrAmbiguousInteractiveSession) {
			t.Fatalf("attended: got sess=%v, err=%v, want ErrAmbiguousInteractiveSession", sess, err)
		}

		// Unattended should attach to console session (SessionID 2)
		sess, desktop, err := ResolveTargetSession(true)
		if err != nil || sess == nil || sess.SessionID != 2 || sess.Username != "bob" || desktop != `winsta0\default` {
			t.Fatalf("unattended: got sess=%v, desktop=%q, err=%v, want SessionID=2 (bob), winsta0\\default", sess, desktop, err)
		}
	})

	t.Run("unattended with single rdp user targets physical console session", func(t *testing.T) {
		enumerateInteractiveSessions = func() ([]InteractiveSession, error) {
			return []InteractiveSession{
				{SessionID: 1, Username: "alice_rdp"},
			}, nil
		}
		origConsole := getActiveConsoleSessionID
		defer func() { getActiveConsoleSessionID = origConsole }()
		getActiveConsoleSessionID = func() uint32 { return 5 }

		// Attended attaches to the single interactive user (Session 1)
		sess, _, err := ResolveTargetSession(false)
		if err != nil || sess == nil || sess.SessionID != 1 {
			t.Fatalf("attended: got sess=%v, err=%v, want SessionID=1", sess, err)
		}

		// Unattended MUST attach to physical console session (Session 5), NOT the RDP session
		sess, desktop, err := ResolveTargetSession(true)
		if err != nil || sess == nil || sess.SessionID != 5 || desktop != `winsta0\default` {
			t.Fatalf("unattended: got sess=%v, desktop=%q, err=%v, want SessionID=5, winsta0\\default", sess, desktop, err)
		}
	})
}

func TestDecodeWTSClientProtocolTypeUsesUSHORTLength(t *testing.T) {
	protocol := uint16(wtsProtocolTypeRDP)
	if got, ok := decodeWTSClientProtocolType(&protocol, 2); !ok || got != wtsProtocolTypeRDP {
		t.Fatalf("decode two-byte RDP protocol = %d, %t", got, ok)
	}
	if _, ok := decodeWTSClientProtocolType(&protocol, 1); ok {
		t.Fatal("accepted a truncated WTSClientProtocolType buffer")
	}
	if _, ok := decodeWTSClientProtocolType(nil, 2); ok {
		t.Fatal("accepted a nil WTSClientProtocolType buffer")
	}
}
