ALTER TABLE relay_nodes ADD COLUMN auto_update INTEGER NOT NULL DEFAULT 1 CHECK (auto_update IN (0,1));
ALTER TABLE docker_node_enrollments ADD COLUMN migrate INTEGER NOT NULL DEFAULT 0 CHECK (migrate IN (0,1));
