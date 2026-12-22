package web

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"html/template"
	"io/fs"
	"log/slog"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"

	"quietdesk/account/wire"
	"quietdesk/server/internal/abuse"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/clock"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/devices"
	"quietdesk/server/internal/events"
	"quietdesk/server/internal/lines"
	"quietdesk/server/internal/mail"
	"quietdesk/server/internal/oidclogin"
	"quietdesk/server/internal/organizations"
	"quietdesk/server/internal/presence"
	"quietdesk/server/internal/relay"
	"quietdesk/server/internal/sessions"
	"quietdesk/server/internal/updater"
	webassets "quietdesk/server/web"
)

const (
	sessionCookie = "__Host-qd-session"
	csrfCookie    = "__Host-qd-csrf"
	formLimit     = 64 * 1024
)

type Dependencies struct {
	OIDC                 *oidclogin.Registry
	Organizations        *organizations.Service
	DB                   *sql.DB
	Clock                clock.Clock
	Logger               *slog.Logger
	PublicURL            string
	ClientIP             func(*http.Request) string
	HTTPS                func(*http.Request) bool
	PublicLimit          func(*http.Request) error
	Abuse                *abuse.Service
	Accounts             *accounts.Service
	Devices              *devices.Service
	Presence             *presence.Service
	Lines                *lines.Service
	Relay                *relay.Service
	Sessions             *sessions.Service
	Mail                 *mail.Stored
	Updater              *updater.Manager
	Events               events.Publisher
	IssueEnrollment      func(context.Context, *sql.Tx, string, string) (wire.EnrollmentTokenResponse, error)
	DeviceCodeInfo       func(context.Context, string) (wire.DeviceCodeInfoResponse, error)
	ApproveDeviceCode    func(context.Context, *sql.Tx, auth.Actor, string, bool) error
	DeviceApprovals      func(context.Context, string) (wire.DeviceApprovalsResponse, error)
	DecideDeviceApproval func(context.Context, *sql.Tx, auth.Actor, string, bool) error
}

type Web struct {
	Dependencies
	templates *template.Template
	passkeys  *webauthn.WebAuthn
	audit     audit.Log
}

type Session struct {
	Account       wire.AccountSummary
	CSRF          string
	digest        []byte
	SetupOnly     bool
	EnterpriseOrg string
}

type Page struct {
	ContentLanguage string
	Path            string
	IsAdmin         bool
	Title           string
	View            string
	Session         *Session
	CSRF            string
	Message         string
	Problem         string
	Data            any
}

