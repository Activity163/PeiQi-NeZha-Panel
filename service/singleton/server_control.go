package singleton

import (
	"context"
	"errors"
	"sync"

	"github.com/nezhahq/nezha/model"
)

// A fixed stripe set bounds lock storage. Sensitive operation admission holds
// a stripe lease until task dispatch or stream registration finishes, so the
// ownership and role check stays valid through the actual send.
var serverControlLocks [256]sync.RWMutex

// ServerOwnershipSettled reports whether userID currently owns the server.
// Unknown IDs have no ownership to check. Admins are exempt at the callers.
func ServerOwnershipSettled(serverID, userID uint64) bool {
	lock := &serverControlLocks[serverID%uint64(len(serverControlLocks))]
	lock.RLock()
	defer lock.RUnlock()
	server, ok := ServerShared.Get(serverID)
	if !ok || server == nil {
		return true
	}
	return server.GetUserID() == userID
}

// BeginServerControl returns a lease held until task dispatch / stream
// registration finishes. Non-admin callers may control only servers they own.
func BeginServerControl(serverID, userID uint64, admin bool) (func(), *model.Server, error) {
	lock := &serverControlLocks[serverID%uint64(len(serverControlLocks))]
	lock.RLock()
	server, ok := ServerShared.Get(serverID)
	if !ok || server == nil || (!admin && server.GetUserID() != userID) {
		lock.RUnlock()
		return nil, nil, errors.New("server access denied")
	}
	return lock.RUnlock, server, nil
}

type serverControlIdentityKey struct{}

type ServerControlIdentity struct {
	UserID uint64
	Admin  bool
}

func WithServerControlIdentity(ctx context.Context, userID uint64, admin bool) context.Context {
	return context.WithValue(ctx, serverControlIdentityKey{}, ServerControlIdentity{userID, admin})
}

func BeginServerControlFromContext(ctx context.Context, serverID uint64) (func(), error) {
	identity, ok := ctx.Value(serverControlIdentityKey{}).(ServerControlIdentity)
	if !ok {
		// Internal callers have already established the server identity.
		return func() {}, nil
	}
	release, _, err := BeginServerControl(serverID, identity.UserID, identity.Admin)
	if err != nil {
		return nil, err
	}
	return release, nil
}

// ServerTaskAdmission resolves both role and ownership at delivery time.
func ServerTaskAdmission(serverID, userID uint64) func() (func(), error) {
	return func() (func(), error) {
		release, _, err := BeginServerControl(serverID, userID, userIsAdmin(userID))
		return release, err
	}
}

// serverTaskResultAdmitted is the inbound dual of ServerTaskAdmission: a task
// result counts for userID's monitor or cron only when the reporter is that
// user's server or the user is an administrator.
func serverTaskResultAdmitted(reporter *model.Server, userID uint64) bool {
	if userIsAdmin(userID) {
		return true
	}
	return reporter.GetUserID() == userID
}
