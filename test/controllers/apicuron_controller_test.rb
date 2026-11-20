require 'test_helper'

class ApicuronControllerTest < ActionController::TestCase
  include Devise::Test::ControllerHelpers

  setup do
    mock_images
    @admin = users(:admin)
    @participant = users(:regular_user)
    @participant.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    sign_in @admin
  end

  test 'only site admins may view or validate activities' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      [users(:curator), users(:private_space_owner), @participant, nil].each do |user|
        sign_out :user
        sign_in user if user
        get :index
        assert_response :forbidden
        post :validate_activities, params: { report_ids: [activity.id] }
        user ? assert_response(:forbidden) : assert_redirected_to(new_user_session_path)
        assert_nil activity.reload.validated_at
      end
    end
  end

  test 'disabled reporting is unavailable even to admins' do
    get :index
    assert_response :not_found
  end

  test 'dashboard lists activities separately from resource approval and filters status and participant' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      waiting = materials(:requested_material).record_apicuron_activity
      get :index
      assert_response :success
      assert_select "#apicuron_report_#{activity.id} .apicuron-awaiting_validation", count: 1
      assert_select "#apicuron_report_#{waiting.id}", count: 1
      assert_select 'select#status[onchange="this.form.submit()"]', count: 1
      assert_select 'select#activity_term[onchange="this.form.submit()"]', count: 1
      assert_select 'select#participant_id[onchange="this.form.submit()"]', count: 1
      assert_select 'form[action="/curate/apicuron"] input[type=submit]', count: 0
      assert_select 'form[action="/curate/apicuron"] form', count: 0
      assert_select 'a[title="Reset filters"]', text: /Reset filters/
      assert_select 'form[action="/curate/apicuron/validate"] .curator-floating-actions input[type=submit]',
                    value: 'Validate selected activities'

      get :index, params: { status: 'awaiting_approval' }
      assert_select "#apicuron_report_#{waiting.id}", count: 1

      waiting.update!(awaiting_apicuron_authentication: true)
      get :index, params: { status: 'awaiting_apicuron_authentication' }
      assert_select "#apicuron_report_#{waiting.id} .apicuron-awaiting_apicuron_authentication", count: 1
      assert_select "#apicuron_report_#{activity.id}", count: 0

      get :index, params: { status: 'all', activity_term: 'register_event' }
      assert_select 'tbody tr', count: 0
      get :index, params: { status: 'all', participant_id: users(:another_regular_user).id }
      assert_select 'tbody tr', count: 0
    end
  end

  test 'site admin validates selected activities with an audit trail but no immediate network request' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      waiting = materials(:requested_material).record_apicuron_activity
      post :validate_activities, params: { report_ids: [activity.id, activity.id] }
      assert_redirected_to curate_apicuron_path
      assert activity.reload.validated_at
      assert_equal @admin, activity.validated_by
      assert_nil activity.submitted_at
      assert_nil waiting.reload.validated_at
      assert_not_requested :post, ApicuronReport.configuration['endpoint']
      get :index, params: { status: 'pending' }
      assert_select "#apicuron_report_#{activity.id} .apicuron-queued", count: 1
    end
  end

  test 'invalid selections roll back the entire validation without a success notice' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      waiting = materials(:requested_material).record_apicuron_activity
      post :validate_activities, params: { report_ids: [activity.id, waiting.id] }
      assert_redirected_to curate_apicuron_path
      assert flash[:alert].present?
      assert_nil activity.reload.validated_at
      assert_nil waiting.reload.validated_at
    end
  end

  test 'missing selection reports an error' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      post :validate_activities
      assert_redirected_to curate_apicuron_path
      assert flash[:alert].present?
    end
  end

  test 'private or submitted activities cannot be validated' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      activity.resource.update_columns(space_id: spaces(:private_space).id)
      post :validate_activities, params: { report_ids: [activity.id] }
      assert flash[:alert].present?
      assert_nil activity.reload.validated_at
      activity.update!(submitted_at: Time.current)
      post :validate_activities, params: { report_ids: [activity.id] }
      assert flash[:alert].present?
    end
  end

  test 'validation keeps the dashboard filters and tolerates stale activity ids' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      post :validate_activities, params: { report_ids: [activity.id, 0], status: 'pending', participant_id: '' }
      assert_redirected_to curate_apicuron_path(status: 'pending')
      assert flash[:alert].present?
      assert_nil activity.reload.validated_at
    end
  end

  test 'participant filter lists only users with an APICURON report' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      activity = materials(:approved_material).record_apicuron_activity
      get :index
      assert_select 'select#participant_id option[value=?]', activity.participant_id.to_s, count: 1
      assert_select 'select#participant_id option[value=?]', users(:another_regular_user).id.to_s, count: 0
    end
  end

  test 'trainer reports render even after the profile is no longer public' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      trainer = profiles(:trainer_one_profile)
      activity = trainer.record_apicuron_trainer_activity
      get :index
      assert_response :success
      assert_select "#apicuron_report_#{activity.id}", count: 1
      trainer.update_columns(public: false, type: 'Profile')
      get :index
      assert_response :success
      assert_select "#apicuron_report_#{activity.id} .apicuron-ineligible", count: 1
    end
  end
end
