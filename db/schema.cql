-- ai-generated: 60% - Claude Code (Opus 5.5) wrote the CQL from DATA-SPEC.md section 8; keys and buckets checked against D-05 and the ring by the author
-- Lab 7 model (D-03, D-06 to D-11): query-first, one table per query, keyspace gh.
-- Buckets: events_by_actor B = 32 (12,000 events of one actor -> ~375 per bucket, sd ~19);
--          events_by_repo  B = 4  (1,500 events of one repository -> ~375 per bucket, sd ~17).
CREATE KEYSPACE IF NOT EXISTS gh
  WITH replication = {'class': 'NetworkTopologyStrategy', 'replication_factor': 3};

-- repo_events: SELECT event_id ... WHERE repo = :repo AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts
CREATE TABLE IF NOT EXISTS gh.events_by_repo (
  repo       text,
  day        date,
  bucket     int,
  created_at timestamp,
  event_id   bigint,
  type       text,
  actor      text,
  PRIMARY KEY ((repo, day, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

-- actor_events: SELECT event_id ... WHERE actor = :actor AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts
CREATE TABLE IF NOT EXISTS gh.events_by_actor (
  actor      text,
  day        date,
  bucket     int,
  created_at timestamp,
  event_id   bigint,
  type       text,
  repo       text,
  PRIMARY KEY ((actor, day, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

-- ticket_events: SELECT at, phase ... WHERE ticket_id = :ticket_id  (at most four events per ticket)
CREATE TABLE IF NOT EXISTS gh.events_by_ticket (
  ticket_id text,
  at        timestamp,
  phase     text,
  priority  text,
  state     text,
  PRIMARY KEY ((ticket_id), at, phase)
) WITH CLUSTERING ORDER BY (at ASC, phase ASC);
