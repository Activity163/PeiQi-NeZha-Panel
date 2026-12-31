package controller

import (
	"github.com/gin-gonic/gin"

	"github.com/nezhahq/nezha/model"
)

const apiTokenCtxKey = "nz_api_token" // #nosec G101 -- gin context key name, not a credential

// APITokenFromContext returns any legacy token-associated identity attached to
// the request. Dashboard authentication is JWT-only, so this is normally nil;
// retained ownership helpers use it as an optional narrowing view.
func APITokenFromContext(c *gin.Context) *model.APIToken {
	v, ok := c.Get(apiTokenCtxKey)
	if !ok {
		return nil
	}
	t, _ := v.(*model.APIToken)
	return t
}
