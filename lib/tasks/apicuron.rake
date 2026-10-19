namespace :tess do
  desc 'Queue a batch submission of all pending APICURON reports'
  task apicuron_report: :environment do
    ApicuronReportWorker.perform_async if ApicuronReport.enabled?
  end

  desc 'Discover missing APICURON registration reports and queue their submission'
  task apicuron_backfill: :environment do
    if ApicuronReport.enabled?
      ApicuronReport.backfill!
      ApicuronReportWorker.perform_async
    end
  end
end
