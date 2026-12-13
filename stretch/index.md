<!-- ai-generated: 40% - Claude Code (Opus 5.5) ran the commands and drafted the prose; the author checked the views on the ring -->
# Stretch 3 - a secondary index is a materialized view (D-23)

`stretch/index.cql` creates `gh_vnodes` (NetworkTopologyStrategy, RF 3, `tablets = {'enabled': false}`), a copy of
`gh.events_by_ticket` with the same columns and key, and `ticket_priority_idx` on `priority`. Transcript from my ring
(ScyllaDB 2026.4.1, 13 December 2026), as cqlsh printed it - before, the apply, after, the view's columns, and the
same index refused on the tablets keyspace `gh`:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name | base_table_name
---------------+-----------+-----------------


(0 rows)
$ docker compose -f ring/compose.yml exec -T n1 cqlsh < stretch/index.cql
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name                 | base_table_name
---------------+---------------------------+------------------
     gh_vnodes | ticket_priority_idx_index | events_by_ticket

(1 rows)
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT column_name, kind, position, type FROM system_schema.columns WHERE keyspace_name = 'gh_vnodes' AND table_name = 'ticket_priority_idx_index';"

 column_name | kind          | position | type
-------------+---------------+----------+-----------
          at |    clustering |        2 | timestamp
   idx_token |    clustering |        0 |    bigint
       phase |    clustering |        3 |      text
    priority | partition_key |        0 |      text
   ticket_id |    clustering |        1 |      text

(5 rows)
$ docker compose -f ring/compose.yml exec -T n1 cqlsh -e "CREATE INDEX IF NOT EXISTS ev_priority_idx ON gh.events_by_ticket (priority);"
<stdin>:1:InvalidRequest: Error from server: code=2200 [Invalid query] message="Materialized views and secondary indexes are not supported on the keyspace 'gh': The keyspace 'gh' is required to be RF-rack-valid. That condition is violated for DC 'datacenter1': RF=3 vs. rack count=1."
```

What it shows. Before the `CREATE INDEX`, `system_schema.views` is empty; after it, there is a view
`ticket_priority_idx_index` whose base table is `events_by_ticket`. The index is not a side structure attached to the
table: it is a second table that the database keeps in sync with the base on every write, and `system_schema.columns`
gives its key away - `priority` is the **partition key**, then `idx_token` (the token of the base partition, so the
view's rows of one priority are ordered by where they live in the base ring) and the base key `ticket_id, at, phase`
as clustering columns.

What that means for the column I chose. `priority` has four values, so the view has at most four partitions, and
every ticket event of priority P3 lands in one of them. On a real service desk that partition grows with every ticket
ever written - the same crime as `events_by_actor` partitioned by actor alone, committed by a table I never created.
D-12 judges the view under its own name, so an index on a low-cardinality column would be convicted as soon as one
priority passed 1,000 events. A query "events of P1 tickets" belongs in its own query-first table with a bucket, or in
a view I design, not in an index on `priority`. The last command shows why the copy lives in `gh_vnodes`: on the
one-rack ring a tablets keyspace with RF 3 is not RF-rack-valid, and ScyllaDB refuses views and indexes on it.
