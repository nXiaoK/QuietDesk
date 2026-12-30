package kernel

import (
	"context"
	"quietdesk/account/wire"
)

// ToolRoutes uses the same staged plan as the viewer. Only direct and
// verified owner routes are returned without a consent requirement. A
// fallback to a different node needs a fresh quote and user decision.
func (k *Kernel) ToolRoutes(ctx context.Context, target, stage string, publicDirect, exchange bool, request wire.TrafficRequest) (RoutePlan, error) {
	var plan RoutePlan
	var err error
	if !request.Valid() || !wire.ValidDeviceUUID(target) {
		return plan, ErrInvalid
	}
	if exchange {
		plan, err = k.ClientRoutes(ctx, target, nil, stage, publicDirect)
	} else {
		plan, err = k.RouteBatchWithPublicDirect(ctx, target, true, stage, publicDirect)
	}
	if err != nil {
		return RoutePlan{}, err
	}
	var hub *wire.RelayHub
	kept := plan.Routes[:0]
	for _, r := range plan.Routes {
		if r.Kind != "relay" || r.Owned != nil {
			kept = append(kept, r)
			continue
		}
		if hub == nil {
			h, err := k.RelayHub(ctx, wire.RelayHubRequest{Action: "read"})
			if err != nil {
				if len(kept) > 0 {
					break
				}
				return RoutePlan{}, err
			}
			hub = &h
		}
		// Discard the ordinary startup credential. The service rechecks
		// restrictions when a confirmed tool actually requests a socket.
		k.mu.Lock()
		if r.Exchange == nil {
			delete(k.viewerStarts, r.RelayAttempt)
			r.RelayAttempt = ""
			r.Ticket = ""
		} else if attempt, ok := k.exchangeStarts[r.RelayAttempt]; ok {
			attempt.choice.active.tool = &request
			k.exchangeStarts[r.RelayAttempt] = attempt
		}
		k.mu.Unlock()
		if hub.Preferences.OwnOnly {
			continue
		}
		platform := r.Exchange == nil || r.Exchange.Platform
		if !platform && (!hub.Consume || !hub.CanConsume || hub.Available <= 0) {
			continue
		}
		r.Traffic = &wire.TrafficQuote{
			Grant:     wire.TrafficGrant{TrafficRequest: request, Target: target, Node: r.Node, Platform: platform, Revision: hub.Preferences.Revision},
			Available: hub.Available, PlatformDaily: hub.PlatformDaily, PlatformRemaining: hub.PlatformRemaining, Threshold: hub.Preferences.Threshold, Second: request.RequiresSecond(hub.Preferences.Threshold)}
		kept = append(kept, r)
	}
	plan.Routes = kept
	if hub != nil && hub.Preferences.OwnOnly {
		plan.NextStage = ""
	}
	if len(kept) == 0 {
		if hub != nil && hub.Preferences.OwnOnly {
			return RoutePlan{}, Error{"own_only", "已启用「仅直连与自有节点」，请切换至可用的免费线路或前往流量与节点修改设置"}
		}
		return RoutePlan{}, noRoute("当前没有符合大流量保护设置的线路")
	}
	return plan, nil
}

func (k *Kernel) ToolViewerTicket(ctx context.Context, uuid, node string, traffic wire.TrafficGrant) (wire.RelayTicketResponse, error) {
	if !traffic.Valid() || !traffic.Confirmed || !traffic.Platform || traffic.Target != uuid || node != "" && node != traffic.Node || !wire.ValidRelayNodeID(traffic.Node) {
		return wire.RelayTicketResponse{}, ErrInvalid
	}
	t, err := k.requestViewerTicket(ctx, uuid, "", node, &traffic)
	if err == nil && t.Node != traffic.Node {
		return wire.RelayTicketResponse{}, errRouteChanged
	}
	return t, err
}
