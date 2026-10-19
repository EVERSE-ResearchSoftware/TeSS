# APICURON contribution credits

TeSS can submit user contributions to APICURON v2. The integration is disabled by
default and currently awards `register_material` and `register_event` credits.
Enable it only after configuring these activity terms for your APICURON resource.

## Configuration

Apply the database migrations before enabling the integration. In the deployment's
`config/tess.yml`, configure:

```yaml
production:
  apicuron:
    enabled: true
    resource_id: everse-tess
    endpoint: https://apicuron.org/api/reports
```

Use the appropriate environment section for your deployment. Supply the API key
through `APICURON_API_KEY` in the Sidekiq worker's environment, or through
`apicuron_api_key` in `config/secrets.yml`. Never commit a real key.
The endpoint must use HTTPS; redirects are not followed.

The daily schedule defaults to 02:00 in the existing Whenever/cron timezone.
Override it in `config/schedule.yml`:

```yaml
apicuron:
  every: day
  at: '2am'
```

Install/update the Whenever crontab through the deployment's normal process.
The scheduled `tess:apicuron_report` task queues `ApicuronReportWorker` in Sidekiq;
both the scheduler and a Sidekiq worker must be running.

## Eligibility and approval

Only manually registered materials and events are eligible, including registrations
through the UI and API. Source-associated resources, previously scraped resources,
and resources owned by the default user or a scraper user are excluded. Private-space
records are excluded. Public named spaces use their own host in the entity URL.

The registering user's profile must contain an authenticated ORCID. Missing or
unverified ORCIDs do not prevent registration. The report credits the registering
user, not the approving curator, and uses the original `created_at` timestamp in
UTC and the TeSS record URL, not the external training URL.

With the corresponding approval feature disabled, registration makes the credit
ready immediately. Otherwise, its first approval makes it ready. Edits, rejection
after an approval, and subsequent reapprovals do not create or retract credits.
Reports are stored durably in PostgreSQL, not an expiring cache. Waiting submissions
are visible in the curation dashboard; administrators can also see credit status on
material and event pages.

## Daily submission and backfill

`tess:apicuron_report` submits all pending approved credits, including late approvals
and previous failures; it does not restrict registration dates to the current day.
Each POST contains up to 100 report objects in `reports`. No `delete_all` is sent.

Run the separate manual `tess:apicuron_backfill` task through the deployment's normal
Rails task runner to discover missing credits for existing approved materials and
events, then queue submission. Repeating backfill does not create duplicate credits.
It also discovers earlier registrations whose owner has since authenticated an ORCID.
For historical records, the current `resource.user` is treated as the registering
user; historical ownership changes cannot reliably be reconstructed.

Privacy and ORCID authentication are rechecked at delivery. Unsent credits are held
if their resource is deleted or moved to a private space, or their credited ORCID is
no longer authenticated on that user's profile. Existing payloads are not rewritten
to a different ORCID. Already submitted credits are retained in the ledger and
never retracted, including after deletion.

## Failures and duplicate prevention

Each contribution is identified locally by its resource, activity term, and original
timestamp. A unique database index makes recording/backfill idempotent. Workers
lock selected credits during submission, so overlapping runs cannot send the same
credit concurrently. A successful 2xx response marks the entire batch submitted.
The integration uses the provided HTTP contract; it does not query remote credit
history or interpret an undocumented response-body format.

HTTP errors and network failures leave credits pending, record the error, and are
logged without the API key or report body. Sidekiq retries five times; the next daily
run also picks up remaining pending credits. A permanently invalid batch requires
operator intervention and is never marked successful.

**Delivery is at least once, not guaranteed exactly once.** If APICURON accepts a
request but the response is lost, or the worker stops before committing the
acknowledgement, retrying sends the identical payload. Absolute prevention of remote
duplicate credit requires APICURON to deduplicate on the stable report fields or
provide an idempotency mechanism. The supplied curl contract does not specify one.

## Additional activities

The `ApicuronCreditable#apicuron_credit` method accepts an `activity_term`, `curator`,
`timestamp`, and `approved` flag. Future activities can reuse the ledger and delivery
pipeline with a stable timestamp for each contribution. Registration-specific
ingestion exclusions are separate from this generic method; adding ingestion credit
will require an explicit choice of credited provider owner/editor and activity term.
