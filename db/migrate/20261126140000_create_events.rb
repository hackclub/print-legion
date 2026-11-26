class CreateEvents < ActiveRecord::Migration[8.1]
  def change
    create_table :events do |t|
      t.string :category, null: false # "audit" (printers) or "admin" (admin actions)
      t.string :action, null: false   # e.g. sign_in, grant_sent
      t.string :result                # e.g. signed_in, not_a_printer; "airtable_failed" needs a retry
      t.string :actor                 # admin email, or the printer's name
      t.string :printer_id            # Airtable record the event is about
      t.string :printer_name
      t.string :slack_id
      t.string :summary               # one line for the log tables
      t.integer :amount_cents
      t.string :hcb_grant_id
      t.text :details                 # JSON: anything else worth keeping
      t.string :dedupe_key            # one send per request or prize step
      t.datetime :created_at, null: false
    end
    add_index :events, [:category, :created_at]
    add_index :events, :printer_id
    add_index :events, :dedupe_key, unique: true
  end
end
