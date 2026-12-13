---
lab7_ai_draft:
  source: ai
  tool: "Claude Code subagent, model Claude Opus 5.5 (claude-opus-5-5), CLI, fresh conversation, 13 December 2026"
  verdict: confirmed
  slice: practice
  slice_sha256: fd55ad9aaebfb382484d237f4bd49165ab0fcc35b466052f3db4cd7bb586c901
  scylla_yaml_sha256: 5806b13274cf2500f400e389d3280996e4797d7a83131a08925d5a6522f92766
  buckets: {events_by_repo: 20, events_by_actor: 50}
  reason: "every statement accepted, both GH tables loaded (66249 rows each), nothing recorded for any gh table on n1, n2, n3 after the flush"
lab7_stress:
  image: scylladb/cassandra-stress:3.21.1
  command: 'write n=60000 cl=QUORUM -schema "replication(strategy=NetworkTopologyStrategy,replication_factor=3)" -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3'
  op_rate: 1940
  p99_ms: 1.2
  p999_ms: 5.6
  max_ms: 19.2
---
<!-- ai-generated: 50% - Claude Code (Opus 5.5) ran the ring commands and drafted the prose; the numbers are the ring's own output, the arithmetic checked by the author -->

# Lab 7 evidence

## AI draft

The draft (`db/ai-model-proposal.cql`) is the first answer of a fresh Claude Code subagent (Claude Opus 5.5) given
`ai/PROMPT.md` verbatim as its only message; it answered with CQL only, so there was no surrounding prose. It
creates keyspace `gh` with `NetworkTopologyStrategy`, `'datacenter1': 3` and `tablets = {'enabled': true}`, and three
tables: `events_by_repo` keyed `((repo, day, hour, bucket), created_at, event_id)` with `-- buckets: 20`,
`events_by_actor` keyed `((actor, day, hour, bucket), created_at, event_id)` with `-- buckets: 50`, and
`events_by_ticket` keyed `((ticket_id), at, phase)`. `event_id` is `bigint` in both GH tables.

What the database said. Every statement was accepted (the only output was the expected "not RF-rack-valid" warning
for RF 3 on one rack - the draft avoided the `SimpleStrategy` trap). `./itsmlab.sh load 7 --keyspace-from
db/ai-model-proposal.cql` loaded 66,249 rows into each GH table (B = 20 and 50 from the comments) and skipped
`events_by_ticket` (keyed by ticket columns, D-16). After flushing all three nodes, the large-data tables held nothing
for any `gh` table:

```
guardrails 7: 3 nodes flushed (gh) and read in 6 s
n1 (172.28.70.11): 0 record(s)
n2 (172.28.70.12): 0 record(s)
n3 (172.28.70.13): 0 record(s)
convicted:     none
not convicted: gh.events_by_actor, gh.events_by_repo, gh.events_by_ticket
```

Verdict: **confirmed** - nothing recorded for any table on the practice slice.

Would D-05's bounds have changed it? No. The draft's partition is (actor, day, hour, bucket): 12,000 events of one
actor spread over 50 buckets is 240 per bucket (spread about 15), and since a 15-minute window touches at most two
hours, the largest partition is at most about 240 + a few standard deviations - a quarter of the threshold. On the
practice slice `github-actions[bot]` put 178 to 240 rows in a bucket. For a repository, 1,500 / 20 = 75 per bucket.
The draft over-buckets: B = 50 and an extra `hour` component cost a reader 50 (or 100, if the window crosses an
hour) partition reads per actor query, where 32 already leave a wide margin. Also, the query must then bind
`hour IN :hours` as well as `bucket IN :buckets`, i.e. up to 2 x 50 = 100 partitions - exactly at ScyllaDB's 100-value
cartesian limit. What I kept: the bucket idea, `event_id` as the last clustering column, and the ticket key
`((ticket_id), at, phase)` unchanged. What I dropped: `hour` in the key (it divides a window only when it crosses an
hour, so it buys nothing against D-05 and doubles the read fan-out) and the oversized B.

## Guardrails

The instructor's schema (`db/instructor-hot-partition.cql`) loaded with the practice slice. Before the flush:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name | partition_key | rows | partition_size
---------------+------------+---------------+------+----------------


(0 rows)
```

Then `nodetool flush instructor` on n1, n2 and n3, and the same query on n1:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name      | partition_key       | rows  | partition_size
---------------+-----------------+---------------------+-------+----------------
    instructor | events_by_actor | github-actions[bot] | 10792 |         713787

(1 rows)
```

