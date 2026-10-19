module ApicuronCreditable
  extend ActiveSupport::Concern

  included do
    has_many :apicuron_credits, as: :resource, inverse_of: :resource
    after_save :record_apicuron_registration
  end

  def registration_apicuron_activity
    "register_#{self.class.model_name.singular}"
  end

  def registration_apicuron_credit
    apicuron_credits.find { |credit| credit.activity_term == registration_apicuron_activity }
  end

  def registration_apicuron_eligible?
    apicuron_creditable?(user) && !scraper_record && last_scraped.nil? && last_scraped_by_id.nil? &&
      !user.has_role?('scraper_user') && !user.has_role?('default_user')
  end

  def record_apicuron_registration
    return unless registration_apicuron_eligible?

    apicuron_credit(activity_term: registration_apicuron_activity)
  end

  def apicuron_credit(activity_term:, curator: user, timestamp: created_at, approved: approved?)
    return unless apicuron_creditable?(curator)

    credit = apicuron_credits.create_or_find_by!(activity_term: activity_term, occurred_at: timestamp) do |entry|
      entry.curator = curator
      entry.report = {
        activity_term: activity_term,
        resource_id: TeSS::Config.apicuron.fetch('resource_id'),
        timestamp: timestamp.utc.iso8601(3),
        curator_orcid: curator.profile.orcid,
        entity_uri: "#{space ? space.url : TeSS::Config.base_url.chomp('/')}#{Rails.application.routes.url_helpers.polymorphic_path(self)}"
      }
    end
    credit.with_lock do
      credit.update!(approved_at: Time.current) if approved && credit.approved_at.nil?
    end
    credit
  end

  private

  def apicuron_creditable?(curator)
    ApicuronCredit.enabled? && persisted? && !space&.is_private? &&
      curator&.profile&.orcid_authenticated? && curator.profile.orcid.present?
  end
end
