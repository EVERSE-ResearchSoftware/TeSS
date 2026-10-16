module InSpace
  extend ActiveSupport::Concern

  included do
    belongs_to :space, optional: true

    if TeSS::Config.solr_enabled
      searchable do
        integer :space_id
      end
    end
  end

  def space= s
    return if s.default?
    super
  end

  class_methods do
    def visible_in_space(space = Space.current_space)
      private_space_ids = Space.where(is_private: true)
      private_space_ids = private_space_ids.where.not(id: space.id) unless space.default?
      where(space_id: nil).or(where.not(space_id: private_space_ids.select(:id)))
    end

    def in_current_space
      Space.current_space&.default? ? all : where(space_id: Space.current_space&.id)
    end
  end
end
