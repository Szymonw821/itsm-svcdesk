-- ai-generated: 50% - Claude Code (Opus 5.5) adapted the course's index.example.cql; the table copy and the indexed column chosen by the author
-- Stretch 3 (DATA-SPEC.md D-23): a secondary index is a materialized view. The keyspace gh (tablets, RF 3) refuses
-- an index on the one-rack ring (not RF-rack-valid), so the index goes on a copy of gh.events_by_ticket in a
-- keyspace with tablets disabled. IF NOT EXISTS everywhere: the checker applies this file on its own ring.
CREATE KEYSPACE IF NOT EXISTS gh_vnodes
  WITH replication = {'class': 'NetworkTopologyStrategy', 'replication_factor': 3}
  AND tablets = {'enabled': false};

-- a copy of gh.events_by_ticket: the same columns, types and primary key
CREATE TABLE IF NOT EXISTS gh_vnodes.events_by_ticket (
  ticket_id text,
  at        timestamp,
  phase     text,
  priority  text,
  state     text,
  PRIMARY KEY ((ticket_id), at, phase)
) WITH CLUSTERING ORDER BY (at ASC, phase ASC);

-- "every ticket event of priority P1": priority is not in the key, so without an index this needs ALLOW FILTERING.
-- Its view is gh_vnodes.ticket_priority_idx_index, partitioned by priority.
CREATE INDEX IF NOT EXISTS ticket_priority_idx ON gh_vnodes.events_by_ticket (priority);
