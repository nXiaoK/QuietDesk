package relay

import (
	"context"
	"crypto/sha256"
	"io"
	"math"
	"net"
	"sort"
	"sync"
	"time"
)

type bucket struct {
	mu       sync.Mutex
	rate     float64
	capacity int
	credit   float64
	updated  time.Time
}

func newBucket(kbps int64) *bucket {
	rate := float64(kbps) * 125
	// Allow a paced video burst while retaining one shared refill rate per direction.
	capacity := int(max(64*1024, min(rate/4, 256*1024)))
	return &bucket{rate: rate, capacity: capacity, credit: float64(capacity), updated: time.Now()}
}

func (b *bucket) take(n int) time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	now := time.Now()
	b.credit = min(float64(b.capacity), b.credit+now.Sub(b.updated).Seconds()*b.rate)
	b.updated = now
	if b.credit >= float64(n) {
		b.credit -= float64(n)
		return 0
	}
	return max(time.Nanosecond, time.Duration(math.Ceil((float64(n)-b.credit)/b.rate*float64(time.Second))))
}

func (b *bucket) wait(ctx context.Context, n int) error {
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		delay := b.take(n)
		if delay == 0 {
			return nil
		}
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

type meterBook struct {
	mu     sync.Mutex
	limit  int
	meters map[[32]byte]*ticketMeter
}

type ticketMeter struct {
	linked  bool
	spooled bool
	budget  *Budget
	// The registry may lock a meter. A meter never takes the registry lock.
	mu     sync.Mutex
	ticket relayTicket
	dirs   [2]*bucket
	refs   int
	active int
	since  time.Time
	days   map[int64]*meterDay
}

type meterDay struct {
	row      UsageRecord
	ack      UsageRecord
	duration time.Duration
}

type pendingUsage struct {
	row   UsageRecord
	day   *meterDay
	meter *ticketMeter
}

func (b *meterBook) acquire(raw string, ticket relayTicket, reporting bool, now int64) (*ticketMeter, bool) {
	return b.claim(raw, ticket, reporting, now, false)
}

// An ordered link owns its segment exclusively. A duplicate circuit or
// previously sealed ticket cannot re-open the same budget.
func (b *meterBook) claim(raw string, ticket relayTicket, reporting bool, now int64, linked bool) (*ticketMeter, bool) {
	if linked && ticket.Version != 2 {
		return nil, false
	}
	reporting = reporting && ticket.UsageID != ""
	if *ticket.Kbps == 0 && !reporting && ticket.Version != 2 {
		return nil, true
	}
	id := sha256.Sum256([]byte(raw))
	if ticket.Version == 2 {
		if ticket.Expires <= now {
			return nil, false
		}
		id = sha256.Sum256([]byte("exchange:" + ticket.Lease))
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if meter := b.meters[id]; meter != nil {
		if linked || meter.linked {
			return nil, false
		}
		if ticket.Version == 2 && (meter.ticket.Ceiling != ticket.Ceiling || meter.ticket.Expires != ticket.Expires || meter.ticket.Boot != ticket.Boot || meter.ticket.Generation != ticket.Generation || meter.ticket.Device != ticket.Device || meter.ticket.targetDevice != ticket.targetDevice) {
			return nil, false
		}
		meter.reference(1)
		return meter, true
	}
	if len(b.meters) >= b.limit {
		b.pruneLocked(now)
		if len(b.meters) >= b.limit {
			return nil, false
		}
	}
	m := &ticketMeter{ticket: ticket, refs: 1, linked: linked}
	if ticket.Version == 2 {
		m.budget = NewBudget(ticket.Ceiling, ticket.Expires)
	}
	if *ticket.Kbps != 0 {
		m.dirs = [2]*bucket{newBucket(*ticket.Kbps), newBucket(*ticket.Kbps)}
	}
	if reporting {
		m.days = make(map[int64]*meterDay)
	}
	b.meters[id] = m
	return m, true
}

func (b *meterBook) pruneLocked(now int64) {
	for id, meter := range b.meters {
		if meter.ticket.Expires >= now {
			continue
		}
		meter.mu.Lock()
		keep := meter.refs != 0 || meter.budget != nil && !meter.spooled
		for _, day := range meter.days {
			keep = keep || day.row != day.ack
		}
		if !keep {
			delete(b.meters, id)
		}
		meter.mu.Unlock()
	}
}

func (m *ticketMeter) reference(change int) {
	if m != nil {
		m.mu.Lock()
		m.refs += change
		m.mu.Unlock()
	}
}

func (m *ticketMeter) daysAt(day int64) *meterDay {
	result := m.days[day]
	if result == nil {
		result = &meterDay{row: UsageRecord{UID: m.ticket.UsageID, Device: m.ticket.Device, Target: m.ticket.targetDevice, Day: day}}
		result.ack = result.row
		m.days[day] = result
	}
	return result
}

func (m *ticketMeter) activeChange(change int) {
	if m == nil || m.days == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := time.Now()
	m.tickLocked(now)
	m.active += change
	if m.active > 0 && m.since.IsZero() {
		m.since = now
	}
	if m.active == 0 {
		m.since = time.Time{}
	}
}

func (m *ticketMeter) tickLocked(now time.Time) {
	if m.since.IsZero() || !now.After(m.since) {
		return
	}
	for cursor := m.since; cursor.Before(now); {
		day := UsageDay(cursor)
		end := time.Unix((day+1)*86400, 0)
		if now.Before(end) {
			end = now
		}
		item := m.daysAt(day)
		item.duration = min(24*time.Hour, item.duration+end.Sub(cursor))
		item.row.Seconds = int64(item.duration / time.Second)
		cursor = end
	}
	m.since = now
}

func (m *ticketMeter) record(udp bool, n int) {
	if m == nil || m.days == nil || n == 0 {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	row := &m.daysAt(UsageDay(time.Now())).row
	counter := &row.TCP
	if udp {
		counter = &row.UDP
	}
	*counter += min(int64(n), math.MaxInt64-*counter)
}

func (b *meterBook) snapshot(now time.Time) []pendingUsage {
	b.mu.Lock()
	meters := make([]*ticketMeter, 0, len(b.meters))
	for _, meter := range b.meters {
		if meter.days != nil {
			meters = append(meters, meter)
		}
	}
	b.mu.Unlock()
	rows := make([]pendingUsage, 0, min(len(meters), 4096))
	for _, meter := range meters {
		meter.mu.Lock()
		meter.tickLocked(now)
		for _, day := range meter.days {
			if day.row != day.ack {
				rows = append(rows, pendingUsage{day.row, day, meter})
			}
		}
		meter.mu.Unlock()
	}
	sort.Slice(rows, func(i, j int) bool {
		if rows[i].row.Day != rows[j].row.Day {
			return rows[i].row.Day < rows[j].row.Day
		}
		return rows[i].row.UID < rows[j].row.UID
	})
	return rows
}

func (b *meterBook) acknowledge(sent []pendingUsage, now int64) {
	for _, row := range sent {
		row.meter.mu.Lock()
		// Reports are cumulative. A delayed acknowledgement cannot roll back
		// a newer snapshot or consume bytes recorded after the sent snapshot.
		ack := &row.day.ack
		ack.TCP = max(ack.TCP, row.row.TCP)
		ack.UDP = max(ack.UDP, row.row.UDP)
		ack.Seconds = max(ack.Seconds, row.row.Seconds)
		row.meter.mu.Unlock()
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.pruneLocked(now)
}

type meterWriter struct {
	idleWriter
	ctx       context.Context
	meter     *ticketMeter
	bucket    *bucket
	direction byte
}

func (w meterWriter) Write(data []byte) (int, error) {
	written := 0
	for len(data) != 0 {
		size := len(data)
		if w.bucket != nil {
			size = min(size, w.bucket.capacity)
			if err := w.bucket.wait(w.ctx, size); err != nil {
				return written, err
			}
		}
		if w.meter.budget != nil {
			size = w.meter.budget.Take(size, false)
			if size == 0 {
				return written, io.ErrClosedPipe
			}
		}
		n, err := w.idleWriter.Write(data[:size])
		if w.meter.budget != nil {
			w.meter.budget.Finish(size, n, w.direction, false, [16]byte{}, 0)
		}
		w.meter.record(false, n)
		written += n
		data = data[n:]
		if err != nil {
			return written, err
		}
		if n != size {
			return written, io.ErrShortWrite
		}
	}
	return written, nil
}

func copyTicket(ctx context.Context, destination, source net.Conn, idle time.Duration, meter *ticketMeter, direction byte) {
	if meter == nil {
		copyWithIdleBudget(destination, source, idle)
		return
	}
	w := meterWriter{idleWriter{destination, idle}, ctx, meter, meter.dirs[direction], direction}
	io.CopyBuffer(w, idleReader{source, idle}, make([]byte, 32*1024))
}
