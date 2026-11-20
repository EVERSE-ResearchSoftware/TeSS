class ApicuronReportWorker
  include Sidekiq::Worker

  sidekiq_options retry: 5

  BATCH_SIZE = 100
  # The endpoint cannot be reached or answered unusably, so further requests in this run are pointless.
  UNREACHABLE_ERRORS = [Timeout::Error, SocketError, EOFError, IOError, SystemCallError,
                        OpenSSL::SSL::SSLError].freeze

  def perform
    return unless ApicuronReport.enabled?

    @errors = []
    @stop = false
    @rejected_ids = []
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
    raise @errors.first if @errors.any?
  end

  private

  def submit_in_batches(scope)
    after_id = 0
    until @stop
      last_id = submit_batch(scope, after_id) { |reports| yield reports }
      break unless last_id

      after_id = last_id
    end
  end

  def submit_batch(scope, after_id)
    last_id = nil
    ApicuronReport.transaction do
      # Keep rows locked through submission so overlapping schedules cannot send the same activity.
      reports = scope.where('id > ?', after_id).order(:id)
                     .lock('FOR UPDATE SKIP LOCKED').limit(BATCH_SIZE).to_a
      last_id = reports.last&.id
      reports = reports.select(&:deliverable?)
      yield reports if reports.any?
    end
    last_id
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
