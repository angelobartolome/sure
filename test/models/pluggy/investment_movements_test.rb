require "test_helper"

class Pluggy::InvestmentMovementsTest < ActiveSupport::TestCase
  CDB = { "id" => "inv-new", "type" => "FIXED_INCOME", "subtype" => "CDB", "issueDate" => "2026-09-12T03:00:00.000Z", "amountOriginal" => 5856.2300000000005 }.freeze

  test "makes up the application of a fixed-income position without a BUY" do
    purchase = Pluggy::InvestmentMovements.missing_purchase(CDB, [])

    assert_equal "synthetic-inv-new", purchase["id"]
    assert_equal "BUY", purchase["type"]
    assert_equal "5856.23", purchase["amount"]
    assert_equal Date.new(2026, 9, 12), Pluggy::Mapping.local_date(purchase["date"])
    assert purchase["synthetic"]
  end

  test "prefers the purchase date to the issue date" do
    purchase = Pluggy::InvestmentMovements.missing_purchase(CDB.merge("purchaseDate" => "2026-09-15T03:00:00.000Z"), [])

    assert_equal Date.new(2026, 9, 15), Pluggy::Mapping.local_date(purchase["date"])
  end

  test "makes up nothing when Pluggy has a BUY, or the date or amount is missing, or it is not fixed income" do
    assert_nil Pluggy::InvestmentMovements.missing_purchase(CDB, [ { type: "BUY", amount: 5856.23 } ])
    assert_nil Pluggy::InvestmentMovements.missing_purchase(CDB.except("issueDate"), [])
    assert_nil Pluggy::InvestmentMovements.missing_purchase(CDB.merge("amountOriginal" => 0), [])
    assert_nil Pluggy::InvestmentMovements.missing_purchase(CDB.merge("type" => "MUTUAL_FUND"), [])
  end

  test "a SELL of one position and a BUY of another on the same day for the net amount are a rollover" do
    rows = Pluggy::InvestmentMovements.mark_rollovers([
      { "id" => "old-sell", "type" => "SELL", "date" => "2026-08-05T03:00:00.000Z", "amount" => 6140.59, "netAmount" => 5932.72, "investmentId" => "inv-old" },
      { "id" => "new-buy", "type" => "BUY", "date" => "2026-08-05T03:00:00.000Z", "amount" => 5932.72, "investmentId" => "inv-new" },
      { "id" => "other-buy", "type" => "BUY", "date" => "2026-08-05T03:00:00.000Z", "amount" => 5932.72, "investmentId" => "inv-other" }
    ])

    assert_equal [ true, true, nil ], rows.map { |row| row["rollover"] }
  end

  test "different days, amounts or the same position are not a rollover" do
    rows = Pluggy::InvestmentMovements.mark_rollovers([
      { "id" => "sell", "type" => "SELL", "date" => "2026-08-05T03:00:00.000Z", "amount" => 100, "investmentId" => "inv-a" },
      { "id" => "next-day", "type" => "BUY", "date" => "2026-08-06T03:00:00.000Z", "amount" => 100, "investmentId" => "inv-b" },
      { "id" => "other-amount", "type" => "BUY", "date" => "2026-08-05T03:00:00.000Z", "amount" => 100.01, "investmentId" => "inv-b" },
      { "id" => "same-position", "type" => "BUY", "date" => "2026-08-05T03:00:00.000Z", "amount" => 100, "investmentId" => "inv-a" }
    ])

    assert rows.none? { |row| row["rollover"] }
  end
end
