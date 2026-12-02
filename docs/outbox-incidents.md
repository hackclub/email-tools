# Loops Outbox Historical Incidents

This document records two historical anomalies in `loops_outbox_envelopes` that predate the current outbox completeness, retry-state, and crash-safe audit architecture. They are documented here so operational checks and audit reconciliations do not misclassify these closed legacy rows as active regressions.

---

## 1. Legacy Blanked `{}` Outbox Envelopes (Oct 31 – Nov 9, 2026)

### Summary
- **Affected rows:** 27 retained `loops_outbox_envelopes` rows created between 2026-10-31 and 2026-11-09 (an earlier 2026-11-06 check observed 355 blanked rows across 2026-10-07 to 2026-11-02).
- **Symptom:** Both `payload` and `provenance` are empty JSON objects (`{}`), and the associated contacts have no matching `loops_contact_change_audits`, `loops_field_baselines`, or `loops_list_subscriptions` rows.

### Analysis
- `LoopsOutboxEnvelope` validates `presence: true` on both `payload` and `provenance`, and no application code path or database trigger blanks those columns.
- Because the affected contacts have no corresponding audits, baselines, or subscriptions anywhere in the database, the pattern is consistent with an out-of-band data scrub / deletion rather than a dispatcher bug. The exact external process that performed the blanking was not confirmed.
- Normal traffic in the same retention window showed zero missing audits for non-blank envelopes.

### Disposition & Prevention
- **Disposition:** Closed legacy anomaly. No backfill is possible because the original payloads were erased. `PruneLoopsOutboxWorker` deletes envelopes older than 30 days whose status is `sent`, `ignored_noop`, `failed`, or `partially_sent` (leaving `queued` and `sending` rows untouched), so blanked rows in terminal statuses are pruned once past the 30-day retention window.
- **Prevention:**
  - Every contact write path (including profile updates, subscriptions, and `MassUnsubscribeJob`) now routes exclusively through `LoopsOutboxEnvelope` and `LoopsDispatchWorker`.
  - `LoopsOutboxEnvelope` now transitions through a `sending` state with a pre-send `sending_context` snapshot before calling Loops, and `LoopsDispatchWorker#recover_stale_sending_envelopes!` reconciles stale `sending` envelopes against live Loops state so crashes or post-confirm DB errors cannot lose audits.

---

## 2. Legacy Transient Failures Left in `failed` Status (7 Envelopes)

### Summary
- **Affected rows:** 7 retained `loops_outbox_envelopes` rows that failed with transient transport or provider errors (timeouts, connection resets, or 5xx responses) prior to the retry-state rollout and remained in `status = 'failed'` without being retried.

### Root Cause
- Before durable retry state was added (`AddRetryStateToLoopsOutboxEnvelopes`, `LoopsFailureClassifier`, and `LoopsOutboxEnvelope#record_failure!`), `LoopsDispatchWorker` immediately persisted `status = 'failed'` on any non-429 error.
- Because dispatch selection queried only `status = 'queued'`, subsequent worker runs never re-selected those `failed` envelopes, leaving transient failures permanently unretried.

### Disposition & Prevention
- **Disposition:** Intentionally left in `failed` status rather than replayed retroactively. Replaying weeks-old payloads risks overwriting newer contact state in Loops, while ongoing syncs and `LoopsBaselineReconcilerWorker` converge current state. These 7 legacy rows age out naturally under `PruneLoopsOutboxWorker` (30-day retention).
- **Prevention:**
  - `LoopsFailureClassifier` classifies errors into transient (timeouts, network/transport errors, HTTP 429 and 5xx) vs. permanent (4xx validation/blocked-email errors).
  - Transient failures remain `status = 'queued'` with incremented `attempt_count` and exponential backoff in `next_attempt_at` (30s to 30m, up to `LoopsOutboxEnvelope::MAX_ATTEMPTS = 6`).
  - Only permanent errors or exhausted transient errors (`error["exhausted"] = true`) transition to terminal `status = 'failed'`.
