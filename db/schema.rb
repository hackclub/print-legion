# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_11_26_160000) do
  create_table "events", force: :cascade do |t|
    t.string "category", null: false
    t.string "action", null: false
    t.string "result"
    t.string "actor"
    t.string "printer_id"
    t.string "printer_name"
    t.string "slack_id"
    t.string "summary"
    t.integer "amount_cents"
    t.string "hcb_grant_id"
    t.text "details"
    t.string "dedupe_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at"
    t.index ["category", "created_at"], name: "index_events_on_category_and_created_at"
    t.index ["dedupe_key"], name: "index_events_on_dedupe_key", unique: true
    t.index ["printer_id"], name: "index_events_on_printer_id"
  end
end
