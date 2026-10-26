class AddApicuronAuthenticationTracking < ActiveRecord::Migration[8.1]
  def change
    add_column :profiles, :apicuron_authenticated, :boolean, default: false, null: false
    add_column :apicuron_reports, :awaiting_apicuron_authentication, :boolean, default: false, null: false
  end
end
