require 'test_helper'

class SourcePolicyTest < ActiveSupport::TestCase
  UserContext = Struct.new(:user, :request)

  setup do
    mock_images

    @source = sources(:approval_requested_source)
    @private_space = spaces(:private_space)
    @curator = users(:curator)
  end

  def policy_for(user, source = @source)
    SourcePolicy.new(UserContext.new(user, nil), source)
  end

  test 'curator can approve a source in a public space' do
    assert policy_for(@curator).approve?
  end

  test 'curator cannot approve a source in a private space unless they are its admin' do
    @source.update_columns(space_id: @private_space.id)

    refute policy_for(@curator).approve?

    @curator.space_roles.create!(space: @private_space, key: 'admin')
    assert policy_for(@curator).approve?
  end

  test 'site admin can approve a source in any space' do
    @source.update_columns(space_id: @private_space.id)

    assert policy_for(users(:admin)).approve?
  end

  test 'private space admin can approve a source from their private provider' do
    space_admin = users(:space_admin)
    space_admin.space_roles.find_or_create_by!(space: @private_space, key: 'admin')
    provider = content_providers(:goblet)
    provider.update!(space: @private_space)
    @source.update!(content_provider: provider, space: @private_space)

    assert policy_for(space_admin).approve?
  end
end