var templates = template.Must(template.New("pages").Funcs(template.FuncMap{
	"navActive": func(path, href string) bool {
		return path == href || ((href == "/admin/accounts" || href == organizationHome) && strings.HasPrefix(path, href+"/"))
	},
	"organizationURL":      organizationURL,
	"organizationMutation": auth.NewUUID,
	"organizationToken":    auth.RandomToken,
	"organizationRole": func(role wire.OrganizationRole) string {
		switch role {
		case wire.OrganizationOwner:
			return "组织所有者"
		case wire.OrganizationAdmin:
			return "组织管理员"
		case wire.OrganizationTechnician:
			return "委派技术员"
		default:
			return "组织成员"
		}
	},
	"initial": func(value string) string {
		for _, r := range strings.TrimSpace(value) {
			return strings.ToUpper(string(r))
		}
		return "Q"
	},
	"pageLead": func(view string, admin bool, title string) string {
		switch view {
		case "auth":
			switch title {
			case "创建超级管理员", "初始化服务", "初始化账号服务":
				return "配置对外访问基地址并初始化首个超级管理员账号"
			case "注册账号", "注册":
				return "创建新的 QuietDesk 成员账号以接入设备与组网线路"
			case "找回密码":
				return "通过已验证邮箱接收一次性验证码并重设登录密码"
			case "验证邮箱":
				return "输入邮件中的 6 位数字验证码以激活账号登录权限"
			case "重置密码":
				return "验证邮箱身份并设置新的高强度账号密码"
			default:
				return "使用 QuietDesk 账号进入个人空间或管理后台"
			}
		case "organizations":
			return ""
		case "overview":
			if admin {
				return ""
			}
			return "查看当前账号关联设备、公共网络接入状态与今日流量"
		case "accounts":
			return "查找成员，管理角色、权限和账号状态。"
		case "account":
			return "设置账号权限、设备上限和中继配额。"
		case "devices":
			if admin {
				return "按账号、平台或在线状态查找已登记的设备。"
			}
			return "管理当前账号名下的已登记设备、在线状态与登录审批请求"
		case "networks":
			return "管理 Headscale 实例，查看可用容量和节点分配。"
		case "relays":
			return "查看中继节点的运行状态、版本和连接能力。"
		case "traffic":
			return "按 UTC 自然日查看中继转发、公共线路和设备上报的直连会话流量。"
		case "connection-reports":
			return "仅显示主动开启诊断的设备。控制连接与视频路径分别记录，时间均为 UTC。"
		case "sessions":
			if admin {
				return "查询设备 ID 连接和同账号设备连接的记录，查看结果或结束进行中的 ID 会话。"
			}
			return "查看当前账号参与的主控与被控远程连接历史记录"
		case "invites":
			return "创建注册邀请码，查看剩余次数和到期时间。"
		case "settings":
			return "配置账号安全、邮件、连接策略和数据留存。"
		case "abuse":
			return "处理举报，管理账号、设备、IP 和邮箱域名的拦截规则。"
		case "audit":
			return "查找登录、管理操作和策略变更记录，可导出为 CSV。"
		case "upgrade":
			return "检查容器镜像版本，查看升级进度和健康检查结果。"
		case "enroll":
			return "通过一次性加密二维码或设备短码将新终端安全绑定至当前账号"
		case "security":
			return "配置登录口令防护、TOTP 动态验证器与新终端准入策略"
		case "personal-lines":
			return "接入个人专属 Headscale / Tailscale 组网与自托管 TLS 中继节点"
		default:
			return "QuietDesk 账号与零信任连接控制中心"
		}
	},
	"listPlatforms":  func() []string { return platforms },
	"meterLevel":     meterLevel,
	"networkHealthy": networkHealthy,
	"formatDate":     func(seconds int64) string { return time.Unix(seconds, 0).UTC().Format("2006-01-02") },
	"formatTime": func(seconds int64) string {
		if seconds == 0 {
			return "—"
		}
		return time.Unix(seconds, 0).UTC().Format("2006-01-02 15:04 UTC")
	},
	"shortDigest": func(value string) string {
		value = strings.TrimSpace(value)
		if value == "" {
			return "—"
		}
		if len(value) > 23 {
			return value[:23] + "…"
		}
		return value
	},
	"shortRev": func(value string) string {
		value = strings.TrimSpace(value)
		if value == "" {
			return "—"
		}
		if len(value) > 12 {
			return value[:12]
		}
		return value
	},
	"nid": func(id int) string { value, _ := wire.FormatNID(id); return value },
	"role": func(role string) string {
		switch role {
		case "superadmin":
			return "超级管理员"
		case "admin":
			return "管理员"
		default:
			return "普通用户"
		}
	},
}).ParseFS(webassets.FS, "templates/*.html"))

