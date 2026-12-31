package controller

import (
	"errors"
	"testing"

	"github.com/nezhahq/nezha/model"
	"github.com/nezhahq/nezha/service/singleton"
	"github.com/stretchr/testify/require"
	"gorm.io/gorm"
)

func TestCronPersistenceFailureDoesNotLeaveScheduledCommand(t *testing.T) {
	setupCoverPATFixture(t)
	require.NoError(t, singleton.DB.Callback().Create().Before("gorm:create").Register("reject_cron_persistence", func(tx *gorm.DB) {
		if tx.Statement.Schema != nil && tx.Statement.Schema.Name == "Cron" {
			tx.AddError(errors.New("simulated cron persistence failure"))
		}
	}))
	before := len(singleton.CronShared.Entries())
	_, err := createCron(ctxAsMemberWithBody(100, model.CronForm{TaskType: model.CronTypeCronTask, Name: "persistence rollback", Scheduler: "@every 1h", Command: "unused-test-command", Servers: []uint64{1}, Cover: model.CronCoverIgnoreAll}))
	require.ErrorContains(t, err, "simulated cron persistence failure")
	require.Len(t, singleton.CronShared.Entries(), before, "failed writes must not leave a live scheduler entry")
}
