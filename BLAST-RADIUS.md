---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-44, commit: f4468c0d0d7103e1f4635c21d4456c604625b58a}
---
<!-- ai-generated: 70% - Claude Code (Opus 5.5) drafted the arithmetic and the prose from deploy.config.yaml, slo.md and the practice runs; the author reviewed and chose the position -->

# Blast radius

## Gate

**Baseline: `lab3: student`** - the `slo.md` of my accepted Lab 3 submission (lab3/v1): window 30d, availability
99 % (budget 1 %), latency 99 % within 0.15 s (budget 1 %). It qualifies: the threshold is far below 1 s, and the
objectives were chosen in Lab 3 precisely so that my `kb-index` profile's floor (0.29-0.38 % 5xx, a burn of about
0.3-0.4) uses only a third of the budget.

**Thresholds as burn rates.** Both SLIs at `max_burn_rate: 10`: a step fails when the canary's 5xx share exceeds
10 x (1 - 0.99) = **10 %**, or its share slower than 0.15 s exceeds 10 x (1 - 0.99) = **10 %**. R-09 holds (10 >= 1,
10 % <= 20 %). Against the floor: 10 % is 26-34 times the honest 5xx share and, on latency, my profile answered no
search above 0.15 s in 4,800 measured (the slow mode ends at about 121 ms), so the honest latency share is about 0.
Against the bad: every errors or slow candidate reaches at least 30 %, three times the threshold. A burn of 1 (1 %)
would sit only 2.6x above the 5xx floor and invite false rollbacks; a burn of 20 (20 %) would leave a 30 % candidate
too close to the line at small counts. 10 is the middle on a log scale.

