namespace :tess do
  desc 'Submit all reports to APICURON'
  task apicuron_report: :environment do
    ApicuronReportWorker.perform_async if ApicuronReport.enabled?
  end

  desc 'Discover missing APICURON registration reports and mark them as awaiting'
  # Cases:
  #   - Users might login with ORCID after their resources got approved (users MUST
  #     be ORCID authenticated AND have their resource validated)
  #   - Resources approved before the APICURON integration was enabled have no report yet
  task apicuron_backfill: :environment do
    ApicuronReport.backfill! if ApicuronReport.enabled?
  end

  desc 'Modify APICURON already submitted reports because of deleted resources'
  # Cases:
  #   - Users authenticated their ORCID, they registered as trainers, admin approved
  #     the activity and TeSS sent the report, user gets credited 'registered_as_a_trainer',
  #     users do not want to be registered as trainers, this activity should then be deleted
  #   - A registered resource that has been credited is deleted, its APICURON activity
  #     should be deleted as well
  task apicuron_delete_all: :environment do
    # if resource unavailable in APICURON activities && ApicuronReport.enabled?
    # ApicuronReport.redo_reports_of(user)
    # ApicuronReport.send_report(delete_all: user.orcid)
  end
end
