package singleton

import (
	"fmt"
	"testing"

	"github.com/stretchr/testify/require"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"

	"github.com/nezhahq/nezha/model"
	"github.com/nezhahq/nezha/pkg/i18n"
	pb "github.com/nezhahq/nezha/proto"
)

// setupOnUserDeleteFixture wires an isolated in-memory database, server index,
// user map and cron registry for user-deletion lifecycle tests. The returned
// cleanup joins/restores the process globals used by those tests.
func setupOnUserDeleteFixture(t *testing.T) func() {
	t.Helper()
	originalDB := DB
	originalServerShared := ServerShared
	originalUserInfoMap := UserInfoMap
	originalCronShared := CronShared
	originalLocalizer := Localizer

	db, err := gorm.Open(sqlite.Open(":memory:"), &gorm.Config{})
	require.NoError(t, err)
	sqlDB, err := db.DB()
	require.NoError(t, err)
	// ":memory:" creates a new database on every new connection.
	sqlDB.SetMaxOpenConns(1)
	require.NoError(t, db.AutoMigrate(&model.Server{}, &model.Cron{}, &model.Transfer{}, &model.ServerGroupServer{}))
	DB = db
	ServerShared = NewServerClass()
	UserInfoMap = make(map[uint64]model.UserInfo)
	CronShared = &CronClass{
		class: class[uint64, *model.Cron]{list: map[uint64]*model.Cron{}},
	}
	Localizer = i18n.NewLocalizer("zh_CN", "nezha", "translations", i18n.Translations)

	return func() {
		_ = sqlDB.Close()
		DB = originalDB
		ServerShared = originalServerShared
		UserInfoMap = originalUserInfoMap
		CronShared = originalCronShared
		Localizer = originalLocalizer
	}
}

func seedServerForTransfer(t *testing.T, id, userID uint64) {
	t.Helper()
	s := &model.Server{
		Common: model.Common{ID: id, UserID: userID},
		UUID:   fmt.Sprintf("uuid-%s-%d", t.Name(), id),
		Name:   "test-srv",
	}
	require.NoError(t, DB.Create(s).Error)
	model.InitServer(s)
	ServerShared.Update(s, s.UUID)
}

type fakeStateStream struct {
	pb.NezhaService_ReportSystemStateServer
}
