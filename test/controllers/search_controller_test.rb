require 'test_helper'

class SearchControllerTest < ActionController::TestCase

  include Devise::Test::ControllerHelpers

  setup do
    mock_images
  end

  test 'should get index' do
    with_settings(solr_enabled: true) do
      search_method = proc { |model| MockSearch.new(model.limit(3).to_a) }

      Sunspot.blockless_stub(:search, search_method) do
        get :index, params: { q: 'banana' }
        assert_response :success
        assert_not_empty assigns(:results)

        assert_select '#main-container ul.nav' do
          assert_select 'li:nth-child(1).active a[href=?]', '#events'
          assert_select 'li:nth-child(2) a[href=?]', '#materials'
          assert_select 'li:nth-child(3) a[href=?]', '#collections'
        end
      end
    end
  end

  test 'search result tabs should respect configured tab order' do
    with_settings(solr_enabled: true,
                  site: { tab_order: ['content_providers', 'materials', 'collections', 'events'] }) do
      search_method = proc { |model| MockSearch.new(model.limit(3).to_a) }

      Sunspot.blockless_stub(:search, search_method) do
        get :index, params: { q: 'banana' }
        assert_response :success
        assert_not_empty assigns(:results)

        assert_select '#main-container ul.nav' do
          assert_select 'li:nth-child(1).active a[href=?]', '#content_providers'
          assert_select 'li:nth-child(2) a[href=?]', '#materials'
          assert_select 'li:nth-child(3) a[href=?]', '#collections'
          assert_select 'li:nth-child(4) a[href=?]', '#events'
        end
      end
    end
  end

  test 'should restrict searches to current space' do
    plant_space = spaces(:plants)
    # Dummy class that records which `with` constraints were used in the search
    dummy_search = Class.new do
      attr_reader :constraints

      def initialize
        @constraints = Hash.new(:unset)
      end

      def clear
        @constraints.clear
      end

      def with(field, value = nil)
        @constraints[field] = value
        self
      end

      def method_missing(*args); self; end
    end

    search = dummy_search.new
    Sunspot.stub(:search, ->(_, &block) { search.instance_eval(&block); MockSearch.new([]) }) do
      # When not in a space, with spaces disabled, space constraint should be unset (show everything)
      with_settings(solr_enabled: true, feature: { spaces: false }) do
        get :index, params: { q: 'banana' }
        assert_response :success
        assert_equal :unset, search.constraints[:space_id]
      end

      search.clear
      # When not in a space, with spaces enabled, space constraint should be nil (show things in default space)
      with_settings(solr_enabled: true, feature: { spaces: true }) do
        get :index, params: { q: 'banana' }
        assert_response :success
        assert_nil search.constraints[:space_id]
      end

      with_host(plant_space.host) do
        search.clear
        # When in a space, with spaces enabled, space constraint should be that space's ID (show things in that space)
        with_settings(solr_enabled: true, feature: { spaces: true }) do
          get :index, params: { q: 'banana' }
          assert_response :success
          assert_equal plant_space.id, search.constraints[:space_id]
        end

        search.clear
        # When in a space, with spaces disabled, space constraint should be unset (show everything)
        with_settings(solr_enabled: true, feature: { spaces: false }) do
          get :index, params: { q: 'banana' }
          assert_response :success
          assert_equal :unset, search.constraints[:space_id]
        end
      end
    end
  end

  test 'global provider search excludes other private spaces' do
    constraints = []
    search_scope = Object.new
    search_scope.define_singleton_method(:without) do |field, value|
      constraints << [field, value]
    end
    search_scope.define_singleton_method(:with) { |*| }
    search_scope.define_singleton_method(:fulltext) { |*| }
    search_scope.define_singleton_method(:paginate) { |*| }
    search_scope.define_singleton_method(:current_user) { nil }
    search_scope.define_singleton_method(:search_params) { 'provider' }
    search_method = lambda do |model, &block|
      search_scope.instance_eval(&block) if model == ContentProvider
      MockSearch.new([])
    end

    with_settings(solr_enabled: true) do
      Sunspot.stub(:search, search_method) do
        get :index, params: { q: 'provider' }
        assert_response :success
        assert_includes constraints, [:space_id, [spaces(:private_space).id]]
      end
    end
  end

  test 'global resource searches apply approval and disabled filters before counting' do
    [Material, Event].each do |model|
      Sunspot.setup(model) do
        text :title
        string :approval_status
        integer :user_id
        integer :space_id
        boolean :visible
        boolean :failing
        boolean :shadowbanned
        boolean :unverified
        time :end if model == Event
      end
    end
    queries = {}
    search_method = lambda do |model, &block|
      queries[model] = Sunspot.new_search(model, &block).query.to_params if [Material, Event].include?(model)
      MockSearch.new([])
    end

    with_settings(solr_enabled: true, feature: {
      material_under_admin_approval: true, event_under_admin_approval: true
    }) do
      [nil, users(:another_regular_user), users(:regular_user), users(:curator), users(:admin)].each do |viewer|
        sign_in viewer if viewer
        Sunspot.stub(:search, search_method) { get :index, params: { q: 'training' } }
        assert_response :success
        [Material, Event].each do |model|
          filters = queries.fetch(model).fetch(:fq).join(' ')
          assert_includes filters, 'visible_b:true'
          if viewer&.is_admin?
            refute_includes filters, 'approval_status_s'
          else
            assert_includes filters, 'approval_status_s:Approved'
            assert_includes filters, "user_id_i:#{viewer.id}" if viewer
          end
        end
        sign_out viewer if viewer
      end
      with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: false }) do
        Sunspot.stub(:search, search_method) { get :index, params: { q: 'training' } }
        [Material, Event].each do |model|
          refute_includes queries.fetch(model).fetch(:fq).join(' '), 'approval_status_s'
        end
      end
    end
  end
end