**How many searches.** In a canary run the shadow comes first: the
canary track sees every search mirrored, 40/s, and `shadow.min_requests: 150` is met in ~4 s (the phase lasts at
least 15 s so a slow candidate's late observations arrive). At weight 10 the canary sees 10 % of 40 = 4 searches/s, about 180 in the 45 s first step;
`min_requests: 150` is reached after ~38 s plus one scrape. At weight 50, 20/s, about 400 in 20 s. A step fails only
with **at least 5 bad searches and** a share above 10 % (the `MIN_BAD` guard in `deploy.sh`). For the honest canary
at a 0.4 % floor, 5 failures in the first 20-50 searches is a binomial tail of about 1e-6 per look, so the gate can
look every 5 s (every 20 searches at weight 10) without paying for it in false rollbacks; a gate failing on the
first 5xx would roll the honest candidate back in a third to a half of first steps (RELEASE-SPEC.md section 8). A
30 % candidate gives 5 bad of 20 searches with probability ~76 % at the first look and ~99.7 % by the second.

**No data.** The windows are the step itself: raw counters read at one instant a second in the past, minus their
values when the step began (no `[5m]`, no extrapolation; the 5xx and `le` sums say `or vector(0)`, so "no errors"
reads 0, not empty). Empty data never passes: a step passes only on 150 *counted* searches, more than the 120 a hang
ever answers. And a canary whose searches stop arriving is a failure, not a quiet success: every look compares the
canary's observed searches over the last 10 s with the whole service's; below a quarter of what its weight predicts
(fewer than 10 of ~400 at weight 10, against ~40 expected) while the service saw at least 100, the gate rolls back
"no data". That is the hang's only signature - its held searches are never observed - and it cannot fire on an
honest canary, whose share is set by Caddy's weighted round robin, not by chance.

## Blast radius

`failures ~ c + R x w x q x D`, R = 40/s. c = 5 for errors and slow (the `MIN_BAD` guard), 0 for the hang (nothing
countable fails). D = scrape (<= 5 s) + next look (<= 5 s) + admin call (~1 s), about 10 s; +d (1.2-2 s) for slow,
since a slow search is observed only when it completes; for the hang, the 10 s no-data window plus the lags, about
20 s after onset. **In a canary run the first phase is the shadow** (Stretch 1): nginx mirrors every user search to
the candidate and discards its answers, so w = 0 for users and every term is multiplied by zero - the gate sees
40 canary searches a second (more than any weighted step) while no user meets the candidate.

Measured: `./itsmlab.sh verify 6 --save`, seed `practice`, 3 December 2026 (`changes/20261203T17*`, `T18*`).

| run | behaviour | outcome | measured blast radius | c | w | q | D (s) | predicted |
|---|---|---|---|---|---|---|---|---|
| rc.1 | hang | rolled back in the shadow after 25 s | **0** | 0 | 0 (shadow) | 1 after onset | ~20 | 0 |
| rc.2 | honest | promoted after 91 s | **4** (1 timeout + 7 candidate 5xx - floor 3) | - | 0, 0.10, 0.50 | floor 0.3 % | - | about 0-3 |
| rc.3 | slow | rolled back in the shadow after 17 s (64 of 161 slow, 40 %) | **0** | 5 | 0 (shadow) | 0.4 | ~12 | 0 |
| rc.4 | errors | rolled back in the shadow after 18 s (79 of 181 5xx, 44 %) | **0** | 5 | 0 (shadow) | 0.44 | ~10 | 0 |
| rc.1 flag | hang | rolled back at 10 % on after 30 s | **40** (40 headerless) | 0 | 0.10 | 1 after onset | ~10 | 40 x 0.1 x 1 x 10 = 40 |
| rc.2 flag | honest | promoted after 79 s | **2** (9 5xx - floor 7 of 3,431) | - | 0.10, 0.50 | floor 0.3 % | - | about 0-3 |

An earlier verify of the same gate without the shadow (weights only, first step 10 %) measured hang 80, slow 22,
errors 21, honest 3 - on the formula: hang 40 x 0.1 x 1 x 20 = 80, slow 5 + 40 x 0.1 x 0.5 x 8.5 = 22, errors
5 + 40 x 0.1 x 0.35 x 11 = 20. The shadow turned those three into 0: the errors and slow candidates crossed their
thresholds at the second or third look (5xx 44 %, slow 40 %, both four times the threshold), and the hang stopped
answering within 3 s of the mirror starting (its counter counts mirrored searches too) and was rolled back by the
no-data check once a full 10 s window showed 0 of ~600 observed searches on the canary track.

The flag run's hang (40) is the w x D term alone: the flag at 10 % gives the candidate 4 searches a second, k of
them answered, then every flag-on search held until the no-data check fired; c = 0. It is half the weights-only
hang because the onset fell later in the step, so the 10 s window filled sooner after it. What would push a run
over 150: a first step or first flag percentage of 20 % or more (twice w), or a longer no-data window (a 60 s window
measured 185-214 in the course's reference). The honest runs' 2-4 are `kb-index`'s floor less the stable build's
predicted share - sampling noise of 0.3 %, plus one timeout - not the release.

## Change classification

The records declare **standard, risk low**. The position: an unattended release with this gate deserves
pre-authorisation, because what is authorised is the procedure, and the procedure bounds the risk before any run.
Between stable and candidate only the image reference and the weights differ (the config-only diff); at most 10 %
of users meet a candidate until 150 of its searches meet my SLO thresholds; the rollback is one admin call to a
stable build that never stops; and the practice runs show both directions working - three rollbacks, one
promotion, each blast radius far below 150. DORA's change-approval research points the same way: an external
approval per release adds delay, not safety; peer review of the script and its config in git is the approval.

Autonomy ladder, per action:
- **reading Caddy's weights, the build versions and the canary's SLIs from Prometheus - read-only**: they change
  nothing.
- **starting the candidate in `svcdesk-canary` - closed-loop**: harmless at weight 0, no user reaches it.
- **setting a canary weight (10, 50) - closed-loop**: bounded by the plan in git; the gate decides when.
- **rolling back - closed-loop**: the safe direction must never wait for a person; at 4 failing searches/s a human
  in the loop costs more than any false rollback.
- **promoting - closed-loop**, and here a real organisation could reasonably pick **approve-then-act** with an
  approval given before the run (a change ticket naming the candidate): promotion is the irreversible-looking
  direction. I keep it closed-loop because the gate's evidence (580 searches across two steps) is more than a
  person would read, and nobody can approve during a run anyway.

What would change my position: a rollback that did not take, a blast radius near 150 in practice, or a candidate
that changes configuration or schema rather than code - that release would be a normal change, with a person
approving the plan before the run.

## Postmortem action

**ITSM-44**, from my Lab 4 postmortem: *"Require a change record and an expiry for every production feature flag
switch, and post flag changes to the incident channel automatically."* The postmortem's root cause was in part that "feature flags can be switched in production with no record and no
alert on their effects": three flags (`paymentFailure`, `loadGeneratorFloodHomepage`, `recommendationCacheFailure`)
switched on at the onset, and the flood and the recommendation cache path went unseen during the incident - the
same pattern, in miniature, as the repurposed flag in the Knight Capital case.

Commit `f4468c0` implements it in the release process. In a flag run every switch of `svcdesk-2-1` goes through one
function, `flag_to`, and there is no other path to flagd in `deploy.sh`: each switch (dark at 0 %, every ramp step,
promotion at 100 %, rollback to 0 %) is (1) an action in this run's `CHANGE.md` under the run's change id, (2) stamped
with an expiry - `lab6_deploy.flag.expiry`, 14 days, after which the flag must be removed from flagd and the code -
and listed again in the record's `## Flag switches (ITSM-44)` section, and (3) posted to the incident channel:
logged with the `[incident-channel]` prefix in `run.log`, and sent to `INCIDENT_CHANNEL_WEBHOOK` (a Slack-style
incoming webhook) when one is set, without ever blocking or failing the release. The two flag runs saved under
`changes/` show it: every switch appears in the record with the same expiry, and in `run.log` as a channel post.

Where it stops short: the grader's sandbox has no network, so there the post is only the log line; the expiry is
recorded, not enforced - nothing yet fails a later release while an expired flag still exists in flagd; and a person
who edits flagd by hand bypasses all of it. Enforcing the expiry (a check in `deploy.sh` that refuses to start while
an expired flag is still configured) is the next step.

