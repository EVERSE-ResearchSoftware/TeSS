# TeSS activities and APICURON reports

TeSS records eligible user activities as durable `ApicuronReport` entries and
submits their report payloads to APICURON v2 in daily batches. The integration is
disabled by default. An activity is the user's contribution in TeSS; a report is
the representation sent to APICURON, not proof of a remotely awarded badge.

## Configuration

Apply database migrations before enabling the integration. Existing unsent and
submitted entries from the initial credit ledger are preserved by the redesign
migration. Previously unsent entries require admin validation by default.

Configure the appropriate environment in `config/tess.yml`:

```yaml
production:
  feature:
    material_under_admin_approval: true
    event_under_admin_approval: true
    apicuron:
      enabled: true
      resource_id: everse-tess
      endpoint: https://apicuron.org/api/reports
      admin_must_validate_before_sending_report: true
      activity_terms:
        register_material:
          enabled: true
        register_event:
          enabled: true
        register_as_a_trainer:
          enabled: true
```

Each material/event activity requires its corresponding resource approval flag.
Turning that flag off stops recording and sending that activity, even if APICURON
and its term are enabled. Trainer activities require neither resource flag.
Individual terms can be disabled without disabling other activities. Switches are
checked again at delivery. Configure the matching terms in APICURON itself.

Supply `APICURON_API_KEY` in the Sidekiq worker's environment, or configure
`apicuron_api_key` in `config/secrets.yml`. Never commit an API key. The endpoint
must use HTTPS; redirects are not followed.

## Implemented activities

| Activity term | Participant | Activity time | Resource approval |
| --- | --- | --- | --- |
| `register_material` | Registering user | Material `created_at` | First material approval |
| `register_event` | Registering user | Event `created_at` | First event approval |
| `register_as_a_trainer` | Profile owner | First becoming a public trainer | Not required |

All participants need an authenticated profile ORCID. Missing/unverified ORCIDs do
not block registration. Material/event activities currently cover manual UI/API
registration only: scraped/source-associated resources, scraper users, and the
default user are excluded. Private-space resources are excluded. Public named
spaces use their own host (TODO: NOT SURE! PIN TO THE DEFAULT SPACE); reports link to the TeSS record, not the external
training URL. Trainer reports link to the canonical trainer page.

Reports retain the captured participant, ORCID, entity URI and UTC activity
timestamp. Edits, reapproval and trainer public/private toggles do not create
another registration activity. A trainer's first public-registration time is
retained even when their ORCID is authenticated later.

Once a resource has been approved, subsequent rejection or editing does not revoke
its activity or retract its report. Privacy, current term switches, authenticated
ORCID ownership and trainer public visibility are rechecked before sending.
Reports for unavailable/private resources or no-longer-authenticated identities
remain held. Already submitted reports remain in the ledger after deletion.

## Site-admin activity review

`/curate/apicuron` is a separate **site-admin-only** dashboard, also linked in the
admin user menu when enabled. Global curators, space admins and ordinary users
cannot access it or validate activities. This is separate from `/curate/resources`:
approving a resource does not validate its APICURON report.

By default, `admin_must_validate_before_sending_report` is true. Site admins select
eligible activities and validate them for submission. The ledger records who
validated each activity and when. Trainer activities also need this validation.
An activity waiting for material/event approval cannot be validated early.
Validation does not make a network request.

Setting this flag to false bypasses only this extra review, not resource approval,
ORCID authentication or activity-term requirements. Previously unvalidated eligible
reports can then be submitted; re-enabling review holds remaining unvalidated reports.

Filter the dashboard by activity term, participant and lifecycle status. Submitted
reports, pending reports, failures, activities awaiting approval and activities
awaiting validation remain inspectable. Admin material/event pages also show their
registration report status. A successful status means APICURON returned HTTP 2xx;
it does not independently verify a remotely awarded badge.

## Scheduling and reconciliation

