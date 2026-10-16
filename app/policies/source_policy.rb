class SourcePolicy < ScrapedResourcePolicy
  class Scope < ApplicationPolicy::Scope
    def resolve
      scope.where(content_provider_id: ContentProvider.visible_in_space.select(:id))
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
    administration?
  end

  def create?
    administration?
  end

  def approve?
    user_has_role?(:admin)
  end

  def request_approval?
    user_management?
  end

  private

  def administration? # Can edit sources for any content provider
    curators_and_admin
  end

  def user_management?
    if TeSS::Config.feature['user_source_creation']
      orig_manage?
    else
      false
    end
  end
end
