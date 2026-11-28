Rails.application.routes.draw do
  root "pages#home"
  get "printers", to: "printers#index"
  get "prints", to: "prints#index"
  get "docs", to: redirect("/docs/printers")
  get "docs/:guide", to: "pages#docs", as: :doc, constraints: { guide: /requesters|printers|organizers/ }

  # Printer sign-in (Hack Club Auth) and dashboard
  get "login", to: "sessions#new"
  get "oauth/callback", to: "sessions#callback"
  delete "logout", to: "sessions#destroy"
  get "join", to: "signups#new"   # first sign-in: become a printer
  post "join", to: "signups#create"
  get "dev/login/:id", to: "sessions#dev", as: :dev_login, constraints: ->(req) { req.local? } if Rails.env.development?

  get "dashboard", to: "dashboard#show"
  get "dashboard/stats", to: "dashboard#stats", as: :dashboard_stats
  get "dashboard/grants", to: "dashboard#grants", as: :dashboard_grants
  post "dashboard/grants/request", to: "dashboard#request_shipping_grant", as: :dashboard_grant_request
  post "dashboard/grants/:grant/cancel", to: "dashboard#cancel_grant", as: :dashboard_grant_cancel,
                                         constraints: { grant: /[A-Za-z0-9]{4,32}/ }
  get "dashboard/send", to: "sent_prints#new", as: :dashboard_send
  post "dashboard/send", to: "sent_prints#create"
  get "dashboard/send/recipient", to: "sent_prints#recipient", as: :dashboard_send_recipient
  patch "dashboard/profile", to: "dashboard#update_profile", as: :dashboard_profile
  patch "dashboard/email", to: "dashboard#update_email", as: :dashboard_email

  # Admin (ADMIN_EMAILS only; everyone else gets a 404)
  namespace :admin do
    root to: "grants#index"
    rec = /rec[A-Za-z0-9]{14}/
    get "grants", to: "grants#index"
    post "grants/requests/:request/send", to: "grants#send_request", as: :send_request, constraints: { request: rec }
    post "grants/requests/:request/reject", to: "grants#reject_request", as: :reject_request, constraints: { request: rec }
    post "grants/:grant/topup", to: "grants#topup", as: :topup, constraints: { grant: /[A-Za-z0-9]{4,32}/ }
    post "grants/:grant/cancel", to: "grants#cancel", as: :cancel_grant, constraints: { grant: /[A-Za-z0-9]{4,32}/ }
    get "prints", to: "prints#index"
    patch "prints/:id", to: "prints#update", as: :print, constraints: { id: rec }
    post "prints/:id/approve", to: "prints#approve", as: :approve_print, constraints: { id: rec }
    post "prints/:id/paid", to: "prints#mark_paid", as: :mark_print_paid, constraints: { id: rec }
    resources :ysws, only: %i[index create update], constraints: { id: rec }
    post "ysws/:id/organizers/:slack_id/ping", to: "ysws#ping", as: :ysws_ping,
                                                constraints: { id: rec, slack_id: /[UW][A-Z0-9]{6,20}/ }
    get "prizes", to: "prizes#index"
    post "prizes/:printer/:prize/send", to: "prizes#send_prize", as: :send_prize,
                                        constraints: { printer: rec, prize: /#{PrizeLadder::PRIZES.keys.join("|")}/ }
    post "prizes/:printer/:prize/mark", to: "prizes#mark", as: :mark_prize,
                                        constraints: { printer: rec, prize: /#{PrizeLadder::PRIZES.keys.join("|")}/ }
    get "audit", to: "logs#audit"
    get "log", to: "logs#admin"
    post "log/:id/retry", to: "logs#retry", as: :retry, constraints: { id: /\d+/ }
    post "log/:id/resolve", to: "logs#resolve", as: :resolve, constraints: { id: /\d+/ }
    get "hcb", to: "hcb#show"
    post "hcb/connect", to: "hcb#connect", as: :hcb_connect
  end
  get "hcb/callback", to: "admin/hcb#callback", as: :admin_hcb_callback # as registered on HCB

  namespace :api do
    get "live", to: "live#show"     # stats (+ optional recent prints)
    get "prints", to: "live#prints" # paginated print feed
  end

  get "up" => "rails/health#show", as: :rails_health_check
end
