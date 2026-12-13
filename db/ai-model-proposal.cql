CREATE KEYSPACE gh
  WITH replication = {'class': 'NetworkTopologyStrategy', 'datacenter1': 3}
  AND tablets = {'enabled': true};

-- buckets: 20
CREATE TABLE gh.events_by_repo (
    repo       text,
    day        date,
    hour       int,
    bucket     int,
    created_at timestamp,
    event_id   bigint,
    PRIMARY KEY ((repo, day, hour, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

-- buckets: 50
CREATE TABLE gh.events_by_actor (
    actor      text,
    day        date,
    hour       int,
    bucket     int,
    created_at timestamp,
    event_id   bigint,
    PRIMARY KEY ((actor, day, hour, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

CREATE TABLE gh.events_by_ticket (
    ticket_id text,
    at        timestamp,
    phase     text,
    priority  text,
    state     text,
    day       date,
    PRIMARY KEY ((ticket_id), at, phase)
) WITH CLUSTERING ORDER BY (at ASC, phase ASC);
