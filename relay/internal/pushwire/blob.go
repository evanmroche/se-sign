// Package pushwire seals what a push says about a request (design: "Push"). Apple sees a fixed
// text and this blob. Only the phone can open it.
package pushwire

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/json"
	"errors"
)

// KeySize is the length of a notification key, which the phone makes for each relay.
const KeySize = 32

const (
	blobAD    = "agent-sign-push-blob-v1"
	plainSize = 128
)

// What a push is about.
const (
	OpNew = "new" // a request waits
	OpEnd = "end" // the request has ended, so its banner can go
)

// Message is the text in a blob.
type Message struct {
	V   int    `json:"v"` // Seal sets it
	Op  string `json:"op"`
	RID string `json:"rid"`
	RK  string `json:"rk"`
	Exp int64  `json:"exp"` // when the request expires, Unix time
}

// Seal returns nonce || ciphertext || tag for m. Spaces fill the text to 128 bytes, so each blob
// has 156 bytes and its length says nothing.
func Seal(key []byte, m Message) ([]byte, error) {
	nonce := make([]byte, 12)
	rand.Read(nonce)
	return seal(key, nonce, m)
}

func seal(key, nonce []byte, m Message) ([]byte, error) {
	if len(key) != KeySize {
		return nil, errors.New("pushwire: the notification key is not 32 bytes")
	}
	m.V = 1
	text, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	if len(text) > plainSize {
		return nil, errors.New("pushwire: the message is too long")
	}
	text = append(text, bytes.Repeat([]byte(" "), plainSize-len(text))...)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return gcm.Seal(nonce, nonce, text, []byte(blobAD)), nil
}
