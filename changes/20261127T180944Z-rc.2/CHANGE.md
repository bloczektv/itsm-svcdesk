---
lab6_change:
  id: CHG-20261127T180944Z
  candidate: "itsmlab.local/lab6-candidate:d903583cc7c1"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Caddy weights back to 100/0/0 through the admin API in one call; svcdesk-stable keeps running at full capacity throughout, so a rollback needs no restart and no redeploy"
  started: 2026-11-27T18:09:44Z
  finished: 2026-11-27T18:11:03Z
  outcome: promoted
  reason: "every phase passed - shadow passed: 709 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %;step 1 at 10 % passed: 140 canary searches, 5xx 0.8 %, slow 0.0 %, flow 100.5 %;step 2 at 50 % passed: 360 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %"
  actions:
    - {at: 2026-11-27T18:09:46Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-27T18:09:46Z, action: "set weights 0/0/100: users served by svcdesk-stable through nginx, a copy of every search mirrored to the candidate", autonomy: closed-loop}
    - {at: 2026-11-27T18:09:56Z, action: "read the canary's searches, 5xx and le=0.3 bucket from Prometheus every 5s (shadow)", autonomy: read-only}
    - {at: 2026-11-27T18:10:06Z, action: "pass the shadow: shadow passed: 709 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %", autonomy: closed-loop}
    - {at: 2026-11-27T18:10:06Z, action: "set weights 90/10/0 (step 1 of 2)", autonomy: closed-loop}
    - {at: 2026-11-27T18:10:17Z, action: "read the canary's searches, 5xx and le=0.3 bucket from Prometheus every 5s (step 1 at 10 %)", autonomy: read-only}
    - {at: 2026-11-27T18:10:43Z, action: "pass step 1: step 1 at 10 % passed: 140 canary searches, 5xx 0.8 %, slow 0.0 %, flow 100.5 %", autonomy: closed-loop}
    - {at: 2026-11-27T18:10:43Z, action: "set weights 50/50/0 (step 2 of 2)", autonomy: closed-loop}
    - {at: 2026-11-27T18:10:53Z, action: "read the canary's searches, 5xx and le=0.3 bucket from Prometheus every 5s (step 2 at 50 %)", autonomy: read-only}
    - {at: 2026-11-27T18:11:03Z, action: "pass step 2: step 2 at 50 % passed: 360 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %", autonomy: closed-loop}
    - {at: 2026-11-27T18:11:03Z, action: "set weights 0/100/0 (promote): the candidate serves every request", autonomy: closed-loop}
---
# Change record

## Why this change type

A standard change. The procedure is the same every time and runs with nobody at the keyboard: the candidate is put
into `svcdesk-canary` at weight 0, it first gets only a mirrored copy of the live searches (the shadow, whose answers
nobody sees), then 10 % and 50 % of the users, and every step is judged against my Lab 3 SLO turned into burn-rate
thresholds (5 % failed searches, 10 % searches slower than 0.3 s) by the gate in `deploy.sh`. The pre-authorisation
is for this procedure, not for a particular candidate: it is low risk because the stable build keeps running at full
capacity during the whole change and a rollback is one admin call, and it is well understood because the four
practice runs under `changes/` (and the sixteen practice seeds) rolled back every bad candidate while the honest one
was promoted. It stops being standard - and becomes a normal change, assessed and authorised each time - as soon as
anything outside this procedure changes: a new dependency or a schema change that a rollback of the weights does not
undo, a plan with a first step above 20 %, thresholds above the ones in `deploy.config.yaml`, or a gate change that
has not yet been through the practice runs. An emergency change (a fix that must go out now) would skip the shadow
and the dwell times; I would then give up the evidence the gate collects, and a person would watch the release.

## Risk and what bounds it

What can reach users: the candidate's own failures while it holds user traffic. The shadow phase shows the candidate
only mirrored copies, so a candidate that fails at 30 % or more, answers 1.2 s late, or stops answering is normally
caught before any user reaches it, at a blast radius of 0. If the shadow missed it, the first user step is 10 %:
with `failures ~ c + R x w x q x D`, R = 40/s, w = 0.10, q at most 1 (a hang), c = 10 and D about 15 s, that is about
10 + 40 x 0.1 x 1 x 15 = 70 failed searches at most, under the ceiling of 150. What stops it: a step fails at 10 bad
searches with a share above the threshold; no data, or a canary that receives less than half of the searches its
weight predicts, is a failure, never a pass; the script's own deadline (`timeout`) rolls back. What the gate cannot
see: a defect that does not show in a search's status or latency (a wrong answer with 200), and anything that only
appears after more traffic than one release sends.

## This run

- candidate `itsmlab.local/lab6-candidate:d903583cc7c1`; outcome **promoted**
- thresholds: 5xx share > 0.05 or share slower than 0.3 s > 0.1, with at least 10 bad searches
- shadow passed: 709 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %
- step 1 at 10 % passed: 140 canary searches, 5xx 0.8 %, slow 0.0 %, flow 100.5 %
- step 2 at 50 % passed: 360 canary searches, 5xx 0.0 %, slow 0.0 %, flow 100.0 %
