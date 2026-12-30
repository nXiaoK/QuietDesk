package kernel

import (
	"context"
	"net/http"
	"slices"
	"sort"
	"time"

	"quietdesk/account/wire"
)

const (
	maxIDSessions         = 128
	endedSessionLifetime  = 10 * time.Minute
	sessionHeartbeatDelay = 30 * time.Second
	idEndRetryDelay       = 2 * time.Second
	idRejectionGrace      = 5 * time.Second
	idOfferWait           = 1500 * time.Millisecond
)

type pendingIDEnd struct {
	result   wire.SessionResult
	seconds  int64
	until    int64
	ready    time.Time
	inFlight bool
}

type idSession struct {
	switchTarget   ExchangeTarget
	exchangeTarget string
	incoming       *wire.SessionIncomingEvent
	routes         []Route
	nid            int
	expires        int64
	claimed        bool
	authorized     bool
	active         bool
	route          wire.SessionRouteKind
}

func (s *idSession) role() string {
	if s.incoming != nil {
		return "host"
	}
	return "viewer"
}

func (s *idSession) allows(route wire.SessionRouteKind) bool {
	if s.incoming != nil {
		return slices.Contains(s.incoming.Routes, route)
	}
	return (s.exchangeTarget != "" && route == wire.SessionRelay) || slices.ContainsFunc(s.routes, func(item Route) bool { return item.Kind == string(route) })
}

func validIDRoutes(routes []wire.SessionRouteKind) bool {
	return len(routes) == 1 && routes[0] == wire.SessionRelay
}

func validIncoming(event wire.SessionIncomingEvent, now int64) bool {
	return wire.ValidSessionID(event.Session) && event.ExpiresAt > now && event.ExpiresAt <= now+240 &&
		validIDRoutes(event.Routes) && wire.ValidDeviceUUID(event.Viewer.UUID) && wire.ValidUUID(event.Viewer.AccountID) &&
		wire.ValidNID(event.Viewer.NID) && wire.ValidDeviceName(event.Viewer.Name) &&
		wire.ValidPlatform(event.Viewer.Platform) && wire.ValidDeviceName(event.Viewer.Account)
}

func (k *Kernel) addIncomingLocked(event wire.SessionIncomingEvent, now int64) {
	if !validIncoming(event, now) || event.Viewer.AccountID == k.state.Account.ID ||
		event.Viewer.UUID == k.state.Identity.UUID || !k.allowedIDInLocked() ||
		k.idSessions[event.Session] != nil || k.endedID[event.Session] > now || len(k.idSessions) >= maxIDSessions {
		return
	}
	if k.idSessions == nil {
		k.idSessions = make(map[string]*idSession)
	}
	k.idSessions[event.Session] = &idSession{incoming: &event, expires: event.ExpiresAt}
}

func (k *Kernel) idSnapshotsLocked(now int64) ([]wire.SessionIncomingEvent, []string) {
	var incoming []wire.SessionIncomingEvent
	for _, x := range k.idSessions {
		if x.incoming != nil && x.expires > now && !x.claimed {
			incoming = append(incoming, *x.incoming)
		}
	}
	sort.Slice(incoming, func(i, j int) bool { return incoming[i].Session < incoming[j].Session })
	var ended []string
	for id, expiry := range k.endedID {
		if expiry > now {
			ended = append(ended, id)
		}
	}
	sort.Strings(ended)
	return incoming, ended
}

func (k *Kernel) hasActiveIDHostLocked(now int64) bool {
	for _, x := range k.idSessions {
		if x.incoming != nil && x.authorized && x.expires > now {
			return true
		}
	}
	return false
}

func (k *Kernel) liveIDLocked(id string, now int64) *idSession {
	x := k.idSessions[id]
	if x == nil || x.expires <= now {
		return nil
	}
	return x
}

