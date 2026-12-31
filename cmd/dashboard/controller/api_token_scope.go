package controller

import (
	"github.com/gin-gonic/gin"

	"github.com/nezhahq/nezha/model"
)

// restScopeMiddleware is kept at each retained REST route so the route table
// still documents its historical scope. Dashboard authentication is JWT-only;
// JWT callers always pass through and enforce their account role and ownership.
func restScopeMiddleware(scope string) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Next()
	}
}

// restScopeAllOf is the multi-scope route variant. JWT callers pass through;
// the named capabilities remain part of the route signature for compatibility.
func restScopeAllOf(scopes ...string) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Next()
	}
}

// serverConfigSensitiveScope names the scope historically required to read
// agent-downlink credentials from GET /server/config/:id.
func serverConfigSensitiveScope() string { return model.ScopeServerWrite }
