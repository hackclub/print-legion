# The current prize ladder (the weight-based plan isn't in use yet):
#
#   filament       $20  every 750 g printed     (reimbursement_count = paid so far)
#   packing        $25  at 3 prints, then every 9 prints
#                       (Last Packing Grant = total prints when the last one went out)
#   stickers       $30  once, at 6 prints       (Stickers Given)
#   label printer  $60  once, at 12 prints      (Label Printer Given)
class PrizeLadder
  P = AirtableConfig::PRINTERS

  Prize = Struct.new(:key, :label, :amount_cents, :airtable_purpose, :hcb_purpose, keyword_init: true)
  PRIZES = {
    "filament" => Prize.new(key: "filament", label: "filament", amount_cents: 20_00, airtable_purpose: "Filament", hcb_purpose: "Filament reimbursement"),
    "packing" => Prize.new(key: "packing", label: "packing", amount_cents: 25_00, airtable_purpose: "Packaging Grant", hcb_purpose: "Packing materials"),
    "stickers" => Prize.new(key: "stickers", label: "stickers", amount_cents: 30_00, airtable_purpose: "Stickers Grant", hcb_purpose: "Stickers"),
    "label_printer" => Prize.new(key: "label_printer", label: "label printer", amount_cents: 60_00, airtable_purpose: "Label Printer", hcb_purpose: "Label printer")
  }.freeze

  GRAMS_PER_FILAMENT = 750
  PACKING_FIRST = 3
  PACKING_EVERY = 9
  STICKERS_AT = 6
  LABEL_PRINTER_AT = 12

  # Where a printer stands on one prize.
  # owed: how many are due now (0 = none); note: short text for the table;
  # key: the reservation key for the next one; steps: Airtable writes that record it.
  Standing = Struct.new(:prize, :owed, :note, :key, :steps, keyword_init: true) do
    def owed? = owed.positive?
  end

  class << self
    def standings(printer) = PRIZES.keys.to_h { [_1, standing(printer, _1)] }

    def owed_total(printer) = standings(printer).values.sum(&:owed)

    def standing(printer, key)
      prize = PRIZES.fetch(key)
      update = ->(fields) { [{ "op" => "update", "table" => P[:table], "id" => printer.id, "fields" => fields }] }
      prints = printer.total_prints
      case key
      when "filament"
        earned = (printer.total_grams / GRAMS_PER_FILAMENT).floor
        paid = printer.reimbursement_count
        owed = [earned - paid, 0].max
        next_at = (earned + 1) * GRAMS_PER_FILAMENT
        Standing.new(prize:, owed:, note: "#{paid} of #{earned} paid#{" · next at #{(next_at / 1000.0).round(2).to_s.delete_suffix(".0")} kg" if owed.zero?}",
                     key: "prize:#{printer.id}:filament:#{paid + 1}", steps: update.({ P[:reimbursement_count] => paid + 1 }))
      when "packing"
        last = printer.last_packing_grant
        due_at = last ? last + PACKING_EVERY : PACKING_FIRST
        owed = prints >= due_at ? 1 : 0
        Standing.new(prize:, owed:, note: last ? "last at #{last} prints · next at #{due_at}" : "first at #{PACKING_FIRST} prints",
                     key: "prize:#{printer.id}:packing:#{prints}", steps: update.({ P[:last_packing_grant] => prints }))
      when "stickers"
        once(prize, printer, given: printer.stickers_given, at: STICKERS_AT, field: :stickers_given, update:)
      when "label_printer"
        once(prize, printer, given: printer.label_printer_given, at: LABEL_PRINTER_AT, field: :label_printer_given, update:)
      end
    end

    private

    def once(prize, printer, given:, at:, field:, update:)
      owed = !given && printer.total_prints >= at ? 1 : 0
      Standing.new(prize:, owed:, note: given ? "given" : "at #{at} prints",
                   key: "prize:#{printer.id}:#{prize.key}", steps: update.({ P[field] => true }))
    end
  end
end
