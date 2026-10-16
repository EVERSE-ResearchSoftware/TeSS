class ContentProviderPolicy < ScrapedResourcePolicy
  class Scope < ApplicationPolicy::Scope
    def resolve
      scope.visible_in_space
    end
  end

  def shown?
    return false if record.space&.is_private && record.space != Space.current_space

    super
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
