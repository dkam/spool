Rails.application.routes.draw do
  # --- Authentication (owned by OidcAuthController; see docs/auth.md) --------
  # Backchannel logout is a server-to-server POST from the IdP, so it sits
  # outside the browser-facing routes and skips CSRF by virtue of being a
  # signed JWT rather than a form.
  post "/oidc/logout", to: "oidc_auth#backchannel_logout"

  get "/login", to: "oidc_auth#login", as: :login
  get "/login/start", to: "oidc_auth#start_oidc"
  get "/auth/callback", to: "oidc_auth#callback"
  delete "/logout", to: "oidc_auth#logout", as: :logout
  # --- End authentication ---------------------------------------------------

  # Liveness probe for the load balancer: 200 if the app boots without raising.
  get "up" => "rails/health#show", :as => :rails_health_check

  # --- Application routes ---------------------------------------------------
  # UI routes live below. See docs/architecture.md for the four screens and
  # docs/ui.md for how the design maps onto them.

  root "tickets#index"

  resources :tickets, only: %i[index show update] do
    resources :messages, only: %i[create], shallow: true do
      # Stop trying to deliver a reply that hasn't gone. Shallow, so it's
      # /messages/:id/give_up — a message id is all it needs.
      post :give_up, on: :member
    end

    # One path, two verbs: POST marks spam (tag + block the sender), DELETE
    # takes it back. Not folded into #update — spam is a paired write the
    # model owns, not an attribute.
    member do
      post :spam, action: :mark_spam
      delete :spam, action: :unmark_spam, as: nil
    end
  end

  # Notes are the only editable field on the customer screen, and they save from
  # a debounced textarea rather than a submit button — hence update with no edit.
  resources :customers, only: %i[show update]

  # One screen, holding the agent's MCP token and the ntfy topic their pushes go
  # to. Issuing a token and rotating it are the same act (a new one replaces the
  # old), so create covers both; saving a topic is update for the same reason.
  resource :settings, only: %i[show]
  namespace :settings do
    resource :mcp_token, only: %i[create destroy]
    resource :push_topic, only: %i[update destroy] do
      post :test
    end
  end

  # The MCP endpoint, authenticated by an agent's bearer token rather than the
  # session. POST is the protocol; GET and DELETE are the Streamable HTTP verbs
  # this server doesn't offer, answered 405 rather than 404. See docs/mcp.md.
  post "mcp", to: "mcp#create"
  match "mcp", to: "mcp#method_not_allowed", via: %i[get delete]

  # Attachment bytes live in the primary SQLite file, not Active Storage, so
  # there is no blob URL to link to — every download is this action. Keyed on
  # the join row because the filename belongs to the join, not the blob.
  get "attachments/:id", to: "attachments#show", as: :attachment
end
