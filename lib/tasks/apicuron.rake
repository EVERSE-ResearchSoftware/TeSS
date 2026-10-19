namespace :tess do
  desc 'Queue a batch submission of all pending APICURON credits'
  task apicuron_report: :environment do
    ApicuronReportWorker.perform_async if ApicuronCredit.enabled?
  end

  desc 'Discover missing APICURON registration credits and queue their submission'
  task apicuron_backfill: :environment do
    if ApicuronCredit.enabled?
      ApicuronCredit.backfill!
      ApicuronReportWorker.perform_async
    end
  end
end
