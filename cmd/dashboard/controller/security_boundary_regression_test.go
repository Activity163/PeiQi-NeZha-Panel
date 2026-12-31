package controller

import (
	"bytes"
	"encoding/json"
	"math"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/nezhahq/nezha/model"
	"github.com/nezhahq/nezha/service/singleton"
	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/bcrypt"
)

// Regression coverage uses in-memory fixtures and never contacts an instance.
func TestSecurityBoundaryBlankPassword(t *testing.T) {
	defer setupTenancyTest(t)()
	defer setupJWTSessionTest(t)()
	require.NoError(t, singleton.DB.AutoMigrate(&model.Oauth2Bind{}, &model.APIToken{}))
	oldUsers, oldSecrets := singleton.UserInfoMap, singleton.AgentSecretToUserId
	singleton.UserInfoMap = map[uint64]model.UserInfo{}
	singleton.AgentSecretToUserId = map[string]uint64{}
	defer func() { singleton.UserInfoMap = oldUsers; singleton.AgentSecretToUserId = oldSecrets }()
	var user model.User
	require.NoError(t, singleton.DB.First(&user, 100).Error)
	hash, err := bcrypt.GenerateFromPassword([]byte("original-password"), bcrypt.MinCost)
	require.NoError(t, err)
	user.Password = string(hash)
	require.NoError(t, singleton.DB.Save(&user).Error)
	_, err = updateProfile(profileUpdateContext(t, user, model.ProfileForm{NewUsername: "renamed"}))
	require.Error(t, err, "a logged-in session alone must not pass the original-password check")
	_, err = updateProfile(profileUpdateContext(t, user, model.ProfileForm{OriginalPassword: "original-password", NewUsername: "renamed"}))
	require.NoError(t, err)
	require.NoError(t, singleton.DB.First(&user, 100).Error)
	require.NoError(t, bcrypt.CompareHashAndPassword([]byte(user.Password), []byte("original-password")))
	c := ctxAsMemberWithBody(100, model.LoginRequest{Username: "renamed", Password: ""})
	claims, err := authenticator()(c)
	require.Error(t, err)
	require.Nil(t, claims, "empty passwords must never create a session")
}

func TestSecurityBoundaryCronWriteSchedulesWithoutExec(t *testing.T) {
	setupCoverPATFixture(t)
	tok := &model.APIToken{ID: 41, UserID: 100}
	tok.SetServerIDs([]uint64{1})
	tok.SetScopes([]string{model.ScopeCronWrite})
	r := gin.New()
	r.Use(func(c *gin.Context) {
		setAuthUser(c, 100, model.RoleMember)
		c.Set(model.CtxKeyAPIToken, tok)
		c.Set(apiTokenCtxKey, tok)
		c.Next()
	})
	r.POST("/api/v1/cron", restScopeMiddleware(model.ScopeCronWrite), commonHandler(createCron))
	body, err := json.Marshal(model.CronForm{TaskType: model.CronTypeCronTask, Name: "scheduled-scope-evidence", Scheduler: "@every 1h", Command: "echo scope-evidence", Servers: []uint64{1}, Cover: model.CronCoverIgnoreAll})
	require.NoError(t, err)
	req := httptest.NewRequest("POST", "/api/v1/cron", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	success, message := decodeCommonResponseError(t, w.Body.Bytes())
	require.False(t, success, message)
	var rows []model.Cron
	require.NoError(t, singleton.DB.Find(&rows).Error)
	require.Empty(t, rows, "missing execution scope must not create or schedule a cron")
}

func TestSecurityBoundaryFormLogin(t *testing.T) {
	defer setupJWTSessionTest(t)()
	hash, err := bcrypt.GenerateFromPassword([]byte("form-password"), bcrypt.MinCost)
	require.NoError(t, err)
	require.NoError(t, singleton.DB.Model(&model.User{}).Where("id = ?", 100).Update("password", string(hash)).Error)
	c, _ := gin.CreateTestContext(httptest.NewRecorder())
	form := url.Values{"Username": {"victim"}, "Password": {"form-password"}}
	c.Request = httptest.NewRequest("POST", "/api/v1/login", strings.NewReader(form.Encode()))
	c.Request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	claims, err := authenticator()(c)
	require.Error(t, err)
	require.Nil(t, claims)
}

func TestSecurityBoundaryInvalidServicePersists(t *testing.T) {
	setupCoverPATFixture(t)
	c := ctxAsMemberWithBody(100, model.ServiceForm{Name: "duration-overflow-evidence", Target: "example.invalid:443", Type: model.TaskTypeTCPPing, Cover: model.ServiceCoverIgnoreAll, SkipServers: map[uint64]bool{1: true}, Duration: math.MaxInt64})
	_, err := createService(c)
	require.Error(t, err, "scheduler rejects the duration")
	var rows []model.Service
	require.NoError(t, singleton.DB.Find(&rows).Error)
	require.Empty(t, rows, "invalid duration must not persist")
}
