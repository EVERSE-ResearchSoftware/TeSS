require 'test_helper'

class ApicuronReportWorkerTest < ActiveSupport::TestCase
  setup do
    @original_features = TeSS::Config.feature.deep_dup
    TeSS::Config.feature['apicuron']['enabled'] = true
    TeSS::Config.feature['apicuron']['submit_per_user'] = false
    TeSS::Config.feature['apicuron']['admin_must_validate_before_sending_report'] = false
    TeSS::Config.feature['material_under_admin_approval'] = true
    TeSS::Config.feature['event_under_admin_approval'] = true
    @original_key = ENV['APICURON_API_KEY']
    ENV['APICURON_API_KEY'] = 'test-apicuron-key'
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    User.current_user = users(:admin)
    with_settings(feature: { material_under_admin_approval: true, event_under_admin_approval: true }) do
      @material = Material.create!(title: 'Reported material', description: 'Training',
                                   url: 'https://example.org/material', user: @user, approval_status: :approved)
      @event = Event.create!(title: 'Reported event', url: 'https://example.org/event', user: @user, approval_status: :approved)
    end
    @reports = [@material.registration_apicuron_report, @event.registration_apicuron_report]
    @endpoint = TeSS::Config.feature["apicuron"]['endpoint']
  end

  teardown do
    TeSS::Config.feature = @original_features
    ENV['APICURON_API_KEY'] = @original_key
  end

  test 'submits both activity types together using the exact v2 contract' do
    request = stub_request(:post, @endpoint).with do |sent_request|
      @sent_body = sent_request.body
      @sent_headers = sent_request.headers
      true
    end.to_return(status: 200)

    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    payload = JSON.parse(@sent_body)
    assert_equal %w[delete_all reports], payload.keys.sort
    assert_equal ['string'], payload['delete_all']
    assert_equal @reports.map(&:report), payload['reports']
    assert_equal '*/*', @sent_headers['Accept']
    assert_equal '2', @sent_headers['Version']
    assert_match(/\Abearer .+\z/i, @sent_headers['Authorization'])
    assert_equal 'application/json', @sent_headers['Content-Type']
    @reports.each do |activity|
      assert activity.reload.submitted_at
      assert activity.last_attempted_at
      assert_nil activity.last_error
    end
    assert @user.profile.reload.apicuron_authenticated?
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
  end

  test 'submits reports in separate requests per ORCID when enabled' do
    second_user = users(:another_regular_user)
    second_orcid = '0000-0001-5109-3700'
    second_user.profile.update_columns(orcid: second_orcid, orcid_authenticated: true)
    source_report = @reports.last
    timestamp = Time.current
    second_report = @event.apicuron_reports.create!(
      participant: second_user, activity_term: 'register_event', occurred_at: timestamp, approved_at: Time.current,
      report: source_report.report.merge('curator_orcid' => second_orcid, 'timestamp' => timestamp.utc.iso8601(3))
    )
    request_bodies = []
    request = stub_request(:post, @endpoint).to_return do |sent_request|
      request_bodies << JSON.parse(sent_request.body)
      { status: 200 }
    end

    with_apicuron_settings(apicuron: { submit_per_user: true }) { ApicuronReportWorker.new.perform }

    assert_requested request, times: 2
    assert_equal [
      [@user.profile.orcid, @user.profile.orcid],
      [second_orcid]
    ], request_bodies.map { |body| body['reports'].map { |report| report['curator_orcid'] } }
    assert_equal [@reports.first, @reports.last].map(&:report), request_bodies.first['reports']
    assert_equal [second_report.report], request_bodies.last['reports']
    (@reports + [second_report]).each { |activity| assert activity.reload.submitted_at }
  end

  test 'an ORCID checksum validation failure marks only the indexed report as awaiting authentication' do
    profile = @user.profile
    profile.update_column(:apicuron_authenticated, true)
    invalid_orcid = @reports.first.report['curator_orcid']
    stub_request(:post, @endpoint).to_return(
      status: 400,
      body: {
        message: ["reports.0.Failed Orcid Checksum validation on (#{invalid_orcid})"],
        error: 'Bad Request',
        statusCode: 400
      }.to_json
    )

    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }

    assert @reports.first.reload.awaiting_apicuron_authentication?
    assert_equal :awaiting_apicuron_authentication, @reports.first.delivery_status
    refute @reports.last.reload.awaiting_apicuron_authentication?
    refute profile.reload.apicuron_authenticated?
  end

  test 'successful delivery clears awaiting authentication and marks the profile authenticated' do
    @reports.each { |activity| activity.update!(awaiting_apicuron_authentication: true) }
    @user.profile.update_column(:apicuron_authenticated, false)
    stub_request(:post, @endpoint).to_return(status: 200)

    ApicuronReportWorker.new.perform

    @reports.each { |activity| refute activity.reload.awaiting_apicuron_authentication? }
    assert @user.profile.reload.apicuron_authenticated?
  end

  test 'reports older registrations and late approvals rather than filtering to today' do
    @reports.first.update!(occurred_at: 1.month.ago)
    request = stub_request(:post, @endpoint).to_return(status: 201)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert @reports.first.reload.submitted_at
  end

  test 'requested resources are not sent before first approval' do
    @reports.each { |activity| activity.update!(approved_at: nil) }
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
    @reports.each { |activity| assert_nil activity.reload.submitted_at }
  end

  test 'a resource needing reapproval is still submitted after its first approval' do
    @material.update_columns(approval_status: Material::APPROVAL_STATUS_CODES[:requested])
    request = stub_request(:post, @endpoint).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert @reports.first.reload.submitted_at
  end

  test 'HTTP failures retain the exact reports and persist errors for retry' do
    reports = @reports.map(&:report)
    @user.profile.update_column(:apicuron_authenticated, true)
    request = stub_request(:post, @endpoint).to_return(status: 503).then.to_return(status: 200)
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    @reports.each do |activity|
      assert_nil activity.reload.submitted_at
      assert_match(/\AAPICURON returned HTTP 503:/, activity.last_error)
      assert activity.last_attempted_at
    end
    assert @user.profile.reload.apicuron_authenticated?
    ApicuronReportWorker.new.perform
    assert_requested request, times: 2
    assert_equal reports, @reports.map { |activity| activity.reload.report }
    @reports.each do |activity|
      assert activity.submitted_at
      assert_nil activity.last_error
    end
  end

  test 'timeouts are visible and leave reports pending' do
    stub_request(:post, @endpoint).to_timeout
    assert_raises(Timeout::Error) { ApicuronReportWorker.new.perform }
    @reports.each do |activity|
      assert_nil activity.reload.submitted_at
      assert activity.last_error.present?
    end
  end

  test 'missing API key fails explicitly without making a request' do
    ENV.delete('APICURON_API_KEY')
    Rails.application.config.secrets.stub(:apicuron_api_key, nil) do
      error = assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
      assert_equal 'APICURON API key is missing', error.message
    end
    assert_not_requested :post, @endpoint
    assert @reports.first.reload.last_error.present?
  end

  test 'does not follow redirects or mark redirected requests as successful' do
    stub_request(:post, @endpoint).to_return(status: 302, headers: { 'Location' => 'https://other.example/reports' })
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    assert_not_requested :post, 'https://other.example/reports'
    assert_nil @reports.first.reload.submitted_at
  end

  test 'HTTP endpoints are rejected before sending credentials' do
    with_apicuron_settings(apicuron: { endpoint: 'http://example.org/reports' }) do
      assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    end
    assert_not_requested :post, 'http://example.org/reports'
  end

  test 'disabling integration stops already queued submissions' do
    with_apicuron_settings(apicuron: { enabled: false }) { ApicuronReportWorker.new.perform }
    assert_not_requested :post, @endpoint
    assert_nil @reports.first.reload.submitted_at
  end

  test 'rechecks privacy and verified identity before submission' do
    @material.update_columns(space_id: spaces(:private_space).id)
    @user.profile.update_columns(orcid_authenticated: false)
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
    @reports.each { |activity| assert_nil activity.reload.submitted_at }
  end

  test 'deleted resources are not sent' do
    @material.destroy!
    @event.destroy!
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
  end

  test 'splits large queues into bounded batches without starving reports behind ineligible rows' do
    @material.update_columns(space_id: spaces(:private_space).id)
    @reports.last.destroy!
    @event.apicuron_reports.reset
    insert_reports(ApicuronReportWorker::BATCH_SIZE)
    activity = @event.record_apicuron_activity
    request = stub_request(:post, @endpoint).with(
      body: { reports: [activity.report], delete_all: ['string'] }.to_json
    ).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert_nil @reports.first.reload.submitted_at
    assert activity.reload.submitted_at
  end

  test 'limits requests to the batch size' do
    insert_reports(ApicuronReportWorker::BATCH_SIZE - 1)
    full_batch = stub_request(:post, @endpoint).with do |req|
      JSON.parse(req.body)['reports'].size == ApicuronReportWorker::BATCH_SIZE
    end.to_return(status: 200)
    last_batch = stub_request(:post, @endpoint).with { |req| JSON.parse(req.body)['reports'].size == 1 }.to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested full_batch, times: 1
    assert_requested last_batch, times: 1
    assert_empty ApicuronReport.pending
  end

  test 'admin review holds reports until a site admin validates them' do
    with_apicuron_settings(apicuron: { admin_must_validate_before_sending_report: true }) do
      ApicuronReportWorker.new.perform
      assert_not_requested :post, @endpoint
      @reports.first.validate_for_submission!(users(:admin))
      request = stub_request(:post, @endpoint).with(
        body: { reports: [@reports.first.report], delete_all: ['string'] }.to_json
      ).to_return(status: 200)
      ApicuronReportWorker.new.perform
      assert_requested request, times: 1
      assert @reports.first.reload.submitted_at
      assert_nil @reports.last.reload.submitted_at
    end
  end

  test 'delivery rechecks individual term and approval feature switches' do
    with_apicuron_settings(apicuron: { activity_terms: { register_material: { enabled: false } } },
                           feature: { event_under_admin_approval: false }) do
      ApicuronReportWorker.new.perform
      assert_not_requested :post, @endpoint
      @reports.each { |report| assert_nil report.reload.submitted_at }
    end
  end

  test 'trainer report uses the same batched delivery pipeline' do
    @reports.each { |report| report.update!(submitted_at: Time.current) }
    profile = profiles(:trainer_one_profile)
    activity = profile.record_apicuron_trainer_activity
    request = stub_request(:post, @endpoint).with(
      body: { reports: [activity.report], delete_all: ['string'] }.to_json
    ).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert activity.reload.submitted_at
  end

  private

  def insert_reports(count)
    attributes = @reports.first.attributes.except('id')
    ApicuronReport.insert_all!(Array.new(count) do |index|
      activity = "test_activity_#{index}"
      timestamp = attributes['occurred_at'] + (index + 1).seconds
      attributes.merge('occurred_at' => timestamp,
                       'report' => attributes['report'].merge('timestamp' => timestamp.utc.iso8601(3)))
    end)
  end
end
