package controller

import (
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"

	"github.com/nezhahq/nezha/model"
	"github.com/nezhahq/nezha/service/singleton"
)

func TestGetServerConfigForeignAndUnknownIDsAreIndistinguishable(t *testing.T) {
	cleanup, _ := setupControllerTest(t)
	defer cleanup()
	require.NoError(t, singleton.DB.Create(&model.User{Common: model.Common{ID: 200}, Username: "bob", Role: model.RoleMember}).Error)

	probe := func(id string) error {
		c := ctxAs(200, model.RoleMember)
		c.Params = gin.Params{{Key: "id", Value: id}}
		_, err := getServerConfig(c)
		return err
	}

	foreignErr := probe("7")
	unknownErr := probe("999999")
	require.Error(t, foreignErr)
	require.Error(t, unknownErr)
	require.Equal(t, foreignErr.Error(), unknownErr.Error())
}

func TestSetServerConfigForeignAndUnknownIDsAreIndistinguishable(t *testing.T) {
	cleanup, _ := setupControllerTest(t)
	defer cleanup()
	require.NoError(t, singleton.DB.Create(&model.User{Common: model.Common{ID: 200}, Username: "bob", Role: model.RoleMember}).Error)

	probe := func(id uint64) error {
		c := ctxAsMemberWithBody(200, model.ServerConfigForm{
			Servers: []uint64{id},
			Config:  "{}",
		})
		_, err := setServerConfig(c)
		return err
	}

	foreignErr := probe(7)
	unknownErr := probe(999999)
	require.Error(t, foreignErr)
	require.Error(t, unknownErr)
	require.Equal(t, foreignErr.Error(), unknownErr.Error())
}
