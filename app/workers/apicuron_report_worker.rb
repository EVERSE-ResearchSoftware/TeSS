class ApicuronReportWorker
  include Sidekiq::Worker

  sidekiq_options retry: 5

  BATCH_SIZE = 100
  DELIVERY_ERRORS = [Apicuron::Client::Error, Timeout::Error, SocketError, EOFError,
                     IOError, SystemCallError, OpenSSL::SSL::SSLError].freeze

  def perform
    return unless ApicuronReport.enabled?

    after_id = 0
    loop do
      last_id, error = submit_batch(after_id)
      raise error if error
      break unless last_id

      after_id = last_id
    end
  end

  private

  def submit_batch(after_id)
    error = nil
    last_id = nil
    ApicuronReport.transaction do
      # Keep rows locked through submission so overlapping schedules cannot send the same activity.
      reports = ApicuronReport.ready.where('id > ?', after_id).order(:id)
                             .lock('FOR UPDATE SKIP LOCKED').limit(BATCH_SIZE).to_a
      last_id = reports.last&.id
      reports = reports.select(&:deliverable?)
      if reports.any?
        attempted_at = Time.current
        delivery_groups = if ApicuronReport.configuration['submit_per_user'] == true
                            reports.group_by { |activity| activity.report.fetch('curator_orcid') }.values
                          else
                            [reports]
                          end
        delivery_groups.each do |delivery_reports|
          begin
            Apicuron::Client.new.submit(delivery_reports.map(&:report))
            delivery_reports.each do |activity|
              activity.update!(submitted_at: Time.current, last_attempted_at: attempted_at, last_error: nil,
                               awaiting_apicuron_authentication: false)
            end
            delivery_reports.filter_map(&:participant).uniq.each do |participant|
              participant.profile.update_column(:apicuron_authenticated, true)
            end
          rescue *DELIVERY_ERRORS => e
            error = e
            failed_indices = e.is_a?(Apicuron::Client::Error) ? e.orcid_failure_indices : []
            delivery_reports.each_with_index do |activity, index|
              attributes = { last_attempted_at: attempted_at, last_error: e.message }
              attributes[:awaiting_apicuron_authentication] = true if failed_indices.include?(index)
              activity.update!(attributes)
            end
            failed_participants = failed_indices.filter_map { |index| delivery_reports[index]&.participant }.uniq
            failed_participants.each { |participant| participant.profile.update_column(:apicuron_authenticated, false) }
            Rails.logger.error("APICURON batch failed for activity IDs #{delivery_reports.map(&:id).join(',')}: #{e.message}")
            break
          end
        end
      end
    end
    [last_id, error]
  end
end
