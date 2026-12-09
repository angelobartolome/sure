# frozen_string_literal: true

class PluggyAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable

  # Encrypt raw provider payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    encrypts :raw_holdings_payload
    encrypts :raw_investment_transactions_payload
  end

  KINDS = %w[bank credit investments].freeze
  ACCOUNTABLE_TYPES = %w[Depository CreditCard Investment Loan OtherAsset OtherLiability Crypto Property Vehicle].freeze
  INVESTMENTS_ID_PREFIX = "investments:".freeze

  belongs_to :pluggy_item

  # Association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :pluggy_account_id, presence: true, uniqueness: { scope: :pluggy_item_id }
  validates :kind, inclusion: { in: KINDS }

  scope :unlinked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }

  # Idempotently create or update AccountProvider link
  # CRITICAL: After creation, reload association to avoid stale nil
  def ensure_account_provider!(linked_account)
    return nil unless linked_account

    provider = account_provider || build_account_provider
    provider.account = linked_account
    provider.save!

    # Reload to clear cached nil value
    reload_account_provider
    account_provider
  end

  # Creates the Sure account for this Pluggy account and links it. The subtype is kept
  # only when the chosen type defines it.
  def create_linked_account!(accountable_type, subtype: nil)
    raise ArgumentError, "Invalid accountable type: #{accountable_type}" unless ACCOUNTABLE_TYPES.include?(accountable_type)

    accountable_class = accountable_type.constantize
    subtypes = accountable_class.const_defined?(:SUBTYPES) ? accountable_class::SUBTYPES : {}

    transaction do
      account = Account.create_and_sync(
        {
          family: pluggy_item.family,
          name: name,
          balance: current_balance || 0,
          currency: currency,
          accountable_type: accountable_type,
          accountable_attributes: subtypes.key?(subtype) ? { subtype: subtype } : {}
        },
        skip_initial_sync: true
      )
      ensure_account_provider!(account)
      account
    end
  end

  def self.investments_account_id(pluggy_item_external_id)
    "#{INVESTMENTS_ID_PREFIX}#{pluggy_item_external_id}"
  end

  def investments?
    kind == "investments"
  end

  def credit?
    kind == "credit"
  end

  # The Sure account type (and subtype) suggested for this account at setup.
  def suggested_accountable_type
    return [ "Investment", "brokerage" ] if investments?

    Pluggy::Mapping.suggested_account_type(raw_payload || {})
  end

  # A BANK or CREDIT account from GET /accounts.
  def upsert_from_pluggy_account!(account_data, institution:)
    data = account_data.with_indifferent_access

    update!(
      pluggy_account_id: data[:id].to_s,
      pluggy_item_external_id: data[:itemId].to_s,
      kind: Pluggy::Mapping.credit_card?(data) ? "credit" : "bank",
      name: Pluggy::Mapping.bank_account_name(data, institution: institution),
      account_number: data[:number],
      current_balance: Pluggy::Mapping.money(data[:balance] || 0),
      currency: parse_currency(data[:currencyCode]) || "BRL",
      account_type: data[:subtype].presence || data[:type],
      account_status: nil,
      institution_metadata: { name: institution }.compact,
      raw_payload: account_data
    )
  end

  # The synthetic account holding every investment position of one Pluggy item.
  # Its balance is the sum of the open positions' values, net or gross as the item is set.
  def upsert_investments!(pluggy_item_external_id:, investments:, institution:)
    net = investment_value_net?
    open_positions = investments.map(&:with_indifferent_access).reject { |inv| self.class.closed_position?(inv, net: net) }
    total = open_positions.sum { |inv| Pluggy::Mapping.investment_value(inv, net: net) }
    currency = open_positions.filter_map { |inv| parse_currency(inv[:currencyCode]) }.first

    update!(
      pluggy_account_id: self.class.investments_account_id(pluggy_item_external_id),
      pluggy_item_external_id: pluggy_item_external_id,
      kind: "investments",
      name: Pluggy::Mapping.investments_account_name(institution),
      current_balance: total,
      currency: currency || self.currency.presence || "BRL",
      account_type: "INVESTMENTS",
      institution_metadata: { name: institution }.compact,
      raw_holdings_payload: investments
    )
  end

  # A position that was fully redeemed (TOTAL_WITHDRAWAL) or is worth nothing.
  def self.closed_position?(investment, net: false)
    inv = investment.with_indifferent_access
    inv[:status] == "TOTAL_WITHDRAWAL" || Pluggy::Mapping.investment_value(inv, net: net).zero?
  end

  def investment_value_net?
    pluggy_item.investment_value_net?
  end

  def investment_positions
    PluggyAccount::Investments::Positions.new(raw_holdings_payload, net: investment_value_net?)
  end

  # Stores the transactions of the latest fetch together with the window it covered and
  # whether the item was healthy, which decides whether missing entries may be deleted.
  def store_transactions_window!(transactions:, from:, to:, item_healthy:, fetched_at: Time.current, history: false)
    attributes = {
      raw_transactions_payload: {
        "window_from" => from.to_date.iso8601,
        "window_to" => to.to_date.iso8601,
        "item_healthy" => item_healthy,
        "transactions" => transactions
      },
      transactions_synced_through: fetched_at
    }
    attributes[:history_synced_from] = from.to_date if history
    update!(attributes)
  end

  def transactions_window
    payload = raw_transactions_payload
    payload.is_a?(Hash) ? payload : nil
  end

  def stored_transactions
    Array(transactions_window&.dig("transactions"))
  end

  # How far ahead a card's transactions are fetched: installments are billed monthly, and
  # Brazilian cards split purchases into up to 24 installments, rarely more.
  FUTURE_INSTALLMENTS_HORIZON = 3.years

  # What the card's future installments add up to: charges Pluggy dates after today, in the
  # month they will be billed, less any credits dated likewise. Pluggy's card balance is the
  # used limit, which includes them, while the transactions bring each one in only on its
  # date. Without leaving them out, every past day of the card would owe them too, and no
  # bill would ever look paid.
  def future_charges(today: Pluggy::Mapping.today)
    stored_transactions.sum(BigDecimal(0)) do |transaction|
      transaction = transaction.with_indifferent_access
      next BigDecimal(0) if transaction[:date].blank? || Pluggy::Mapping.local_date(transaction[:date]) <= today

      amount = Pluggy::Mapping.money(transaction[:amount]).abs
      transaction[:type] == "CREDIT" ? -amount : amount
    end
  end
end
