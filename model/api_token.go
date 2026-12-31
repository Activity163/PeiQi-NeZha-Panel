package model

import (
	"crypto/sha256"
	"encoding/hex"
	"slices"
	"strings"
	"time"

	"gorm.io/gorm"
)

// Scope 命名规范（唯一一套）：nezha:{resource}:{verb}
//
//   - resource: inventory / server / service / alertrule / cron / ddns / nat /
//     notification / notification-group / transfer / admin
//   - verb: read / write / delete / exec
//
// `*` 通配在 resource 或 verb 位均可：
//   - nezha:server:* 给定资源的所有动作
//   - nezha:* admin-only 全权
//
// 这些常量随保留路由的 restScopeMiddleware(scope) 参数和兼容数据库中的
// api_tokens 表结构一起保留。面板认证已统一为 JWT，PAT 不再签发或认证，
// 因此 scope 不再承担运行时授权；账号角色与资源归属仍由 JWT 权限校验执行。
const (
	ScopeNezhaAll = "nezha:*"

	// inventory 资源域：管理后台对“服务器清单”本身的枚举与删除（列出 GET /server、
	// 删除 batch-delete/server、server-group 的列出/删除，以及 MCP server.list）。
	// 刻意与 nezha:server:* 分开：后者是对已知 server 的运行态操作（exec / 文件读写 /
	// 编辑 / metrics），而 inventory 是“能看到/能删哪些机器”的台账权限。拆开后，
	// 一张只跑命令的 PAT 不必同时具备遍历和删除整个清单的能力。
	ScopeInventoryRead   = "nezha:inventory:read"
	ScopeInventoryDelete = "nezha:inventory:delete"

	ScopeServerRead   = "nezha:server:read"
	ScopeServerWrite  = "nezha:server:write"
	ScopeServerDelete = "nezha:server:delete"
	ScopeServerExec   = "nezha:server:exec"

	ScopeServiceRead   = "nezha:service:read"
	ScopeServiceWrite  = "nezha:service:write"
	ScopeServiceDelete = "nezha:service:delete"

	ScopeAlertRuleRead   = "nezha:alertrule:read"
	ScopeAlertRuleWrite  = "nezha:alertrule:write"
	ScopeAlertRuleDelete = "nezha:alertrule:delete"

	ScopeCronRead   = "nezha:cron:read"
	ScopeCronWrite  = "nezha:cron:write"
	ScopeCronDelete = "nezha:cron:delete"
	ScopeCronExec   = "nezha:cron:exec"

	ScopeDDNSRead   = "nezha:ddns:read"
	ScopeDDNSWrite  = "nezha:ddns:write"
	ScopeDDNSDelete = "nezha:ddns:delete"

	ScopeNATRead   = "nezha:nat:read"
	ScopeNATWrite  = "nezha:nat:write"
	ScopeNATDelete = "nezha:nat:delete"

	ScopeNotificationRead   = "nezha:notification:read"
	ScopeNotificationWrite  = "nezha:notification:write"
	ScopeNotificationDelete = "nezha:notification:delete"

	ScopeNotificationGroupRead   = "nezha:notification-group:read"
	ScopeNotificationGroupWrite  = "nezha:notification-group:write" // #nosec G101 -- scope identifier, not a credential
	ScopeNotificationGroupDelete = "nezha:notification-group:delete"

	ScopeTransferRead   = "nezha:transfer:read"
	ScopeTransferWrite  = "nezha:transfer:write"
	ScopeTransferDelete = "nezha:transfer:delete"

	ScopeAdminAll = "nezha:admin:*"
)

// APITokenPrefix 是明文 token 的人类可识别前缀。`nzp_` = nezha personal access token。
const APITokenPrefix = "nzp_"

