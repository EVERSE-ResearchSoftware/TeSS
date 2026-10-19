class ApicuronCredit < ApplicationRecord
  belongs_to :resource, polymorphic: true, optional: true, inverse_of: :apicuron_credits
  belongs_to :curator, class_name: 'User', optional: true

  validates :resource_type, :resource_id, :activity_term, :occurred_at, :report, presence: true

  scope :pending, -> { where(submitted_at: nil).where.not(approved_at: nil) }

  def self.enabled?
    TeSS::Config.apicuron['enabled'] == true
  end

  def self.backfill!
    return unless enabled?

    [Material, Event].each do |klass|
      klass.approved.includes(:space, user: :profile).find_each(&:record_apicuron_registration)
    end
  end

  def deliverable?
    resource.present? && !resource.space&.is_private? &&
      curator&.profile&.orcid_authenticated? && curator.profile.orcid == report['curator_orcid']
  end
end
