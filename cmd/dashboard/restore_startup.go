package main

import (
	"crypto/tls"
	"fmt"
	"net"

	"github.com/nezhahq/nezha/service/singleton"
)

// closeDatabase releases the database handles opened during startup. main
// calls it before exiting on a startup failure.
func closeDatabase() {
	if singleton.DB != nil {
		if sqlDB, err := singleton.DB.DB(); err == nil {
			_ = sqlDB.Close()
		}
	}
}

// openDashboardHTTPS opens the listener and loads the certificate the HTTPS
// server will use. The listener comes from the same selection as every
// dashboard listener (an inherited socket in builds that adopt one, otherwise
// a bind), and the server later serves on exactly this listener with exactly
// this certificate, so nothing that was checked can change in between. It
// returns nil when HTTPS is disabled.
func openDashboardHTTPS(address string, port uint16, certPath, keyPath string) (net.Listener, *tls.Certificate, error) {
	if port == 0 {
		return nil, nil, nil
	}
	cert, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		return nil, nil, fmt.Errorf("https: load certificate: %w", err)
	}
	l, err := openDashboardListener("tcp", address, dashboardHTTPSListener)
	if err != nil {
		return nil, nil, fmt.Errorf("https: %w", err)
	}
	return l, &cert, nil
}
