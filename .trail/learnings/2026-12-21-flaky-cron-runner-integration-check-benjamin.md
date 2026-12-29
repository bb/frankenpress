---
title: Flaky cron runner integration check
author: Benjamin
date: 2026-12-21
branch: bb/base-digests-20261221
cost: { minutes: 1, tokens: 3996 }
id: l-3ca76b79
scope: repo
status: active
src: agent
touches:
  - tests/integration.sh
  - frankenpress-cron.php
---

The intermittent 'cron runner runs due plugin events' failure (PR #68, #73) was a WP-Cron lost-update race, not a runner bug: on a fresh site the runner's first pass runs ~6 due core events, and each reschedule/unschedule writes back the whole 'cron' option from the copy loaded at process boot (alloptions cache), dropping an event the test scheduled meanwhile. Logs showed the core events ran and fp_cron_test never did. Fix: the test schedules under the runner's own GET_LOCK (frankenpress-cron.php) and clears the alloptions cache after taking it. The same race exists in production for any event scheduled during a cron pass; it's upstream WordPress behaviour, not something the image adds.
