require 'test_helper'

class ContentProvidersHelperTest < ActionView::TestCase
  include Pundit::Authorization
  include ContentProvidersHelper

  attr_accessor :current_user

  def pundit_user
    Pundit::CurrentContext.new(current_user, nil)
  end

  def policy_scope(resources)
    Pundit.policy_scope!(pundit_user, resources)
  end

  def policy(resource)
    Pundit.policy!(pundit_user, resource)
  end

  test 'visible resource counts match approval and space policies for every viewer' do
    private_space = spaces(:private_space)
    private_space.administrators << users(:space_admin)
    private_space.groups << groups(:one)
    groups(:one).users << users(:regular_user)
    material_scope = Material.where(id: [
      materials(:approved_material), materials(:requested_material),
      materials(:not_approved_material), materials(:requested_private_material)
    ])
    event_scope = Event.where(id: [events(:one), events(:two)])
    events(:one).update_columns(approval_status: 2, space_id: nil)
    events(:two).update_columns(approval_status: 1, space_id: private_space.id)

    with_settings(feature: { material_under_admin_approval: true, event_under_admin_approval: true }) do
      [Space.default, private_space].each do |space|
        Space.current_space = space
        [nil, users(:another_regular_user), users(:regular_user),
         users(:curator), users(:space_admin), users(:admin)].each do |viewer|
          self.current_user = viewer
          [material_scope, event_scope].each do |resources|
            expected = policy_scope(resources).count { |resource| policy(resource).shown? }
            assert_equal expected, visible_resource_count(resources), "#{space.title}: #{viewer&.username}"
          end
        end
      end
    end
  end

  test 'visible resource counts exclude disabled records and handle empty relations with approval off' do
    material = materials(:requested_material)
    event = events(:one)
    material.update_columns(visible: false)
    event.update_columns(visible: false)

    with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: false }) do
      assert_equal 0, visible_resource_count(Material.where(id: material))
      assert_equal 0, visible_resource_count(Event.where(id: event))
      assert_equal 0, visible_resource_count(Material.none)
      assert_equal 1, visible_resource_count(Material.where(id: materials(:not_approved_material)))
    end
  end
end
