require 'test_helper'

class PrivateContentProvidersTest < ActionController::TestCase
  include Devise::Test::ControllerHelpers
  tests ContentProvidersController

  setup do
    mock_images
    @space = spaces(:private_space)
    @member = users(:regular_user)
    @space.groups << groups(:one)
    groups(:one).users << @member
    @space.administrators << users(:space_admin)
    @provider = content_providers(:goblet)
    @provider.update!(space: @space)
  end

  test 'registration associates a provider with its private space' do
    sign_in users(:space_admin)
    with_host(@space.host) do
      assert_difference('ContentProvider.count') do
        post :create, params: { content_provider: {
          title: 'Private provider', url: 'https://private-provider.example.org',
          content_provider_type: 'Organisation'
        } }
      end
      assert_redirected_to content_provider_path(assigns(:content_provider))
      assert_equal @space, assigns(:content_provider).space
    end
  end

  test 'public indexes hide private providers in every format' do
    [:html, :json, :json_api].each do |format|
      get :index, params: { format: format }
      assert_response :success
      refute_includes assigns(:content_providers), @provider
      refute_includes response.body, @provider.title
    end
  end

  test 'another public space cannot list or access a private provider even for a member' do
    sign_in @member
    with_host(spaces(:plants).host) do
      get :index
      assert_response :success
      refute_includes assigns(:content_providers), @provider

      get :show, params: { id: @provider }
      assert_response :forbidden
    end
  end

  test 'private provider detail is inaccessible outside its space in every format' do
    [nil, @member, users(:curator)].each do |user|
      sign_in user if user
      [:html, :json, :json_api].each do |format|
        get :show, params: { id: @provider, format: format }
        assert_response :forbidden
        refute_includes response.body, @provider.title
      end
      sign_out user if user
    end
  end

  test 'site admin can list and access private providers from the default space' do
    sign_in users(:admin)

    get :index
    assert_response :success
    assert_includes assigns(:content_providers), @provider

    [:html, :json, :json_api].each do |format|
      get :show, params: { id: @provider, format: format }
      assert_response :success
      assert_includes response.body, @provider.title
    end
  end

  test 'private space admin can list and access their providers from the default space' do
    sign_in users(:space_admin)

    get :index
    assert_response :success
    assert_includes assigns(:content_providers), @provider

    get :show, params: { id: @provider }
    assert_response :success
    assert_includes response.body, @provider.title
  end

  test 'provider grid counts materials visible to a private space admin' do
    provider = ContentProvider.create!(
      title: 'Private provider with one material',
      url: 'https://private-provider-with-material.example.org',
      content_provider_type: 'Organisation',
      user: users(:admin),
      space: @space
    )
    materials(:requested_private_material).update!(content_provider: provider)

    sign_in users(:space_admin)
    get :index

    assert_response :success
    assert_select 'li.masonry-brick', text: /#{provider.title}/ do
      assert_select 'strong', text: '1 training material'
    end
  end

  test 'private space member can list and access its providers' do
    sign_in @member
    with_host(@space.host) do
      get :index
      assert_response :success
      assert_includes assigns(:content_providers), @provider

      [:html, :json, :json_api].each do |format|
        get :show, params: { id: @provider, format: format }
        assert_response :success
        assert_includes response.body, @provider.title
      end
    end
  end

  test 'nonmember cannot access provider through the private host' do
    sign_in users(:another_regular_user)
    with_host(@space.host) do
      get :show, params: { id: @provider }
      assert_response :forbidden
    end
  end

  test 'duplicate lookup does not reveal a private provider from a public host' do
    sign_in @member
    post :check_exists, params: { format: :json, content_provider: { url: @provider.url } }
    assert_response :success
    assert_equal({}, JSON.parse(response.body))
  end

  test 'public provider pages and API relationships hide private materials and events' do
    public_provider = content_providers(:iann)
    material = materials(:good_material)
    event = events(:one)
    material.update_columns(space_id: @space.id, content_provider_id: public_provider.id)
    event.update_columns(space_id: @space.id, content_provider_id: public_provider.id)

    get :show, params: { id: public_provider }
    assert_response :success
    assert_select 'a[href=?]', material_path(material), count: 0
    assert_select 'a[href=?]', event_path(event), count: 0

    get :show, params: { id: public_provider, format: :json_api }
    assert_response :success
    relationships = JSON.parse(response.body).fetch('data').fetch('relationships')
    refute_includes relationships.fetch('materials').fetch('data').map { |r| r['id'] }, material.id.to_s
    refute_includes relationships.fetch('events').fetch('data').map { |r| r['id'] }, event.id.to_s
  end
end
