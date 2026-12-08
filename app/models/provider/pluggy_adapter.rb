class Provider::PluggyAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  # Register this adapter with the factory
  Provider::Factory.register("PluggyAccount", self)
  declares_connection key: "pluggy", name: "Pluggy", panel: true,
                      metadata: { region: "BR", kinds: %w[Bank Investment], maturity: :alpha, logo_text: "PG", logo_color: "#ef294b", domain: "pluggy.ai" },
                      lists: { accounts_index: ->(items) { items.active.ordered.with_attached_logo.includes(:pluggy_accounts) } }

  # Define which account types this provider supports
  def self.supported_account_types
    %w[Depository CreditCard Investment]
  end

  # Returns connection configurations for this provider
  def self.connection_configs(family:)
    [ {
      key: "pluggy",
      name: "Pluggy",
      description: I18n.t("pluggy_items.connection_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_pluggy_items_path(
          accountable_type: accountable_type,
          return_to: return_to
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_pluggy_items_path(
          account_id: account_id
        )
      }
    } ]
  end

  def provider_name
    "pluggy"
  end

  # Build a Pluggy provider instance with family-specific credentials
  # @param family [Family] The family to get credentials for (required)
  # @return [Provider::Pluggy, nil] Returns nil if credentials are not configured
  def self.build_provider(family: nil)
    return nil unless family.present?

    # Get family-specific credentials
    pluggy_item = family.pluggy_items.where.not(client_id: nil).first
    return nil unless pluggy_item&.credentials_configured?

    pluggy_item.pluggy_provider
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_pluggy_item_path(item)
  end

  def item
    provider_account.pluggy_item
  end

  # Pluggy accounts only carry the institution name (see PluggyAccount#upsert_from_pluggy_account!).
  def institution_name
    provider_account.institution_metadata&.dig("name")
  end
end