func Mount(mux *http.ServeMux, dependencies Dependencies, lifecycle context.Context) {
	w := &Web{Dependencies: dependencies, templates: templates, passkeys: newPasskeyRP(dependencies.PublicURL), audit: audit.Log{Clock: dependencies.Clock}}
	files, err := fs.Sub(webassets.FS, "static")
	if err != nil {
		panic(err)
	}
	mux.Handle("GET /static/", security(http.StripPrefix("/static/", http.FileServerFS(files))))
	w.public(mux, "GET /{$}", w.home)
	w.public(mux, "GET /setup", w.setup)
	w.public(mux, "POST /setup", w.setup)
	w.public(mux, "GET /login", w.login)
	w.public(mux, "POST /login", w.login)
	w.public(mux, "POST /oidc/start", w.oidcStart)
	w.public(mux, "GET "+oidclogin.CallbackPath+"/{provider}", w.oidcCallback)
	if slices.ContainsFunc(w.OIDC.List(), func(p *oidclogin.Provider) bool { return p.SAML != nil }) {
		mux.Handle("POST "+oidclogin.SAMLCallbackPath+"/{provider}", security(http.HandlerFunc(w.samlCallback)))
	}
	w.public(mux, "GET /oidc/confirm", w.oidcConfirm)
	w.public(mux, "POST /oidc/confirm", w.oidcConfirm)
	w.protect(mux, "GET /me/oidc", "user", w.oidcSettings)
	w.protect(mux, "POST /me/oidc/start", "user", w.oidcStart)
	w.protect(mux, "GET /me/oidc/confirm", "user", w.oidcConfirm)
	w.protect(mux, "POST /me/oidc/confirm", "user", w.oidcConfirm)
	w.protect(mux, "POST /me/oidc/unlink", "user", w.oidcUnlink)
	w.public(mux, "GET /register", w.register)
	w.public(mux, "POST /register", w.register)
	w.public(mux, "GET /verify", w.verify)
	w.public(mux, "POST /verify", w.verify)
	w.public(mux, "GET /forgot", w.forgot)
	w.public(mux, "POST /forgot", w.forgot)
	w.public(mux, "GET /reset", w.reset)
	w.public(mux, "POST /reset", w.reset)
	w.public(mux, "GET /link/{token}", w.webLink)
	w.public(mux, "POST /link/{token}", w.webLink)
	w.protect(mux, "POST /logout", "user", w.logout)
	w.protect(mux, "GET /me", "user", w.me)
	w.mountOrganizationActivity(mux)
	w.mountHelpdesk(mux)
	w.mountIntegrations(mux)
	w.mountBooking(mux)
	w.mountOrganizationArchive(mux)
	w.protect(mux, "GET "+organizationHome, "user", w.organizationPage)
	w.protect(mux, "POST "+organizationHome, "user", w.organizationPage)
	w.protect(mux, "GET "+organizationHome+"/{organization}", "user", w.organizationPage)
	w.protect(mux, "POST "+organizationHome+"/{organization}", "user", w.organizationPage)
	w.protect(mux, "GET /me/browser", "user", w.browserTargets)
	w.protect(mux, "POST /me/browser", "user", w.browserTargets)
	w.protect(mux, "GET /me/devices", "user", w.myDevices)
	w.protect(mux, "POST /me/devices", "user", w.myDevices)
	w.protect(mux, "GET /me/enroll", "user", w.enrollment)
	w.protect(mux, "POST /me/enroll", "user", w.enrollment)
	w.protect(mux, "GET /me/security", "user", w.mySecurity)
	w.protect(mux, "POST /me/security", "user", w.mySecurity)
	w.protect(mux, "GET /me/sessions", "user", w.mySessions)
	w.protect(mux, "GET /me/lines", "user", w.myPersonalLines)
	w.protect(mux, "POST /me/lines", "user", w.myPersonalLines)
	w.protect(mux, "GET /admin", "admin", w.admin)
	w.protect(mux, "GET /admin/accounts", "admin", w.adminAccounts)
	w.protect(mux, "POST /admin/accounts", "admin", w.adminAccounts)
	w.protect(mux, "GET /admin/accounts/{id}", "admin", w.adminAccount)
	w.protect(mux, "POST /admin/accounts/{id}", "admin", w.adminAccount)
	w.protect(mux, "GET /admin/devices", "admin", w.adminDevices)
	w.protect(mux, "POST /admin/devices", "admin", w.adminDevices)
	w.protect(mux, "GET /admin/networks", "superadmin", w.networks)
	w.protect(mux, "POST /admin/networks", "superadmin", w.networks)
	w.protect(mux, "GET /admin/relays", "admin", w.relays)
	w.protect(mux, "GET /admin/relays/{artifact}/{arch}", "superadmin", w.relayPackage)
	w.protect(mux, "GET /admin/relay-update-log/{id}", "admin", w.relayUpdateLog)
	w.protect(mux, "GET /admin/traffic", "admin", w.traffic)
	w.protect(mux, "POST /admin/relays", "superadmin", w.relays)
	w.protect(mux, "POST /admin/node-enrollment/{kind}", "superadmin", w.mintNodeEnrollment)
	mux.Handle("POST /node-enrollment/redeem", security(http.HandlerFunc(w.redeemNodeEnrollment)))
	mux.Handle("POST /node-enrollment/relay-image/{arch}", security(http.HandlerFunc(w.nodeRelayImage)))
	mux.Handle("GET /node-enrollment/install.sh", security(http.HandlerFunc(w.nodeInstaller)))
	mux.Handle("GET /node-enrollment/headscale-config", security(http.HandlerFunc(w.nodeHeadscaleConfig)))
	mux.Handle("GET /node-enrollment/relay-keys", security(http.HandlerFunc(w.nodeRelayKeys)))
	w.protect(mux, "GET /admin/sessions", "admin", w.adminSessions)
	w.protect(mux, "GET "+connectionReportsPath, "admin", w.connectionReports)
	w.protect(mux, "POST /admin/sessions", "admin", w.adminSessions)
	w.protect(mux, "GET /admin/invites", "admin", w.invites)
	w.protect(mux, "POST /admin/invites", "admin", w.invites)
	w.protect(mux, "GET /admin/settings", "superadmin", w.settings)
	w.protect(mux, "POST /admin/settings", "superadmin", w.settings)
	w.protect(mux, "GET /admin/audit", "admin", w.auditPage)
	w.protect(mux, "GET /admin/abuse", "admin", w.abuse)
	w.protect(mux, "POST /admin/abuse", "admin", w.abuse)
	w.protect(mux, "GET /admin/upgrade", "superadmin", w.upgradePage)
	w.protect(mux, "POST /admin/upgrade", "superadmin", w.upgradePage)
	w.protect(mux, "GET /admin/upgrade/status", "superadmin", w.upgradeStatus)
}