func (k *Kernel) retireIDLocked(id string, now int64) {
	if k.endedID[id] > now {
		return
	}
	if k.endedID == nil {
		k.endedID = make(map[string]int64)
	}
	if len(k.endedID) >= maxIDSessions {
		var oldest string
		for key, expiry := range k.endedID {
			if oldest == "" || expiry < k.endedID[oldest] {
				oldest = key
			}
		}
		delete(k.endedID, oldest)
	}
	k.endedID[id] = now + int64(endedSessionLifetime/time.Second)
	x := k.idSessions[id]
	delete(k.idSessions, id)
	for key, start := range k.viewerStarts {
		if start.session == id {
			delete(k.viewerStarts, key)
		}
	}
	for key, start := range k.exchangeStarts {
		if start.choice.active.exchangeSession == id {
			delete(k.exchangeStarts, key)
		}
	}
	if x != nil {
		if x.incoming != nil {
			for _, visit := range k.state.idSettings().RecentVisitors {
				if visit.ID == id && visit.Result == visitPending {
					_ = k.storeVisitLocked(x.incoming, visitExpired, now)
					break
				}
			}
		}
		if x.incoming != nil && x.active {
			state := k.state.idSettings()
			if state.Rotate == "afterSession" && k.rotateIDCodeLocked(&state, now) == nil {
				_ = k.setIDLocked(state)
			}
		}
	}
}

func (k *Kernel) maintainIDSessionsLocked(now int64) {
	for id, x := range k.idSessions {
		if x.expires <= now {
			k.retireIDLocked(id, now)
		}
	}
	for id, expiry := range k.endedID {
		if expiry <= now {
			delete(k.endedID, id)
		}
	}
}

func (k *Kernel) watchIDConnect(active session) {
	for {
		k.mu.Lock()
		if active.ctx.Err() != nil || !k.sessionCurrentLocked(active) {
			k.mu.Unlock()
			return
		}
		now := active.client.now().Unix()
		k.maintainIDSessionsLocked(now)
		k.scheduleIDEndsLocked(active, now)
		k.maintainIDCodeLocked(now)
		k.refreshLocked()
		k.mu.Unlock()
		if !k.sleep(active.ctx, time.Second) {
			return
		}
	}
}

func (k *Kernel) ensureIDWatchLocked(active session) {
	if !k.idWatch && (k.state.Info.Features.IDConnect || len(k.idSessions) > 0 || len(k.endedID) > 0 || len(k.pendingIDEnds) > 0) {
		k.idWatch = true
		k.startLocked(func() { k.watchIDConnect(active) })
	}
}

func (k *Kernel) waitIDOfferLocked(ctx context.Context, ready func() bool) {
	if ready() {
		return
	}
	generation := k.generation
	wait, cancel := context.WithTimeout(ctx, idOfferWait)
	defer cancel()
	for wait.Err() == nil && !k.closed && k.generation == generation {
		changed := k.changed
		k.mu.Unlock()
		select {
		case <-changed:
		case <-wait.Done():
		}
		k.mu.Lock()
		if !k.closed && k.generation == generation && ready() {
			return
		}
	}
}

