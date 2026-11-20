class ApicuronReport < ApplicationRecord
  belongs_to :resource, polymorphic: true, optional: true, inverse_of: :apicuron_reports
  belongs_to :participant, class_name: 'User', optional: true
  belongs_to :validated_by, class_name: 'User', optional: true

  validates :resource_type, :resource_id, :activity_term, :occurred_at, :report, presence: true

  IMPLEMENTED_TERMS = %w[register_material register_event register_as_a_trainer].freeze
  APPROVAL_FLAGS = { 'register_material' => 'material_under_admin_approval',
                     'register_event' => 'event_under_admin_approval' }.freeze

  scope :pending, -> { where(submitted_at: nil).where.not(approved_at: nil) }
  scope :awaiting_apicuron_authentication,
        -> { where(awaiting_apicuron_authentication: true, submitted_at: nil) }
  scope :awaiting_validation, -> { pending.where(validated_at: nil) }

  def self.configuration
    TeSS::Config.feature.fetch('apicuron')
  end

  # Runs APICURON bookkeeping for a record without ever failing the save that triggered it. The savepoint keeps a
  # database error from aborting the surrounding transaction.
  def self.safely(record)
    transaction(requires_new: true) { yield }
  rescue StandardError => e
    Rails.logger.error("APICURON activity not recorded for #{record.class.name} #{record.id}: #{e.class}: #{e.message}")
    nil
  end

  def self.enabled?
    configuration['enabled'] == true
  end

  def self.activity_enabled?(term)
    return false unless enabled? && IMPLEMENTED_TERMS.include?(term)
    return false unless configuration.dig('activity_terms', term, 'enabled') == true

    flag = APPROVAL_FLAGS[term]
    flag.nil? || TeSS::Config.feature[flag] == true
  end

  def self.admin_validation_required?
    configuration['admin_must_validate_before_sending_report'] == true
  end

  def self.ready
    admin_validation_required? ? pending.where.not(validated_at: nil) : pending
  end

  def self.backfill!
    return unless enabled?

    [Material, Event].each do |klass|
      next unless activity_enabled?("register_#{klass.model_name.singular}")

      klass.approved.includes(:space, user: :profile).find_each(&:record_apicuron_activity)
    end
    if activity_enabled?('register_as_a_trainer')
      Profile.where(public: true).includes(:user).find_each(&:record_apicuron_trainer_activity)
    end
  end

  def self.record_activity(resource:, participant:, activity_term:, timestamp:, entity_uri:, approved:)
    return unless activity_enabled?(activity_term) && participant&.profile&.orcid_authenticated? &&
                  participant.profile.orcid.present?

    # The participant is part of the activity identity: several people may contribute to one resource.
    entry = resource.apicuron_reports.create_or_find_by!(
      activity_term: activity_term,
      participant: participant, 
      occurred_at: timestamp
    ) do |activity|
      activity.report = {
        activity_term: activity_term,
        resource_id: configuration.fetch('resource_id'),
        timestamp: timestamp.utc.iso8601(3),
        curator_orcid: participant.profile.orcid,
        entity_uri: entity_uri
      }
    end
    entry.with_lock { entry.update!(approved_at: Time.current) if approved && entry.approved_at.nil? }
    entry
  end

  def deliverable?
    self.class.activity_enabled?(activity_term) && resource.present? &&
      !(resource.respond_to?(:space) && resource.space&.is_private?) &&
      participant&.profile&.orcid_authenticated? && participant.profile.orcid == report['curator_orcid'] && # must have orcid auth
      (activity_term != 'register_as_a_trainer' || resource.public?)
  end

  def validate_for_submission!(admin)
    raise Pundit::NotAuthorizedError, 'Only site admins may validate APICURON activities' unless admin&.is_admin?

    with_lock do
      if submitted_at || validated_at || approved_at.nil? || !deliverable?
        errors.add(:base, I18n.t('apicuron.not_validatable'))
        raise ActiveRecord::RecordInvalid, self
      end
      update!(validated_at: Time.current, validated_by: admin)
    end
  end

  def delivery_status
    return :submitted if submitted_at
    return :awaiting_apicuron_authentication if awaiting_apicuron_authentication?
    return :ineligible unless deliverable?
    return :awaiting_approval unless approved_at
    return :awaiting_validation if self.class.admin_validation_required? && validated_at.nil?
    return :failed if last_error.present?

    :queued
  end
end
