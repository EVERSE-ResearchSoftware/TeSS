require 'test_helper'

class CuratorsHelperTest < ActionView::TestCase
  include CuratorsHelper
  include ApplicationHelper
  include UsersHelper

  setup do
    @original_features = TeSS::Config.feature.deep_dup
    TeSS::Config.feature['material_under_admin_approval'] = true
    TeSS::Config.feature['apicuron']['enabled'] = true
    TeSS::Config.feature['apicuron']['admin_must_validate_before_sending_report'] = false
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    @material = materials(:requested_material)
  end

  teardown do
    TeSS::Config.feature = @original_features
  end

  test 'requested resources show eligibility for activity upon approval' do
    assert_includes apicuron_report_status(@material), 'Activity eligible upon resource approval'
  end

  test 'private and unverified registrations show ineligibility' do
    assert_includes apicuron_report_status(materials(:requested_private_material)), 'not eligible'
    @user.profile.update_columns(orcid_authenticated: false)
    assert_includes apicuron_report_status(@material.reload), 'not eligible'
  end

  test 'queued failed and submitted reports have distinct statuses' do
    @material.update!(approval_status: :approved)
    activity = @material.registration_apicuron_report
    assert_includes apicuron_report_status(@material), 'queued for submission'
    activity.update!(last_error: 'APICURON returned HTTP 503')
    assert_includes apicuron_report_status(@material), 'Submission failed'
    activity.update!(submitted_at: Time.current, last_error: nil)
    assert_includes apicuron_report_status(@material), 'Report successfully submitted'
  end

  test 'approved historical records indicate that backfill is needed' do
    assert_includes apicuron_report_status(materials(:approved_material)), 'awaiting backfill'
  end

  test 'status line is translated, has alt text and survives a resource without a profile' do
    status = apicuron_report_status(@material)
    assert_includes status, 'alt="APICURON"'
    assert_includes status, 'and shown in'
    @material.stub(:user, nil) do
      status = apicuron_report_status(@material)
      assert_includes status, 'not eligible'
    end
  end

  test 'disabled integration and unsupported types have no status' do
    with_apicuron_settings(apicuron: { enabled: false }) { assert_nil apicuron_report_status(@material) }
    assert_nil apicuron_report_status(sources(:first_source))
  end
end
