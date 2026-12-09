# Pure mapping rules for Pluggy data: dates, money, institutions, account names,
# fixed-income grouping and the category codes the sync relies on.
# See docs/providers/pluggy.md. Account names use I18n.locale (the family's during a sync).
module Pluggy::Mapping
  TIMEZONE = "America/Sao_Paulo".freeze

  # Pluggy's aggregator connector: its name says nothing about the bank behind an item.
  MEU_PLUGGY_CONNECTOR_ID = 200

  # COMPE codes (first part of bankData.transferNumber) of common Brazilian institutions.
  COMPE_NAMES = {
    "001" => "Banco do Brasil",
    "033" => "Santander",
    "070" => "BRB",
    "077" => "Inter",
    "104" => "Caixa",
    "208" => "BTG Pactual",
    "212" => "Banco Original",
    "237" => "Bradesco",
    "260" => "Nubank",
    "290" => "PagBank",
    "323" => "Mercado Pago",
    "336" => "C6 Bank",
    "341" => "Itau",
    "380" => "PicPay",
    "422" => "Safra",
    "748" => "Sicredi",
    "756" => "Sicoob"
  }.freeze

  # Positions traded on an exchange (stocks, real-estate funds, BDRs, ETFs). A broker
  # settles their trades as one net amount per trading note, days later and after fees,
  # so there is no one-to-one cash movement per BUY/SELL.
  EXCHANGE_TRADED_TYPES = %w[EQUITY ETF].freeze

  module_function

  def exchange_traded?(investment)
    EXCHANGE_TRADED_TYPES.include?(investment.with_indifferent_access[:type].to_s)
  end

  # Pluggy sends dates in UTC, in several shapes for the same meaning. Date-only values
  # arrive as midnight UTC (seen as both .000Z and .001Z) and must not be shifted, or they
  # would land on the previous day in Brazil. Real timestamps are converted to the local date.
  def local_date(value, timezone: TIMEZONE)
    return value.to_date if value.is_a?(Date) && !value.is_a?(DateTime)

    text = value.to_s.strip
    raise ArgumentError, "Blank Pluggy date" if text.blank?
    return Date.iso8601(text) if text.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    return Date.iso8601(text[0, 10]) if text.match?(/T00:00:00(\.\d+)?Z\z/)

    Time.iso8601(text).in_time_zone(timezone).to_date
  end

  # Today in Brazil, the day Pluggy's dates are counted in.
  def today
    Time.current.in_time_zone(TIMEZONE).to_date
  end

  # Money as BigDecimal rounded to cents (floats like 55.900000000001 occur).
  def money(value)
    BigDecimal(value.to_s).round(2)
  end

  # A position's value. Net is Pluggy's `balance`: what a redemption pays out after the
  # income tax and IOF withheld, as the bank apps show it. Those shrink with the holding
  # period, so the net value steps up on bracket dates. Gross is `amount`, before them.
  # Each falls back to the other when absent.
  def investment_value(investment, net: false)
    inv = investment.with_indifferent_access
    preferred, fallback = net ? %i[balance amount] : %i[amount balance]
    money(inv[preferred].presence || inv[fallback] || 0)
  end

  def institution_from_compe(transfer_number)
    code = transfer_number.to_s.split("/").first.to_s.strip
    return nil unless code.match?(/\A\d{1,3}\z/)

    COMPE_NAMES[code.rjust(3, "0")]
  end

  # Name used to prefix an item's accounts: the user's label, else the connector name,
  # else (for Meu Pluggy, which hides the bank) the bank code of its accounts.
  def institution_name(label:, connector:, accounts:)
    return label if label.present?

    connector = connector&.with_indifferent_access
    if connector.present? && connector[:id].to_i != MEU_PLUGGY_CONNECTOR_ID && connector[:name].present?
      return connector[:name]
    end

    Array(accounts).each do |account|
      name = institution_from_compe(account.with_indifferent_access.dig(:bankData, :transferNumber))
      return name if name
    end
    nil
  end

  def credit_card?(account)
    account = account.with_indifferent_access
    account[:type] == "CREDIT" || account[:subtype] == "CREDIT_CARD"
  end

  # "Nubank - Checking 6789", "Nubank - Card Gold 1234" (pt-BR: "Nubank - Conta corrente 6789",
  # "Nubank - Cartão Gold 1234"). Bank accounts are named by kind, since Pluggy's names are
  # often the bank's legal name; cards keep their product name.
  def bank_account_name(account, institution: nil)
    account = account.with_indifferent_access
    label =
      if credit_card?(account)
        product = account[:marketingName].to_s.strip.presence || account[:name].to_s.strip
        product.match?(/cart[aã]o|\bcard\b/i) ? product : "#{I18n.t("pluggy_items.account_names.card")} #{product}".strip
      else
        I18n.t(account[:subtype] == "SAVINGS_ACCOUNT" ? "pluggy_items.account_names.savings" : "pluggy_items.account_names.checking")
      end
    currency = account[:currencyCode].present? && account[:currencyCode] != "BRL" ? " #{account[:currencyCode]}" : ""
    "#{prefix(institution)}#{label}#{currency}#{last_digits(account[:number])}"
  end

  def investments_account_name(institution)
    "#{prefix(institution)}#{I18n.t("pluggy_items.account_names.investments")}"
  end

  # Sure account type suggested for a Pluggy account at setup.
  def suggested_account_type(account)
    account = account.with_indifferent_access
    return [ "CreditCard", "credit_card" ] if credit_card?(account)

    [ "Depository", account[:subtype] == "SAVINGS_ACCOUNT" ? "savings" : "checking" ]
  end

  # Groups fixed-income positions with the same terms within one item, e.g. all
  # "CDB 100% CDI" from Nubank. Maturity is deliberately not part of it. Nil for anything
  # that stays one holding per position (stocks, funds, ...).
  def fixed_income_group_key(investment)
    inv = investment.with_indifferent_access
    return nil unless inv[:type] == "FIXED_INCOME"

    parts = [ inv[:subtype] || "fixed", inv[:rateType] || "pre", number(inv[:rate]), number(inv[:fixedAnnualRate]) ]
    "#{inv[:itemId]}.#{parts.join("-")}".downcase.gsub(/[^\w.-]+/, "_")
  end

  # "CDB 100% CDI": the terms shared by every member of a fixed-income group.
  def fixed_income_group_name(sample)
    inv = sample.with_indifferent_access
    [ inv[:subtype] || "Renda fixa", format_rate(inv) ].compact.join(" ")
  end

  def format_rate(investment)
    inv = investment.with_indifferent_access
    rate = inv[:rate].presence && inv[:rate].to_d.nonzero? && number(inv[:rate])
    fixed = inv[:fixedAnnualRate].presence && inv[:fixedAnnualRate].to_d.nonzero? && number(inv[:fixedAnnualRate])
    rate_type = inv[:rateType].presence

    if rate_type && rate
      fixed ? "#{rate}% #{rate_type} + #{fixed}%" : "#{rate}% #{rate_type}"
    elsif rate_type && fixed
      "#{rate_type} + #{fixed}%"
    elsif fixed
      "#{fixed}% a.a."
    end
  end

  # Own money (not income or expense), from Pluggy's category codes:
  # 04* same-person transfer, 05100000 credit card payment, 03* (except 0306 interest and
  # dividends) investment applications and redemptions.
  def own_money(category_id)
    code = category_id.to_s
    return nil unless code.match?(/\A\d{8}\z/)
    return "transfer" if code.start_with?("04")
    return "card_payment" if code == "05100000"
    return "investment" if code.start_with?("03") && !code.start_with?("0306")

    nil
  end

  # "08010000" -> "08000000"
  def category_group_id(category_id)
    code = category_id.to_s
    code.match?(/\A\d{8}\z/) ? "#{code[0, 2]}000000" : nil
  end

  def prefix(institution)
    institution.present? ? "#{institution} - " : ""
  end

  def last_digits(number)
    digits = number.to_s.gsub(/\D/, "")
    digits.length >= 4 ? " #{digits[-4..]}" : ""
  end

  # 100 -> "100", 6.5 -> "6.5", nil -> ""
  def number(value)
    return "" if value.nil? || value.to_s.strip.empty?

    decimal = BigDecimal(value.to_s)
    decimal.frac.zero? ? decimal.to_i.to_s : decimal.to_s("F")
  end
end
