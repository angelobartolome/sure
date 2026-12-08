# frozen_string_literal: true

require "digest/md5"

# Imports one Pluggy transaction (GET /v2/transactions) into a linked Sure account.
#
# - Direction comes from `type`; the sign of `amount` differs by account kind (bank debits
#   are negative, card purchases positive). Sure stores outflows as positive amounts.
# - Foreign purchases: `amount`/`currencyCode` are in the original currency and
#   `amountInAccountCurrency` in the account's; the latter is booked, the former kept as fx.
# - Future-dated transactions (card installments) are skipped until their date.
# - Pending state, Pluggy's category and the own-money signal live in extra["pluggy"].
class PluggyEntry::Processor
  SOURCE = "pluggy".freeze

  def self.external_id(pluggy_transaction_id)
    "pluggy_#{pluggy_transaction_id}"
  end

  def initialize(pluggy_transaction, pluggy_account:, category_lookup: nil, today: nil)
    @data = pluggy_transaction.with_indifferent_access
    @pluggy_account = pluggy_account
    @category_lookup = category_lookup
    @today = today
  end

  # Returns the Entry, or nil when the transaction is skipped.
  def process
    return nil unless account
    raise ArgumentError, "Pluggy transaction without id" if data[:id].blank?
    return nil if date > today
    return nil if pending? && !include_pending?

    import_adapter.import_transaction(
      external_id: self.class.external_id(data[:id]),
      amount: amount,
      currency: currency,
      date: date,
      name: name,
      source: SOURCE,
      category_id: category_id,
      merchant: merchant,
      notes: notes,
      extra: { SOURCE => pluggy_extra },
      replace_extra_namespaces: [ SOURCE ]
    )
  end

  private

    attr_reader :data, :pluggy_account, :category_lookup

    def account
      @account ||= pluggy_account.account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def today
      @today ||= Pluggy::Mapping.today
    end

    def include_pending?
      Rails.configuration.x.pluggy.include_pending
    end

    # On a card, Open Finance marks everything in the open bill PENDING (the bill payment
    # included) until the bill closes, although the charges are final. Those carry the
    # bill they are headed for (billPostDate, billForecastDate) and are booked; only a
    # PENDING card transaction without one is treated as pending.
    def pending?
      data[:status] == "PENDING" && !unbilled?
    end

    def unbilled?
      return false unless pluggy_account.credit? && data[:status] == "PENDING"

      metadata = data[:creditCardMetadata] || {}
      metadata[:billPostDate].present? || metadata[:billForecastDate].present?
    end

    def date
      @date ||= Pluggy::Mapping.local_date(data[:date])
    end

    def booked_value
      data[:amountInAccountCurrency].nil? ? data[:amount] : data[:amountInAccountCurrency]
    end

    def amount
      value = Pluggy::Mapping.money(booked_value).abs
      data[:type] == "CREDIT" ? -value : value
    end

    def currency
      pluggy_account.currency.presence || account.currency
    end

    def institution
      pluggy_account.institution_metadata&.dig("name")
    end

    def payee
      @payee ||= Pluggy::Names.payee_name(data, institution: institution)
    end

    def name
      Pluggy::Names.describe(data, payee)
    end

    # The bank's own text, kept when the readable name differs from it.
    def notes
      original = data[:description].to_s.squish
      original.presence unless original == name
    end

    def merchant
      return nil if data.dig(:merchant, :name).blank? && data.dig(:merchant, :businessName).blank?

      import_adapter.find_or_create_merchant(
        provider_merchant_id: "pluggy_merchant_#{Digest::MD5.hexdigest(payee.downcase)}",
        name: payee,
        source: SOURCE
      )
    rescue ActiveRecord::RecordInvalid => e
      Rails.logger.warn("PluggyEntry::Processor - merchant '#{payee}' not saved: #{e.message}")
      nil
    end

    def own_money
      Pluggy::Mapping.own_money(data[:categoryId])
    end

    # Own money is not income or expense, so it gets no category from the hint.
    def category_id
      return nil if own_money || category_lookup.nil?

      category_lookup.category_id_for(data[:categoryId])
    end

    def foreign?
      data[:currencyCode].present? && !data[:amountInAccountCurrency].nil? && data[:currencyCode] != currency
    end

    def installment
      number = data.dig(:creditCardMetadata, :installmentNumber)
      total = data.dig(:creditCardMetadata, :totalInstallments)
      "#{number}/#{total}" if number.present? && total.to_i > 1
    end

    def pluggy_extra
      {
        "pending" => pending?,
        "unbilled" => (true if unbilled?),
        "category_id" => data[:categoryId].presence,
        "category" => category_lookup&.group_name(data[:categoryId]),
        "subcategory" => category_lookup&.subcategory_name(data[:categoryId]),
        "own_money" => own_money,
        "fx_from" => (data[:currencyCode] if foreign?),
        "fx_amount" => (Pluggy::Mapping.money(data[:amount]).abs.to_s("F") if foreign?),
        "installment" => installment,
        "operation_type" => data[:operationType].presence
      }.compact
    end
end
