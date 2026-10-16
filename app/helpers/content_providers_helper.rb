# The helper for Content Providers
module ContentProvidersHelper
  def content_providers_info
    I18n.t('info.providers.description')
  end

  def visible_resource_count(resources)
    policy_scope(resources).includes(:space).count do |resource|
      policy(resource).shown?
    end
  end

  def resource_visibility_cache_key
    return unless current_user

    [
      current_user.id,
      current_user.is_admin?,
      current_user.is_curator?,
      current_user.space_roles.pluck(:space_id, :key).sort,
      current_user.groups.pluck(:id).sort
    ]
  end
end
