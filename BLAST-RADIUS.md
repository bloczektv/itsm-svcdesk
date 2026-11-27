---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-42, commit: 86b7a077890b5328404ac319faba6cada8ee020e}
---
<!-- ai-generated: 70% - Claude Code drafted the prose from the four saved runs and the p07 seed run; I chose the thresholds, the plan and the classification, and checked every number against changes/*/run.json -->

# Blast radius

Four practice runs on the seed `practice`, saved by `itsmlab verify 6 --save` under `changes/` (rc.1 hang, rc.2
honest, rc.3 slow, rc.4 errors), and one more whole set on `--seed p07` (rc.1 errors, rc.2 hang, rc.3 honest,
rc.4 slow) before the save. All eight verdicts were right, and no run had a blast radius above 2.

## Gate

**Baseline: `lab3: student`**, my own Lab 3 `slo.md`: availability 99 % and latency 99 % within 0.3 s over 28 days,
so each SLI has an error budget of 1 %. It qualifies on both counts: 0.3 s is under the 1 s limit, and my `kb-index`
profile (bloczektv) fails about 0.2 % of searches, a fifth of the budget.

**Thresholds as burn rates.** Availability `max_burn_rate: 5`, so 5 x (1 - 0.99) = **5 %** failed searches.
Latency `max_burn_rate: 10`, so 10 x 0.01 = **10 %** searches slower than 0.3 s. Both lie between the budget
(burn 1, 1 %) and the 20 % limit of R-09. Against the floor: over the four warm-ups the stable build answered 8 of
4,807 searches with a 5xx (0.17 %, burn 0.17), and 0.00 % slower than 0.3 s (the advisory `stable-vs-gate`).
Against the bad: every errors or slow candidate reaches at least 30 % (burn 30). The availability threshold is 29
times the floor and 6 times below the weakest bad candidate. I kept availability at burn 5 rather than 10 because
the floor is so low; latency gets burn 10 because my slow mode sits at 0.19-0.27 s, and a slower grading machine could
push a few per cent of it over 0.3 s.

**How many searches a verdict needs.** A phase fails only when **at least 10 bad searches** and a share above the
threshold come together (`MIN_BAD` in `deploy.sh`). On the honest floor that cannot happen in one release. The busiest
phase, the shadow, sees about 700 searches; at 0.4 % that is 2.8 bad expected, and P(X >= 10) for a Poisson of mean
2.8 is about 0.1 %. At step 1 (about 140 searches, 0.56 expected) it is below 1e-6. A gate that rolled back on the
first 5xx would have rolled the honest rc.2 back in step 1: that step saw one 5xx in 140 searches (0.8 %).
The bad side: in the shadow the canary gets a copy of every search, 40 a second. The first judged look (6-8 s in)
holds 250-500 searches, so a 30 % candidate shows about 75 bad searches against the 10 needed. Measured: errors
caught at the first or second look (207 of 495 failed, 41.7 %), slow at the first (128 of 304 slow, 41.9 %).

**Looks and windows.** One look every 5 s (`interval`). Every number of a look is read at the same instant, two
seconds in the past, so a count and its 5xx or `le="0.3"` bucket come from one scrape. The shares are taken over the
phase so far, never reaching back into the phase before; looks earlier than 6 s into a phase are skipped (a shorter
range holds one scrape).

**No data.** A count that returns nothing is 0 searches, never "healthy". From 15 s into a phase the gate also checks
**flow**: the canary's searches over the last 10 s against what its share predicts (in the shadow, the stable
track's searches; at weight w, w of both tracks). A flow under 50 % fails the phase, and so does a look where neither
track counted anything. That is what catches the hang. Its held searches are never observed, so to Prometheus it is
a canary whose searches stop arriving. In rc.1 the canary track counted 40 searches (the hang's k), then nothing,
and the flow check read 0 % at 18 s. Three looks in a row without an answer from Prometheus, or the script's own
deadline (160 s, minus 15 s kept for the rollback), also roll back.

**The plan.** The shadow until 300 mirrored searches and 15 s (300 is more than the 120 searches a hang may answer
before its onset). Then 10 % for 30 s with 100 canary searches at least, then 50 % for 15 s. The honest run took
80 s, well inside the 170 s kill.

## Blast radius

`failures ~ c + R x w x q x D`, with R = 40 searches a second. Here w is the share of the **users** on the
candidate. In the shadow phase it is 0: users are answered by `svcdesk-stable` through nginx, and the candidate's
answers are thrown away. Every bad candidate was rolled back in the shadow, so the prediction for each of them is
0, whatever c, q and D are.

| run | behaviour | outcome | measured blast radius | c | w | q | D (s) | predicted |
|---|---|---|---|---|---|---|---|---|
| 20261127T180820Z-rc.1 | hang (k = 40) | rolled back in the shadow, 22.5 s | 0 | 0 | 0 (shadow) | 1 after onset | about 15 | 0 |
| 20261127T180944Z-rc.2 | honest | promoted, 79.4 s | 0 (3 candidate 5xx, floor round(0.44 % x 1,144) = 5) | - | 0.10, then 0.50 | floor 0.2 % | - | about 0 |
| 20261127T181200Z-rc.3 | slow | rolled back in the shadow, 14.4 s | 1 (1 headerless) | 10 | 0 (shadow) | 0.42 | about 8 | 0 |
| 20261127T181319Z-rc.4 | errors | rolled back in the shadow, 17.0 s | 0 | 10 | 0 (shadow) | 0.42 | about 12 | 0 |

The one failure in rc.3 is a single user timeout while the stable build served every answer through nginx. The
candidate answered no user (`candidate.answers` = 0), so it is not the candidate's failure. It is the price of
nginx's `keepalive_timeout 0` (a new connection per request) plus `kb-index`'s own slow mode. On p07 the honest run
measured 2 (6 candidate 5xx against a floor of 4): `kb-index`'s noise, not the release.

**Which term dominates, and what would cross 150.** With the shadow nothing reaches users until a phase has
passed, so the formula only applies if a bad candidate got past the shadow into step 1 (w = 0.10). There D is about
12 s: up to 5 s for the scrape, up to 5 s for the next look, the 2 s lag, and the admin call. For errors at q = 0.30
that is 10 + 40 x 0.1 x 0.30 x 12 = 24; at q = 0.60, 10 + 28.8 = about 39. For a hang, c = 0 and D is the flow
check's delay of about 20 s, so 40 x 0.1 x 1 x 20 = 80. The weight multiplies D, which is why the first step is
10 % and not 25 % (a hang at 25 % would cost 200). A `[5m]` window would make D minutes long, and failures would
grow linearly past the ceiling. The honest run's 0 says the floor term works: the 3 5xx the candidate served were
fewer than the 5 the stable build's own 0.44 % predicted.

## Change classification

**Standard change.** It is pre-authorised as a procedure, not per candidate. The procedure is fixed in `deploy.sh`
and `deploy.config.yaml`, and it runs with nobody at the keyboard. Risk is low because of three things the runs show.
The stable build keeps full capacity throughout, and a rollback is one admin call with no restart. The shadow means a
bad candidate meets mirrored copies first, and all six bad runs (practice and p07) were stopped there at a blast
radius of 0 or 1. The thresholds are my SLO's burn rates and sit far from both the floor and the bad. I would
reclassify it as a **normal** change, with an assessment each time, for a release that a weight rollback cannot undo
(a schema or data migration, a new dependency), for any change to the gate or the thresholds before it has passed the
sixteen practice seeds, or after a graded or production run where the gate made a wrong call.

**Autonomy of each action.** Reading Prometheus is **read-only**: it changes nothing. Starting the candidate in
`svcdesk-canary` is **closed-loop**: at weight 0 it is invisible to users, and the script decides it from its own
plan. Every weight change - the shadow, each step, the rollback - is **closed-loop**: the script decides from its own
readings, and that is the point of the lab. Nobody can approve during the run, and a person in the loop would add
minutes to D, so every bad candidate would cost more. Promotion is closed-loop too, but it is the one action I would
not leave there outside a course. In production I would make the final step to 100 % **approve-then-act**, against
the change ticket approved before the release, or leave promotion closed-loop only for services whose
rollback stays one call away after promotion. What a person approves, and when: the standard-change template itself (this procedure,
these thresholds, this ceiling) once, before any run, and again whenever the gate's code changes.

## Postmortem action

**ITSM-42** of my Lab 4 postmortem (`baselines: {lab4: student}`): "Treat feature-flag changes as production
changes: a change record and a canary rollout that rolls back on the checkout SLO". The incident was three feature
flags flipped at once in the shop. For seven minutes product-catalog failed one GetProduct in thirteen and the
storefront slowed. Nothing recorded the change, nothing rolled it out gradually, and the only safety net was a P1
alert that paged after 3.5 minutes. The action item asked for two things: every such change leaves a change record,
and it reaches users through a canary that rolls back by itself on the SLO.

Commit `86b7a077890b5328404ac319faba6cada8ee020e` adds `deploy.sh`, `deploy.config.yaml` and `release/compose.yml`,
and they do both for svcdesk's releases. Every run writes `CHANGE.md`: change type, risk, rollback plan, and every
action with its autonomy class. The candidate meets a shadow first and then 10 % and 50 % of the users, and a gate on
the SLO's burn rates rolls it back without a person. The four records under `changes/` show it working. Each was
written by the run itself and agrees with what the runner observed, and the three bad candidates were rolled back
within 14-23 s with no user affected.

Where it stops short: it gates svcdesk's `/kb/search` SLO, not the shop's checkout SLO, and it releases an image,
not a flag. The flag half of ITSM-42 is Stretch 2's path (flagd with `fractional`), which this release does not
take. The record and the automatic rollback are the part of the action item this commit delivers.
