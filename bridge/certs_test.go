package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestGenerateSelfSignedCert(t *testing.T) {
	cert, err := GenerateSelfSignedCert("my-mac")
	if err != nil {
		t.Fatalf("generate: %v", err)
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if leaf.Subject.CommonName != "pipe-bridge" {
		t.Errorf("CN = %q, want pipe-bridge", leaf.Subject.CommonName)
	}
	found := map[string]bool{}
	for _, d := range leaf.DNSNames {
		found[d] = true
	}
	for _, ip := range leaf.IPAddresses {
		found[ip.String()] = true
	}
	for _, want := range []string{"localhost", "my-mac", "my-mac.local", "127.0.0.1", "::1"} {
		if !found[want] {
			t.Errorf("SAN missing %q (dns=%v ips=%v)", want, leaf.DNSNames, leaf.IPAddresses)
		}
	}
	if valid := leaf.NotAfter.Sub(leaf.NotBefore); valid < 9*365*24*time.Hour {
		t.Errorf("validity = %v, want ~10 years", valid)
	}
	if err := leaf.VerifyHostname("127.0.0.1"); err != nil {
		t.Errorf("VerifyHostname(127.0.0.1) = %v, want nil", err)
	}
	if err := leaf.VerifyHostname("10.255.255.1"); err == nil {
		t.Error("VerifyHostname(10.255.255.1) = nil, want mismatch error")
	}
}

func TestResolveTLSCertRequiresPair(t *testing.T) {
	if _, _, err := resolveTLSCert("/tmp/cert.pem", ""); err == nil {
		t.Fatal("expected error when only -tls-cert is given")
	}
	if _, _, err := resolveTLSCert("", "/tmp/key.pem"); err == nil {
		t.Fatal("expected error when only -tls-key is given")
	}
}

func pemEncodeKey(c tls.Certificate) ([]byte, error) {
	ec, ok := c.PrivateKey.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("private key is not ECDSA")
	}
	der, err := x509.MarshalECPrivateKey(ec)
	if err != nil {
		return nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}), nil
}

func TestResolveTLSCertLoadsFiles(t *testing.T) {
	gen, err := GenerateSelfSignedCert("test-host")
	if err != nil {
		t.Fatal(err)
	}
	keyPEM, err := pemEncodeKey(gen)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: gen.Certificate[0]})
	dir := t.TempDir()
	certPath := filepath.Join(dir, "cert.pem")
	keyPath := filepath.Join(dir, "key.pem")
	if err := os.WriteFile(certPath, certPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	cert, fromFiles, err := resolveTLSCert(certPath, keyPath)
	if err != nil {
		t.Fatalf("resolve: %v", err)
	}
	if !fromFiles {
		t.Error("fromFiles = false, want true")
	}
	if len(cert.Certificate) == 0 {
		t.Error("no certificate loaded")
	}
	// 不存在的文件必须报错，不能回退随机证书
	if _, _, err := resolveTLSCert(filepath.Join(dir, "nope.pem"), keyPath); err == nil {
		t.Error("expected error for missing cert file")
	}
}

func TestTLSListenerHandshake(t *testing.T) {
	cert, err := GenerateSelfSignedCert("test-host")
	if err != nil {
		t.Fatal(err)
	}
	hub := newHub("tok")
	mux := http.NewServeMux()
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
		if err != nil {
			return
		}
		newConn(ws, hub, "").readPump()
	})
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{cert},
		MinVersion:   tls.VersionTLS12,
	})
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	client := &http.Client{Transport: &http.Transport{
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
	}}
	url := "wss://" + ln.Addr().String() + "/ws"
	c, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPClient: client})
	if err != nil {
		t.Fatalf("dial wss: %v", err)
	}
	defer c.Close(websocket.StatusNormalClosure, "")
	if err := c.Write(ctx, websocket.MessageText, []byte(`{"type":"hello","role":"client","token":"tok"}`)); err != nil {
		t.Fatalf("write: %v", err)
	}
	_, data, err := c.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if !strings.Contains(string(data), "hello_ack") {
		t.Fatalf("reply = %s, want hello_ack", data)
	}

	// 错误 token 经 wss 仍应被拒：invalid token 并关闭。
	bad, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPClient: client})
	if err != nil {
		t.Fatalf("dial wss (bad token): %v", err)
	}
	defer bad.Close(websocket.StatusNormalClosure, "")
	if err := bad.Write(ctx, websocket.MessageText, []byte(`{"type":"hello","role":"client","token":"wrong"}`)); err != nil {
		t.Fatalf("write (bad token): %v", err)
	}
	_, badData, err := bad.Read(ctx)
	if err != nil {
		t.Fatalf("read (bad token): %v", err)
	}
	if !strings.Contains(string(badData), "invalid token") {
		t.Fatalf("reply = %s, want invalid token", badData)
	}
}

func TestPlaintextRejectedOnTLSListener(t *testing.T) {
	cert, err := GenerateSelfSignedCert("test-host")
	if err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{cert},
		MinVersion:   tls.VersionTLS12,
	})
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: http.NewServeMux()}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })

	resp, err := http.Get("http://" + ln.Addr().String() + "/ws")
	if err == nil {
		resp.Body.Close()
		// Go's TLS server replies 400 to plaintext HTTP; it must never serve the request.
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("plaintext HTTP got status %d, want 400 (rejected)", resp.StatusCode)
		}
	}
}
