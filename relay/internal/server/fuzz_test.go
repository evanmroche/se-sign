package server

import (
	"bytes"
	"crypto/ed25519"
	"io"
	"log"
	"testing"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

func fuzzSigner(f *testing.F) ssh.Signer {
	s, err := ssh.NewSignerFromKey(ed25519.NewKeyFromSeed(make([]byte, ed25519.SeedSize)))
	if err != nil {
		f.Fatal(err)
	}
	return s
}

// fuzzMessages is one valid message of each kind.
func fuzzMessages(f *testing.F) [][]byte {
	sg := fuzzSigner(f)
	blob := sg.PublicKey().Marshal()
	sig, err := sg.Sign(nil, []byte("sess"))
	if err != nil {
		f.Fatal(err)
	}
	ext := func(name string, contents []byte) []byte {
		return append(sshwire.AppendString([]byte{agentExtension}, []byte(name)), contents...)
	}
	return [][]byte{
		{agentRequestIDs},
		signMsg(sg.PublicKey(), sshsigData([]byte("x"))),
		ext(extSessionBind, bindBytes(blob, []byte("sess"), ssh.Marshal(sig))),
		ext(extPayload, sshwire.AppendString(sshwire.AppendString(nil, []byte("tree")), []byte("https://example.com/r"))),
		ext(extPick, sshwire.AppendString(nil, []byte("yk,k"))),
		certExtMsg("k", blob),
		signAnyMsg("yk,k", sshsigData([]byte("x"))),
		certAnyMsg("yk,k", blob),
		{agentExtension, 0xff, 0xff, 0xff, 0xff},
	}
}

// Any message gets a well-formed reply, and the state of the connection stays in its limits.
func FuzzAgentMessage(f *testing.F) {
	for _, m := range fuzzMessages(f) {
		f.Add(m)
	}
	cfg := Config{Name: "fuzz", URL: "https://signer.test", Listen: "127.0.0.1:0"}
	s, err := New(cfg, f.TempDir(), log.New(io.Discard, "", 0))
	if err != nil {
		f.Fatal(err)
	}
	// One device with one key, so a message can get as far as a request.
	pub := fuzzSigner(f).PublicKey()
	s.Timeout = time.Millisecond
	s.rateMax = 1 << 30
	s.devices = []*Device{{Device: "d", keys: []pairedKey{{name: "k", blob: pub.Marshal(), pub: pub}}}}
	f.Fuzz(func(t *testing.T, msg []byte) {
		if len(msg) == 0 {
			return // readFrame refuses it
		}
		st := &agentConn{}
		in := bytes.Clone(msg)
		for i := 0; i < 2; i++ {
			out := s.handleAgentMsg(st, msg)
			s.replied(st, nil)
			if len(out) == 0 {
				t.Fatal("empty reply")
			}
			switch out[0] {
			case agentFailure, agentExtensionFailure:
				if len(out) != 1 {
					t.Fatalf("reply %x", out)
				}
			case agentSuccess, agentIdentitiesAnswer:
			default:
				t.Fatalf("reply %x", out) // nobody approves here, so there is no signature
			}
		}
		if !bytes.Equal(in, msg) {
			t.Fatal("the message was changed")
		}
		if len(st.binds) > maxBinds || st.bindBytes > maxBindBytes || st.pending || s.PendingCount() != 0 {
			t.Fatalf("state %+v", st)
		}
	})
}

func FuzzReadFrame(f *testing.F) {
	f.Add([]byte{0, 0, 0, 1, agentRequestIDs})
	f.Add([]byte{0, 0, 0, 0})
	f.Add([]byte{0xff, 0xff, 0xff, 0xff, 1})
	f.Fuzz(func(t *testing.T, in []byte) {
		b, err := readFrame(bytes.NewReader(in))
		if err != nil {
			return
		}
		var out bytes.Buffer
		if err := writeFrame(&out, b); err != nil || len(b) == 0 || len(b) > maxMsg || !bytes.HasPrefix(in, out.Bytes()) {
			t.Fatalf("%x -> %x (%v)", in, b, err)
		}
	})
}

func FuzzParsers(f *testing.F) {
	f.Add(sshsigData([]byte("x")))
	f.Add(ssh.Marshal(&ssh.Signature{Format: "ssh-ed25519", Blob: make([]byte, 64)}))
	f.Add(sshwire.AppendString(nil, []byte("yk-git,git")))
	f.Add([]byte("https://example.com/\u202e"))
	f.Fuzz(func(t *testing.T, in []byte) {
		if sig, err := paragentSignature(in); err == nil {
			b := sshwire.AppendString(sshwire.AppendString(nil, []byte(sig.Format)), sig.Blob)
			if !bytes.Equal(b, in) {
				t.Fatalf("signature %x -> %x", in, b)
			}
		}
		if h := sshsigHash(in); h != nil && (len(h) != 64 || !bytes.HasSuffix(in, h)) {
			t.Fatalf("hash %x", h)
		}
		if names, err := parsePickNames(in); err == nil {
			if len(names) == 0 || len(names) > maxPickNames {
				t.Fatalf("names %q", names)
			}
			for _, n := range names {
				if !keyNameRE.MatchString(n) {
					t.Fatalf("name %q", n)
				}
			}
		}
		if r := cleanRemote(in); r != "" {
			if r != string(in) || len(r) > maxRemote || !utf8.ValidString(r) {
				t.Fatalf("remote %q", r)
			}
			for _, c := range r {
				if unicode.IsControl(c) || unicode.Is(unicode.Cf, c) {
					t.Fatalf("remote %q", r)
				}
			}
		}
	})
}
