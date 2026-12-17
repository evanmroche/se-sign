package server

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"golang.org/x/crypto/ssh"
)

// Device is one paired signer device (the iPhone, or the desk signer on the
// Mac), as stored in pairing.json. A published Device is never changed: a
// change makes a copy, so pointer identity tells whether it was replaced.
type Device struct {
	Device       string            `json:"device"`
	APNsToken    string            `json:"apns_token"`
	APNsEnv      string            `json:"apns_env"`
	TransportKey string            `json:"transport_key"`
	Keys         map[string]string `json:"keys"`
	Paired       int64             `json:"paired"`

	transport *ecdsa.PublicKey
	tkRaw     []byte      // the 65-byte X9.63 point
	keys      []pairedKey // sorted by name
}

// pairingFile is the format of pairing.json.
type pairingFile struct {
	Devices []*Device `json:"devices"`
}

// maxDevices is the most devices one relay pairs.
const maxDevices = 4

// pairedKey is one parsed entry of Keys. The relay gives names no meaning.
type pairedKey struct {
	name    string
	pub     ssh.PublicKey
	blob    []byte
	comment string
}

// Limits on the key map.
const maxKeys = 16

var keyNameRE = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)

// check parses every key and refuses anything the design does not allow.
func (p *Device) check() error {
	if len(p.Device) > 200 {
		return errors.New("device is too long")
	}
	for _, c := range p.Device {
		if c < 0x20 || c == 0x7f {
			return errors.New("device has a control character")
		}
	}
	if err := checkAPNs(p.APNsToken, p.APNsEnv); err != nil {
		return err
	}
	tk, raw, err := parseTransportKey(p.TransportKey)
	if err != nil {
		return err
	}
	if len(p.Keys) == 0 || len(p.Keys) > maxKeys {
		return errors.New("keys must hold 1 to 16 keys")
	}
	names := make([]string, 0, len(p.Keys))
	for n := range p.Keys {
		names = append(names, n)
	}
	sort.Strings(names)
	keys := make([]pairedKey, 0, len(names))
	seen := map[string]bool{}
	for _, n := range names {
		if !keyNameRE.MatchString(n) {
			return errors.New("keys: bad key name")
		}
		pub, comment, err := parseP256AuthorizedKey(p.Keys[n])
		if err != nil {
			return errors.New("keys." + n + ": " + err.Error())
		}
		blob := pub.Marshal()
		// Each blob belongs to one name, so the name of a request is never in doubt.
		if seen[string(blob)] {
			return errors.New("keys: the same key is given twice")
		}
		seen[string(blob)] = true
		keys = append(keys, pairedKey{name: n, pub: pub, blob: blob, comment: comment})
	}
	p.transport, p.tkRaw, p.keys = tk, raw, keys
	return nil
}

func checkAPNs(token, env string) error {
	if env != "development" && env != "production" {
		return errors.New("apns_env must be development or production")
	}
	if len(token) > 200 {
		return errors.New("apns_token is too long")
	}
	if _, err := hex.DecodeString(token); err != nil {
		return errors.New("apns_token is not hex")
	}
	return nil
}

// parseTransportKey reads a b64 X9.63 uncompressed P-256 point (65 bytes).
func parseTransportKey(s string) (*ecdsa.PublicKey, []byte, error) {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil || len(b) != 65 || b[0] != 4 {
		return nil, nil, errors.New("transport_key is not a b64 65-byte P-256 point")
	}
	// ecdh checks that the point is on the curve.
	if _, err := ecdh.P256().NewPublicKey(b); err != nil {
		return nil, nil, errors.New("transport_key is not on P-256")
	}
	return &ecdsa.PublicKey{
		Curve: elliptic.P256(),
		X:     new(big.Int).SetBytes(b[1:33]),
		Y:     new(big.Int).SetBytes(b[33:]),
	}, b, nil
}

// transportFP is the transport key fingerprint: "SHA256:" and the b64 of the
// SHA-256 of the 65-byte point, with no padding, like an ssh fingerprint.
func (p *Device) transportFP() string {
	sum := sha256.Sum256(p.tkRaw)
	return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
}

