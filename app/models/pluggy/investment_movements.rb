# Corrections to Pluggy's investment movements (BUY/SELL rows with Pluggy's camelCase keys,
# plus "investmentId"). Pure functions; see docs/providers/pluggy.md, "Investments".
module Pluggy::InvestmentMovements
  SYNTHETIC_ID_PREFIX = "synthetic-".freeze

  module_function

  # The application of a fixed-income position for which Pluggy returns no BUY (seen with
  # Nubank: positions keep their issue date and invested amount, but some have no
  # movements). Nil when the position has a BUY, or lacks the date or the amount.
  def missing_purchase(investment, transactions)
    inv = investment.with_indifferent_access
    return nil unless inv[:type] == "FIXED_INCOME" && inv[:id].present?
    return nil if Array(transactions).any? { |transaction| transaction.with_indifferent_access[:type] == "BUY" }

    date = inv[:purchaseDate].presence || inv[:issueDate].presence
    amount = inv[:amountOriginal].presence && Pluggy::Mapping.money(inv[:amountOriginal])
    return nil unless date && amount&.positive?

    { "id" => synthetic_id(inv[:id]), "type" => "BUY", "date" => date, "amount" => amount.to_s("F"), "synthetic" => true }
  end

  def synthetic_id(investment_id)
    "#{SYNTHETIC_ID_PREFIX}#{investment_id}"
  end

  # Marks rollovers with "rollover" => true: a SELL of one position and a BUY of another on
  # the same day, for the same amount (the SELL's net amount). A matured CDB reinvested by
  # the bank is reported as both, although no money left the investments account.
  def mark_rollovers(rows)
    rows = rows.map { |row| row.to_h.stringify_keys }
    rows.group_by { |row| row["date"].present? ? Pluggy::Mapping.local_date(row["date"]) : nil }.each do |date, day_rows|
      next if date.nil?

      buys = day_rows.select { |row| row["type"] == "BUY" }
      day_rows.select { |row| row["type"] == "SELL" }.each do |sell|
        value = sell["netAmount"].presence || sell["amount"]
        next if value.blank?

        buy = buys.find do |candidate|
          candidate["amount"].present? && candidate["investmentId"] != sell["investmentId"] &&
            Pluggy::Mapping.money(candidate["amount"]).abs == Pluggy::Mapping.money(value).abs
        end
        next unless buy

        buys.delete(buy)
        sell["rollover"] = buy["rollover"] = true
      end
    end
    rows
  end
end
