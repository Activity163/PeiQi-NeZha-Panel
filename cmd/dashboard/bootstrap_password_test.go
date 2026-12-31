package main

import "testing"

func TestBootstrapAdminPassword(t *testing.T) {
	t.Run("default when env unset", func(t *testing.T) {
		t.Setenv("NZ_INITIAL_ADMIN_PASSWORD", "")
		if got := bootstrapAdminPassword(); got != "admin" {
			t.Fatalf("bootstrapAdminPassword() = %q, want admin", got)
		}
	})
	t.Run("env override", func(t *testing.T) {
		t.Setenv("NZ_INITIAL_ADMIN_PASSWORD", "LeanInitPass-0123456789abcdef")
		if got := bootstrapAdminPassword(); got != "LeanInitPass-0123456789abcdef" {
			t.Fatalf("bootstrapAdminPassword() = %q, want env value", got)
		}
	})
}
