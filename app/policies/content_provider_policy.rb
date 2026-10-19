class ContentProviderPolicy < ScrapedResourcePolicy
  class Scope < ApplicationPolicy::Scope
    def resolve
      return scope.all if user&.is_admin?

      visible = scope.visible_in_space
      return visible unless user

      admin_space_ids = user.space_roles.where(key: 'admin').pluck(:space_id)
      if admin_space_ids.any?
        visible = visible.or(scope.where(space_id: admin_space_ids))
      end
      visible
    end
  end

  def show?
    shown? && super
  end

  def manage?
    shown? && (super || user&.has_space_role?(record.space, :admin))
  end

  def create_source?
    shown? && ((TeSS::Config.feature['user_source_creation'] && manage?) ||
      user_has_role?(:admin, :curator))
  end
end
