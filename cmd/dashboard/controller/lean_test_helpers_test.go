package controller

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"testing/fstest"

	jwt "github.com/appleboy/gin-jwt/v2"
	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/bcrypt"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"

	"github.com/nezhahq/nezha/model"
	"github.com/nezhahq/nezha/pkg/i18n"
	"github.com/nezhahq/nezha/pkg/idcodec"
	"github.com/nezhahq/nezha/service/singleton"
)

// setupControllerTest installs an isolated in-memory controller fixture. It
// keeps the compatibility dependencies used by the REST authorization tests
// (one member-owned server, an API token table and a WAF table), without
// restoring any of the retired MCP routes.
func setupControllerTest(t *testing.T) (func(), uint64) {
	t.Helper()
	return setupControllerTestWithDatabase(t, ":memory:")
}

func setupControllerTestWithDatabase(t *testing.T, databasePath string) (func(), uint64) {
	t.Helper()
	originalDB := singleton.DB
	originalServer := singleton.ServerShared
	originalConf := singleton.Conf
	originalLocalizer := singleton.Localizer
	originalPATRegistry := patConnectionRegistryShared
	singleton.Localizer = i18n.NewLocalizer("en_US", "nezha", "translations", i18n.Translations)
	// Fresh per test: the DB resets token IDs to 1 each run, so a stale
	// revoke tombstone from a prior test would otherwise cancel a reused id.
	patConnectionRegistryShared = newPATConnectionRegistry()
	db, err := gorm.Open(sqlite.Open(databasePath), &gorm.Config{})
	require.NoError(t, err)
	sqlDB, err := db.DB()
	require.NoError(t, err)
	require.NoError(t, db.AutoMigrate(&model.User{}, &model.APIToken{}, &model.Server{}, &model.WAF{}))
	singleton.DB = db
	singleton.Conf = &singleton.ConfigClass{Config: &model.Config{
		JWTTimeout: 1,
		ConfigDashboard: model.ConfigDashboard{
			DashboardHost: "example.com",
		},
	}}

	user := model.User{Common: model.Common{ID: 100}, Username: "alice", Role: model.RoleMember}
	require.NoError(t, db.Create(&user).Error)

	sc := singleton.NewEmptyServerClassForTest()
	srv := &model.Server{}
	srv.ID = 7
	srv.Name = "alpha"
	srv.SetUserID(100)
	sc.InsertForTest(srv)
	singleton.ServerShared = sc

	cleanup := func() {
		_ = sqlDB.Close()
		singleton.DB = originalDB
		singleton.ServerShared = originalServer
		singleton.Conf = originalConf
		singleton.Localizer = originalLocalizer
		patConnectionRegistryShared = originalPATRegistry
	}
	return cleanup, user.ID
}

func makeTestPAT(t *testing.T, uid uint64, scopes []string, serverIDs []uint64) (*model.APIToken, string) {
	t.Helper()
	plain := "nzp_" + strings.Repeat("a", 32) + "_" + strconv.FormatUint(uid, 10)
	tok := model.APIToken{UserID: uid, Name: "t", TokenHash: model.HashAPIToken(plain)}
	tok.SetScopes(scopes)
	if len(serverIDs) > 0 {
		tok.SetServerIDs(serverIDs)
	}
	require.NoError(t, singleton.DB.Create(&tok).Error)
	return &tok, plain
}

// installTestConfig swaps singleton.Conf with one backed by a tmp file so
// updateConfig's save write-through has a real target, and returns that path.
// The caller's controller fixture restores the original Conf on cleanup.
func installTestConfig(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.yaml")
	cfg := &model.Config{}
	require.NoError(t, cfg.Read(path, nil))
	singleton.Conf = &singleton.ConfigClass{Config: cfg}
	return path
}

// productionRouterTest exercises the real routers() handler stack, including
// authentication and request-body middleware, against an isolated database.
type productionRouterTest struct {
	router *gin.Engine
	pat    string
	admin  *http.Cookie
	member *http.Cookie
	csrf   string
}

const routerTestLoginPassword = "login password for router tests"

