class ApicuronReportWorker
  include Sidekiq::Worker

  sidekiq_options retry: 5

  BATCH_SIZE = 100
  DELIVERY_ERRORS = [Apicuron::Client::Error, Timeout::Error, SocketError, EOFError,
                     IOError, SystemCallError, OpenSSL::SSL::SSLError].freeze

  def perform
    return unless ApicuronCredit.enabled?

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
    ApicuronCredit.transaction do
      # Keep rows locked through submission so overlapping schedules cannot send the same credit.
      credits = ApicuronCredit.pending.where('id > ?', after_id).order(:id)
                             .lock('FOR UPDATE SKIP LOCKED').limit(BATCH_SIZE).to_a
      last_id = credits.last&.id
      credits = credits.select(&:deliverable?)
      if credits.any?
        attempted_at = Time.current
        begin
          Apicuron::Client.new.submit(credits.map(&:report))
          credits.each { |credit| credit.update!(submitted_at: Time.current, last_attempted_at: attempted_at, last_error: nil) }
        rescue *DELIVERY_ERRORS => e
          error = e
          credits.each { |credit| credit.update!(last_attempted_at: attempted_at, last_error: e.message) }
          Rails.logger.error("APICURON batch failed for credit IDs #{credits.map(&:id).join(',')}: #{e.message}")
        end
      end
    end
    [last_id, error]
  end
end
