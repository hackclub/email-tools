# Sync your Airtable bases to Loops!

- Automatically create and sync fields from Airtable to contact properties in Loops
- Automatically add people from Airtable to lists on Loops without re-subscribing them if they've already unsubscribed

## Tutorial

Supported fields: 

- Fields (your table in Airtable must have a field called "Email" with the person's email):
  - `Loops - highwaySignedUpAt` will upsert the Airtable value for the row into Loops (if the Airtable field is null, it will not overwrite the Loops value)
  - `Loops - Override - highwaySignedUpAt` will copy the Airtable value for the row into Loops, overwriting any existing value in Loops
  - `Loops - Special - setFullName` - Uses AI to break a full name (including preferred name) into parts for Loops. This is a good way to get high quality names in Loops.
  - `Loops - Special - setFullAddress` - Uses AI to break a given full address into individual parts. This does not geocode. It just breaks into parts.
  - `Loops List - {Note}` - Set value to a comma separated list of mailing list IDs to add the email to. This will not re-subscribe users who have previously unsubscribed from a list.
    - Ex. Field name: `Loops List - 3 Cool Things`. Value: `cm96o4ubl02b30i1n6l1jctbb`
   
# How to add properties to Loops contacts

First, identify which properties you want to set in Loops. You should always do `programSignUpAt` at a minimum.

It is better to create timestamped properties than boolean properties.

- Create `highwaySignUpAt -> timestamp` instead of `highwaySignUp -> true/false`
- Create `hackatimeFirstHeartbeatReceivedAt -> timestamp` instead of `hackatimeReceivedHeartbeat -> true/false`.

1. Create a field in your Airtable called `Loops - {eventName}` (must be lowerCamelCase, ex. `Loops - highwaySignedUpAt`). If you are running a YSWS, the event **MUST** be prefixed with your YSWS's name (the lowerCamelCase name of your program in the "YSWS Programs" table of the Unified YSWS Projects DB). Examples: `Athena Award -> athenaAward`, `Hackcraft Mod Edition -> hackcraftModEdition`, `Milkyway -> milkyway`.

<img width="598" height="60" alt="Screenshot 2025-11-05 at 8 15 00 PM" src="https://github.com/user-attachments/assets/263d0994-a573-4916-9243-a7dd187c1b3f" />

2. Verify that you table has a column called "Email" (case insenstiive)

3. When you set a value to `Loops - toyboxSignUpAt`, it will automatically be picked up and synced to Loops. In most cases, it should happen in under 5 minutes.

4. Recommendation: I recommend using `Created time` field types for fields like `Loops - toyboxSignUpAt`. If you have a field like `Project Name`, I recommend using Formula fields to sync that value to a field called `Loops - toyboxProjectName` (instead of writing directly into the field).

![toyboxsubmittedat](https://github.com/user-attachments/assets/7179fe59-7208-469a-8843-20838af491f7)

![formulaexample](https://github.com/user-attachments/assets/963d5f2a-6505-4a0a-8eb7-b3f06f207fb3)

Currently supported:

- Select specific Airtable bases to sync

## Self-service subscriptions

`/subscriptions` lets anyone verify an email with a one-time code, then subscribe it (creating the Loops contact if it's new), resubscribe after a past unsubscribe, unsubscribe, or choose which public mailing lists they're on. Changes don't call Loops from the web request. Each save is queued as a `loops_outbox_envelopes` row (`provenance.sync_source_type = "self_service"`, with who asked, from where, and the state they saw) and sent by `LoopsDispatchWorker`, the same per-email-locked, rate-limited pipeline the Airtable sync uses. After Loops confirms, the dispatcher writes one `loops_contact_change_audits` row per changed field (`is_self_service = true`, linked to the envelope and Loops request id) and updates baselines. Failed sends are marked `failed` with the error and write no audit. List opt-outs are recorded in `loops_list_subscriptions` so the Airtable sync never re-adds them; an explicit rejoin on this page bypasses that check. The page shows pending changes immediately and a "Recent changes" log (pending, failed and completed changes, from this page or from syncs); admins see the same audit rows, tagged self-service, on `/emails/:email`.

## Config

```
# required - airtable token with access to whatever bases you want it to poll
AIRTABLE_PERSONAL_ACCESS_TOKEN=
# required - for updating loops contacts
LOOPS_API_KEY=
# required - for splitting addresses and full names into individual parts, and for alt unsubscribe contact merging
OPENAI_API_KEY=
# optional - OpenAI model / reasoning effort for name+address splitting (default: gpt-6-luna / low)
LLM_MODEL=
LLM_REASONING_EFFORT=
# optional - OpenAI model / reasoning effort for alt unsubscribe contact merging (default: gpt-6.1-terra / high)
LLM_MERGE_MODEL=
LLM_MERGE_REASONING_EFFORT=
# optional - ID of the mailing list to automatically add all new contacts to, ex. "Announcements"
DEFAULT_LOOPS_LIST_ID=
# optional - URL of a readonly user to the prod database for easier debugging
PROD_READONLY_DATABASE_URL=
# URL for the read-only warehouse database containing the base_loops.audience table
WAREHOUSE_LOOPS_AUDIENCE_READONLY_URL=
# required - Transactional email ID for sending alt unsubscribe results
LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID=
# required - Transactional email ID for sending OTP codes
LOOPS_OTP_TRANSACTIONAL_ID=
# optional - Loops requests per second Email Tools may send, a whole number from 1 to 10 (default: 10).
# Set the same value on the web app and every Sidekiq worker. See "Loops rate limit" below.
LOOPS_RATE_LIMIT_PER_SECOND=

# alerting (see "Alerts" below) - set on the web app and every Sidekiq worker.
# who gets alert emails, comma-separated
ALERT_EMAIL_TO=
# Email Tools' own Loops transactional email for alerts; `bin/rails alerts:create_loops_template` makes it (see "Alerts" below)
LOOPS_ALERT_TRANSACTIONAL_ID=
# optional - CC address for alert emails (fills the template's optional `cc` variable)
ALERT_EMAIL_CC=
# optional - hours between reminders while an alert keeps firing (default: 12)
ALERT_REMIND_AFTER_HOURS=
# optional - set to 0 to turn off the web-process watchdog
ALERT_WATCHDOG=
# optional - status page link in alert emails (default: https://email-tools.hackclub.com/internal-dashboard)
ALERT_DASHBOARD_URL=

# must be set on 1 of the sidekiq workers. this will cause that worker to queue cron jobs
SIDEKIQ_SCHEDULER=1
```

## Alerts

`SystemAlertWorker` runs every minute (Sidekiq `scheduler` queue). It reads the same snapshot as the status page (`/internal-dashboard`) and emails `ALERT_EMAIL_TO` through a Loops transactional email when any of these fire:

| Alert | Fires when |
| --- | --- |
| `verdict` | the status page verdict is not `ok` (`degraded` is a warning; `down` or `unknown` is critical) |
| `queue_age` | the oldest queued Sidekiq job waits over 5 min, or the oldest Loops write over 15 min |
| `write_failures` | Loops write failures pass the status page thresholds, or 25+ permanent failures in an hour |
| `dispatcher_heartbeat` | `LoopsDispatchWorker` (every 10 s) has not run for 5 min |
| `dead_jobs` | any Sidekiq job dies (each one is reported once; jobs already dead when alerting first ran are not) |
| `stale_sources` | any sync source has not polled successfully for 10 min |
| `retries` | 25+ jobs are waiting to retry after an error |
| `watchdog` | sent from the web process when the alert check itself has not run for 10 min, or Redis is unreachable |

To avoid floods, each alert emails when it starts, when it gets worse, every `ALERT_REMIND_AFTER_HOURS` while it keeps firing, and once when it has stayed clear for 10 minutes. Alerts due at the same time share one email, and at most 6 emails go out per hour. Emails hold only aggregate counts, never email addresses, job arguments or error messages.

Alerts go out through Email Tools' own Loops transactional email, `Email Tools alert`. It sends like the OTP and alt-unsubscribe results emails: from "Hack Club" `team@hackclub.com`, reply-to `noreply@hackclub.com`. Don't reuse another team's template (such as the shared "generic empty mailer", which sends as a person).

Create it with the Loops API, using the app's `LOOPS_API_KEY`:

```bash
DRY_RUN=1 bin/rails alerts:create_loops_template   # read-only: shows what it would create
bin/rails alerts:create_loops_template             # creates, configures and publishes it
```

The task copies the group, sender, reply-to, language, format and theme from the OTP template (`LOOPS_OTP_TRANSACTIONAL_ID`). It sets the subject to `{data.subject}`, the body to `{data.body}` and CC to an optional `{data.cc}`, then prints `LOOPS_ALERT_TRANSACTIONAL_ID=...`. It is safe to run again: it returns a published `Email Tools alert` unchanged, finishes an unpublished one, and stops if it finds more than one. Put the printed ID in `LOOPS_ALERT_TRANSACTIONAL_ID` on the web app and every Sidekiq worker, then check with `bin/rails alerts:test_fire ALERTS=verdict`.

The status page shows whether alert email is configured, the last check, the last alert sent and what is firing now.

Check delivery with `bin/rails alerts:test_fire` (one clearly marked TEST email per alert class; `ALERTS=verdict,dead_jobs` picks some). `bin/rails alerts:check` runs one real check and prints what is firing.

## Loops rate limit

Loops allows **10 requests per second per team**, not per API key ([Loops API docs](https://loops.so/docs/api-reference/intro)). Above that it answers HTTP 429. Every Hack Club app that holds a key for the Hack Club Loops team draws on the same 10 req/s, so other apps' traffic can cause 429s here even when Email Tools stays under its own limit.

### How Email Tools limits itself

- Every Loops call goes through one Redis rolling-window limiter (`rate:loops:global`), shared by the web app and all Sidekiq workers.
- `LOOPS_RATE_LIMIT_PER_SECOND` sets that limiter. The default is 10 (all of Loops' team limit). It must be a whole number from 1 to 10; any other value stops the app at boot.
- Every process must use the same value, because the limiter compares against its own process's setting. The value is read at boot, so a change takes effect on the next deploy or restart.
- `LoopsDispatchWorker` runs at most `min(10, LOOPS_RATE_LIMIT_PER_SECOND)` jobs at once.
- On a 429, Email Tools retries with exponential backoff (up to 5 retries) and logs the attempt. The status page and `/internal-dashboard.json` count 429s for the last hour and last 24 hours (`loops_rate_limited`).

### Shared budget

The team's 10 req/s is split like this:

| Client | Budget |
| --- | --- |
| Email Tools (bulk Airtable sync, self-service subscriptions, OTP emails) | `LOOPS_RATE_LIMIT_PER_SECOND` |
| Every other client below, combined | 10 − `LOOPS_RATE_LIMIT_PER_SECOND` |

The other clients don't coordinate with this limiter. Most of them send transactional email (login codes, notifications) in short bursts, so leave them headroom: set `LOOPS_RATE_LIMIT_PER_SECOND` below 10 in production. If 429s keep showing up on the status page, lower it again. A higher team limit is available from Loops support.

### Clients that share the Hack Club Loops team

Inventory taken on 2026-12-02 from the running deployments' environment variable **names** (values were never read into the inventory) on Hack Club's Coolify servers and Orchard. "Verified" means Loops' key-check endpoint (`GET /api/v1/api-key`) reported the key as the Hack Club team's. Each app uses its own key, but every key that was checked belongs to the same team, so all of them share one budget.

| App (repo) | Loops env vars | Team |
| --- | --- | --- |
| Email Tools ([hackclub/email-tools](https://github.com/hackclub/email-tools)), web + 2 Sidekiq workers | `LOOPS_API_KEY`, `LOOPS_OTP_TRANSACTIONAL_ID`, `LOOPS_ALT_UNSUBSCRIBE_RESULTS_TRANSACTIONAL_ID`, `DEFAULT_LOOPS_LIST_ID`, `LOOPS_RATE_LIMIT_PER_SECOND` | Verified |
| Data warehouse, Dagster `orpheus_engine` ([hackclub/data-warehouse](https://github.com/hackclub/data-warehouse)) | `LOOPS_API_KEY` | Verified |
| Revoker ([hackclub/revoker](https://github.com/hackclub/revoker)) | `LOOPS_API_KEY`, `LOOPS_REVOKED_TRANSACTIONAL_ID`, `LOOPS_ACTION_NEEDED_TRANSACTIONAL_ID` | Verified |
| The Carnival ([hackclub/the-carnival](https://github.com/hackclub/the-carnival)) | `LOOPS_API_KEY` | Verified |
| Blueprint ([hackclub/blueprint](https://github.com/hackclub/blueprint)), web + worker | `LOOPS_API_KEY` | Verified |
| Shipwrecked ([hackclub/shipwrecked](https://github.com/hackclub/shipwrecked)), app + staging pipeline | `LOOPS_API_KEY` | Verified |
| Campfire | `LOOPS_API_KEY` | Verified |
| Blot ([hackclub/blot](https://github.com/hackclub/blot)) | `LOOPS_API_KEY` | Verified |
| Toriel ([hackclub/toriel](https://github.com/hackclub/toriel)) | `LOOPS_API_KEY` | Verified |
| Eight more apps from private repos (two share one key) | `LOOPS_API_KEY`, plus app-specific transactional email ID vars | 6 verified, 1 not checked (secret), 1 not verified |
| NDA ([hackclub/nda](https://github.com/hackclub/nda)) | `LOOPS_API_KEY`, `LOOPS_IMPORT_CHALLENGE_TRANSACTIONAL_ID`, `LOOPS_IMPORT_SETTLED_TRANSACTIONAL_ID`, `LOOPS_IMPORT_REJECTED_TRANSACTIONAL_ID`, `LOOPS_IMPORT_NEEDS_REVIEW_TRANSACTIONAL_ID`, `LOOPS_SIGNATURE_RECEIPT_TRANSACTIONAL_ID`, `LOOPS_COSIGN_REQUEST_TRANSACTIONAL_ID`, `LOOPS_COSIGN_RECEIPT_TRANSACTIONAL_ID` | Verified |
| Flavortown ([hackclub/flavortown](https://github.com/hackclub/flavortown)), 2 deployments | `LOOPS_API_KEY` | Verified |
| Loops proxy | `LOOPS_API_KEY` | Verified |
| Merch ([hackclub/merch](https://github.com/hackclub/merch)) | `LOOPS_API_KEY` | Not checked (secret) |
| Fallout ([hackclub/fallout](https://github.com/hackclub/fallout)), web + worker | `LOOPS_API_KEY` | Not checked (secret) |
| Fallen ([hackclub/fallen](https://github.com/hackclub/fallen)) | `LOOPS_API_KEY` | Not checked (secret) |
| Certificate reviews (Capitol) | `LOOPS_API_KEY`, `LOOPS_APPROVED_ID`, `LOOPS_CHANGES_ID` | Not checked (secret) |
| Podium auth ([hackclub/podium](https://github.com/hackclub/podium)) | `LOOPS_API_KEY`, `LOOPS_TRANSACTIONAL_ID` | Not checked (secret) |
| Horizons ([hackclub/horizons](https://github.com/hackclub/horizons)) | `LOOPS_API_KEY`, `LOOPS_TID_SUBMISSION_APPROVED`, `LOOPS_TID_SUBMISSION_DENIED`, `LOOPS_TID_TICKET_QUALIFY` | Not verified |
| DummiesV2 ([hackclub/DummiesV2](https://github.com/hackclub/DummiesV2)) | `LOOPS_API_KEY` | Not verified |

Only API-key clients are listed: apps that reach Loops through a dashboard login rather than an API key don't use the API budget. Not covered: two Hack Club Coolify servers could not be inspected, and apps hosted elsewhere are not in the table (for example HCB, which reads its Loops key from Rails credentials, `Credentials.fetch(:LOOPS)`; its Loops team was not checked). Other repos whose code calls the Loops API, but with no running deployment holding a Loops key on the inspected servers, include [hcb](https://github.com/hackclub/hcb), [hackathons-backend](https://github.com/hackclub/hackathons-backend), [sprig](https://github.com/hackclub/sprig), [stasis](https://github.com/hackclub/stasis), [stardance](https://github.com/hackclub/stardance), [forge](https://github.com/hackclub/forge), [embassy](https://github.com/hackclub/embassy), [breadcrumb](https://github.com/hackclub/breadcrumb), [jamegam](https://github.com/hackclub/jamegam), [macondo](https://github.com/hackclub/macondo), [marmalade](https://github.com/hackclub/marmalade), [theseus](https://github.com/hackclub/theseus) and [etl-scripts](https://github.com/hackclub/etl-scripts) (a Fivetran Loops connector). Update this table when an app adds or drops a Loops key.

## To-Do

- Write-back to SyncSource with status so users can see success / error
  - Maybe pull from envelopes? Show detailed errors
- For `LlmCache`, we probably don't need to store the full request. Hash is probably enough.