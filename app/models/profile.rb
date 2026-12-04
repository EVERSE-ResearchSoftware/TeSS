require 'uri'

class Profile < ApplicationRecord
  include HasOrcid

  auto_strip_attributes :firstname, :surname, :website, squish: false
  belongs_to :user, inverse_of: :profile
  has_many :apicuron_reports, as: :resource, inverse_of: :resource
  before_save :set_trainer_registration_time
  before_save :unauthenticate_orcid_if_changed
  after_save { ApicuronReport.safely(self) { record_apicuron_trainer_activity } }

  validates :firstname, :surname, :description, presence: true, if: :public?
  validates :website, url: true, http_url: { allow_inaccessible: true }, allow_blank: true

  after_validation :check_public
  after_commit :reindex_trainer, on: %i[create update]
  clean_array_fields(:expertise_academic, :expertise_technical, :fields,
                     :interest, :activity, :language, :social_media)
  update_suggestions(:expertise_technical, :interest)

  extend FriendlyId
  friendly_id :full_name, use: :slugged

  def self.facet_fields
    field_list = %w( full_name )
  end

  def full_name
    "#{firstname} #{surname}".strip
  end

  def merge(*others)
    Profile.transaction do
      attrs = attributes
      others.each do |other|
        other.attributes.each do |attr, value|
          if value.is_a?(Array)
            attrs[attr] ||= []
            attrs[attr] |= value
          elsif attrs[attr].blank?
            attrs[attr] = value
          end
        end
      end

      self.update(attrs)
    end
  end

  def authenticate_orcid(orcid)
    old_orcid = self.orcid
    existing = Profile.where(orcid: orcid, orcid_authenticated: true)
    self.orcid = orcid
    self.orcid_authenticated = true
    @authenticating_orcid = true
    out = save

    if out
      existing.each do |profile|
        next if profile == self
        profile.update_column(:orcid_authenticated, false)
      end
      PersonLinkWorker.perform_async([old_orcid, orcid].compact_blank)
    end

    out
  ensure
    @authenticating_orcid = false
  end

  def self.visible
    joins(:user).merge(User.visible)
  end

  # For autocomplete
  def self.starting_with(query)
    where('lower(firstname) LIKE ?', "#{query.downcase}%").or(where('lower(surname) LIKE ?', "#{query.downcase}%"))
  end

  def self.query(query, limit = nil)
    q = visible.where.not(orcid: nil).where(orcid_authenticated: true)
               .select(:id, :firstname, :surname, :orcid, :orcid_authenticated)
               .starting_with(query).distinct
    q = q.limit(limit) if limit
    q.order(firstname: :asc, surname: :asc, orcid: :asc)
  end

  def record_apicuron_trainer_activity
    return unless public? && ApicuronReport.activity_enabled?('register_as_a_trainer')

    timestamp = trainer_registered_at || created_at
    entity_uri = "#{TeSS::Config.base_url.chomp('/')}#{Rails.application.routes.url_helpers.trainer_path(self)}"
    ApicuronReport.record_activity(resource: self, participant: user, activity_term: 'register_as_a_trainer',
                                  timestamp: timestamp, entity_uri: entity_uri, approved: true)
  end

  private

  def check_public
    public ? self.type = 'Trainer' : self.type = 'Profile'
  end

  def should_generate_new_friendly_id?
    firstname_changed? or surname_changed?
  end

  # This is needed if the `public` status of the profile changes when it is already instantiated - it won't be cast
  # to a Trainer object and indexed by solr (only Trainer class is `searchable`).
  def reindex_trainer
    return unless TeSS::Config.solr_enabled
    becomes(Trainer).solr_index
  end

  def set_trainer_registration_time
    return unless public?

    self.trainer_registered_at ||= persisted? && public_in_database ? created_at : Time.current
  end

  def unauthenticate_orcid_if_changed
    self.orcid_authenticated = false if orcid_authenticated? && will_save_change_to_orcid? && !@authenticating_orcid
  end
end