func security(handler http.Handler) http.Handler {
	return http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		header := response.Header()
		header.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
		header.Set("X-Frame-Options", "DENY")
		header.Set("Referrer-Policy", "no-referrer")
		header.Set("X-Content-Type-Options", "nosniff")
		header.Set("Cache-Control", "no-store")
		handler.ServeHTTP(response, request)
	})
}

type pageHandler func(http.ResponseWriter, *http.Request, *Session)

func (w *Web) public(mux *http.ServeMux, pattern string, handler pageHandler) {
	mux.Handle(pattern, security(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		if request.Method == http.MethodPost && !validForm(response, request, cookieValue(request, csrfCookie)) {
			w.errorPage(response, request, nil, http.StatusForbidden, "表单已失效，请刷新页面后重试")
			return
		}
		if w.PublicLimit != nil && request.URL.Path != "/" && request.URL.Path != "/setup" {
			if err := w.PublicLimit(request); err != nil {
				if request.URL.Path == "/login" && request.Method == http.MethodPost {
					settings, settingsErr := config.Read(request.Context(), w.DB)
					if settingsErr != nil {
						w.fail(response, request, nil, settingsErr)
						return
					}
					w.authError(response, request, authForm{Mode: "login", Registration: settings.Registration,
						Username: collected(request, "username")}, err)
				} else {
					w.fail(response, request, nil, err)
				}
				return
			}
		}
		handler(response, request, nil)
	})))
}

