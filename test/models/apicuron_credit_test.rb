require 'test_helper'

class ApicuronCreditTest < ActiveSupport::TestCase
  setup do
    @original_config = TeSS::Config.apicuron
    TeSS::Config.apicuron = @original_config.merge('enabled' => true)
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
  end

  teardown do
    TeSS::Config.apicuron = @original_config
  end

  test 'approved registrations queue one immutable report for materials and events' do
    with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: false }) do
      [Material, Event].each do |klass|
        record = create_resource(klass)
        credit = record.registration_apicuron_credit
        assert_equal "register_#{klass.model_name.singular}", credit.activity_term
        assert_equal @user, credit.curator
        assert credit.approved_at
        assert_nil credit.submitted_at
        assert_equal record.created_at.utc.iso8601(3), credit.report['timestamp']
        assert_equal 'everse-tess', credit.report['resource_id']
        assert_equal @user.profile.orcid, credit.report['curator_orcid']
        assert_equal "#{TeSS::Config.base_url}#{Rails.application.routes.url_helpers.polymorphic_path(record)}",
                     credit.report['entity_uri']
        report = credit.report
        assert_no_difference('ApicuronCredit.count') { record.update!(title: 'Changed title') }
        assert_equal report, credit.reload.report
      end
    end
  end

  test 'registration waits for approval and credits the submitter rather than approving admin' do
    with_settings(feature: { material_under_admin_approval: true, event_under_admin_approval: true }) do
      [Material, Event].each do |klass|
        User.current_user = @user
        record = create_resource(klass)
        credit = record.registration_apicuron_credit
        assert record.approval_requested?
        assert_nil credit.approved_at
        assert_not_includes ApicuronCredit.pending, credit

        User.current_user = users(:admin)
        assert_no_difference('ApicuronCredit.count') { record.update!(approval_status: :approved) }
        assert credit.reload.approved_at
        assert_equal @user, credit.curator
        assert_equal @user.profile.orcid, credit.report['curator_orcid']
      end
    end
  end

  test 'editing and reapproving does not generate another registration credit or revoke eligibility' do
    with_settings(feature: { material_under_admin_approval: true }) do
      User.current_user = @user
      record = create_resource(Material)
      record.update!(approval_status: :approved)
      credit = record.registration_apicuron_credit.reload
      first_approval = credit.approved_at
      report = credit.report

      assert_no_difference('ApicuronCredit.count') do
        record.update!(title: 'An edit needing reapproval')
        assert record.approval_requested?
        assert_includes ApicuronCredit.pending, credit
        record.update!(approval_status: :approved)
        record.update!(approval_status: :not_approved)
      end
      assert_equal first_approval, credit.reload.approved_at
      assert_equal report, credit.report
    end
  end

  test 'no credit is recorded when the integration is disabled' do
    with_settings(apicuron: { enabled: false }) do
      assert_no_difference('ApicuronCredit.count') { create_resource(Material) }
    end
  end

  test 'unauthenticated or missing ORCIDs do not block registration or generate credits' do
    @user.profile.update_columns(orcid_authenticated: false)
    assert_no_difference('ApicuronCredit.count') { create_resource(Material) }
    @user.profile.update_columns(orcid: nil, orcid_authenticated: true)
    assert_no_difference('ApicuronCredit.count') { create_resource(Event) }
  end

  test 'private-space registrations are excluded and public-space reports use the space host' do
    Space.current_space = spaces(:private_space)
    assert_no_difference('ApicuronCredit.count') { create_resource(Material, space: spaces(:private_space)) }

    record = create_resource(Material, space: spaces(:astro))
    credit = record.registration_apicuron_credit
    assert_equal "#{spaces(:astro).url}#{Rails.application.routes.url_helpers.material_path(record)}",
                 credit.report['entity_uri']
  end

  test 'source-associated and scraped resources are excluded even when their owner has an ORCID' do
    assert_no_difference('ApicuronCredit.count') do
      create_resource(Material, last_scraped_by_source: sources(:first_source))
      create_resource(Event, last_scraped: Time.current)
      create_resource(Material, scraper_record: true)
    end
  end

  test 'scraper and default users are excluded' do
    %w[scraper_user default_user].each do |role|
      @user.role = Role.fetch(role)
      assert_no_difference('ApicuronCredit.count') { create_resource(Material) }
    end
  end

  test 'registration and its credit roll back together' do
    assert_no_difference('ApicuronCredit.count') do
      Material.transaction do
        create_resource(Material)
        raise ActiveRecord::Rollback
      end
    end
  end

  test 'credit identity is enforced by a unique database index' do
    credit = create_resource(Material).registration_apicuron_credit
    assert_raises(ActiveRecord::RecordNotUnique) do
      ApicuronCredit.transaction(requires_new: true) { credit.dup.save! }
    end
  end

  test 'other activities can use the reusable credit method with their own actor and time' do
    record = create_resource(Material)
    timestamp = record.created_at + 1.hour
    credit = record.apicuron_credit(activity_term: 'edit_material', curator: @user, timestamp: timestamp, approved: true)
    assert_equal 'edit_material', credit.report['activity_term']
    assert_equal timestamp.utc.iso8601(3), credit.report['timestamp']
    assert_equal 2, record.apicuron_credits.count
    assert_no_difference('ApicuronCredit.count') do
      record.apicuron_credit(activity_term: 'edit_material', curator: @user, timestamp: timestamp, approved: true)
    end
  end

  test 'backfill discovers approved existing records and is idempotent' do
    record = materials(:approved_material)
    assert_empty record.apicuron_credits
    ApicuronCredit.backfill!
    credit = record.reload.registration_apicuron_credit
    assert credit.approved_at
    assert_equal record.created_at.utc.iso8601(3), credit.report['timestamp']
    assert_nil materials(:requested_material).registration_apicuron_credit
    assert_nil materials(:requested_private_material).registration_apicuron_credit
    assert_no_difference('ApicuronCredit.count') { ApicuronCredit.backfill! }
  end

  test 'backfill credits earlier registrations after the owner authenticates their ORCID' do
    @user.profile.update_columns(orcid_authenticated: false)
    with_settings(feature: { material_under_admin_approval: false }) do
      record = create_resource(Material)
      assert_nil record.registration_apicuron_credit
      @user.profile.update_columns(orcid_authenticated: true)
      ApicuronCredit.backfill!
      assert record.reload.registration_apicuron_credit.approved_at
    end
  end

  test 'backfill excludes ingested and private records' do
    record = materials(:approved_material)
    record.update_columns(last_scraped_by_id: sources(:first_source).id)
    private_record = materials(:requested_private_material)
    private_record.update_columns(approval_status: Material::APPROVAL_STATUS_CODES[:approved])
    ApicuronCredit.backfill!
    assert_empty record.reload.apicuron_credits
    assert_empty private_record.reload.apicuron_credits
  end

  test 'submitted ledger survives deletion of the resource' do
    record = create_resource(Material)
    credit = record.registration_apicuron_credit
    credit.update!(submitted_at: Time.current)
    assert_no_difference('ApicuronCredit.count') { record.destroy! }
    assert credit.reload.submitted_at
  end

  private

  def create_resource(klass, **attributes)
    klass.create!({ title: 'APICURON test resource', description: 'Training resource',
                    url: 'https://example.org/training', user: @user }.merge(attributes))
  end
end