Before the flush the answer was `(0 rows)`: the 66,249 rows were still in memtables, and the large-data records are
written only together with an SSTable. After the flush the same query lists `github-actions[bot]` with 10792 rows -
exactly that bot's events in the slice, because one partition per actor puts all of them in one partition, more
than ten times the 1,000-row threshold. Every node lists it (`./itsmlab.sh guardrails 7 --keyspace instructor` shows
n1, n2, n3), because with RF 3 on three nodes each node holds a full replica and judges its own SSTables;
`system.large_partitions` is local per node. The row count counts clustering rows in the partition - events, since
`(created_at, event_id)` makes each event its own row. `events_by_repo` is not listed: the largest repository has
only 521 events in this slice.

## Model

The queries come first (`db/model.yaml`):

- `repo_events`: `SELECT event_id FROM gh.events_by_repo WHERE repo = :repo AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts`
- `actor_events`: `SELECT event_id FROM gh.events_by_actor WHERE actor = :actor AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts`
- `ticket_events`: `SELECT at, phase FROM gh.events_by_ticket WHERE ticket_id = :ticket_id`

The keys follow from them. `events_by_repo` is `PRIMARY KEY ((repo, day, bucket), created_at, event_id)`: the query
names every partition-key column (`repo` and `day` by equality, `bucket` by `IN` over all B values), and
`created_at` is the first clustering column, so `>= :from_ts AND < :to_ts` is a slice inside each partition - no
`ALLOW FILTERING`. `event_id` as the last clustering column makes every event its own row, so two events of the same
second never overwrite each other (D-11). `events_by_actor` is the same shape with `actor`. A window is at most 15
minutes inside one UTC day, so `:day` (the date of `:from_ts`) is the only day it can touch.

The arithmetic, against D-05 rather than the practice slice. Bucket = `event_id mod B`; remainders of event ids are
close to uniform, so n events put about n/B in a bucket with a standard deviation of about sqrt(n/B).

- `events_by_actor`, B = 32: 12,000 events of one actor / 32 = 375 rows per bucket, spread about 19. The largest of 32
  buckets is maybe 375 + 3 x 19 = 432, far from 1,000 - reaching 1,000 would need a bucket 33 standard deviations
  above the mean. Measured on the practice slice: `github-actions[bot]`'s 10,792 events gave 294 to 367 rows per
  bucket. B = 12 would put the mean at exactly 1,000 (half the buckets convicted); B = 16 gives 750 +- 27, which
  passes but with too little margin for my taste. Rows are about 66 bytes (the instructor's 10,792-row partition was
  about 714 KB), so 432 rows is about 30 KB, nowhere near the 1 MB partition threshold either.
- `events_by_repo`, B = 4: 1,500 events of one repository / 4 = 375 per bucket, spread about 17; largest bucket
  around 425. B = 1 (no bucket) would be 1,500 rows - convicted on a graded window near the bound even though it
  passes the practice slice (521). B = 2 gives 750 +- 19: passes, but thin. Measured: the largest repository's 521
  events gave 110 to 140 per bucket.

What the day bucket does: nothing inside one slice - every event of a 15-minute window has the same UTC day, so the
12,000 events of one actor are still one partition per (actor, day) without the bucket. It bounds growth over time: a
real table keeps every day, and without `day` an actor's partition would grow forever. What a bucket costs: every
query reads all B partitions (`bucket IN :buckets`), so `actor_events` is 32 partition reads and `repo_events` 4 -
which is why B is the smallest number with a comfortable margin, and why repo gets fewer buckets than actor.

`events_by_ticket` is `PRIMARY KEY ((ticket_id), at, phase)`. The query names the ticket, so `ticket_id` is the whole
partition key. A ticket reaches at most four phases (created, acknowledged, resolved, closed: one event per phase, Lab 2's
contract), so a partition holds at most 4 rows (250 times below the threshold) and needs
no bucket. `at` and `phase` in the clustering key keep the events apart even if two phases land on the same
millisecond (the timestamp is stored at millisecond precision, while svcdesk emits microseconds).

| table | partition key | clustering columns | B | rows per partition at D-05's bound | against 1,000 |
|---|---|---|---|---|---|
| `events_by_repo` | `(repo, day, bucket)` | `created_at, event_id` | 4 | 1,500 / 4 = 375 (+- 17) | about 2.6x below |
| `events_by_actor` | `(actor, day, bucket)` | `created_at, event_id` | 32 | 12,000 / 32 = 375 (+- 19) | about 2.6x below |
| `events_by_ticket` | `(ticket_id)` | `at, phase` | - | at most 4 | 250x below |

