class CreateApicuronReports < ActiveRecord::Migration[8.1]
  def change
    create_table :apicuron_reports do |t|
      t.references :resource, polymorphic: true, null: false
      t.references :participant, foreign_key: { to_table: :users, on_delete: :nullify }
      t.references :validated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :activity_term, null: false
      t.datetime :occurred_at, null: false
      t.jsonb :report, null: false
      t.datetime :approved_at
      t.datetime :validated_at
      t.datetime :submitted_at
      t.datetime :last_attempted_at
      t.text :last_error
      t.boolean :awaiting_apicuron_authentication, default: false, null: false
      t.timestamps
    end

    add_index :apicuron_reports, [:resource_type, :resource_id, :activity_term, :participant_id, :occurred_at],
              unique: true, name: 'index_apicuron_reports_on_activity'
    add_index :apicuron_reports, :submitted_at

    add_column :profiles, :trainer_registered_at, :datetime
    add_column :profiles, :apicuron_authenticated, :boolean, default: false, null: false
  end
end