// APIToken 是用户用于程序化访问的长期凭证。MCP 接入点 /mcp 用它做鉴权。
// 双层鉴权：闸 1 用 UserID 复用 Server.HasPermission；闸 2 用 Scopes / ServerIDs。
type APIToken struct {
	ID         uint64     `gorm:"primaryKey" json:"id,omitempty"`
	UserID     uint64     `gorm:"index" json:"user_id,omitempty"`
	Name       string     `gorm:"type:varchar(128)" json:"name,omitempty"`
	TokenHash  string     `gorm:"uniqueIndex;type:char(64)" json:"-"`
	ScopesCSV  string     `gorm:"type:text" json:"-"`
	ServersCSV string     `gorm:"type:text" json:"-"`
	ExpiresAt  *time.Time `gorm:"index" json:"expires_at,omitempty"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
	LastUsedIP string     `gorm:"type:varchar(64)" json:"last_used_ip,omitempty"`
	CreatedAt  time.Time  `json:"created_at,omitempty"`
	UpdatedAt  time.Time  `gorm:"autoUpdateTime" json:"updated_at,omitempty"`

	// serverWhitelist is ServersCSV decoded once (AfterFind / SetServerIDs) so
	// that CanAccessServer does not parse the CSV again on every call.
	serverWhitelist *apiTokenServerWhitelist

	// UserVersion is the owner's User.TokenVersion at issue time. A credential
	// change bumps that counter and retires the token, like JWT sessions and
	// MCP OAuth grants.
	UserVersion uint64 `gorm:"not null;default:0" json:"-"`
}

// apiTokenServerWhitelist is an immutable decoded ServersCSV. It remembers the
// CSV it was built from, so a token whose ServersCSV was assigned directly is
// never answered from a stale whitelist.
type apiTokenServerWhitelist struct {
	csv string
	ids []uint64 // sorted
}

func (t *APIToken) decodeServerWhitelist() *apiTokenServerWhitelist {
	ids := t.ServerIDs()
	slices.Sort(ids)
	return &apiTokenServerWhitelist{csv: t.ServersCSV, ids: ids}
}

func (APIToken) TableName() string {
	return "api_tokens"
}

// HashAPIToken 计算明文 token 的存储哈希。
func HashAPIToken(plaintext string) string {
	sum := sha256.Sum256([]byte(plaintext))
	return hex.EncodeToString(sum[:])
}

// Scopes 解码逗号分隔的 scope 列表。
func (t *APIToken) Scopes() []string {
	if t.ScopesCSV == "" {
		return nil
	}
	parts := strings.Split(t.ScopesCSV, ",")
	out := parts[:0]
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

// SetScopes 编码 scope 列表为 CSV。
func (t *APIToken) SetScopes(scopes []string) {
	t.ScopesCSV = strings.Join(scopes, ",")
}

// ServerIDs 解码服务器 ID 白名单。空切片 = 不限制（继承用户原有权限）。
func (t *APIToken) ServerIDs() []uint64 {
	if t.ServersCSV == "" {
		return nil
	}
	parts := strings.Split(t.ServersCSV, ",")
	out := make([]uint64, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		var id uint64
		for _, c := range p {
			if c < '0' || c > '9' {
				id = 0
				break
			}
			id = id*10 + uint64(c-'0')
		}
		if id != 0 {
			out = append(out, id)
		}
	}
	return out
}

// SetServerIDs 编码服务器 ID 白名单。
func (t *APIToken) SetServerIDs(ids []uint64) {
	parts := make([]string, 0, len(ids))
	for _, id := range ids {
		parts = append(parts, formatUint(id))
	}
	t.ServersCSV = strings.Join(parts, ",")
	t.serverWhitelist = t.decodeServerWhitelist()
}

// AfterFind 解码一次服务器 ID 白名单，供 CanAccessServer 复用。
func (t *APIToken) AfterFind(tx *gorm.DB) error {
	t.serverWhitelist = t.decodeServerWhitelist()
	return nil
}

// HasScope 判定 token 是否携带某个 scope。
//
// 匹配规则：
//   - nezha:* 覆盖整个 nezha 命名空间
//   - 资源级通配：nezha:server:* 匹配所有 nezha:server:read/write/delete/exec
//   - 精确匹配
//
// 不再做 mcp:* 别名展开；任何遗留的 mcp:* scope 都视为无效。
func (t *APIToken) HasScope(scope string) bool {
	for _, s := range t.Scopes() {
		if scopeMatches(s, scope) {
			return true
		}
	}
	return false
}

// scopeMatches 判定 owned scope 是否覆盖 wanted scope。
func scopeMatches(owned, wanted string) bool {
	if owned == wanted {
		return true
	}
	if owned == ScopeNezhaAll {
		return strings.HasPrefix(wanted, "nezha:")
	}
	if strings.HasSuffix(owned, ":*") {
		prefix := strings.TrimSuffix(owned, ":*")
		return strings.HasPrefix(wanted, prefix+":") || wanted == prefix
	}
	return false
}

// CanAccessServer 判定 token 是否被允许操作某 server（白名单层；
// 仍需上层调用 Server.HasPermission 做用户级权限校验）。
//
// 列表/推流类调用方会对每台 server 调用一次，所以这里查已解码的白名单，
// 而不是每次调用都重新解析 ServersCSV。
func (t *APIToken) CanAccessServer(serverID uint64) bool {
	if t.ServersCSV == "" {
		return true
	}
	wl := t.serverWhitelist
	if wl == nil || wl.csv != t.ServersCSV {
		wl = t.decodeServerWhitelist()
	}
	if len(wl.ids) == 0 {
		return true
	}
	_, found := slices.BinarySearch(wl.ids, serverID)
	return found
}

// IsExpired 判定 token 是否已过期。ExpiresAt 为 nil 表示永不过期。
func (t *APIToken) IsExpired(now time.Time) bool {
	return t.ExpiresAt != nil && now.After(*t.ExpiresAt)
}

// BeforeCreate 在写入前强校验 TokenHash 必填，避免空哈希撞键。
func (t *APIToken) BeforeCreate(tx *gorm.DB) error {
	if t.TokenHash == "" {
		return gorm.ErrInvalidData
	}
	return nil
}

// formatUint —— 小工具，避免引入 strconv。
func formatUint(v uint64) string {
	if v == 0 {
		return "0"
	}
	var buf [20]byte
	i := len(buf)
	for v > 0 {
		i--
		buf[i] = byte('0' + v%10)
		v /= 10
	}
	return string(buf[i:])
}
