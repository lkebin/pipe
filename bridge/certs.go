package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"time"
)

// localIPs returns all non-loopback interface IPs (IPv4 and IPv6).
func localIPs() []net.IP {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil
	}
	var ips []net.IP
	for _, a := range addrs {
		ipn, ok := a.(*net.IPNet)
		if !ok || ipn.IP.IsLoopback() || ipn.IP.IsLinkLocalUnicast() {
			continue
		}
		ips = append(ips, ipn.IP)
	}
	return ips
}

// GenerateSelfSignedCert creates an in-memory self-signed server certificate
// (ECDSA P-256, CN=pipe-bridge, valid 10 years). Nothing is written to disk.
func GenerateSelfSignedCert(hostname string) (tls.Certificate, error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, err
	}
	now := time.Now()
	tmpl := x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: "pipe-bridge", Organization: []string{"pipe-bridge"}},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              []string{"localhost"},
		IPAddresses:           append([]net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")}, localIPs()...),
	}
	if hostname != "" {
		tmpl.DNSNames = append(tmpl.DNSNames, hostname, hostname+".local")
	}
	der, err := x509.CreateCertificate(rand.Reader, &tmpl, &tmpl, &priv.PublicKey, priv)
	if err != nil {
		return tls.Certificate{}, err
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		return tls.Certificate{}, err
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	return tls.X509KeyPair(certPEM, keyPEM)
}

// resolveTLSCert returns the certificate the bridge should serve with: loaded
// from -tls-cert/-tls-key when both are given, otherwise a freshly generated
// random self-signed certificate (never written to disk).
func resolveTLSCert(certFile, keyFile string) (tls.Certificate, bool, error) {
	if (certFile == "") != (keyFile == "") {
		return tls.Certificate{}, false, errors.New("-tls-cert and -tls-key must be provided together")
	}
	if certFile != "" {
		cert, err := tls.LoadX509KeyPair(certFile, keyFile)
		if err != nil {
			return tls.Certificate{}, false, fmt.Errorf("load TLS cert: %w", err)
		}
		return cert, true, nil
	}
	hostname, _ := os.Hostname()
	cert, err := GenerateSelfSignedCert(hostname)
	if err != nil {
		return tls.Certificate{}, false, fmt.Errorf("generate self-signed cert: %w", err)
	}
	return cert, false, nil
}
