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

  # Admin: connect the HCB account that sends grants
  get "admin/hcb", to: "admin/hcb#show", as: :admin_hcb
  post "admin/hcb/connect", to: "admin/hcb#connect", as: :admin_hcb_connect
  get "hcb/callback", to: "admin/hcb#callback", as: :admin_hcb_callback # as registered on HCB

  namespace :api do
    get "live", to: "live#show"     # stats (+ optional recent prints)
    get "prints", to: "live#prints" # paginated print feed
  end

  get "up" => "rails/health#show", as: :rails_health_check
end
