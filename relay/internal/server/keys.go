package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

// LoadOrCreateKey reads the relay's Ed25519 seed, or makes one on first start.
// The file is 0600 and holds the 32-byte seed only. It appears complete or not
// at all, so a full disk or a crash on the first start leaves no short file.
func LoadOrCreateKey(path string) (ed25519.PrivateKey, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		seed := make([]byte, ed25519.SeedSize)
		if _, err := rand.Read(seed); err != nil {
			return nil, err
		}
		tmp, err := writeTemp(path, seed)
		if err != nil {
			return nil, err
		}
		defer os.Remove(tmp)
		// Link, not rename: it fails when the file exists, so it never replaces a key.
		if err := os.Link(tmp, path); err != nil {
			return nil, err
		}
		// When only the sync fails, the key is in place and usable. The first pairing syncs
		// the same directory again, and nothing depends on the key before that.
		if err := syncDir(filepath.Dir(path)); err != nil && !errors.Is(err, errNotSynced) {
			return nil, err
		}
		return ed25519.NewKeyFromSeed(seed), nil
	}
	if err != nil {
		return nil, err
	}
	if len(b) != ed25519.SeedSize {
		// Never repair it here: a new key would break every pairing.
		return nil, fmt.Errorf("relay key: %s is not a 32-byte seed. Restore it from a backup. Delete it only if no device was ever paired", path)
	}
	return ed25519.NewKeyFromSeed(b), nil
}

// RK is the relay ID: the first 8 bytes of SHA-256 of the public key, as hex.
func RK(pub ed25519.PublicKey) string {
	sum := sha256.Sum256(pub)
	return hex.EncodeToString(sum[:8])
}
