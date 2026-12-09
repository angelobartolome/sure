# frozen_string_literal: true

# Groups the open Pluggy investments of one item into the holdings Sure shows:
# - fixed income with the same item, product and rate terms is one holding (e.g. 27 CDBs
#   become "CDB 100% CDI"); Pluggy repeats the issuer's name for every application, and
#   maturity is deliberately not part of the key
# - listed assets with a ticker (stocks, ETFs, BDRs, REITs) are one holding per ticker
# - anything else (funds, COE, pension) is one holding per position
# Fixed income and funds have no market price, so they are counted in units of R$ 1 (one
# currency unit): quantity is the position's value, price is 1. Applications and
# redemptions then add and remove units one to one, which lets Sure rebuild the holding's
# history from its trades (see TradesProcessor).
class PluggyAccount::Investments::Positions
  Position = Struct.new(:key, :name, :ticker, :listed, :quantity, :price, :amount, :currency, :investment_ids, keyword_init: true)

  # net: value positions after the tax withheld on redemption (see Pluggy::Mapping.investment_value).
  def initialize(investments, net: false)
    @investments = Array(investments).map(&:with_indifferent_access)
    @net = net
  end

  def open_investments
    @investments.reject { |investment| PluggyAccount.closed_position?(investment, net: @net) }
  end

  def to_a
    open_investments.group_by { |investment| key_for(investment) }.map do |key, members|
      build(key, members)
    end
  end

  # Readable name of the position an investment belongs to, also for closed ones.
  def label_for(investment_id)
    investment = @investments.find { |inv| inv[:id].to_s == investment_id.to_s }
    return nil unless investment

    name_for(investment)
  end

  # The position an investment belongs to, also for closed ones: its key, name and ticker
  # (amount and quantity are that one investment's).
  def position_for(investment_id)
    investment = @investments.find { |inv| inv[:id].to_s == investment_id.to_s }
    return nil unless investment

    build(key_for(investment), [ investment ])
  end

  def key_for(investment)
    if (group = Pluggy::Mapping.fixed_income_group_key(investment))
      "fixed-income:#{group}"
    elsif listed?(investment)
      "ticker:#{investment[:code].to_s.upcase}"
    else
      "investment:#{investment[:id]}"
    end
  end

  private

    def listed?(investment)
      Pluggy::Mapping.exchange_traded?(investment) && investment[:code].to_s.match?(/\A[A-Za-z0-9.\-]{1,12}\z/)
    end

    def name_for(investment)
      if Pluggy::Mapping.fixed_income_group_key(investment)
        Pluggy::Mapping.fixed_income_group_name(investment)
      elsif investment[:code].present? && !investment[:name].to_s.upcase.start_with?(investment[:code].to_s.upcase)
        "#{investment[:code]} - #{investment[:name].to_s.strip}"
      else
        investment[:name].to_s.strip
      end
    end

    def build(key, members)
      sample = members.first
      amount = members.sum { |inv| Pluggy::Mapping.investment_value(inv, net: @net) }
      listed = key.start_with?("ticker:")
      if listed
        quantity = members.sum { |inv| BigDecimal((inv[:quantity] || 0).to_s) }
        quantity = BigDecimal("1") unless quantity.positive?
        price = (amount / quantity).round(4)
      else
        quantity = amount
        price = BigDecimal("1")
      end

      Position.new(
        key: key,
        name: name_for(sample),
        ticker: listed ? sample[:code].to_s.upcase : synthetic_ticker(key),
        listed: listed,
        quantity: quantity,
        price: price,
        amount: amount,
        currency: sample[:currencyCode].presence || "BRL",
        investment_ids: members.map { |inv| inv[:id].to_s }
      )
    end

    # Securities are global in Sure, so positions without a ticker get one derived from
    # their Pluggy identity (item id or investment id), never from their name.
    def synthetic_ticker(key)
      "PLUGGY:#{Digest::SHA256.hexdigest(key)[0, 12].upcase}"
    end
end
