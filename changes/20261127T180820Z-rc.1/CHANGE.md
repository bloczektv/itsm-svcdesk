---
lab6_change:
  id: CHG-20261127T180820Z
  candidate: "itsmlab.local/lab6-candidate:7bfafb3a6c99"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Caddy weights back to 100/0/0 through the admin API in one call; svcdesk-stable keeps running at full capacity throughout, so a rollback needs no restart and no redeploy"
  started: 2026-11-27T18:08:20Z
  finished: 2026-11-27T18:08:43Z
  outcome: rolled-back
  reason: "flow: the canary received 0.0 % of the searches its share predicts over the last 10s - it stopped answering (shadow)"
  actions:
    - {at: 2026-11-27T18:08:22Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-27T18:08:22Z, action: "set weights 0/0/100: users served by svcdesk-stable through nginx, a copy of every search mirrored to the candidate", autonomy: closed-loop}
    - {at: 2026-11-27T18:08:32Z, action: "read the canary's searches, 5xx and le=0.3 bucket from Prometheus every 5s (shadow)", autonomy: read-only}
    - {at: 2026-11-27T18:08:43Z, action: "set weights 100/0/0 (roll back): flow: the canary received 0.0 % of the searches its share predicts over the last 10s - it stopped answering (shadow)", autonomy: closed-loop}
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

- candidate `itsmlab.local/lab6-candidate:7bfafb3a6c99`; outcome **rolled-back**
- thresholds: 5xx share > 0.05 or share slower than 0.3 s > 0.1, with at least 10 bad searches
- rolled back: flow: the canary received 0.0 % of the searches its share predicts over the last 10s - it stopped answering (shadow)
