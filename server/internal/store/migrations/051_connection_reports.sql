-- A diagnostic belongs to the device which signed it. It is separate from
-- mandatory session accounting and the anonymous client-incident counters.
CREATE TABLE connection_reports (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    device_uuid TEXT NOT NULL REFERENCES devices(uuid) ON DELETE CASCADE,
    report_id TEXT NOT NULL,
    started_at INTEGER NOT NULL,
    received_at INTEGER NOT NULL,
    role TEXT NOT NULL,
    result TEXT NOT NULL,
    connection_id INTEGER NOT NULL,
    peer_trace INTEGER NOT NULL,
    p2p INTEGER NOT NULL,
    relay_udp INTEGER NOT NULL,
    tcp INTEGER NOT NULL,
    payload TEXT NOT NULL CHECK(json_valid(payload) AND length(payload)<=49152),
    UNIQUE(account_id,device_uuid,report_id)
);
CREATE INDEX connection_reports_received ON connection_reports(received_at,id);
CREATE INDEX connection_reports_device ON connection_reports(device_uuid,id);
CREATE INDEX connection_reports_trace ON connection_reports(connection_id) WHERE connection_id>0;
CREATE INDEX connection_reports_peer ON connection_reports(peer_trace) WHERE peer_trace>0;
