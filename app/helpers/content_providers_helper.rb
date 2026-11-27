# The helper for Content Providers
module ContentProvidersHelper
  def content_providers_info
    I18n.t('info.providers.description')
  end

  def visible_resource_count(resources)
    visible_resources(resources).count
  end

  def visible_resources(resources)
    resources = policy_scope(resources.not_disabled)
    return resources if current_user&.is_admin?

    resources.where(space_id: [nil, *ApplicationPolicy::Scope.accessible_space_ids(current_user)])
  end

  def visible_resource_items(items, model)
    visible = visible_resources(model.in_current_space)
    items.where(resource_id: visible.select(:id))
         .or(items.where.not(resource_id: model.select(:id)))
  end

  def resource_visibility_cache_key
    [
      Space.current_space&.id,
      TeSS::Config.feature['material_under_admin_approval'],
      TeSS::Config.feature['event_under_admin_approval'],
      ApplicationPolicy::Scope.accessible_space_ids(current_user).sort,
      current_user&.id,
      current_user&.is_admin?,
      current_user&.is_curator?,
      current_user&.space_roles&.pluck(:space_id, :key)&.sort,
      current_user&.groups&.pluck(:id)&.sort
    ]
  end
end
