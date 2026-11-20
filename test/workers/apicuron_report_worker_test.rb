require 'test_helper'

class ApicuronReportWorkerTest < ActiveSupport::TestCase
  setup do
    @original_features = TeSS::Config.feature.deep_dup
    TeSS::Config.feature['apicuron']['enabled'] = true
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
    assert_equal %w[reports], payload.keys.sort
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

  test 'an ORCID checksum validation failure sets the indexed report aside and sends the rest again' do
    profile = @user.profile
    profile.update_column(:apicuron_authenticated, true)
    invalid_orcid = @reports.first.report['curator_orcid']
    sent_report_counts = []
    stub_request(:post, @endpoint).to_return do |sent_request|
      sent_report_counts << JSON.parse(sent_request.body)['reports'].size
      if sent_report_counts.size == 1
        { status: 400,
          body: { message: ["reports.0.Failed Orcid Checksum validation on (#{invalid_orcid})"],
                  error: 'Bad Request', statusCode: 400 }.to_json }
      else
        { status: 200 }
      end
    end

    ApicuronReportWorker.new.perform

    assert_equal [2, 1], sent_report_counts
    assert @reports.first.reload.awaiting_apicuron_authentication?
    assert_nil @reports.first.submitted_at
    assert_equal :awaiting_apicuron_authentication, @reports.first.delivery_status
    assert @reports.last.reload.submitted_at
    refute @reports.last.awaiting_apicuron_authentication?
    assert profile.reload.apicuron_authenticated?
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
      body: { reports: [activity.report] }.to_json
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
        body: { reports: [@reports.first.report] }.to_json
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
      body: { reports: [activity.report] }.to_json
    ).to_return(status: 200)
    ApicuronReportWorker.new.perform
    assert_requested request, times: 1
    assert activity.reload.submitted_at
  end

  test 'a participant who is still unregistered never blocks others and is released once registered' do
    other_report = create_other_participant_report
    @reports.each { |activity| activity.update!(awaiting_apicuron_authentication: true) }
    unregistered = @reports.first.report['curator_orcid']
    requests = []
    stub_apicuron(requests) { |orcids| orcids.include?(unregistered) ? checksum_failure(orcids, unregistered) : { status: 200 } }

    ApicuronReportWorker.new.perform

    assert_equal [[@other_orcid], [unregistered, unregistered]], requests
    assert other_report.reload.submitted_at
    @reports.each do |activity|
      assert_nil activity.reload.submitted_at
      assert activity.awaiting_apicuron_authentication?
    end

    WebMock.reset!
    requests.clear
    stub_apicuron(requests) { { status: 200 } }
    ApicuronReportWorker.new.perform

    assert_equal [[unregistered, unregistered]], requests
    @reports.each do |activity|
      assert activity.reload.submitted_at
      refute activity.awaiting_apicuron_authentication?
    end
  end

  test 'awaiting reports are retried per ORCID and a failing ORCID does not stop the next' do
    other_report = create_other_participant_report
    [*@reports, other_report].each { |activity| activity.update!(awaiting_apicuron_authentication: true) }
    failing = @reports.first.report['curator_orcid']
    requests = []
    stub_apicuron(requests) { |orcids| orcids.include?(failing) ? { status: 503 } : { status: 200 } }

    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }

    assert_equal [[failing, failing], [@other_orcid]].sort, requests.sort
    assert other_report.reload.submitted_at
    @reports.each do |activity|
      assert_nil activity.reload.submitted_at
      assert_match(/HTTP 503/, activity.last_error)
    end
  end

  test 'reports set aside for registration keep their error when the remaining reports then fail' do
    invalid_orcid = @reports.first.report['curator_orcid']
    responses = [{ status: 400, body: { message: ["reports.0.Failed Orcid Checksum validation on (#{invalid_orcid})"] }.to_json },
                 { status: 503 }]
    stub_request(:post, @endpoint).to_return { responses.shift }

    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }

    assert @reports.first.reload.awaiting_apicuron_authentication?
    assert_match(/Failed Orcid Checksum/, @reports.first.last_error)
    refute @reports.last.reload.awaiting_apicuron_authentication?
    assert_match(/HTTP 503/, @reports.last.last_error)
    @reports.each { |activity| assert_nil activity.submitted_at }
  end

  test 'a generic failure on one batch is recorded and later batches are still sent' do
    insert_reports(ApicuronReportWorker::BATCH_SIZE - 1)
    statuses = [503, 200]
    stub_request(:post, @endpoint).to_return { { status: statuses.shift } }

    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }

    assert_requested :post, @endpoint, times: 2
    assert_equal ApicuronReportWorker::BATCH_SIZE, ApicuronReport.where.not(last_error: nil).count
    assert_equal 1, ApicuronReport.where.not(submitted_at: nil).count
  end

  test 'a JSON array error body is treated as a generic failure' do
    stub_request(:post, @endpoint).to_return(status: 400, body: '["unexpected"]')
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    @reports.each do |activity|
      refute activity.reload.awaiting_apicuron_authentication?
      assert_match(/HTTP 400/, activity.last_error)
    end
  end

  test 'protocol errors are recorded and stop the run' do
    [Net::ProtocolError, Net::HTTPBadResponse].each do |error|
      WebMock.reset!
      ApicuronReport.update_all(last_error: nil)
      insert_reports(ApicuronReportWorker::BATCH_SIZE - 1) if ApicuronReport.count == @reports.size
      stub_request(:post, @endpoint).to_raise(error)

      assert_raises(error) { ApicuronReportWorker.new.perform }

      assert_requested :post, @endpoint, times: 1
      assert @reports.first.reload.last_error.present?
    end
  end

  test 'stored errors contain neither the request body nor more than 500 characters of the response' do
    orcid = @reports.first.report['curator_orcid']
    stub_request(:post, @endpoint).to_return(status: 500, body: "boom #{'x' * 2000}")
    assert_raises(Apicuron::Client::Error) { ApicuronReportWorker.new.perform }
    @reports.each do |activity|
      refute_includes activity.reload.last_error, orcid
      assert_operator activity.last_error.length, :<=, 'APICURON returned HTTP 500: '.length + 500
    end
  end

  test 'a concurrent run holds the lock and this run sends nothing' do
    # Tests pin a single pooled connection, so a separate session is needed to simulate another process.
    config = ApicuronReport.connection_db_config.configuration_hash
    other = PG.connect(host: config[:host], port: config[:port], user: config[:username],
                       password: config[:password], dbname: config[:database])
    begin
      assert_equal 't', other.exec("SELECT pg_try_advisory_lock(#{ApicuronReportWorker::LOCK_KEY})").getvalue(0, 0)
      ApicuronReportWorker.new.perform
      assert_not_requested :post, @endpoint
      @reports.each { |activity| assert_nil activity.reload.submitted_at }
    ensure
      other.close
    end
  end

  private

  def create_other_participant_report
    other_user = users(:another_regular_user)
    @other_orcid = '0000-0002-1825-0097'
    other_user.profile.update_columns(orcid: @other_orcid, orcid_authenticated: true)
    with_settings(feature: { material_under_admin_approval: true }) do
      Material.create!(title: 'Other material', description: 'Training', url: 'https://example.org/other',
                       user: other_user, approval_status: :approved)
    end.registration_apicuron_report
  end

  def stub_apicuron(requests)
    stub_request(:post, @endpoint).to_return do |sent_request|
      orcids = JSON.parse(sent_request.body)['reports'].map { |report| report['curator_orcid'] }
      requests << orcids
      yield orcids
    end
  end

  def checksum_failure(orcids, orcid)
    messages = orcids.each_index.select { |index| orcids[index] == orcid }.map do |index|
      "reports.#{index}.Failed Orcid Checksum validation on (#{orcid})"
    end
    { status: 400, body: { message: messages, error: 'Bad Request', statusCode: 400 }.to_json }
  end

  def insert_reports(count)
    attributes = @reports.first.attributes.except('id')
    ApicuronReport.insert_all!(Array.new(count) do |index|
      timestamp = attributes['occurred_at'] + (index + 1).seconds
      attributes.merge('occurred_at' => timestamp,
                       'report' => attributes['report'].merge('timestamp' => timestamp.utc.iso8601(3)))
    end)
  end
end