// findBlob returns the key with this blob, or nil.
func (p *Device) findBlob(blob []byte) *pairedKey {
	for i := range p.keys {
		if bytes.Equal(blob, p.keys[i].blob) {
			return &p.keys[i]
		}
	}
	return nil
}

// findName returns the key with this name, or nil.
func (p *Device) findName(name string) *pairedKey {
	for i := range p.keys {
		if p.keys[i].name == name {
			return &p.keys[i]
		}
	}
	return nil
}

// replaces reports whether a new pairing n replaces the paired device d: the
// same device name, the same transport key, or a key blob in common.
func (n *Device) replaces(d *Device) bool {
	if n.Device == d.Device || bytes.Equal(n.tkRaw, d.tkRaw) {
		return true
	}
	for _, k := range n.keys {
		if d.findBlob(k.blob) != nil {
			return true
		}
	}
	return false
}

// collides returns why n cannot sit beside d: a key name or a key blob that
// both hold. It returns "" when they can.
func (n *Device) collides(d *Device) string {
	for _, k := range n.keys {
		if d.findName(k.name) != nil {
			return "key name " + k.name + " is held by another device"
		}
		if d.findBlob(k.blob) != nil {
			return "key " + k.name + " is held by another device"
		}
	}
	return ""
}

// checkDevices refuses a device list the design does not allow: more than
// maxDevices, or a key name or blob held by two devices.
func checkDevices(ds []*Device) error {
	if len(ds) > maxDevices {
		return errors.New("more than 4 devices")
	}
	for i := range ds {
		for j := i + 1; j < len(ds); j++ {
			if why := ds[i].collides(ds[j]); why != "" {
				return errors.New(why)
			}
		}
	}
	return nil
}

// parseP256AuthorizedKey accepts exactly one ecdsa-sha2-nistp256 authorized_keys
// line with no options.
func parseP256AuthorizedKey(line string) (ssh.PublicKey, string, error) {
	if strings.ContainsAny(line, "\r\n") {
		return nil, "", errors.New("must be one line")
	}
	pub, comment, opts, rest, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil {
		return nil, "", errors.New("not an authorized_keys line")
	}
	if len(opts) != 0 || len(rest) != 0 {
		return nil, "", errors.New("options or extra lines are not allowed")
	}
	if pub.Type() != ssh.KeyAlgoECDSA256 {
		return nil, "", errors.New("must be ecdsa-sha2-nistp256")
	}
	return pub, comment, nil
}

// loadDevices reads pairing.json. A missing file means no devices. A file in
// the old one-device format (the device's fields at the top level) loads as
// one device. The next save writes the new format.
func loadDevices(path string) ([]*Device, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var top map[string]json.RawMessage
	if err := json.Unmarshal(b, &top); err != nil {
		return nil, errors.New("pairing.json: " + err.Error())
	}
	var ds []*Device
	if _, ok := top["devices"]; ok {
		var f pairingFile
		if err := json.Unmarshal(b, &f); err != nil {
			return nil, errors.New("pairing.json: " + err.Error())
		}
		ds = f.Devices
	} else {
		var d Device
		if err := json.Unmarshal(b, &d); err != nil {
			return nil, errors.New("pairing.json: " + err.Error())
		}
		ds = []*Device{&d}
	}
	for _, d := range ds {
		if d == nil {
			return nil, errors.New("pairing.json: a device is null")
		}
		if err := d.check(); err != nil {
			return nil, errors.New("pairing.json: " + err.Error())
		}
	}
	if err := checkDevices(ds); err != nil {
		return nil, errors.New("pairing.json: " + err.Error())
	}
	return ds, nil
}

// saveDevices writes pairing.json atomically with mode 0600. With no devices
// it removes the file.
func saveDevices(path string, ds []*Device) error {
	if len(ds) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		return nil
	}
	b, err := json.MarshalIndent(pairingFile{Devices: ds}, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(path, append(b, '\n'))
}

func writeFileAtomic(path string, b []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".tmp-"+filepath.Base(path))
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if err := f.Chmod(0o600); err != nil {
		f.Close()
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
