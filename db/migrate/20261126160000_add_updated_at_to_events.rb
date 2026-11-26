class AddUpdatedAtToEvents < ActiveRecord::Migration[8.1]
  def change
    # When an entry last changed: an entry "sending" for minutes is stuck.
    add_column :events, :updated_at, :datetime
  end
end
