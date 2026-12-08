# frozen_string_literal: true

# Writes today's holdings of a Pluggy investments account (see Positions for grouping).
# Positions that closed since an earlier sync today are removed from today's snapshot.
class PluggyAccount::Investments::HoldingsProcessor
  SOURCE = "pluggy".freeze

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    return { holdings: 0 } unless account

    date = Date.current
    kept = positions.filter_map { |position| import(position, date) }
    kept_ids = kept.map(&:id)
    superseded = kept.flat_map { |holding| remove_superseded(holding) }.uniq - kept.map(&:security_id)
    remove_calculated(superseded)

    account.holdings
      .where(date: date)
      .where("external_id LIKE ?", "pluggy_holding_%")
      .where.not(id: kept_ids)
      .destroy_all

    { holdings: kept_ids.size }
  end

  # Listed tickers go through Sure's resolver (prices, logos); everything else, and any
  # ticker the resolver cannot place, becomes an offline security.
  #
  # The resolver can fall back to a close match on another ticker or exchange (BRK.B came
  # back as BRKC, an options ETF; PRIO3 as PRIO3.BA in Buenos Aires), which for a position
  # Pluggy names exactly is always wrong. Only the same ticker is taken, with the B3 suffix
  # for BRL (PETR4.SA). A position keeps the market security it was matched to before, so
  # a rate-limited lookup does not move it to an offline one between syncs.
  def security_for(position)
    if position.listed
      symbols = accepted_symbols(position)
      previous = previous_market_security(position, symbols)
      return previous if previous

      begin
        security = Security::Resolver.new(symbols.first, exchange_operating_mic: exchange_for(position)).resolve
        return security if symbols.include?(security&.ticker.to_s.upcase)

        Rails.logger.warn("PluggyAccount::Investments::HoldingsProcessor - #{position.ticker} resolved to #{security&.ticker}, ignored")
      rescue => e
        Rails.logger.warn("PluggyAccount::Investments::HoldingsProcessor - resolver failed for #{position.ticker}: #{e.class}")
      end
    end

    Security.find_or_initialize_by_ticker_and_exchange(ticker: position.ticker, exchange_operating_mic: (exchange_for(position) if position.listed)).tap do |security|
      security.offline = true unless position.listed && security.persisted?
      security.name = position.name if security.name.blank?
      security.save! if security.changed?
    end
  end

  # The tickers a listed position may resolve to, the one to look up first. US share
  # classes are written with a dot (BRK.B); market data uses a dash (BRK-B).
  def accepted_symbols(position)
    ticker = position.ticker.to_s.upcase
    if position.currency == "BRL"
      [ ticker, "#{ticker}.SA" ]
    elsif ticker.match?(/\A[A-Z]+\.[A-Z]\z/)
      [ ticker.tr(".", "-"), ticker ]
    else
      [ ticker ]
    end
  end

  private

    def account
      pluggy_account.account
    end

    def positions
      PluggyAccount::Investments::Positions.new(pluggy_account.raw_holdings_payload).to_a
    end

    def import(position, date)
      security = security_for(position)
      return nil unless security

      Account::ProviderImportAdapter.new(account).import_holding(
        security: security,
        quantity: position.quantity,
        amount: position.amount,
        currency: position.currency,
        date: date,
        price: position.price,
        external_id: "#{external_id_prefix(position)}#{date.iso8601}",
        account_provider_id: pluggy_account.account_provider&.id,
        source: SOURCE,
        delete_future_holdings: false
      )
    rescue => e
      Rails.logger.error("PluggyAccount::Investments::HoldingsProcessor - #{position.key}: #{e.class} #{e.message}")
      nil
    end

    def external_id_prefix(position)
      "pluggy_holding_#{Digest::SHA256.hexdigest(position.key)[0, 16]}_"
    end

    def previous_market_security(position, symbols)
      return nil unless account

      account.holdings
        .where("holdings.external_id LIKE ?", "#{external_id_prefix(position)}%")
        .joins(:security)
        .where(securities: { offline: false, ticker: symbols })
        .order(date: :desc)
        .first&.security
    end

    # Snapshots of the same position on another security (one an earlier sync matched
    # differently) would count it twice next to the history rebuilt on this one.
    def remove_superseded(holding)
      prefix = holding.external_id.to_s.sub(/\d{4}-\d{2}-\d{2}\z/, "")
      return [] if prefix.blank? || prefix == holding.external_id

      account.holdings.where("external_id LIKE ?", "#{prefix}%").where.not(security_id: holding.security_id).destroy_all.map(&:security_id)
    end

    # The history Sure calculated on a security a position left. Its trades move to the
    # new security in the same sync (TradesProcessor), and the next materialization
    # rebuilds the history there.
    def remove_calculated(security_ids)
      return if security_ids.empty?

      account.holdings.where(security_id: security_ids, account_provider_id: nil).delete_all
    end

    # A BRL ticker is listed on B3 (PETR4, BOVA11); without the hint the resolver could pick
    # a security with the same symbol on another exchange. Others (e.g. US stocks held
    # through a Brazilian broker) are left to the resolver.
    def exchange_for(position)
      "BVMF" if position.currency == "BRL"
    end
end
