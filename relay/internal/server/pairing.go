package server

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"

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
	// Relay is the relay's name when the device paired. The device builds its
	// certificates with that name. A file can lack it.
	Relay string `json:"relay,omitempty"`
	// Version is what the device said it runs in its last call, and Seen is when it first said so.
	Version string `json:"version,omitempty"`
	Seen    int64  `json:"seen,omitempty"`
	// Calls holds the nonces of the last calls that changed this entry, so that
	// a restart does not let one of them work again.
	Calls []appliedCall `json:"calls,omitempty"`
	// PushOff says why the relay dropped the push token. A new token clears it.
	PushOff *pushOff `json:"push_off,omitempty"`
	// NotifyKey seals the pushes to the device, b64. Without it they have the form from before the
	// sealed push. It is a secret like the token: never show it.
	NotifyKey string `json:"notify_key,omitempty"`
	// NoBanners says that the owner chose no banners on the device.
	NoBanners bool `json:"no_banners,omitempty"`
	// App is the last report of the device about its build.
	App *AppReport `json:"app,omitempty"`

	transport *ecdsa.PublicKey
	tkRaw     []byte      // the 65-byte X9.63 point
	notifyKey []byte      // NotifyKey, or nil
	keys      []pairedKey // sorted by name
	lastCall  *int64      // when the last good call came, or Seen after a restart. Copies share it. Guard it with Server.mu.
}

// appliedCall is one call that changed the device's entry.
type appliedCall struct {
	Nonce string `json:"nonce"` // b64url
	Time  int64  `json:"time"`  // the Agent-Sign-Time of the call
}

// pushOff is the push failure that made the relay drop a token.
type pushOff struct {
	At     int64  `json:"at"`
	Reason string `json:"reason"`
}

// maxCalls caps Calls. The oldest goes first.
const maxCalls = 64

// addCall records a call. It makes a new slice, because copies of a Device share the old one.
func (p *Device) addCall(nonce [16]byte, t int64, now time.Time) {
	keep := []appliedCall{}
	for _, c := range p.Calls {
		if now.Unix()-c.Time <= int64(nonceKeep/time.Second) {
			keep = append(keep, c)
		}
	}
	keep = append(keep, appliedCall{Nonce: base64.RawURLEncoding.EncodeToString(nonce[:]), Time: t})
	p.Calls = keep[max(len(keep)-maxCalls, 0):]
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

var (
	keyNameRE = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)
	commentRE = regexp.MustCompile(`^[A-Za-z0-9._@-]{0,64}$`)
)

// commentOK reports whether the key with this name may have this comment. People and scripts
// find a key by its comment in "ssh-add -L", and put the line in shell files. So a comment holds
// no shell characters, and a comment of the phone app belongs to the key that it names.
func commentOK(name, comment string) bool {
	if !commentRE.MatchString(comment) {
		return false
	}
	of, phone := strings.CutPrefix(comment, "iphone-agent-sign-")
	switch {
	case !phone:
		return true
	case of == "ca": // the app's comment for ssh-ca
		return name == "ssh-ca"
	default:
		return of == name
	}
}

// checkNew is check for the keys that a device sends. It also refuses a comment that is not OK.
func (p *Device) checkNew() error {
	if err := p.check(); err != nil {
		return err
	}
	for _, k := range p.keys {
		if _, comment, err := parseP256AuthorizedKey(p.Keys[k.name]); err != nil || !commentOK(k.name, comment) {
			return errors.New("keys." + k.name + ": bad comment")
		}
	}
	return nil
}

// check parses every key and refuses anything the design does not allow. A pairing from an older
// relay can hold a comment that is not OK. The agent then serves "key-<name>" in its place.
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
	notify, err := parseNotifyKey(p.NotifyKey)
	if err != nil {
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
		if !commentOK(n, comment) {
			comment = "key-" + n
		}
		keys = append(keys, pairedKey{name: n, pub: pub, blob: blob, comment: comment})
	}
	p.transport, p.tkRaw, p.notifyKey, p.keys, p.lastCall = tk, raw, notify, keys, new(int64)
	*p.lastCall = p.Seen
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
	// It checks that the point is on the curve.
	key, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), b)
	if err != nil {
		return nil, nil, errors.New("transport_key is not on P-256")
	}
	return key, b, nil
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
// same transport key, or a key blob in common. The same name alone is not
// enough: two devices can have the same default name.
func (n *Device) replaces(d *Device) bool {
	if bytes.Equal(n.tkRaw, d.tkRaw) {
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

// errNotSynced means that the change is in place, but may not survive a power loss.
var errNotSynced = errors.New("cannot sync the directory")

// saveDevices writes pairing.json atomically with mode 0600. With no devices
// it removes the file. On errNotSynced the change is in place.
func saveDevices(path string, ds []*Device) error {
	if len(ds) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		return syncDir(filepath.Dir(path))
	}
	b, err := json.MarshalIndent(pairingFile{Devices: ds}, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(path, append(b, '\n'))
}

func writeFileAtomic(path string, b []byte) error {
	tmp, err := writeTemp(path, b)
	if err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	return syncDir(filepath.Dir(path))
}

// writeTemp writes b to a new 0600 file next to path, syncs it, and returns its
// name. It leaves no file on an error.
func writeTemp(path string, b []byte) (string, error) {
	f, err := os.CreateTemp(filepath.Dir(path), ".tmp-"+filepath.Base(path))
	if err != nil {
		return "", err
	}
	err = f.Chmod(0o600)
	if err == nil {
		_, err = f.Write(b)
	}
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(f.Name())
		return "", err
	}
	return f.Name(), nil
}

// syncDir makes a rename, link, or remove in dir survive a power loss. Some file
// systems cannot sync a directory. That is not an error.
func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return fmt.Errorf("%w: %v", errNotSynced, err)
	}
	defer d.Close()
	if err := d.Sync(); err != nil && !errors.Is(err, syscall.EINVAL) && !errors.Is(err, errors.ErrUnsupported) && !errors.Is(err, syscall.ENOTTY) {
		return fmt.Errorf("%w: %v", errNotSynced, err)
	}
	return nil
}
