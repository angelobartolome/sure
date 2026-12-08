# frozen_string_literal: true

# Fetches everything for the Pluggy items configured on a PluggyItem and stores it on
# PluggyAccount rows; PluggyAccount::Processor turns it into Sure entries.
#
# Per Pluggy item (connection): health (GET /items/:id), accounts with balances,
# investments, then the transactions of linked accounts in a window:
# - first fetch: from the chosen sync start date, or up to 365 days (Pluggy keeps 12 months)
# - later fetches: the last 30 days, to catch late, changed and deleted transactions
class PluggyItem::Importer
  INITIAL_LOOKBACK = 365.days
  ROLLING_WINDOW = 30.days
  AUTH_ERROR_TYPES = %i[unauthorized client_secret_expired].freeze
  INVESTMENT_TRANSACTION_TYPES = %w[BUY SELL].freeze

  attr_reader :pluggy_item, :pluggy_provider, :warnings, :errors

  def initialize(pluggy_item, pluggy_provider:, sync: nil, today: nil)
    @pluggy_item = pluggy_item
    @pluggy_provider = pluggy_provider
    @sync = sync
    @today = today
    @warnings = []
    @errors = []
  end

  def self.auth_error?(error)
    AUTH_ERROR_TYPES.include?(error.error_type)
  end

  # Returns { success:, warnings: [{ code:, message: }], errors: [{ message:, category: }] }.
  # Authentication errors propagate: nothing can be fetched without credentials.
  # Runs in the family's locale: account names and warnings are stored from a background job.
  def import
    I18n.with_locale(pluggy_item.family.locale) { import_items }
  end

  private

    def import_items
      configs = pluggy_item.item_configs
      previous_snapshots = pluggy_item.item_snapshots
      snapshots = {}
      categories = fetch_categories

      configs.each do |config|
        previous = previous_snapshots[config[:id]]
        snapshot = tolerate_provider_errors(pluggy_item_id: config[:id]) { import_item(config, previous) } || previous
        snapshots[config[:id]] = snapshot if snapshot
      end

      attributes = { raw_payload: { "items" => snapshots, "imported_at" => Time.current.iso8601 } }
      attributes[:raw_institution_payload] = { "categories" => categories } if categories.present?
      pluggy_item.update!(attributes)

      { success: errors.empty?, warnings: warnings, errors: errors }
    end

    def today
      @today ||= Pluggy::Mapping.today
    end

    # Pluggy category id -> Portuguese name, used for the category hint.
    def fetch_categories
      tolerate_provider_errors(step: "categories") do
        pluggy_provider.get_categories.each_with_object({}) do |category, names|
          category = category.with_indifferent_access
          name = category[:descriptionTranslated].presence || category[:description].presence
          names[category[:id].to_s] = name if category[:id].present? && name
        end
      end || {}
    end

    def import_item(config, previous_snapshot)
      item_id = config[:id]
      item = pluggy_provider.get_item(item_id).with_indifferent_access
      accounts = pluggy_provider.get_accounts(item_id).map(&:with_indifferent_access)
      institution = Pluggy::Mapping.institution_name(label: config[:label], connector: item[:connector], accounts: accounts)
      healthy = PluggyItem.item_healthy?(item)

      item_warnings = PluggyItem.item_warnings(item, label: institution || config[:label])
      record_warnings(item_warnings, item_id: item_id, previous_codes: Array(previous_snapshot&.dig("warning_codes")))

      accounts.each do |account_data|
        pluggy_account = pluggy_item.pluggy_accounts.find_or_initialize_by(pluggy_account_id: account_data[:id].to_s)
        pluggy_account.upsert_from_pluggy_account!(account_data, institution: institution)
        next unless pluggy_account.account_provider.present?

        tolerate_provider_errors(pluggy_account_id: pluggy_account.pluggy_account_id, step: "transactions") do
          fetch_transactions(pluggy_account, item_healthy: healthy)
        end
      end

      tolerate_provider_errors(pluggy_item_id: item_id, step: "investments") { import_investments(item_id, institution: institution) }

      {
        "id" => item_id,
        "label" => config[:label],
        "institution" => institution,
        "connector" => item[:connector].is_a?(Hash) ? item[:connector].slice(:id, :name) : nil,
        "status" => item[:status],
        "executionStatus" => item[:executionStatus],
        "lastUpdatedAt" => item[:lastUpdatedAt],
        "consentExpiresAt" => item[:consentExpiresAt],
        "healthy" => healthy,
        "warning_codes" => item_warnings.map { |warning| warning[:code] }
      }
    end

    def import_investments(item_id, institution:)
      investments = pluggy_provider.get_investments(item_id)
      investments_account_id = PluggyAccount.investments_account_id(item_id)
      pluggy_account = pluggy_item.pluggy_accounts.find_by(pluggy_account_id: investments_account_id)
      return if investments.empty? && pluggy_account.nil?

      # Pluggy keeps redeemed positions (status TOTAL_WITHDRAWAL), so an empty list where
      # positions existed means missing data (an expired consent returns empty lists, not
      # errors), not a full redemption. Keep the last positions instead of zeroing the account.
      if investments.empty? && Array(pluggy_account.raw_holdings_payload).any?
        warnings << { code: "investments_missing", message: I18n.t("pluggy_items.warnings.investments_missing", name: institution || item_id) }
        return
      end

      pluggy_account ||= pluggy_item.pluggy_accounts.build(pluggy_account_id: investments_account_id)
      pluggy_account.upsert_investments!(pluggy_item_external_id: item_id, investments: investments, institution: institution)
      return unless pluggy_account.account_provider.present?

      tolerate_provider_errors(pluggy_account_id: pluggy_account.pluggy_account_id, step: "investment_transactions") do
        fetch_investment_transactions(pluggy_account, investments)
      end
    end

    def fetch_transactions(pluggy_account, item_healthy:)
      history = history_needed?(pluggy_account)
      from = window_start(pluggy_account, history: history)
      fetched_at = Time.current
      # A card's future installments come along (dated in the month they will be billed), so
      # the card's balance can leave them out until then; see PluggyAccount#future_charges.
      to = pluggy_account.credit? ? today + PluggyAccount::FUTURE_INSTALLMENTS_HORIZON : today
      transactions = pluggy_provider.get_transactions(pluggy_account.pluggy_account_id, date_from: from, date_to: to)

      pluggy_account.store_transactions_window!(
        transactions: transactions, from: from, to: today, item_healthy: item_healthy,
        fetched_at: fetched_at, history: history
      )
    end

    # BUY/SELL booked as cash movements on the investments account so Sure can match them
    # against the checking-account side. Pluggy returns each position's whole history, so:
    # - SELLs: since the window start
    # - BUYs and rollovers: since the history start, so a late or missing application
    #   (one per position) and the cleanup of rollovers reach the whole history
    def fetch_investment_transactions(pluggy_account, investments)
      history = history_needed?(pluggy_account)
      from = window_start(pluggy_account, history: history)
      history_from = history ? from : [ pluggy_account.history_synced_from, from ].compact.min
      fetched_at = Time.current

      # Every position, exchange-traded ones included (their trades rebuild the holdings'
      # history). Rollovers only exist in fixed income and funds.
      exchange_traded, others = investments.partition { |investment| Pluggy::Mapping.exchange_traded?(investment) }
      rows = Pluggy::InvestmentMovements.mark_rollovers(others.flat_map { |investment| investment_rows(investment.with_indifferent_access) })
      rows += exchange_traded.flat_map { |investment| investment_rows(investment.with_indifferent_access) }
      rows = rows.select do |row|
        date = Pluggy::Mapping.local_date(row["date"])
        date >= from || (date >= history_from && (row["type"] == "BUY" || row["rollover"]))
      end

      attributes = { raw_investment_transactions_payload: rows, transactions_synced_through: fetched_at }
      attributes[:history_synced_from] = from if history
      pluggy_account.update!(attributes)
    end

    # The position's BUY/SELL rows, plus its application when Pluggy has no BUY for it.
    def investment_rows(investment)
      transactions = pluggy_provider.get_investment_transactions(investment[:id]).map(&:with_indifferent_access)
      rows = transactions.select { |transaction| INVESTMENT_TRANSACTION_TYPES.include?(transaction[:type]) && transaction[:date].present? }
      missing = Pluggy::InvestmentMovements.missing_purchase(investment, transactions)
      rows << missing.with_indifferent_access if missing

      rows.map do |transaction|
        transaction.merge(
          "investmentId" => investment[:id],
          "investmentName" => investment[:name],
          "investmentType" => investment[:type],
          "investmentSubtype" => investment[:subtype],
          "currencyCode" => transaction[:currencyCode].presence || investment[:currencyCode]
        ).to_h
      end
    end

    # True until the account has a successful fetch, and again when the chosen start date
    # moves before the history already fetched.
    def history_needed?(pluggy_account)
      return true if pluggy_account.transactions_synced_through.nil?

      synced_from = pluggy_account.history_synced_from
      synced_from.present? && chosen_start_date.present? && chosen_start_date < synced_from
    end

    def window_start(pluggy_account, history:)
      earliest = today - INITIAL_LOOKBACK
      return [ chosen_start_date || earliest, earliest ].max if history

      rolling = pluggy_account.transactions_synced_through.in_time_zone(Pluggy::Mapping::TIMEZONE).to_date - ROLLING_WINDOW
      [ rolling, chosen_start_date, earliest ].compact.max
    end

    def chosen_start_date
      start = pluggy_item.sync_start_date
      start && pluggy_item.family.local_date(start)
    end

    def record_warnings(item_warnings, item_id:, previous_codes:)
      item_warnings.each do |warning|
        warnings << warning
        next if previous_codes.include?(warning[:code]) # logged when it first appeared

        DebugLogEntry.capture(
          category: "provider_sync",
          level: "warn",
          message: warning[:message],
          source: self.class.name,
          provider_key: "pluggy",
          family: pluggy_item.family,
          metadata: { pluggy_item_id: item_id, code: warning[:code] }
        )
      end
    end

    # Runs the block, recording a provider error and returning nil instead of raising, so
    # one failing step does not stop the rest. Authentication errors still propagate.
    def tolerate_provider_errors(**context)
      yield
    rescue Provider::Pluggy::Error => e
      raise if self.class.auth_error?(e)

      register_error(e.message, **context)
      nil
    end

    def register_error(message, **context)
      Rails.logger.error("PluggyItem::Importer - #{message} #{context.to_json}")
      errors << { message: message, category: "pluggy_import" }
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "error",
        message: message,
        source: self.class.name,
        provider_key: "pluggy",
        family: pluggy_item.family,
        metadata: context
      )
    end
end
