class ApicuronReportWorker
  include Sidekiq::Worker

  sidekiq_options retry: 5

  BATCH_SIZE = 100
  LOCK_KEY = Zlib.crc32('apicuron_report_worker')
  # The endpoint cannot be reached or answered unusably, so further requests in this run are pointless.
  UNREACHABLE_ERRORS = [Timeout::Error, SocketError, EOFError, IOError, SystemCallError, OpenSSL::SSL::SSLError,
                        Net::ProtocolError, Net::HTTPBadResponse].freeze

  def perform
    return unless ApicuronReport.enabled?

    @errors = []
    @stop = false
    @rejected_ids = []
    with_advisory_lock { submit_reports }
    raise @errors.first if @errors.any?
  end

  private

  def submit_reports
    submit_in_batches(ApicuronReport.ready.where(awaiting_apicuron_authentication: false)) do |reports|
      deliver(reports)
    end
    # Participants not registered in APICURON yet are retried per ORCID, so they never hold back the others.
    awaiting = ApicuronReport.ready.where(awaiting_apicuron_authentication: true).where.not(id: @rejected_ids)
    submit_in_batches(awaiting) do |reports|
      reports.group_by { |activity| activity.report.fetch('curator_orcid') }.each_value do |group|
        deliver(group)
        break if @stop
      end
    end
  end

  # Only one run may send at a time, so overlapping schedules cannot send the same activity. Unlike row locks,
  # this holds no database transaction open during the HTTP requests; each outcome is saved straight away.
  def with_advisory_lock
    ApicuronReport.connection_pool.with_connection do |connection|
      unless connection.select_value("SELECT pg_try_advisory_lock(#{LOCK_KEY})")
        Rails.logger.info('APICURON delivery skipped: another run is in progress')
        return
      end

      begin
        yield
      ensure
        connection.execute("SELECT pg_advisory_unlock(#{LOCK_KEY})")
      end
    end
  end

  def submit_in_batches(scope)
    after_id = 0
    until @stop
      reports = scope.where('id > ?', after_id).order(:id).limit(BATCH_SIZE).to_a
      break if reports.empty?

      after_id = reports.last.id
      deliverable = reports.select(&:deliverable?)
      yield deliverable if deliverable.any?
    end
  end

  # Sends the reports in one request. APICURON rejects a whole request when one ORCID is not registered, so the
  # reports it identifies are set aside and the rest are sent again.
  def deliver(reports)
    while reports.any?
      begin
        Apicuron::Client.new.submit(reports.map(&:report))
        mark_submitted(reports)
        return
      rescue Apicuron::Client::Error => e
        rejected = e.orcid_failure_indices.filter_map { |index| reports[index] }
        if rejected.empty?
          record_failure(reports, e)
          @errors << e
          return
        end
        mark_awaiting_authentication(rejected, e)
        @rejected_ids.concat(rejected.map(&:id))
        reports -= rejected
      rescue *UNREACHABLE_ERRORS => e
        record_failure(reports, e)
        @errors << e
        @stop = true
        return
      end
    end
  end

  def mark_submitted(reports)
    now = Time.current
    ApicuronReport.where(id: reports.map(&:id)).update_all(
      submitted_at: now, last_attempted_at: now, last_error: nil, awaiting_apicuron_authentication: false,
      updated_at: now
    )
    Profile.where(user_id: reports.filter_map(&:participant_id).uniq).update_all(apicuron_authenticated: true)
  end

  def mark_awaiting_authentication(reports, error)
    now = Time.current
    ApicuronReport.where(id: reports.map(&:id)).update_all(
      last_attempted_at: now, last_error: error.message, awaiting_apicuron_authentication: true, updated_at: now
    )
    Profile.where(user_id: reports.filter_map(&:participant_id).uniq).update_all(apicuron_authenticated: false)
  end

  def record_failure(reports, error)
    now = Time.current
    ApicuronReport.where(id: reports.map(&:id)).update_all(
      last_attempted_at: now, last_error: error.message, updated_at: now
    )
    Rails.logger.error("APICURON delivery failed for activity IDs #{reports.map(&:id).join(',')}: #{error.message}")
  end
end
