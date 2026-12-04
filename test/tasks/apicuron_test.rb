require 'test_helper'
require 'rake'

class ApicuronTaskTest < ActiveSupport::TestCase
  setup do
    @original_rake = Rake.application
    Rake.application = Rake::Application.new
    Rake::Task.define_task(:environment)
    load Rails.root.join('lib', 'tasks', 'apicuron.rake')
    ApicuronReportWorker.clear
  end

  teardown do
    Rake.application = @original_rake
    ApicuronReportWorker.clear
  end

  test 'daily task queues delivery without backfilling historical records' do
    with_apicuron_settings(apicuron: { enabled: true }) do
      assert_no_difference('ApicuronReport.count') do
        assert_difference('ApicuronReportWorker.jobs.size', 1) { Rake::Task['tess:apicuron_report'].invoke }
      end
    end
  end

  test 'manual backfill discovers and records existing eligible resources without queueing delivery' do
    users(:regular_user).profile.update_columns(orcid: '0000-0002-1694-233X', orcid_authenticated: true)
    with_apicuron_settings(apicuron: { enabled: true }) do
      assert_no_difference('ApicuronReportWorker.jobs.size') { Rake::Task['tess:apicuron_backfill'].invoke }
      assert materials(:approved_material).registration_apicuron_report.approved_at
    end
  end

  test 'disabled integration queues neither task' do
    with_apicuron_settings(apicuron: { enabled: false }) do
      assert_no_difference('ApicuronReportWorker.jobs.size') do
        Rake::Task['tess:apicuron_report'].invoke
        Rake::Task['tess:apicuron_backfill'].invoke
      end
    end
  end
end
