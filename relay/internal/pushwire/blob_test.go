package pushwire

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
)

// vectors is testdata/blob.json. The Swift tests read the same file.
type vectors struct {
	Good []struct {
		Name string  `json:"name"`
		Key  []byte  `json:"key"`
		Blob []byte  `json:"blob"`
		Want Message `json:"want"`
	} `json:"good"`
	// Bad blobs. The phone must open none of them.
	Bad []struct {
		Name string `json:"name"`
		Key  []byte `json:"key"`
		Blob []byte `json:"blob"`
	} `json:"bad"`
}

// open does what the phone does.
func open(key, blob []byte) (Message, error) {
	var m Message
	if len(blob) != 156 {
		return m, errors.New("length")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return m, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return m, err
	}
	text, err := gcm.Open(nil, blob[:12], blob[12:], []byte("agent-sign-push-blob-v1"))
	if err != nil {
		return m, err
	}
	// Unmarshal takes spaces after the object, and nothing else.
	if err := json.Unmarshal(text, &m); err != nil {
		return m, err
	}
	if m.V != 1 || (m.Op != OpNew && m.Op != OpEnd) {
		return m, errors.New("version or op")
	}
	return m, nil
}

func TestVectors(t *testing.T) {
	b, err := os.ReadFile("testdata/blob.json")
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Good) < 2 || len(v.Bad) < 9 {
		t.Fatalf("%d good and %d bad vectors", len(v.Good), len(v.Bad))
	}
	for _, c := range v.Good {
		if m, err := open(c.Key, c.Blob); err != nil || m != c.Want {
			t.Errorf("%s: %+v %v", c.Name, m, err)
		}
		// The relay makes the same bytes.
		if got, err := seal(c.Key, bytes.Clone(c.Blob[:12]), c.Want); err != nil || !bytes.Equal(got, c.Blob) {
			t.Errorf("%s: sealed %x, %v", c.Name, got, err)
		}
	}
	for _, c := range v.Bad {
		if m, err := open(c.Key, c.Blob); err == nil {
			t.Errorf("%s: opened %+v", c.Name, m)
		}
	}
}

func TestSeal(t *testing.T) {
	key := bytes.Repeat([]byte{7}, KeySize)
	m := Message{Op: OpNew, RID: "abcdefghijklmnopqrstuv", RK: "0011223344556677", Exp: 1797465660}
	a, err := Seal(key, m)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := Seal(key, m)
	if len(a) != 156 || bytes.Equal(a[:12], b[:12]) {
		t.Fatalf("%d bytes, the nonces are equal: %v", len(a), bytes.Equal(a[:12], b[:12]))
	}
	m.V = 1
	if got, err := open(key, a); err != nil || got != m {
		t.Fatalf("%+v %v", got, err)
	}
	if _, err := Seal(key[:16], m); err == nil {
		t.Error("sealed with a short key")
	}
	m.RID = strings.Repeat("x", 128)
	if _, err := Seal(key, m); err == nil {
		t.Error("sealed a long message")
	}
}
