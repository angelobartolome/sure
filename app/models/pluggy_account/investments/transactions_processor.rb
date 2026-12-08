# frozen_string_literal: true

# Books Pluggy's investment BUY/SELL as cash movements on the investments account:
# a BUY (application) brings money in, a SELL (redemption) takes it out. As transactions,
# not trades, they can be matched by Sure's transfer matcher against the checking-account
# side, which turns the application into a transfer instead of an expense.
# A SELL uses the net amount, which is what reaches the checking account.
#
# Exchange-traded positions (stocks, real-estate funds, ETFs) are left out: the broker
# settles them as one net amount per trading note, days later and after fees, so per-trade
# movements would never match the cash side and would count as income and expenses.
# Their value is followed through the holdings instead.
#
# Rollovers (a matured position reinvested the same day, see Pluggy::InvestmentMovements)
# move no money in or out, so they are not booked, and earlier bookings are removed unless
# the user edited them or they are in a transfer. An application made up from a position because Pluggy had no BUY for it is
# taken over by the real BUY if Pluggy sends one later, keeping its transfer and edits.
class PluggyAccount::Investments::TransactionsProcessor
  SOURCE = "pluggy".freeze

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    return { imported: 0 } unless account

    rows = Array(pluggy_account.raw_investment_transactions_payload).map(&:with_indifferent_access)
    exchange_traded, rows = rows.partition { |row| Pluggy::Mapping.exchange_traded?(type: row[:investmentType]) }
    rollovers, movements = rows.partition { |row| row[:rollover] }

    removed = remove_movements(rollovers.map { |row| "pluggy_invtx_#{row[:id]}" })
    removed += remove_exchange_traded_movements(exchange_traded.map { |row| row[:investmentId] })

    imported = movements.count do |row|
      adopt_synthetic_entry(row)
      import(row)
    rescue => e
      Rails.logger.error("PluggyAccount::Investments::TransactionsProcessor - #{e.class}: #{e.message}")
      false
    end

    { imported: imported, removed: removed }
  end

  private

    def account
      pluggy_account.account
    end

    def positions
      @positions ||= PluggyAccount::Investments::Positions.new(pluggy_account.raw_holdings_payload)
    end

    def movement_entries
      account.entries.where(source: SOURCE, entryable_type: "Transaction").where("entries.external_id LIKE ?", "pluggy_invtx_%")
    end

    def remove_movements(external_ids)
      return 0 if external_ids.empty?

      destroy_unprotected(movement_entries.where(external_id: external_ids))
    end

    # Exchange-traded positions are followed through holdings and trades, so cash movements
    # booked for them earlier are removed.
    def remove_exchange_traded_movements(investment_ids)
      investment_ids = (investment_ids + exchange_traded_holding_ids).compact_blank.map(&:to_s).uniq
      return 0 if investment_ids.empty?

      destroy_unprotected(
        movement_entries.joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
          .where("transactions.extra -> 'pluggy' ->> 'investment_id' IN (?)", investment_ids)
      )
    end

    def exchange_traded_holding_ids
      Array(pluggy_account.raw_holdings_payload)
        .select { |investment| Pluggy::Mapping.exchange_traded?(investment) }
        .map { |investment| investment.with_indifferent_access[:id] }
    end

    # Leaves what the user edited or confirmed as a transfer.
    def destroy_unprotected(scope)
      entries = scope.includes(:entryable).reject { |entry| entry.protected_from_sync? || entry.entryable.transfer.present? }
      entries.each(&:destroy!)
      entries.size
    end

    # A real BUY for a position whose application was made up: the made-up entry becomes
    # the real one, so the import updates it instead of adding a second application.
    def adopt_synthetic_entry(row)
      return if row[:type] != "BUY" || row[:synthetic] || row[:id].blank? || row[:investmentId].blank?

      external_id = "pluggy_invtx_#{row[:id]}"
      return if movement_entries.exists?(external_id: external_id)

      synthetic = movement_entries.find_by(external_id: "pluggy_invtx_#{Pluggy::InvestmentMovements.synthetic_id(row[:investmentId])}")
      synthetic&.update!(external_id: external_id)
    end

    def import(row)
      buy = row[:type] == "BUY"
      value = buy ? row[:amount] : (row[:netAmount].presence || row[:amount])
      return false if row[:id].blank? || value.blank?

      amount = Pluggy::Mapping.money(value).abs
      return false if amount.zero?

      label = positions.label_for(row[:investmentId]) || row[:investmentName].to_s.strip
      Account::ProviderImportAdapter.new(account).import_transaction(
        external_id: "pluggy_invtx_#{row[:id]}",
        amount: buy ? -amount : amount,
        currency: pluggy_account.currency.presence || account.currency,
        date: Pluggy::Mapping.local_date(row[:date]),
        name: [ I18n.t(buy ? "pluggy_items.investment_transactions.contribution" : "pluggy_items.investment_transactions.withdrawal"), label.presence ].compact.join(" - "),
        source: SOURCE,
        investment_activity_label: buy ? "Contribution" : "Withdrawal",
        allow_heuristic_matching: false,
        extra: {
          SOURCE => {
            "investment_id" => row[:investmentId].to_s,
            "type" => row[:type],
            "gross_amount" => row[:amount].presence && Pluggy::Mapping.money(row[:amount]).abs.to_s("F"),
            "net_amount" => row[:netAmount].presence && Pluggy::Mapping.money(row[:netAmount]).abs.to_s("F"),
            "from_position" => row[:synthetic] ? true : nil
          }.compact
        },
        replace_extra_namespaces: [ SOURCE ]
      )
      true
    end
end
