---
lab6_change:
  id: CHG-20261203T175856Z
  candidate: "itsmlab.local/lab6-candidate:7b1c2c6b33ac"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: flag
  change_type: standard
  risk: low
  rollback_plan: "weights back to 100/0 in one admin-API call (never through 0/0); svcdesk-stable 2.0.0 keeps running and serving throughout, the candidate container is left at weight 0"
  started: 2026-12-03T17:58:56Z
  finished: 2026-12-03T17:59:26Z
  outcome: rolled-back
  reason: "no data: the canary was observed answering 9 of 377 searches in the last 12 s, expected about 37.7 in flag step 1/2 (10 % on) - it stopped answering"
  actions:
    - {at: 2026-12-03T17:58:56Z, action: "read Caddy's weights before the change: 100 0 0", autonomy: read-only}
    - {at: 2026-12-03T17:58:58Z, action: "flag svcdesk-2-1 to 0 % before the candidate starts (dark; expires 2026-12-17T17:58:56Z)", autonomy: closed-loop}
    - {at: 2026-12-03T17:58:59Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-12-03T17:59:02Z, action: "read svcdesk_build_info of both tracks from Prometheus (stable 2.0.0, canary 2.1.0-rc.1)", autonomy: read-only}
    - {at: 2026-12-03T17:59:02Z, action: "set weights 0/100/0 with the flag at 0 % (the candidate in place, dark)", autonomy: closed-loop}
    - {at: 2026-12-03T17:59:02Z, action: "read the canary's starting counters from Prometheus for flag step 1/2 (10 % on)", autonomy: read-only}
    - {at: 2026-12-03T17:59:04Z, action: "flag svcdesk-2-1 to 10 % (flag step 1/2 (10 % on); expires 2026-12-17T17:58:56Z)", autonomy: closed-loop}
    - {at: 2026-12-03T17:59:26Z, action: "read the canary's SLIs from Prometheus (4 looks so far)", autonomy: read-only}
    - {at: 2026-12-03T17:59:26Z, action: "flag svcdesk-2-1 to 0 % (roll back, expires 2026-12-17T17:58:56Z): no data: the canary was observed answering 9 of 377 searches in the last 12 s, expected about 37.7 in flag step 1/2 (10 % on) - it stopped answering", autonomy: closed-loop}
---
# Change record

Release of `itsmlab.local/lab6-candidate:7b1c2c6b33ac` next to `ghcr.io/swasik/svcdesk-v2-seeded:2.0.0`, strategy flag. Canary runs: a shadow
phase first (nginx mirrors every user search to the candidate and throws its answers away, at least
150 mirrored searches), then weights 10 50 % for at least 45 20 s. Flag runs: the
candidate in place dark (flag off), then the flag 10 50 % for at least 45 20 s. Thresholds
10 % 5xx and 10 % slower than 0.15 s (burn rates 10 and 10 of my
Lab 3 SLO), deadline 165 s.

## Why this change type

A **standard** change: pre-authorised, because the procedure - not the candidate - is what was assessed. Every
run follows the same script and the same deploy.config.yaml, reviewed in git; the candidate is a course-built
image with the same interface and configuration as 2.0.0 (the config-only diff of release/compose.yml), so
nothing but the image reference changes. The risk is bounded before the run starts: at most 10 % of users meet
the candidate until it has passed 150 searches against my SLO thresholds, and the rollback is one admin-API call
to a stable build that never stops. The evidence is the four practice runs under changes/: three bad candidates
rolled back and the honest one promoted, each blast radius well under the ceiling of 150.

It would become a **normal** change - assessed and authorised each time - if the candidate changed anything the
gate cannot see: its configuration, the schema, kb-index, or a behaviour my two SLIs do not measure (wrong
search results answered fast with 200). An **emergency** change would use the same script, perhaps with a
shorter first step, rather than bypass it: the regular process is fast enough (about 80 s to promote).

## Risk and what bounds it

What users can meet: the candidate's errors, its slow answers, or searches it never answers (a hang). In a
canary run the shadow meets them first, with w = 0 for users: a bad candidate is normally rolled back there
with no user failure at all. If the shadow missed it, the bound is failures ~ c + R x w x q x D with R = 40/s
and w = 0.10 at the first step (the same in a flag run at 10 %): an errors or slow
candidate is caught after c = 5 bad searches and about D = 10-15 s of reaction (scrape, look, admin call),
at most 5 + 40 x 0.1 x 0.6 x 15 = 41 failures; a hang is seen only as the canary's searches stopping
(the no-data check over 10 s), at most about 40 x 0.1 x 1 x 20 = 80. Empty data never passes a step,
and the deadline rolls back whatever has not passed. Unbounded: what the SLIs cannot see - a wrong answer
with status 200 inside the threshold.

## Flag switches (ITSM-44)

Every switch of the production flag in this run, under this change record; the flag expires on
2026-12-17T17:58:56Z and must be removed from flagd and the code by then.

- 2026-12-03T17:58:56Z svcdesk-2-1 -> 0 % on (change CHG-20261203T175856Z, flag expires 2026-12-17T17:58:56Z)
- 2026-12-03T17:59:02Z svcdesk-2-1 -> 10 % on (change CHG-20261203T175856Z, flag expires 2026-12-17T17:58:56Z)
- 2026-12-03T17:59:26Z svcdesk-2-1 -> 0 % on (change CHG-20261203T175856Z, flag expires 2026-12-17T17:58:56Z)