func (w *Web) protect(mux *http.ServeMux, pattern, role string, handler pageHandler) {
	mux.Handle(pattern, security(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		session, err := w.session(request)
		if err != nil {
			w.errorPage(response, request, nil, http.StatusServiceUnavailable, "暂时无法读取会话")
			return
		}
		if session == nil {
			http.Redirect(response, request, "/login", http.StatusSeeOther)
			return
		}
		if session.SetupOnly && request.URL.Path != "/me/security" && request.URL.Path != "/logout" {
			http.Redirect(response, request, "/me/security", http.StatusSeeOther)
			return
		}
		if !allows(session.Account.Role, role) {
			w.errorPage(response, request, session, http.StatusForbidden, "没有权限访问此页面")
			return
		}
		if request.Method == http.MethodPost && !validForm(response, request, session.CSRF) {
			w.errorPage(response, request, session, http.StatusForbidden, "表单已失效，请刷新页面后重试")
			return
		}
		handler(response, request, session)
	})))
}

func allows(role, minimum string) bool {
	switch minimum {
	case "user":
		return role == "user" || role == "admin" || role == "superadmin"
	case "admin":
		return role == "admin" || role == "superadmin"
	case "superadmin":
		return role == "superadmin"
	default:
		return false
	}
}

func (w *Web) render(response http.ResponseWriter, request *http.Request, status int, page Page) {
	if page.Path == "" && request != nil {
		page.Path = request.URL.Path
	}
	page.IsAdmin = strings.HasPrefix(page.Path, "/admin")
	if page.Session != nil {
		page.CSRF = page.Session.CSRF
	} else {
		page.CSRF = cookieValue(request, csrfCookie)
		if _, err := auth.TokenDigest(page.CSRF); err != nil {
			page.CSRF, err = auth.RandomToken()
			if err != nil {
				http.Error(response, "暂时无法加载页面", http.StatusServiceUnavailable)
				return
			}
			setCookie(response, csrfCookie, page.CSRF, 12*60*60)
		}
	}
	var rendered bytes.Buffer
	if err := w.templates.ExecuteTemplate(&rendered, "layout", page); err != nil {
		w.Logger.Error("cannot render account page", "view", page.View)
		http.Error(response, "暂时无法加载页面", http.StatusServiceUnavailable)
		return
	}
	response.Header().Set("Content-Type", "text/html; charset=utf-8")
	response.WriteHeader(status)
	_, _ = response.Write(rendered.Bytes())
}

func (w *Web) errorPage(response http.ResponseWriter, request *http.Request, session *Session, status int, problem string) {
	w.render(response, request, status, Page{Title: "操作提示", View: "message", Session: session, Problem: problem})
}

func displayError(err error) (int, string) {
	var failure auth.Failure
	if errors.As(err, &failure) {
		return failure.Response.Error.Code.HTTPStatus(), failure.Response.Error.Message
	}
	if errors.Is(err, sql.ErrNoRows) {
		return http.StatusNotFound, "没有找到对应记录"
	}
	return http.StatusServiceUnavailable, "暂时无法完成操作，请稍后重试"
}

func (w *Web) fail(response http.ResponseWriter, request *http.Request, session *Session, err error) {
	status, label := displayError(err)
	w.errorPage(response, request, session, status, label)
}

func badInput(message string) error { return auth.Reject(wire.CodeBadRequest, message) }

func inputNumber(request *http.Request, field string, minimum, maximum int) (int, error) {
	value, err := strconv.Atoi(request.PostForm.Get(field))
	if err != nil || value < minimum || value > maximum {
		return 0, badInput("请输入范围内的数值")
	}
	return value, nil
}

func collected(request *http.Request, key string) string {
	return strings.TrimSpace(request.PostForm.Get(key))
}
