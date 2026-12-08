# frozen_string_literal: true

# Books Pluggy's investment BUY/SELL as trades on the investments account, so Sure can
# rebuild each holding's history backwards from today's snapshot instead of showing it
# only from the first sync. Cash stays at zero: every trade is paired with a cash entry
# that brings its money in (or takes it out).
#
# Fixed income and funds: the cash entry is the application or redemption that
# TransactionsProcessor books (and that can be matched as a transfer from checking).
# They are counted in units of R$ 1 (see Positions), so a BUY of R$ 1.000 adds 1.000
# units at price 1. A SELL removes its gross amount and takes the difference to the net
# amount (income tax, IOF) as a fee. Rollovers get trades too: they move value between
# holdings without touching cash. Yield is not a movement, so a holding's past value is
# today's value less what was applied since: earlier days show the yield earned later.
#
# Exchange-traded positions (stocks, real-estate funds, ETFs): the trade has Pluggy's
# quantity and price, and past values follow market prices. Their cash entry is booked
# here (a funds movement, out of budgets), since the broker's settlement never matches a
# single trade (see TransactionsProcessor). Pluggy repeats a trading note's fees on every
# row of the note, so fees are left out.
#
# Trades are never removed when a row leaves Pluggy's window, since older SELLs are not
# fetched again.
class PluggyAccount::Investments::TradesProcessor
  SOURCE = "pluggy".freeze
  EXTERNAL_ID_PREFIX = "pluggy_invtrade_".freeze
  FUNDING_PREFIX = "pluggy_invfund_".freeze
  UNIT_TICKER_PREFIX = "PLUGGY:".freeze

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    return { trades: 0 } unless account

    rows = Array(pluggy_account.raw_investment_transactions_payload).map(&:with_indifferent_access)

    imported = rows.count do |row|
      adopt_synthetic_trade(row)
      import(row)
    rescue => e
      Rails.logger.error("PluggyAccount::Investments::TradesProcessor - #{e.class}: #{e.message}")
      false
    end

    anchor_unit_prices

    { trades: imported }
  end

  private

    def account
      pluggy_account.account
    end

    def positions
      @positions ||= PluggyAccount::Investments::Positions.new(pluggy_account.raw_holdings_payload)
    end

    def holdings_processor
      @holdings_processor ||= PluggyAccount::Investments::HoldingsProcessor.new(pluggy_account)
    end

    def trade_entries
      account.entries.where(source: SOURCE, entryable_type: "Trade").where("entries.external_id LIKE ?", "#{EXTERNAL_ID_PREFIX}%")
    end

    # Securities by position key, so a group of applications resolves once.
    def security_for(investment_id)
      position = positions.position_for(investment_id)
      return nil unless position

      @securities ||= {}
      @securities[position.key] ||= [ position, holdings_processor.security_for(position) ]
    end

    # A real BUY for a position whose application was made up takes over its trade, as
    # TransactionsProcessor does for the cash movement.
    def adopt_synthetic_trade(row)
      return if row[:type] != "BUY" || row[:synthetic] || row[:id].blank? || row[:investmentId].blank?

      external_id = "#{EXTERNAL_ID_PREFIX}#{row[:id]}"
      return if trade_entries.exists?(external_id: external_id)

      synthetic = trade_entries.find_by(external_id: "#{EXTERNAL_ID_PREFIX}#{Pluggy::InvestmentMovements.synthetic_id(row[:investmentId])}")
      synthetic&.update!(external_id: external_id)
    end

    def import(row)
      return false if row[:id].blank? || row[:date].blank? || row[:amount].blank?

      external_id = "#{EXTERNAL_ID_PREFIX}#{row[:id]}"
      return false if trade_entries.find_by(external_id: external_id)&.protected_from_sync?

      position, security = security_for(row[:investmentId])
      return false unless security

      security = booked_market_security(external_id, position) || security if position.listed

      trade = position.listed ? listed_trade(row) : unit_trade(row)
      return false unless trade

      buy = row[:type] == "BUY"
      currency = pluggy_account.currency.presence || account.currency
      date = Pluggy::Mapping.local_date(row[:date])
      adapter = Account::ProviderImportAdapter.new(account)

      adapter.import_trade(
        **trade,
        external_id: external_id,
        security: security,
        currency: currency,
        date: date,
        name: trade_name(buy, security),
        source: SOURCE,
        activity_label: buy ? "Buy" : "Sell"
      )
      fund(adapter, row, trade[:amount], currency: currency, date: date, security: security) if position.listed
      true
    end

    # A sold position has no snapshot to keep its market match, so its trade keeps the
    # market security it was booked on when the lookup now falls back to offline.
    def booked_market_security(external_id, position)
      security = trade_entries.find_by(external_id: external_id)&.trade&.security
      security if security && !security.offline && holdings_processor.accepted_symbols(position).include?(security.ticker.to_s.upcase)
    end

    # R$ 1 units: a BUY adds its amount, a SELL removes its gross amount and pays out the net.
    def unit_trade(row)
      buy = row[:type] == "BUY"
      gross = Pluggy::Mapping.money(row[:amount]).abs
      return nil if gross.zero?

      net = buy ? gross : Pluggy::Mapping.money(row[:netAmount].presence || row[:amount]).abs
      {
        quantity: buy ? gross : -gross,
        price: BigDecimal("1"),
        amount: buy ? net : -net,
        fee: buy ? nil : [ gross - net, 0 ].max
      }
    end

    # Shares at Pluggy's price; the amount is what Pluggy reports (net of a SELL).
    def listed_trade(row)
      buy = row[:type] == "BUY"
      quantity = BigDecimal((row[:quantity] || 0).to_s).abs
      price = row[:value].present? ? Pluggy::Mapping.money(row[:value]).abs : nil
      gross = Pluggy::Mapping.money(row[:amount]).abs
      return nil if quantity.zero? || gross.zero?

      price = (gross / quantity).round(10) unless price&.positive?
      net = buy ? gross : Pluggy::Mapping.money(row[:netAmount].presence || row[:amount]).abs
      { quantity: buy ? quantity : -quantity, price: price, amount: buy ? net : -net }
    end

    # The money a stock trade used or freed, in and out of the account the same day.
    def fund(adapter, row, trade_amount, currency:, date:, security:)
      external_id = "#{FUNDING_PREFIX}#{row[:id]}"
      return if account.entries.find_by(external_id: external_id, source: SOURCE)&.protected_from_sync?

      buy = trade_amount.positive?
      adapter.import_transaction(
        external_id: external_id,
        amount: -trade_amount,
        currency: currency,
        date: date,
        name: [ I18n.t(buy ? "pluggy_items.investment_trades.funding_in" : "pluggy_items.investment_trades.funding_out"), security.ticker ].join(" - "),
        source: SOURCE,
        kind: "funds_movement",
        # "Transfer" keeps it a funds movement; "Contribution" would make it an
        # investment contribution, which budgets count.
        investment_activity_label: "Transfer",
        allow_heuristic_matching: false,
        extra: { SOURCE => { "investment_id" => row[:investmentId].to_s, "funds_trade" => true } },
        replace_extra_namespaces: [ SOURCE ]
      )
    end

    def trade_name(buy, security)
      verb = I18n.t(buy ? "pluggy_items.investment_trades.buy" : "pluggy_items.investment_trades.sell")
      [ verb, security.name.presence ].compact.join(" - ")
    end

    # A unit is worth R$ 1 on every day, so each unit-priced holding gets that price from
    # the start of the account's history. Without it, a holding the trades only explain
    # in part would have no price, and no value, before its first trade.
    def anchor_unit_prices
      date = account.start_date
      currency = pluggy_account.currency.presence || account.currency

      securities = positions.to_a.reject(&:listed).filter_map { |position| holdings_processor.security_for(position) }
      securities += Security.where(id: trade_entries.joins("INNER JOIN trades ON trades.id = entries.entryable_id").select("trades.security_id"))
        .where("securities.ticker LIKE ?", "#{UNIT_TICKER_PREFIX}%")

      securities.uniq.each do |security|
        Security::Price.find_or_create_by!(security: security, date: date, currency: currency) do |price|
          price.price = 1
        end
      end
    end
end
