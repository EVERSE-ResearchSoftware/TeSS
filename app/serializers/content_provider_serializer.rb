class ContentProviderSerializer < ApplicationSerializer
  attributes :id, :slug, :title, :description, :url, :image_url, :keywords, :created_at, :updated_at, :contact

  has_many :events
  has_many :materials

  def events
    policy_scope(object.events.visible_in_space.in_current_space)
  end

  def materials
    policy_scope(object.materials.visible_in_space.in_current_space)
  end
end
