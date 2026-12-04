require 'test_helper'

class ApicuronReportTest < ActiveSupport::TestCase
  setup do
    mock_images
    stub_request(:any, 'http://example.com').to_return(status: 200, body: 'hi')
    stub_request(:any, 'https://library.brown.edu/info/hay/carberry/').to_return(status: 200, body: 'hi')
    @original_features = TeSS::Config.feature.deep_dup
    TeSS::Config.feature['material_under_admin_approval'] = true
    TeSS::Config.feature['event_under_admin_approval'] = true
    TeSS::Config.feature['apicuron']['enabled'] = true
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
  end

  teardown do
    TeSS::Config.feature = @original_features
  end

  test 'approved registrations queue one immutable report for materials and events' do
    User.current_user = users(:admin)
    with_settings(feature: { material_under_admin_approval: true, event_under_admin_approval: true }) do
      [Material, Event].each do |klass|
        record = create_resource(klass, approval_status: :approved)
        activity = record.registration_apicuron_report
        assert_equal "register_#{klass.model_name.singular}", activity.activity_term
        assert_equal @user, activity.participant
        assert activity.approved_at
        assert_nil activity.submitted_at
        assert_equal record.created_at.utc.iso8601(3), activity.report['timestamp']
        assert_equal 'tess', activity.report['resource_id']
        assert_equal @user.profile.orcid, activity.report['curator_orcid']
        assert_equal "#{TeSS::Config.base_url}#{Rails.application.routes.url_helpers.polymorphic_path(record)}",
                     activity.report['entity_uri']
        report = activity.report
        assert_no_difference('ApicuronReport.count') { record.update!(title: 'Changed title') }
        assert_equal report, activity.reload.report
      end
    end
  end

  test 'registration waits for approval and reports the submitter rather than approving admin' do
    with_settings(feature: { material_under_admin_approval: true, event_under_admin_approval: true }) do
      [Material, Event].each do |klass|
        User.current_user = @user
        record = create_resource(klass)
        activity = record.registration_apicuron_report
        assert record.approval_requested?
        assert_nil activity.approved_at
        assert_not_includes ApicuronReport.pending, activity

        User.current_user = users(:admin)
        assert_no_difference('ApicuronReport.count') { record.update!(approval_status: :approved) }
        assert activity.reload.approved_at
        assert_equal @user, activity.participant
        assert_equal @user.profile.orcid, activity.report['curator_orcid']
      end
    end
  end

  test 'editing and reapproving does not generate another registration activity or revoke eligibility' do
    with_settings(feature: { material_under_admin_approval: true }) do
      User.current_user = @user
      record = create_resource(Material)
      record.update!(approval_status: :approved)
      activity = record.registration_apicuron_report.reload
      first_approval = activity.approved_at
      report = activity.report

      assert_no_difference('ApicuronReport.count') do
        record.update!(title: 'An edit needing reapproval')
        assert record.approval_requested?
        assert_includes ApicuronReport.pending, activity
        record.update!(approval_status: :approved)
        record.update!(approval_status: :not_approved)
      end
      assert_equal first_approval, activity.reload.approved_at
      assert_equal report, activity.report
    end
  end

  test 'no activity is recorded when the integration is disabled' do
    with_apicuron_settings(apicuron: { enabled: false }) do
      assert_no_difference('ApicuronReport.count') { create_resource(Material) }
    end
  end

  test 'unauthenticated or missing ORCIDs do not block registration or generate reports' do
    @user.profile.update_columns(orcid_authenticated: false)
    assert_no_difference('ApicuronReport.count') { create_resource(Material) }
    @user.profile.update_columns(orcid: nil, orcid_authenticated: true)
    assert_no_difference('ApicuronReport.count') { create_resource(Event) }
  end

  test 'private-space registrations are excluded and public-space reports use the TeSS base URL' do
    Space.current_space = spaces(:private_space)
    assert_no_difference('ApicuronReport.count') { create_resource(Material, space: spaces(:private_space)) }

    record = create_resource(Material, space: spaces(:astro))
    activity = record.registration_apicuron_report
    assert_equal "#{TeSS::Config.base_url}#{Rails.application.routes.url_helpers.material_path(record)}",
                 activity.report['entity_uri']
  end

  test 'source-associated and scraped resources are excluded even when their owner has an ORCID' do
    assert_no_difference('ApicuronReport.count') do
      create_resource(Material, last_scraped_by_source: sources(:first_source))
      create_resource(Event, last_scraped: Time.current)
      create_resource(Material, scraper_record: true)
    end
  end

  test 'scraper and default users are excluded' do
    %w[scraper_user default_user].each do |role|
      @user.role = Role.fetch(role)
      assert_no_difference('ApicuronReport.count') { create_resource(Material) }
    end
  end

  test 'registration and its activity roll back together' do
    assert_no_difference('ApicuronReport.count') do
      Material.transaction do
        create_resource(Material)
        raise ActiveRecord::Rollback
      end
    end
  end

  test 'activity identity is enforced by a unique database index' do
    activity = create_resource(Material).registration_apicuron_report
    assert_raises(ActiveRecord::RecordNotUnique) do
      ApicuronReport.transaction(requires_new: true) { activity.dup.save! }
    end
  end

  test 'activity identity includes the participant and unsupported terms are not reported' do
    record = create_resource(Material)
    timestamp = record.created_at + 1.hour
    participant = users(:another_regular_user)
    participant.profile.update_columns(orcid: '0000-0001-5109-3700', orcid_authenticated: true)
    activity = record.apicuron_report(activity_term: 'register_material', participant: participant, timestamp: timestamp, approved: true)
    assert_equal 'register_material', activity.report['activity_term']
    assert_equal timestamp.utc.iso8601(3), activity.report['timestamp']
    assert_equal 2, record.apicuron_reports.count
    assert_no_difference('ApicuronReport.count') do
      record.apicuron_report(activity_term: 'register_material', participant: participant, timestamp: timestamp, approved: true)
    end
    assert_nil record.apicuron_report(activity_term: 'curated_by_editing')
  end

  test 'backfill discovers approved existing records and is idempotent' do
    record = materials(:approved_material)
    assert_empty record.apicuron_reports
    ApicuronReport.backfill!
    activity = record.reload.registration_apicuron_report
    assert activity.approved_at
    assert_equal record.created_at.utc.iso8601(3), activity.report['timestamp']
    assert_nil materials(:requested_material).registration_apicuron_report
    assert_nil materials(:requested_private_material).registration_apicuron_report
    assert_no_difference('ApicuronReport.count') { ApicuronReport.backfill! }
  end

  test 'backfill reports earlier registrations after the owner authenticates their ORCID' do
    @user.profile.update_columns(orcid_authenticated: false)
    with_settings(feature: { material_under_admin_approval: true }) do
      record = create_resource(Material)
      record.update!(approval_status: :approved)
      assert_nil record.registration_apicuron_report
      @user.profile.update_columns(orcid_authenticated: true)
      ApicuronReport.backfill!
      assert record.reload.registration_apicuron_report.approved_at
    end
  end

  test 'backfill excludes ingested and private records' do
    record = materials(:approved_material)
    record.update_columns(last_scraped_by_id: sources(:first_source).id)
    private_record = materials(:requested_private_material)
    private_record.update_columns(approval_status: Material::APPROVAL_STATUS_CODES[:approved])
    ApicuronReport.backfill!
    assert_empty record.reload.apicuron_reports
    assert_empty private_record.reload.apicuron_reports
  end

  test 'submitted ledger survives deletion of the resource' do
    record = create_resource(Material)
    activity = record.registration_apicuron_report
    activity.update!(submitted_at: Time.current)
    assert_no_difference('ApicuronReport.count') { record.destroy! }
    assert activity.reload.submitted_at
  end

  test 'each registration requires its own resource approval feature' do
    with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: true }) do
      assert_no_difference('ApicuronReport.count') { create_resource(Material) }
      assert_difference('ApicuronReport.count', 1) { create_resource(Event) }
    end
  end

  test 'individual activity terms can be disabled independently' do
    with_apicuron_settings(apicuron: { activity_terms: { register_material: { enabled: false } } }) do
      assert_no_difference('ApicuronReport.count') { create_resource(Material) }
      assert_difference('ApicuronReport.count', 1) { create_resource(Event) }
    end
  end

  test 'deferred activity terms cannot be reported even if configured as enabled' do
    with_apicuron_settings(apicuron: { activity_terms: { curated_by_accepting: { enabled: true } } }) do
      record = create_resource(Material)
      assert_no_difference('ApicuronReport.count') { assert_nil record.apicuron_report(activity_term: 'curated_by_accepting') }
    end
  end

  test 'changing ownership does not change the participant of a captured registration activity' do
    record = create_resource(Material)
    original = record.registration_apicuron_report
    another_user = users(:another_regular_user)
    another_user.profile.update_columns(orcid: '0000-0001-5109-3700', orcid_authenticated: true)
    assert_no_difference('ApicuronReport.count') { record.update!(user: another_user, approval_status: :approved) }
    assert_equal @user, original.reload.participant
    assert original.approved_at
  end

  test 'first public trainer registration is reportable without resource approval flags' do
    with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: false }) do
      profile = @user.profile
      assert_difference('ApicuronReport.count', 1) do
        profile.update!(public: true, firstname: 'Test', surname: 'Trainer', description: 'Available trainer')
      end
      activity = profile.apicuron_reports.first
      timestamp = profile.reload.trainer_registered_at
      assert_equal 'register_as_a_trainer', activity.activity_term
      assert_equal 'Profile', activity.resource_type
      assert activity.approved_at
      assert_nil activity.validated_at
      assert_equal timestamp, activity.occurred_at
      assert_equal "#{TeSS::Config.base_url}#{Rails.application.routes.url_helpers.trainer_path(profile)}",
                   activity.report['entity_uri']
      assert_no_difference('ApicuronReport.count') do
        profile.update!(public: false)
        profile.update!(public: true)
      end
      assert_equal timestamp, profile.reload.trainer_registered_at
    end
  end

  test 'trainer backfill uses historical creation time and remains idempotent after subsequent profile saves' do
    profile = profiles(:trainer_one_profile)
    assert_nil profile.trainer_registered_at
    ApicuronReport.backfill!
    activity = profile.apicuron_reports.first
    assert_equal profile.created_at, activity.occurred_at
    assert_no_difference('ApicuronReport.count') do
      profile.update!(description: 'Updated trainer description')
      ApicuronReport.backfill!
    end
  end

  test 'trainer registration time survives late ORCID authentication and remains independently configurable' do
    profile = @user.profile
    profile.update_columns(orcid_authenticated: false)
    assert_no_difference('ApicuronReport.count') do
      profile.update!(public: true, firstname: 'Late', surname: 'Trainer', description: 'Available trainer')
    end
    timestamp = profile.reload.trainer_registered_at
    profile.update_columns(orcid_authenticated: true)
    with_apicuron_settings(apicuron: { activity_terms: { register_as_a_trainer: { enabled: false } } }) do
      assert_no_difference('ApicuronReport.count') { profile.record_apicuron_trainer_activity }
    end
    activity = profile.record_apicuron_trainer_activity
    assert_equal timestamp, activity.occurred_at
    assert_equal profile.orcid, activity.report['curator_orcid']
  end

  test 'admin validation requires a site admin and resource approval' do
    activity = create_resource(Material).registration_apicuron_report
    assert_raises(Pundit::NotAuthorizedError) { activity.validate_for_submission!(users(:curator)) }
    assert_raises(ActiveRecord::RecordInvalid) { activity.validate_for_submission!(users(:admin)) }
    activity.resource.update!(approval_status: :approved)
    activity.reload.validate_for_submission!(users(:admin))
    assert activity.reload.validated_at
    assert_raises(ActiveRecord::RecordInvalid) { activity.validate_for_submission!(users(:admin)) }
  end

  test 'a failing APICURON hook never prevents saving a resource or profile' do
    failing = -> { ApicuronReport.connection.execute('SELECT * FROM missing_apicuron_table') }
    material = Material.new(title: 'Hook material', description: 'Training', url: 'https://example.org/hook', user: @user)
    material.stub(:record_apicuron_activity, failing) { assert material.save }
    assert Material.exists?(material.id)

    profile = @user.profile
    profile.stub(:record_apicuron_trainer_activity, failing) { assert profile.update(description: 'Still saved') }
    assert_equal 'Still saved', profile.reload.description
  end

  private

  def create_resource(klass, **attributes)
    klass.create!({ title: 'APICURON test resource', description: 'Training resource',
                    url: 'https://example.org/training', user: @user }.merge(attributes))
  end
end
