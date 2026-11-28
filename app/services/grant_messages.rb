# What a printer sees on a card grant: its purpose (HCB caps it at 30
# characters), the invite email's message, and the instructions on the
# card's page.
module GrantMessages
  SITE = "https://printlegion.hackclub.com"
  HELP = "Questions? Ask in #printing-legion on Slack."

  Message = Struct.new(:purpose, :invite, :instructions, keyword_init: true)

  MESSAGES = {
    "shipping" => Message.new(
      purpose: "Print Legion: shipping label",
      invite: "Here's your Print Legion shipping grant! It's a single-use card: use it for one shipping label for a print you're sending. " \
              "Once the package is on its way, log the print at #{SITE}/dashboard/send and pick this card.",
      instructions: "Use this card once, to buy the shipping label for a Print Legion print. Keep the receipt: you'll upload it when you " \
                    "log the print at #{SITE}/dashboard/send. #{HELP}"
    ),
    "filament" => Message.new(
      purpose: "Print Legion: filament",
      invite: "Thanks for printing for Print Legion! This grant pays you back for filament: you get one for every 750 g you print.",
      instructions: "Spend this on filament for your printer, and upload the receipt on HCB. #{HELP}"
    ),
    "packing" => Message.new(
      purpose: "Print Legion: packing",
      invite: "Thanks for printing for Print Legion! This grant is for packing materials, so your prints arrive in one piece.",
      instructions: "Spend this on packing materials for Print Legion shipments (boxes, mailers, padding, tape), and upload the receipt on HCB. #{HELP}"
    ),
    "stickers" => Message.new(
      purpose: "Print Legion: stickers",
      invite: "You've sent 6 prints for Print Legion, so this one's for stickers! Thank you.",
      instructions: "Spend this on stickers, and upload the receipt on HCB. #{HELP}"
    ),
    "label_printer" => Message.new(
      purpose: "Print Legion: label printer",
      invite: "You've sent 12 prints for Print Legion! This grant is towards a label printer, to make shipping easier.",
      instructions: "Spend this on a shipping label printer (and labels for it), and upload the receipt on HCB. #{HELP}"
    )
  }.freeze

  def self.for(kind) = MESSAGES.fetch(kind)
end
