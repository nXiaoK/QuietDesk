-- A change of UDP destination does not confirm video delivery. Only
-- a committed keyframe on the node path counts as confirmed relay UDP.
ALTER TABLE connection_reports ADD COLUMN relay_attempted INTEGER NOT NULL DEFAULT 0;
UPDATE connection_reports
SET relay_attempted=relay_udp OR EXISTS (
    SELECT 1 FROM json_each(payload, '$.mediaTransitions') AS m
    WHERE json_extract(m.value,'$.path')=1 AND json_extract(m.value,'$.phase')=1
      AND json_extract(m.value,'$.relayedUDP')=1 AND COALESCE(json_extract(m.value,'$.directPeer'),0)=0
),
relay_udp=EXISTS (
    SELECT 1 FROM json_each(payload, '$.mediaTransitions') AS m
    WHERE json_extract(m.value,'$.path')=1 AND json_extract(m.value,'$.phase')=2
      AND json_extract(m.value,'$.relayedUDP')=1 AND COALESCE(json_extract(m.value,'$.directPeer'),0)=0
);
