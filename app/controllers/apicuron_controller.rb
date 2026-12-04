class ApicuronController < ApplicationController
  before_action :require_site_admin
  before_action :require_apicuron

  def index
    @status = params[:status].presence || (ApicuronReport.admin_validation_required? ? 'all' : 'pending')
    @participants = User.where(id: ApicuronReport.select(:participant_id)).order(:username)
    @reports = filtered_reports.includes(:participant, :validated_by, :resource)
                               .order(created_at: :desc).paginate(page: params[:page], per_page: 25)
  end

  def validate_activities
    ids = params[:report_ids]
    unless ids.is_a?(Array) && ids.any?
      redirect_to curate_apicuron_path(filter_params), alert: t('apicuron.select_activities')
      return
    end

    ApicuronReport.transaction do
      ids.uniq.each { |id| ApicuronReport.find(id).validate_for_submission!(current_user) }
    end
    redirect_to curate_apicuron_path(filter_params), notice: t('apicuron.validated', count: ids.uniq.size)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to curate_apicuron_path(filter_params), alert: e.record.errors.full_messages.to_sentence
  rescue ActiveRecord::RecordNotFound
    redirect_to curate_apicuron_path(filter_params), alert: t('apicuron.not_validatable')
  end

  private

  # Dashboard filters carried through the validation form so the admin returns to the same view.
  def filter_params
    params.permit(:status, :activity_term, :participant_id, :page).to_h.compact_blank
  end

  def require_site_admin
    handle_error(:forbidden, t('apicuron.admin_only')) unless current_user&.is_admin?
  end

  def require_apicuron
    handle_error(:not_found, t('apicuron.disabled')) unless ApicuronReport.enabled?
  end

  def filtered_reports
    scope = case @status
            when 'awaiting_validation' then ApicuronReport.awaiting_validation
            when 'awaiting_approval' then ApicuronReport.where(approved_at: nil, submitted_at: nil)
            when 'awaiting_apicuron_authentication' then ApicuronReport.awaiting_apicuron_authentication
            when 'pending' then ApicuronReport.ready
            when 'submitted' then ApicuronReport.where.not(submitted_at: nil)
            when 'failed' then ApicuronReport.pending.where.not(last_error: nil)
            else ApicuronReport.all
            end
    scope = scope.where(activity_term: params[:activity_term]) if params[:activity_term].present?
    scope = scope.where(participant_id: params[:participant_id]) if params[:participant_id].present?
    scope
  end
end
