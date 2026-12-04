# APICURON Integration (`docs/APICURON.md`)

Read before modifying `Apicuron*`, `ApicuronReport`, `Apicuron::Client`, `ApicuronReportWorker`, or APICURON UI/admin views.

## Core Concepts & Vocabulary

- **Activity vs. report:** An *activity* is a user contribution in TeSS; a *report* is the payload sent to APICURON v2 (not proof of a remotely awarded badge). One `ApicuronReport` = one participant's activity on a resource.
- **Separate gates:**
  - TeSS ORCID verification != APICURON account registration.
  - Resource approval != site-admin report validation.
- **Delivery guarantee:** At-least-once (not guaranteed exactly-once). Retries after lost responses or interrupted commits may resend payloads; true deduplication requires APICURON-side handling.

## Configuration & Migrations

- Configure under `feature.apicuron` in `config/tess.yml` (template/docs in `config/tess.example.yml`). Keep secrets out of git (`APICURON_API_KEY` env var or `apicuron_api_key` in `config/secrets.yml`).
- Endpoint must use HTTPS; redirects are not followed.
- Migrations were squashed into `create_apicuron_reports` prior to deployment; do not add rename migrations for unreleased tables.
- Preserved legacy credit-ledger entries from migration require admin validation by default when unsent.

```yaml
production:
  feature:
    material_under_admin_approval: true
    event_under_admin_approval: true
    apicuron:
      enabled: true
      resource_id: everse-tess
      endpoint: [https://apicuron.org/api/reports](https://apicuron.org/api/reports)
      admin_must_validate_before_sending_report: true
      activity_terms:
        register_material:
          enabled: true
        register_event:
          enabled: true
        register_as_a_trainer:
          enabled: true

```

## Implemented Activities & Eligibility

| Term | Participant | Activity time | Resource approval required |
| --- | --- | --- | --- |
| `register_material` | Registering user | Material `created_at` | First material approval |
| `register_event` | Registering user | Event `created_at` | First event approval |
| `register_as_a_trainer` | Profile owner | First public trainer timestamp | None |

- **ORCID:** Participant must have an authenticated TeSS ORCID profile. Missing/unverified ORCIDs do not block registration. Later ORCID authentication discovers earlier eligible registrations during backfill and retains the trainer's initial public timestamp.
- **Scope & URLs:** Material/event activities cover manual UI/API registration only (exclude scraped/source-linked resources, scraper users, default user, and private spaces). Named public spaces use their own host; reports link to the TeSS record (not external training URLs), and trainer reports link to the canonical trainer page.
- **Immutability vs. pre-send checks:** Edits, reapproval, or trainer public/private toggles do not create new registration activities; prior approval is not revoked by later rejection/editing. However, privacy, term switches, ORCID authentication, and trainer public visibility are rechecked before sending; ineligible items stay held. Already-submitted reports remain in the ledger after resource deletion.
- **Hook safety:** Wrap `after_save` bookkeeping on `Material`, `Event`, and `Profile` in `ApicuronReport.safely(record) { ... }` (savepoint + rescue + log) so saves never fail. Never `throw`/`break` out of a transaction block; use flags.

## Admin Review & UI

- **Dashboard (`/curate/apicuron`):** Site-admin-only (linked in admin user menu when enabled). Blocked for global curators, space admins, and standard users. Approving a resource at `/curate/resources` does not validate its APICURON report.
- **Validation:** When `admin_must_validate_before_sending_report` is `true` (default), site admins must validate eligible activities (recording validator + timestamp; no network call). Items awaiting resource approval cannot be validated early. Setting the flag to `false` bypasses only this validation step; toggling it back holds remaining unvalidated reports.
- **Statuses & filters:** Filter by activity term, participant, and lifecycle status (submitted, pending, failed, awaiting approval, awaiting validation). Admin material/event pages also show report status. HTTP 2xx = accepted by APICURON, not independent badge verification.
- **User notices & cards:**
- Users awaiting APICURON registration see a notice with pending count, `https://apicuron.org` link, and configured site title on their own home page and above BIP!Scholar on their own trainer page only.
- Resource-card status icons show only to the registering user using existing Font Awesome helpers and inline overlay markup (no new stylesheet placement rules unless requested).

## Scheduling, Backfill & Worker Contract

- **Schedule:** Daily at `02:00` in existing Whenever/cron timezone (`config/schedule.yml`: `every: day`, `at: '2am'`), running `tess:apicuron_backfill tess:apicuron_report` (backfill first so newly found activities send in the same run). Both Whenever/cron and Sidekiq must run.
- **Backfill:** Idempotent (`tess:apicuron_backfill`). Discovers missing activities for approved materials/events (using current owner when original registrant is unavailable) and currently public trainers (using profile `created_at` if no first-public timestamp exists; preserve that timestamp on later saves). Respects term switches and admin validation; does not queue delivery itself.
- **Worker & client (`ApicuronReportWorker`, `Apicuron::Client`):**
- Preserve APICURON v2 request format; send batches of up to 100 reports under `reports` with v2 and bearer auth headers.
- Process all ready reports (not just today's) so late approvals, validations, and prior retries are caught.
- Coordinate runs with Postgres advisory lock (`pg_try_advisory_lock`)—never long transactions or row locks. Persist each batch's outcome immediately after its HTTP call.
- **Checksum 400 handling:** On HTTP 400 with indexed checksum failure (e.g., `{"message":["reports.0.Failed Orcid Checksum validation on (0009-0008-6767-6721)"],"error":"Bad Request","statusCode":400}`), set only matching indexed reports aside as awaiting APICURON registration and immediately resend the remaining batch items. Retry items awaiting registration once per ORCID per run; clear awaiting status once a participant registers or succeeds. Do not assume all items in a 400 batch need registration.
- **Errors & retries:** Treat non-Hash JSON error bodies as generic failures (leave affected reports pending, persist error, continue other batches). Treat `Net::ProtocolError`, `Net::HTTPBadResponse`, timeouts, and connection errors as unreachable-endpoint errors and stop the run. Raise errors at end of run for Sidekiq retries (5) and next daily run.
- **Security/logging:** Never log or store request bodies (contain ORCIDs) or API keys. Truncate stored/logged response bodies to 500 chars.

## Deferred Terms (Reserved, Not Implemented)

Do not implement or send reports for these without explicit rules, capture hooks, tests, and term support (enabling the config flag alone does nothing):

- `curated_by_accepting` (approval scope, self-approval, pre-approved creation)
- `curated_by_editing` (substantive edit definition, co-curator approval, editor attribution, reapproval)
- `register_through_source` (provider owner vs. editors, ingestion vs. review snapshot, updates, backfill)
- `has_authored` (types/roles, ORCID matching, approval/timestamp gating, add/remove/retrospective)
- `has_contributed` (roles, multi-participant, approval/timestamp gating, add/remove)

Broader resource types beyond Materials, Events, and trainer profiles are also future work.

## Known Intentional Behaviors (Do Not "Fix" Unasked)

- CI runs without an APICURON API key.
- `entity_uri` behavior for named Spaces.
- `deliverable?` does not recheck approval, visibility, or banned users.
- Dashboard filters are SQL approximations of `delivery_status`.

## Tests

Run targeted Minitest suites in Docker:

```bash
docker compose run --rm test rails test test/workers/apicuron_report_worker_test.rb

```