func (k *Kernel) ClaimTrustedID(ctx context.Context, uuid, accountID string) (string, error) {
	if !wire.ValidDeviceUUID(uuid) || !wire.ValidUUID(accountID) {
		return "", ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	_, err := k.localExchangeLocked()
	if err != nil {
		return "", err
	}
	state := k.state.idSettings()
	if !k.codeConnectionAllowedLocked(state) {
		return "", ErrNotFound
	}
	var id string
	generation := k.generation
	k.waitIDOfferLocked(ctx, func() bool {
		id = ""
		for key, x := range k.idSessions {
			if x.incoming == nil || x.claimed || x.expires <= k.client.now().Unix() ||
				x.incoming.Viewer.UUID != uuid || x.incoming.Viewer.AccountID != accountID {
				continue
			}
			if id != "" {
				id = ""
				return true
			}
			id = key
		}
		return id != ""
	})
	if id == "" || ctx.Err() != nil || k.closed || k.generation != generation || !k.codeConnectionAllowedLocked(k.state.idSettings()) {
		return "", ErrNotFound
	}
	x := k.idSessions[id]
	now := k.client.now().Unix()
	if x == nil || x.expires <= now {
		return "", ErrNotFound
	}
	if denial := k.idHostDenialLocked(x.incoming); denial != "" {
		return "", k.rejectNewIDHostLocked(x.incoming, denial, now)
	}
	if err := k.storeVisitLocked(x.incoming, visitPending, now); err != nil {
		k.rejectIDLocked(id, wire.SessionFailed, false)
		return "", err
	}
	x.claimed, x.authorized = true, true
	k.refreshLocked()
	return id, nil
}

func (k *Kernel) codeConnectionAllowedLocked(state idState) bool {
	return !k.idPolicyBlocked && k.state.Info.Features.IDConnect && k.allowedIDInLocked() && k.host.Sharing &&
		(state.Permission == "all" || state.Permission == "confirm")
}

func (k *Kernel) idHostDenialLocked(offer *wire.SessionIncomingEvent) string {
	state := k.state.idSettings()
	if !state.Lists.allows(offer.Viewer.AccountID, offer.Viewer.NID) {
		return visitBlocked
	}
	if !k.codeConnectionAllowedLocked(state) {
		return visitDenied
	}
	return ""
}

func (k *Kernel) rejectNewIDHostLocked(offer *wire.SessionIncomingEvent, denial string, now int64) error {
	err := k.storeVisitLocked(offer, denial, now)
	k.rejectIDLocked(offer.Session, wire.SessionDenied, false)
	if err != nil {
		return err
	}
	return ErrNotFound
}

func (k *Kernel) BeginIDSession(ctx context.Context, id, role, route string) error {
	kind := wire.SessionRouteKind(route)
	if !wire.ValidSessionID(id) || (role != "viewer" && role != "host") || kind != wire.SessionRelay {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	k.mu.Lock()
	x := k.liveIDLocked(id, active.client.now().Unix())
	if !k.sessionCurrentLocked(active) || x == nil || x.role() != role || !x.allows(kind) ||
		(role == "host" && !x.authorized) {
		k.mu.Unlock()
		return ErrNotFound
	}
	if x.incoming != nil && !x.active {
		if denial := k.idHostDenialLocked(x.incoming); denial != "" {
			err := k.rejectNewIDHostLocked(x.incoming, denial, active.client.now().Unix())
			k.mu.Unlock()
			return err
		}
	}
	k.mu.Unlock()

	ttl, err := k.sendIDHeartbeat(ctx, active, id, kind)
	if err != nil {
		return err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.sessionCurrentLocked(active) || k.idSessions[id] != x {
		return ErrNotFound
	}
	now := active.client.now().Unix()
	expired := x.expires <= now
	x.expires = now + int64(ttl)
	if x.incoming != nil && !x.active {
		denial := k.idHostDenialLocked(x.incoming)
		if expired {
			denial = visitExpired
		}
		if denial != "" {
			return k.rejectNewIDHostLocked(x.incoming, denial, now)
		}
		if err := k.storeVisitLocked(x.incoming, visitApproved, now); err != nil {
			k.rejectIDLocked(id, wire.SessionFailed, false)
			return err
		}
	}
	x.route = kind
	if !x.active {
		x.active = true
		k.startLocked(func() { k.watchIDHeartbeat(active, id, x) })
	}
	return nil
}

func (k *Kernel) sendIDHeartbeat(ctx context.Context, active session, id string, route wire.SessionRouteKind) (int, error) {
	var reply wire.SessionHeartbeatResponse
	err := k.deviceRequest(ctx, active, http.MethodPost, "/sessions/"+id+"/heartbeat",
		wire.SessionHeartbeatRequest{State: "active", Route: route}, &reply)
	if err == nil && (!reply.OK || reply.TTL < 1 || reply.TTL > 90) {
		err = ErrInternal
	}
	return reply.TTL, err
}

func (k *Kernel) watchIDHeartbeat(active session, id string, x *idSession) {
	for k.sleep(active.ctx, sessionHeartbeatDelay) {
		k.mu.Lock()
		now := active.client.now().Unix()
		if !k.sessionCurrentLocked(active) || k.liveIDLocked(id, now) != x {
			k.mu.Unlock()
			return
		}
		route := x.route
		k.mu.Unlock()
		ttl, err := k.sendIDHeartbeat(active.ctx, active, id, route)
		k.mu.Lock()
		if !k.sessionCurrentLocked(active) || k.idSessions[id] != x {
			k.mu.Unlock()
			return
		}
		now = active.client.now().Unix()
		if err == nil {
			x.expires = now + int64(ttl)
		} else if code := PublicError(err).Code; code == "not_found" || code == "not_allowed" {
			k.retireIDLocked(id, now)
			k.refreshLocked()
			k.mu.Unlock()
			return
		}
		k.mu.Unlock()
	}
}

func validSessionResult(result wire.SessionResult) bool {
	switch result {
	case wire.SessionOK, wire.SessionBadSecret, wire.SessionDenied, wire.SessionLocked, wire.SessionFailed, wire.SessionTimeout:
		return true
	default:
		return false
	}
}

func (k *Kernel) EndIDSession(ctx context.Context, id string, result wire.SessionResult, seconds int64) error {
	if !wire.ValidSessionID(id) || !validSessionResult(result) || seconds < 0 {
		return ErrInvalid
	}
	active, err := k.activeSession()
	if err != nil {
		return err
	}
	k.mu.Lock()
	if !k.sessionCurrentLocked(active) {
		k.mu.Unlock()
		return ErrNotLogged
	}
	now := active.client.now().Unix()
	pending := k.queueIDEndLocked(id, result, seconds, 0, now)
	if pending == nil {
		ended := k.endedID[id] > now
		k.mu.Unlock()
		if ended {
			return nil
		}
		return ErrNotFound
	}
	if pending.inFlight || k.clock.Now().Before(pending.ready) {
		k.mu.Unlock()
		return nil
	}
	pending.inFlight = true
	k.mu.Unlock()
	return k.deliverIDEnd(ctx, active, id, pending)
}

func (k *Kernel) reportIDEnd(ctx context.Context, active session, id string, result wire.SessionResult, seconds int64) error {
	var reply wire.OKResponse
	err := k.deviceRequest(ctx, active, http.MethodPost, "/sessions/"+id+"/end",
		wire.EndSessionRequest{Result: result, Seconds: seconds}, &reply)
	if serviceCode(err) == wire.CodeNotFound {
		return nil
	}
	if err == nil && !reply.OK {
		return ErrInternal
	}
	return err
}

func (k *Kernel) queueIDEndLocked(id string, result wire.SessionResult, seconds int64, grace time.Duration, now int64) *pendingIDEnd {
	if pending := k.pendingIDEnds[id]; pending != nil {
		return pending
	}
	x := k.idSessions[id]
	if x == nil {
		return nil
	}
	if k.pendingIDEnds == nil {
		k.pendingIDEnds = make(map[string]*pendingIDEnd)
	}
	pending := &pendingIDEnd{result: result, seconds: seconds, until: x.expires, ready: k.clock.Now().Add(grace)}
	k.pendingIDEnds[id] = pending
	k.retireIDLocked(id, now)
	k.refreshLocked()
	return pending
}

func (k *Kernel) scheduleIDEndsLocked(active session, now int64) {
	for id, pending := range k.pendingIDEnds {
		if pending.inFlight {
			continue
		}
		if now >= pending.until {
			delete(k.pendingIDEnds, id)
			continue
		}
		if k.clock.Now().Before(pending.ready) {
			continue
		}
		pending.inFlight = true
		k.startLocked(func() {
			ctx, cancel := context.WithTimeout(active.ctx, 8*time.Second)
			defer cancel()
			_ = k.deliverIDEnd(ctx, active, id, pending)
		})
	}
}

func (k *Kernel) deliverIDEnd(ctx context.Context, active session, id string, pending *pendingIDEnd) error {
	err := k.reportIDEnd(ctx, active, id, pending.result, pending.seconds)
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.sessionCurrentLocked(active) && k.pendingIDEnds[id] == pending {
		if err == nil {
			delete(k.pendingIDEnds, id)
		} else {
			pending.inFlight = false
			pending.ready = k.clock.Now().Add(idEndRetryDelay)
		}
	}
	return err
}

func (k *Kernel) CompleteIDRejection(id string) error {
	if !wire.ValidSessionID(id) {
		return ErrInvalid
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed || k.phase != LoggedIn {
		return ErrNotLogged
	}
	pending := k.pendingIDEnds[id]
	if pending == nil {
		if k.endedID[id] > k.client.now().Unix() {
			return nil
		}
		return ErrNotFound
	}
	pending.ready = k.clock.Now()
	active := k.sessionLocked(k.work)
	k.scheduleIDEndsLocked(active, active.client.now().Unix())
	return nil
}

func (k *Kernel) rejectIDLocked(id string, result wire.SessionResult, afterFrame bool) {
	active := k.sessionLocked(k.work)
	now := active.client.now().Unix()
	grace := time.Duration(0)
	if afterFrame {
		grace = idRejectionGrace
	}
	if k.queueIDEndLocked(id, result, 0, grace, now) != nil && !afterFrame {
		k.scheduleIDEndsLocked(active, now)
	}
}
