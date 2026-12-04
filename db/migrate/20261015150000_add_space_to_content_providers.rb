class AddSpaceToContentProviders < ActiveRecord::Migration[8.1]
  def change
    add_reference :content_providers, :space, foreign_key: true
  end
end
