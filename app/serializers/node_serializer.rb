class NodeSerializer < ApplicationSerializer
  attributes :id, :slug, :name, :member_status, :country_code, :home_page, :staff, :twitter, :created_at, :updated_at

  has_many :content_providers

  def content_providers
    object.content_providers.visible_in_space
  end

  def staff
    object.staff.map do |staff|
      {
        name: staff.name,
        role: staff.role,
        email: staff.email
      }
    end
  end
end
