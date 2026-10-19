class CreateApicuronCredits < ActiveRecord::Migration[8.1]
  def change
    create_table :apicuron_credits do |t|
      t.references :resource, polymorphic: true, null: false
      t.references :curator, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :activity_term, null: false
      t.datetime :occurred_at, null: false
      t.jsonb :report, null: false
      t.datetime :approved_at
      t.datetime :submitted_at
      t.datetime :last_attempted_at
      t.text :last_error
      t.timestamps
    end

    add_index :apicuron_credits, [:resource_type, :resource_id, :activity_term, :occurred_at],
              unique: true, name: 'index_apicuron_credits_on_contribution'
    add_index :apicuron_credits, :submitted_at
  end
end
