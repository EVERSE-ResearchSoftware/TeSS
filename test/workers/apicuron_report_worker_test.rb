require 'test_helper'

class ApicuronReportWorkerTest < ActiveSupport::TestCase
  setup do
    @original_config = TeSS::Config.apicuron
    TeSS::Config.apicuron = @original_config.merge('enabled' => true)
    @original_key = ENV['APICURON_API_KEY']
    ENV['APICURON_API_KEY'] = 'test-apicuron-key'
    @user = users(:regular_user)
    @user.profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    with_settings(feature: { material_under_admin_approval: false, event_under_admin_approval: false }) do
      @material = Material.create!(title: 'Reported material', description: 'Training',
                                   url: 'https://example.org/material', user: @user)
      @event = Event.create!(title: 'Reported event', url: 'https://example.org/event', user: @user)
    end
    @credits = [@material.registration_apicuron_credit, @event.registration_apicuron_credit]
    @endpoint = TeSS::Config.apicuron['endpoint']
  end

  teardown do
    TeSS::Config.apicuron = @original_config
    ENV['APICURON_API_KEY'] = @original_key
  end

  test 'submits both activity types together using the exact v2 contract without delete_all' do
    request = stub_request(:post, @endpoint).with(
      headers: { 'Accept' => '*/*', 'Version' => '2', 'Authorization' => 'bearer test-apicuron-key',
                 'Content-Type' => 'application/json' },
      body: { reports: @credits.map(&:report) }.to_json
    ).to_return(status: 200)

    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    @credits.each do |credit|
      assert credit.reload.submitted_at
      assert credit.last_attempted_at
      assert_nil credit.last_error
    end
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
  end

  test 'reports older registrations and late approvals rather than filtering to today' do
    @credits.first.update!(occurred_at: 1.month.ago)
    request = stub_request(:post, @endpoint).to_return(status: 201)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert @credits.first.reload.submitted_at
  end

  test 'requested resources are not sent before first approval' do
    @credits.each { |credit| credit.update!(approved_at: nil) }
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
    @credits.each { |credit| assert_nil credit.reload.submitted_at }
  end

  test 'a resource needing reapproval is still submitted after its first approval' do
    @material.update_columns(approval_status: Material::APPROVAL_STATUS_CODES[:requested])
    request = stub_request(:post, @endpoint).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert @credits.first.reload.submitted_at
  end

  test 'HTTP failures retain the exact reports and persist errors for retry' do
    reports = @credits.map(&:report)
    request = stub_request(:post, @endpoint).to_return(status: 503).then.to_return(status: 200)
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    @credits.each do |credit|
      assert_nil credit.reload.submitted_at
      assert_equal 'APICURON returned HTTP 503', credit.last_error
      assert credit.last_attempted_at
    end
    ApicuronReportWorker.new.perform
    assert_requested request, times: 2
    assert_equal reports, @credits.map { |credit| credit.reload.report }
    @credits.each do |credit|
      assert credit.submitted_at
      assert_nil credit.last_error
    end
  end

  test 'timeouts are visible and leave credits pending' do
    stub_request(:post, @endpoint).to_timeout
    assert_raises(Timeout::Error) { ApicuronReportWorker.new.perform }
    @credits.each do |credit|
      assert_nil credit.reload.submitted_at
      assert credit.last_error.present?
    end
  end

  test 'missing API key fails explicitly without making a request' do
    ENV.delete('APICURON_API_KEY')
    Rails.application.config.secrets.stub(:apicuron_api_key, nil) do
      error = assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
      assert_equal 'APICURON API key is missing', error.message
    end
    assert_not_requested :post, @endpoint
    assert @credits.first.reload.last_error.present?
  end

  test 'does not follow redirects or mark redirected requests as successful' do
    stub_request(:post, @endpoint).to_return(status: 302, headers: { 'Location' => 'https://other.example/reports' })
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    assert_not_requested :post, 'https://other.example/reports'
    assert_nil @credits.first.reload.submitted_at
  end

  test 'HTTP endpoints are rejected before sending credentials' do
    with_settings(apicuron: { endpoint: 'http://example.org/reports' }) do
      assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    end
    assert_not_requested :post, 'http://example.org/reports'
  end

  test 'disabling integration stops already queued submissions' do
    with_settings(apicuron: { enabled: false }) { ApicuronReportWorker.new.perform }
    assert_not_requested :post, @endpoint
    assert_nil @credits.first.reload.submitted_at
  end

  test 'rechecks privacy and verified identity before submission' do
    @material.update_columns(space_id: spaces(:private_space).id)
    @user.profile.update_columns(orcid_authenticated: false)
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
    @credits.each { |credit| assert_nil credit.reload.submitted_at }
  end

  test 'deleted resources are not sent' do
    @material.destroy!
    @event.destroy!
    ApicuronReportWorker.new.perform
    assert_not_requested :post, @endpoint
  end

  test 'splits large queues into bounded batches without starving credits behind ineligible rows' do
    @material.update_columns(space_id: spaces(:private_space).id)
    @credits.last.destroy!
    insert_credits(ApicuronReportWorker::BATCH_SIZE)
    credit = @event.record_apicuron_registration
    request = stub_request(:post, @endpoint).with(body: { reports: [credit.report] }.to_json).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert_nil @credits.first.reload.submitted_at
    assert credit.reload.submitted_at
  end

  test 'limits requests to the batch size' do
    insert_credits(ApicuronReportWorker::BATCH_SIZE - 1)
    full_batch = stub_request(:post, @endpoint).with do |req|
      JSON.parse(req.body)['reports'].size == ApicuronReportWorker::BATCH_SIZE
    end.to_return(status: 200)
    last_batch = stub_request(:post, @endpoint).with { |req| JSON.parse(req.body)['reports'].size == 1 }.to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested full_batch, times: 1
    assert_requested last_batch, times: 1
    assert_empty ApicuronCredit.pending
  end

  private

  def insert_credits(count)
    attributes = @credits.first.attributes.except('id')
    ApicuronCredit.insert_all!(Array.new(count) do |index|
      activity = "test_activity_#{index}"
      attributes.merge('activity_term' => activity,
                       'report' => attributes['report'].merge('activity_term' => activity))
    end)
  end
end