On my ring, after `./itsmlab.sh load 7` and `./itsmlab.sh guardrails 7`: n1, n2, n3 each 0 records; convicted: none.

## CAP

Transcript (stdout and stderr together, so the refusals are in place; the `# time` lines are `date -u` between the
commands, added to show how long each step took):

```
$ docker compose -f ring/compose.yml stop n2 n3
 Container itsm-lab7-n3-1  Stopping
 Container itsm-lab7-n2-1  Stopping
 Container itsm-lab7-n3-1  Stopped
 Container itsm-lab7-n2-1  Stopped
$ docker compose -f ring/compose.yml exec n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack 
UN 172.28.70.11 14.80 MiB 256    ?    d038ba37-1546-476d-a1d7-7435ff48d721 rack1
DN 172.28.70.12 14.77 MiB 256    ?    1e774c69-6b1f-4f86-9aa8-7c48665b2a82 rack1
DN 172.28.70.13 14.79 MiB 256    ?    3e232f3d-a44d-4d85-909f-dcd87e21b75a rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "CONSISTENCY ONE; SELECT event_id FROM gh.events_by_actor WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND bucket IN (0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31) AND created_at >= '2025-01-15 15:00:00+0000' AND created_at < '2025-01-15 15:00:02+0000';"
Consistency level set to ONE.

 event_id
-------------
 45588038818
 45588039013
 45588038824
 45588038153
 45588039114
 45588038155
 45588038539
 45588038220
 45588038284
 45588038670
 45588038096
 45588038448
 45588038097
 45588038325
 45588038902
 45588038776
 45588038808
 45588039128
 45588039065
 45588038682
 45588038655

(21 rows)
# time (UTC): 19:59:50
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "CONSISTENCY QUORUM; SELECT event_id FROM gh.events_by_actor WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND bucket IN (0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31) AND created_at >= '2025-01-15 15:00:00+0000' AND created_at < '2025-01-15 15:00:02+0000';"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: Unavailable('Error from server: code=1000 [Unavailable exception] message="Cannot achieve consistency level for cl QUORUM. Requires 2, alive 1" info={\'consistency\': \'QUORUM\', \'required_replicas\': 2, \'alive_replicas\': 1}')})
Consistency level set to QUORUM.
# time (UTC): 19:59:51
$ docker compose -f ring/compose.yml exec n1 cqlsh --request-timeout=90 -e "CREATE TABLE gh.cap_probe (pk int PRIMARY KEY);"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: <Error from server: code=0000 [Server error] message="group [35231050-f72f-11f1-b8b6-f4b506a9e1d5] raft operation [read_barrier] timed out, there is no raft quorum, total voters count 3, alive voters count 1, dead voters [1e774c69-6b1f-4f86-9aa8-7c48665b2a82,3e232f3d-a44d-4d85-909f-dcd87e21b75a]">})
# time (UTC): 20:00:53
$ docker compose -f ring/compose.yml start n2 n3
 Container itsm-lab7-n1-1  Waiting
 Container itsm-lab7-n1-1  Waiting
 Container itsm-lab7-n1-1  Healthy
 Container itsm-lab7-n3-1  Starting
 Container itsm-lab7-n1-1  Healthy
 Container itsm-lab7-n2-1  Starting
 Container itsm-lab7-n2-1  Started
 Container itsm-lab7-n3-1  Started
$ docker compose -f ring/compose.yml exec n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack 
UN 172.28.70.11 14.80 MiB 256    ?    d038ba37-1546-476d-a1d7-7435ff48d721 rack1
DN 172.28.70.12 14.77 MiB 256    ?    1e774c69-6b1f-4f86-9aa8-7c48665b2a82 rack1
DN 172.28.70.13 14.79 MiB 256    ?    3e232f3d-a44d-4d85-909f-dcd87e21b75a rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless
# about 30 s later, once both nodes had rejoined:
$ docker compose -f ring/compose.yml exec n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack 
UN 172.28.70.11 14.80 MiB 256    ?    d038ba37-1546-476d-a1d7-7435ff48d721 rack1
UN 172.28.70.12 23.24 MiB 256    ?    1e774c69-6b1f-4f86-9aa8-7c48665b2a82 rack1
UN 172.28.70.13 23.00 MiB 256    ?    3e232f3d-a44d-4d85-909f-dcd87e21b75a rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless
```

