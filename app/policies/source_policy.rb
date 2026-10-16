class SourcePolicy < ScrapedResourcePolicy
  class Scope < ApplicationPolicy::Scope
    def resolve
      return scope.all if user&.is_admin?

      providers = ContentProvider.visible_in_space
      sources = scope.visible_in_space
      if user
        admin_space_ids = user.space_roles.where(key: 'admin').pluck(:space_id)
        providers = providers.or(ContentProvider.where(space_id: admin_space_ids))
        sources = sources.or(scope.where(space_id: admin_space_ids)) if admin_space_ids.any?
      end

      sources.where(content_provider_id: providers.select(:id))
    end
  end

  def show?
    user_management? || administration?
  end

  alias_method :orig_manage?, :manage?
  def manage?
    (user_management? && !@record.approval_requested?) || administration?
  end

  def index?
    administration? || user&.has_role_in_any_space?('admin')
  end

  def create?
    administration?
  end

  def approve?
    return false unless user
    return true if user.is_admin?

    space = source_space
    return true if space && user.has_space_role?(space, 'admin')

    user.is_curator? && (space.nil? || !space.is_private)
  end

  def request_approval?
    user_management?
  end

  private

  def administration? # Can edit sources for any content provider
    curators_and_admin || (source_space && user&.has_space_role?(source_space, 'admin'))
  end

  def user_management?
    if TeSS::Config.feature['user_source_creation']
      orig_manage?
    else
      false
    end
  end

  def source_space
    record.space if record.respond_to?(:space)
  end
end