The `tess:apicuron_report` task queues `ApicuronReportWorker` in Sidekiq daily at
02:00 in the existing Whenever/cron timezone. Override `config/schedule.yml`:

```yaml
apicuron:
  every: day
  at: '2am'
```

Install/update the Whenever crontab using the deployment's normal procedure.
Both the scheduler and Sidekiq must be running. Each POST contains up to 100 report
objects under `reports`, with v2 and bearer-authorization headers. No `delete_all`
is sent. All ready reports are considered, not only today's registrations, so late
approvals, admin validations and previous failures are not lost.

The `tess:apicuron_backfill` task discovers missing activities for
approved materials/events and currently public trainers. It does not queue
submission itself: the scheduled job runs it right before `tess:apicuron_report`,
so newly discovered activities are sent in the same run. It can also be run manually.
It respects term switches and admin validation. Repeated runs are idempotent.
It also discovers earlier registrations after ORCID authentication.

Historical material/event backfill uses the current resource owner, since the
original registrant cannot always be reconstructed. Historical trainer backfill
uses profile `created_at` when no first-public timestamp was captured. That timestamp
is preserved on subsequent profile saves so reconciliation does not duplicate it.

## Reliability

Activity identity includes resource, activity term, participant and occurrence
timestamp, allowing future activities with multiple participants. A unique database
index prevents duplicate local reports. A database advisory lock lets only one worker
run send at a time, so overlapping schedules cannot send the same report
concurrently; no transaction or row lock is held during the HTTP requests, and each
outcome is saved as soon as its request finishes. Success marks the batch submitted. When
APICURON rejects a request because some participants' ORCIDs are not registered
(HTTP 400, `reports.N.Failed Orcid Checksum validation`), only those reports are set
aside as awaiting APICURON registration and the rest of the batch is sent again, so
one unregistered participant never holds back the others. Reports awaiting
registration are retried once per ORCID on each run and are released as soon as the
participant registers. Any other failure persists an error on the affected batch,
leaves its reports pending and does not stop other batches, except that an
unreachable endpoint (timeouts, connection errors) ends the run. Errors are raised
at the end of the run for five Sidekiq retries and the next daily run. Error messages
are visible to site admins; API keys and payloads are not logged. A permanently
invalid batch requires operator intervention.

**Delivery is at least once, not guaranteed exactly once.** If APICURON accepts a
request but the response is lost, or the worker stops before committing its
acknowledgement, retrying sends the same payload. Absolute prevention of duplicate
remote awards requires APICURON-side deduplication or an idempotency mechanism not
specified in the supplied HTTP contract.

## Deferred activity terms and open decisions

These terms are reserved under `feature.apicuron.activity_terms` but **not
implemented**. Setting their `enabled` flag does not activate them. The common
`ApicuronReport.record_activity` path supports a participant, resource, term,
stable timestamp, entity URI and resource-approval readiness; a future implementation
must add its explicit eligibility rules, capture hooks, tests and supported term.

| Term | Questions to settle before implementation |
| --- | --- |
| `curated_by_accepting` | First approval or every approval transition? Self-approval? Already-approved creation? What counts as a distinct action? |
| `curated_by_editing` | Which substantive edits qualify? How does another curator approve them? Which editor(s) receive an activity per review cycle? What happens to edits needing reapproval? |
| `register_through_source` | Credit provider owner, editors or both? Snapshot recipients at ingestion or review? Once per new resource or also updates? Historical recipient reconstruction? |
| `has_authored` | Which resource types and author roles? Match authenticated ORCIDs only? Activity timestamp and approval gating? Removal/readdition and retrospective matches? |
| `has_contributed` | Which contributor roles count? Multiple participants? Approval gating, activity time and removal/readdition? |

The current implementation does not invent historical curation activities or send
reports for authors, contributors or ingestion. Broader resource types beyond
Materials, Events and trainer profiles remain future work.