func newProductionRouterTest(t *testing.T) *productionRouterTest {
	t.Helper()
	cleanup, _ := setupControllerTestWithDatabase(t, filepath.Join(t.TempDir(), "sqlite.db"))
	t.Cleanup(cleanup)
	singleton.Conf.JWTSecretKey = strings.Repeat("lean-route-test-signing-key-", 3)
	require.NoError(t, idcodec.Init([]byte(singleton.Conf.JWTSecretKey)))
	require.NoError(t, singleton.DB.AutoMigrate(
		&model.JWTSession{}, &model.ServerGroup{}, &model.ServerGroupServer{}, &model.Service{},
	))
	hash, err := bcrypt.GenerateFromPassword([]byte(routerTestLoginPassword), bcrypt.MinCost)
	require.NoError(t, err)
	admin := model.User{Common: model.Common{ID: 1}, Username: "root", Password: string(hash), Role: model.RoleAdmin}
	require.NoError(t, singleton.DB.Create(&admin).Error)

	gin.SetMode(gin.TestMode)
	router := gin.New()
	oldParser := dashboardCredentialJWTParser
	t.Cleanup(func() { dashboardCredentialJWTParser = oldParser })
	routers(router, fstest.MapFS{})
	env := &productionRouterTest{router: router}
	env.admin = env.login(t, &admin)
	var member model.User
	require.NoError(t, singleton.DB.First(&member, 100).Error)
	env.member = env.login(t, &member)
	env.csrf = issueCSRFToken()
	_, env.pat = makeTestPAT(t, admin.ID, []string{model.ScopeNezhaAll}, nil)
	return env
}

func (env *productionRouterTest) login(t *testing.T, user *model.User) *http.Cookie {
	t.Helper()
	ctx, _ := gin.CreateTestContext(httptest.NewRecorder())
	ctx.Request = httptest.NewRequest("POST", "https://example.com/api/v1/login", nil)
	claims, err := issueJWTSession(ctx, user, 1)
	require.NoError(t, err)
	mw, err := jwt.New(initParams())
	require.NoError(t, err)
	token, _, err := mw.TokenGenerator(claims)
	require.NoError(t, err)
	return &http.Cookie{Name: "nz-jwt", Value: token}
}

type routerCaller struct {
	cookie *http.Cookie
	csrf   string
	pat    string
}

func (env *productionRouterTest) as(c routerCaller, method, path string, body any) *httptest.ResponseRecorder {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			panic(err)
		}
		reader = bytes.NewReader(data)
	}
	request := httptest.NewRequest(method, "https://example.com"+path, reader)
	request.Header.Set("Content-Type", "application/json")
	if c.cookie != nil {
		request.AddCookie(c.cookie)
	}
	if c.csrf != "" {
		request.AddCookie(&http.Cookie{Name: csrfCookieName, Value: c.csrf})
		request.Header.Set(csrfHeaderName, c.csrf)
	}
	if c.pat != "" {
		request.Header.Set("Authorization", "Bearer "+c.pat)
	}
	recorder := httptest.NewRecorder()
	env.router.ServeHTTP(recorder, request)
	return recorder
}

func (env *productionRouterTest) adminCaller() routerCaller {
	return routerCaller{cookie: env.admin, csrf: env.csrf}
}

func decodeResponse[T any](t *testing.T, recorder *httptest.ResponseRecorder) model.CommonResponse[T] {
	t.Helper()
	var resp model.CommonResponse[T]
	require.NoError(t, json.Unmarshal(recorder.Body.Bytes(), &resp), recorder.Body.String())
	return resp
}

func (env *productionRouterTest) do(method, path, body string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(method, path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Bearer "+env.pat)
	recorder := httptest.NewRecorder()
	env.router.ServeHTTP(recorder, request)
	return recorder
}

type commonResponseShape struct {
	Success bool   `json:"success"`
	Error   string `json:"error"`
}

// seedServer inserts a server and registers it in the shared in-memory index.
// It is used by the retained server edit/delete race tests.
func seedServer(t *testing.T, id, ownerID uint64) {
	t.Helper()
	s := &model.Server{
		Common: model.Common{ID: id, UserID: ownerID},
		UUID:   "uuid-" + strconv.FormatUint(id, 10),
		Name:   "seeded",
	}
	require.NoError(t, singleton.DB.Create(s).Error)
	model.InitServer(s)
	singleton.ServerShared.Update(s, s.UUID)
}
