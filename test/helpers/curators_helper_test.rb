require 'test_helper'

class CuratorsHelperTest < ActionView::TestCase
  include CuratorsHelper

  setup do
    @original_config = TeSS::Config.apicuron
    TeSS::Config.apicuron = @original_config.merge('enabled' => true)
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    @material = materials(:requested_material)
  end

  teardown do
    TeSS::Config.apicuron = @original_config
  end

  test 'requested resources show eligibility for credit upon approval' do
    assert_includes apicuron_credit_status(@material), 'eligible for credit upon approval'
  end

  test 'private and unverified registrations show ineligibility' do
    assert_includes apicuron_credit_status(materials(:requested_private_material)), 'not eligible'
    @user.profile.update_columns(orcid_authenticated: false)
    assert_includes apicuron_credit_status(@material.reload), 'not eligible'
  end

  test 'queued failed and submitted credits have distinct statuses' do
    @material.update!(approval_status: :approved)
    credit = @material.registration_apicuron_credit
    assert_includes apicuron_credit_status(@material), 'queued for submission'
    credit.update!(last_error: 'APICURON returned HTTP 503')
    assert_includes apicuron_credit_status(@material), 'submission failed'
    credit.update!(submitted_at: Time.current, last_error: nil)
    assert_includes apicuron_credit_status(@material), 'successfully credited'
  end

  test 'approved historical records indicate that backfill is needed' do
    assert_includes apicuron_credit_status(materials(:approved_material)), 'awaiting backfill'
  end

  test 'disabled integration and unsupported types have no status' do
    with_settings(apicuron: { enabled: false }) { assert_nil apicuron_credit_status(@material) }
    assert_nil apicuron_credit_status(sources(:first_source))
  end
end
