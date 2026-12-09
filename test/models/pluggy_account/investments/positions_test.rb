require "test_helper"

class PluggyAccount::Investments::PositionsTest < ActiveSupport::TestCase
  setup do
    @investments = JSON.parse(file_fixture("pluggy/investments.json").read)["results"]
  end

  test "groups fixed income by terms, keeps tickers, drops closed positions" do
    positions = PluggyAccount::Investments::Positions.new(@investments).to_a.index_by(&:name)

    assert_equal [ "AMZN - Amazon.com Inc.", "CDB 100% CDI" ], positions.keys.sort

    cdb = positions["CDB 100% CDI"]
    assert_equal BigDecimal("3030.00"), cdb.amount # gross (amount), not net balance
    assert_equal BigDecimal("3030.00"), cdb.quantity
    assert_equal 1, cdb.price
    assert_equal %w[inv-cdb-1 inv-cdb-2], cdb.investment_ids
    assert_match(/\APLUGGY:[0-9A-F]{12}\z/, cdb.ticker)
    assert_not cdb.listed

    stock = positions["AMZN - Amazon.com Inc."]
    assert stock.listed
    assert_equal "AMZN", stock.ticker
    assert_equal 2, stock.quantity
    assert_equal BigDecimal("200"), stock.price
  end

  test "values positions net of the taxes withheld on redemption when asked" do
    positions = PluggyAccount::Investments::Positions.new(@investments, net: true).to_a.index_by(&:name)

    cdb = positions["CDB 100% CDI"]
    assert_equal BigDecimal("3000.30"), cdb.amount
    assert_equal BigDecimal("3000.30"), cdb.quantity
  end

  test "synthetic tickers are stable and differ between items" do
    other_item = @investments.map { |inv| inv.merge("itemId" => "22222222-2222-4222-8222-222222222222") }
    ticker = ->(list) { PluggyAccount::Investments::Positions.new(list).to_a.find { |p| p.name == "CDB 100% CDI" }.ticker }

    assert_equal ticker.call(@investments), ticker.call(@investments)
    assert_not_equal ticker.call(@investments), ticker.call(other_item)
  end

  test "finds the position of any investment, closed ones included" do
    positions = PluggyAccount::Investments::Positions.new(@investments)

    open_cdb = positions.to_a.find { |p| p.name == "CDB 100% CDI" }
    assert_equal open_cdb.ticker, positions.position_for("inv-cdb-1").ticker
    assert_equal "CDB 110% CDI", positions.position_for("inv-cdb-closed").name
    assert_nil positions.position_for("unknown")
  end

  test "labels closed positions too, for their redemptions" do
    assert_equal "CDB 110% CDI", PluggyAccount::Investments::Positions.new(@investments).label_for("inv-cdb-closed")
  end
end
