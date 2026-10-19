class RedesignApicuronReports < ActiveRecord::Migration[8.1]
  def change
    rename_table :apicuron_credits, :apicuron_reports
    rename_column :apicuron_reports, :curator_id, :participant_id
    remove_index :apicuron_reports, name: 'index_apicuron_credits_on_contribution',
                 column: [:resource_type, :resource_id, :activity_term, :occurred_at], unique: true
    add_index :apicuron_reports, [:resource_type, :resource_id, :activity_term, :participant_id, :occurred_at],
              unique: true, name: 'index_apicuron_reports_on_activity'
    add_column :apicuron_reports, :validated_at, :datetime
    add_reference :apicuron_reports, :validated_by, foreign_key: { to_table: :users, on_delete: :nullify }
    add_column :profiles, :trainer_registered_at, :datetime
  end
end
