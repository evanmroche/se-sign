// Command fakeapns plays Apple's push service on the relay machine of the end to end test. The
// container sends both APNs host names to it, so no push of the test goes to Apple.
//
//	fakeapns <folder>
//
// It writes ca.pem and the push key apns.p8 to the folder, listens on 127.0.0.1:443, and adds each
// push to the file "pushes" as one JSON line.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"log"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"
)

func must[T any](v T, err error) T {
	if err != nil {
		log.Fatal(err)
	}
	return v
}

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: fakeapns <folder>")
	}
	dir := os.Args[1]
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	cert := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		DNSNames:     []string{"api.push.apple.com", "api.sandbox.push.apple.com"},
		NotBefore:    time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
	}
	der := must(x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key))
	// The relay reads both as another user. They are worth nothing outside the container.
	write := func(name, kind string, der []byte) {
		must(0, os.WriteFile(filepath.Join(dir, name), pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der}), 0o644))
	}
	write("apns.p8", "PRIVATE KEY", must(x509.MarshalPKCS8PrivateKey(key)))
	pushes := must(os.OpenFile(filepath.Join(dir, "pushes"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644))
	l := must(tls.Listen("tcp", "127.0.0.1:443", &tls.Config{
		NextProtos:   []string{"h2"},
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
	}))
	// The last file: the relay starts when it is there.
	write("ca.pem", "CERTIFICATE", der)

	var mu sync.Mutex
	log.Fatal(http.Serve(l, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		must(0, json.NewEncoder(pushes).Encode(map[string]any{"host": r.Host, "path": r.URL.Path, "header": r.Header, "body": string(body)}))
	})))
}
