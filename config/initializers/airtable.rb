# Airtable wiring for Print Legion.
#
# Field IDs (not names) are used for reads so that renaming a column in
# Airtable doesn't break the site. Formulas still have to reference names.
module AirtableConfig
  BASE_ID = ENV["AIRTABLE_BASE_ID"].presence || "appH3Qc3ucJh5RIcX"

  PRINTERS = {
    table: "tblmd08E0b4iC1dNB",
    display_name: "fldBmVw7GeHr1lss4",
    profile_picture: "fldYoF0z9w2ZCPrj0",
    country: "flddwpabLIUpqvT84",
    website: "fldhBPbm1BTMtU9dF",
    bio: "fldgcrDf5es0PTRQn",
    slack_id: "fldd0ISlzUNk7q6py",
    active: "fldDogi3qCL2d3jPG", # "active?" — only these printers appear on the site
    total_grams: "fldEchFZJZ4qP0MAv",
    prints: "fldKgZLjHISDJYTIt",
    email: "fldXRE6VWYqFB0cjL", # also their HCB email; printers can change it
    total_prints: "fldYp5mgwaflSimaz",
    grants: "fldnHbwaOwsH6ChYh", # "Grants Issued" links
    shipping_requests: "fldqkfJHmdzow6GqZ", # "Shipping Grants" links (requests)
    hackatime: "fld2Y5zNk4jPZyz3D", # hackatime_status: blue, green, red or blank
    # Prizes (admin prizes tab; see PrizeLadder)
    reimbursement_count: "fldgKQIUTi9k4UVb3", # filament grants paid
    label_printer_given: "fldasFQWfCYNayM8o",
    stickers_given: "fldjywMDMsLjtZxKY",
    last_packing_grant: "fldg21W0TpZxlitBv", # total_prints when the last packing grant went out
    # Formula names (formulas can't use field IDs).
    slack_id_name: "slack_id",
    email_name: "email"
  }.freeze

  PRINTS = {
    table: "tblV8Sp8TVcjHAtE9",
    print_image: "fld3bVy0gHGLUDhsT",
    printer: "fldYKimyppP7Shpf7",
    created: "fldPRrCmf4UzsK6ye",
    program: "fldXfIWlLUgVxzsMM",
    sent_to_country: "fldQejFiO8Xdyv9jQ", # "Sent to Country (full)", text; counts every print
    weight_grams: "fldM0Vzfef77s4y2i",
    tracking: "fldWA0WpcVd0eWaqY",
    shipping_cost: "fldcFmNuKKZROwP4r", # "Shipping Cost (USD)"
    approved: "fld5p04FZk6PALjf1",
    duplicate: "fldzXmIGXuzlSAFhw",
    shipping_grant: "fldDKvrdYPtMlgOj9", # "HCB Grant (Shipping)" link
    message_url: "fldZgAuEky6xhRooi",
    recipient: "fldosutiMB5qJEQ5N", # slack_id_recipient
    # Written by the dashboard's sent-print form (/dashboard/send):
    slack_id: "fldl4GSgmo8GbCm1K",
    github_url: "fldGcbheCzSIoFYI3",
    recipient_grant: "fldRJ4kbiF6nIKSUK", # "HCB Grant (Recipient)"
    shipping_proof: "fldSPmqbF0oS42YIu", # "Shipping Cost Proof"
    stl_file: "fldyiozjritIyNqOY",
    anything_else: "fld4ab8rGqcJ9UIo0",
    files_location: "fldCwdYmh4gQ7IsXp", # "(ALT) Location of files", for files over 5 MB
    # Print review (admin prints tab)
    notes: "fldKG6ehvAOsPiDxQ",
    fulfilled: "flddEbnXRJHdoZLD0", # paid: the YSWS has been charged (or paid another way)
    # Checkbox that hides a print from the site. Formulas need the name, not the ID.
    exclude_name: ENV["AIRTABLE_PRINT_EXCLUDE_FIELD"].presence || "Exclude on website"
  }.freeze

  # "[Config] Website Data": settings staff edit in Airtable, one per row
  # (Config = name, Data = value). allowed_ysws is a comma-separated list of
  # the YSWS the sent-print form offers.
  WEBSITE_CONFIG = {
    table: "tblZQoFiPXseI8daB",
    key: "fldzREGqpMZgDnJE6",
    data: "fldtpUkAzUw8lnurS",
    key_name: "Config" # for formulas
  }.freeze

  # "Shipping Grants": requests for a shipping grant card. Unticked "Sent?" =
  # still pending.
  SHIPPING_REQUESTS = {
    table: "tblJP0vS1aJ7LmEKQ",
    slack_id: "fldAboxrYANBsRHiu",
    printer: "fldTs7vUZ6j3Fz3eH",
    hcb_email: "fldpn0552spIWcb05",
    anything_else: "fldVX4TT9EtO5bS3T",
    notes: "fldJ8bUgor94JLttL",
    sent: "fldOQte7b6s5dnlja",
    rejected: "flduZusKXM29ULTF8", # an admin turned it down; the printer can ask again
    reject_reason: "flds7kxbf23y3z8tF", # shown to the printer
    created: "fldFVdy60x0LJcTck"
  }.freeze

  # "YSWS": one row per YSWS. Name matches the option on prints; Active puts it
  # on the sent-print form; approved prints are charged to HCB Organization.
  YSWS = {
    table: "tblvTJTz5lEPkgU68",
    name: "fldRDL1QNyqB9GgLt",
    active: "fldK2ibOYatZzbmCu",
    hcb_org: "fldHXutchn2OyeANM", # organization slug
    organizers: "fldZGBQeRcUMx44im", # Slack IDs, one per line
    notes: "fldRMlZK3Wqj7P6RS"
  }.freeze

  # "Grants Issued": one row per HCB grant card, linked to its printer.
  GRANTS = {
    table: "tbl6ygoiDkgC7Zln5",
    card_url: "fldTuUESKeiQjeUFX",
    printer: "fldegQ8RN87iJG3zD",
    purpose: "fld8ysthUgfnpwPl7",
    amount: "fldkdqNIOQfVwhYXL", # USD, as issued on HCB
    issued: "fldjI8ZwqDlKXjCUe"  # date issued on HCB
  }.freeze

  # Cache windows. Profiles change rarely; live numbers get only a short
  # shared window so bursts of visitors don't trip Airtable's 5 req/s limit.
  PROFILE_TTL = ENV.fetch("PROFILE_CACHE_SECONDS", 6 * 3600).to_i
  LIVE_TTL = ENV.fetch("LIVE_CACHE_SECONDS", 15).to_i
end
