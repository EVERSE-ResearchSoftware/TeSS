module ApicuronReportable
  extend ActiveSupport::Concern

  included do
    has_many :apicuron_reports, as: :resource, inverse_of: :resource
    after_save { ApicuronReport.safely(self) { record_apicuron_activity } }
  end

  def registration_activity_term
    "register_#{self.class.model_name.singular}"
  end

  def registration_apicuron_report
    apicuron_reports.find { |report| report.activity_term == registration_activity_term }
  end

  def registration_apicuron_eligible?
    ApicuronReport.activity_enabled?(registration_activity_term) &&
      apicuron_reportable?(user) && !scraper_record && last_scraped.nil? && last_scraped_by_id.nil? &&
      !user.has_role?('scraper_user') && !user.has_role?('default_user')
  end

  def record_apicuron_activity
    existing = registration_apicuron_report if ApicuronReport.activity_enabled?(registration_activity_term)
    if existing
      existing.with_lock { existing.update!(approved_at: Time.current) if approved? && existing.approved_at.nil? }
      return existing
    end
    return unless registration_apicuron_eligible?

    apicuron_report(activity_term: registration_activity_term)
  end

  def apicuron_report(activity_term:, participant: user, timestamp: created_at, approved: approved?)
    return unless apicuron_reportable?(participant)

    # "entity_uri must share the samehost as the resource" – APICURON
    entity_uri = "#{TeSS::Config.base_url.chomp('/')}#{Rails.application.routes.url_helpers.polymorphic_path(self)}"
    ApicuronReport.record_activity(resource: self, participant: participant, activity_term: activity_term,
                                  timestamp: timestamp, entity_uri: entity_uri, approved: approved)
  end

  private

  def apicuron_reportable?(participant)
    ApicuronReport.enabled? && persisted? && !space&.is_private? &&
      participant&.profile&.orcid_authenticated? && participant.profile.orcid.present?
  end
end