Why `ONE` served and `QUORUM` did not. The keyspace has RF 3, so each partition of `events_by_actor` has three
replicas, one on each node. `CONSISTENCY ONE` needs one replica to answer; n1 is alive and holds a replica of every
bucket, so the coordinator answered from its own data - 21 rows. `QUORUM` needs floor(3/2) + 1 = 2 replicas; the
coordinator's failure detector already marked n2 and n3 down (DN), so it knew before sending anything that only one
was alive and refused at once with `Requires 2, alive 1` - the timestamps show it took about a second, it did not
wait for a timeout. That is the data plane choosing per request: the same read, at a level the client picks, is
either available (ONE, possibly stale) or consistent-or-nothing (QUORUM).

Why the `CREATE TABLE` waited a minute. A schema change is not a data write with a consistency level: it goes
through Raft group 0, the control plane that serialises schema and topology changes. Before changing the schema the
node needs a read barrier - confirmation from a majority of group 0's three voters that it has the latest state. With
one voter alive out of three there is no majority, so the node waited for one to come back, and after its 60-second
Raft operation timeout (19:59:51 to 20:00:53) it answered `there is no raft quorum, total voters count 3, alive voters
count 1`. The table was not created. cqlsh's default 10 s would have printed only the client's `OperationTimedOut`,
which says nothing about the outcome; hence `--request-timeout=90`.

What it says about my ring: with one node of three, the data plane keeps serving reads (and writes) at ONE, while the
control plane is frozen - no schema change, no topology change, until a majority is back. The planes fail
differently: the data plane degrades per request and per consistency level, the control plane is all-or-nothing on a
majority. Recovery must therefore never depend on a control-plane action (creating a table, adding a node) while the
majority is gone - the same lesson as AWS's "rely on the data plane, not the control plane, during recovery". After
`start n2 n3` the two nodes came back on their fixed addresses and the ring showed three UN again.

## Stress

```
$ docker run --rm --network itsm-lab7_ring scylladb/cassandra-stress:3.21.1 write n=60000 cl=QUORUM -schema "replication(strategy=NetworkTopologyStrategy,replication_factor=3)" -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3
...
Warming up WRITE with 15000 iterations...
Running WRITE with 32 threads for 60000 iteration
...
Results:
Op rate                   :    1,940 op/s  [WRITE: 1,940 op/s]
Partition rate            :    1,940 pk/s  [WRITE: 1,940 pk/s]
Row rate                  :    1,940 row/s [WRITE: 1,940 row/s]
Latency mean              :    0.6 ms [WRITE: 0.6 ms]
Latency median            :    0.6 ms [WRITE: 0.6 ms]
Latency 95th percentile   :    0.8 ms [WRITE: 0.8 ms]
Latency 99th percentile   :    1.2 ms [WRITE: 1.2 ms]
Latency 99.9th percentile :    5.6 ms [WRITE: 5.6 ms]
Latency max               :   19.2 ms [WRITE: 19.2 ms]
```

Op rate 1,940 op/s against a fixed 2,000/s: 3 % below, within the 10 % band (the first second of the run ramps up).
The median and mean write took 0.6 ms, p95 0.8 ms, p99 1.2 ms - but p99.9 was 5.6 ms and the maximum 19.2 ms, sixteen
times the p99. Of 60,000 writes, the p99 says 600 took longer than 1.2 ms and the p99.9 says 60 took longer than 5.6
ms; the maximum is one single write. Those few waited for things that happen rarely and are not about the write
itself: a memtable flush or compaction on one replica competing for the node's single shard (`--smp 1`, and
`--overprovisioned` lets the reactor yield the CPU), the commitlog segment rollover, the WSL2/Docker Desktop VM
descheduling a container, and on this laptop three ScyllaDB nodes, the client JVM and Windows sharing the same cores.
At `cl=QUORUM` with RF 3 every write is sent to all three replicas and acknowledged when two have it, so a write is
as slow as the second-fastest replica: one stalled node is hidden, but two nodes stalling at once (both busy with
their own flush after the same burst) show up in the tail. The p99 describes the normal path; the maximum describes
the worst stall, and an SLO on latency has to say which one it is about.

What `-rate fixed=2000/s` changes: the tool schedules each operation at its intended start time (every 0.5 ms) and
measures latency from that intended moment, not from when a thread got around to sending it. Without it (the default
or `throttle=`), a stall of 19 ms would delay the ~38 writes queued behind it, but each of those would be timed only
from its actual send, so the tool would record one slow write and then fast ones - coordinated omission, which hides
exactly the tail this measurement is for. With `fixed=` the writes that waited behind the stall are counted as late,
which is what a user arriving at a constant rate experiences. And the defaults would have measured a different
system: RF 1 and `LOCAL_ONE`, one replica answering, instead of a quorum of three.

