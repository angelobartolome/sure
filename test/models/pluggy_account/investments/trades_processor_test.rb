require "test_helper"

class PluggyAccount::Investments::TradesProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @pluggy_account = @pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "investments:item-1", kind: "investments", name: "Corretora - Investments", currency: "BRL",
      raw_holdings_payload: [
        { "id" => "inv-cdb", "type" => "FIXED_INCOME", "subtype" => "CDB", "itemId" => "item-1", "rate" => 100, "rateType" => "CDI", "balance" => 1000, "status" => "ACTIVE" },
        { "id" => "inv-lci", "type" => "FIXED_INCOME", "subtype" => "LCI", "itemId" => "item-1", "rate" => 90, "rateType" => "CDI", "balance" => 0, "status" => "TOTAL_WITHDRAWAL" },
        { "id" => "inv-stock", "type" => "EQUITY", "subtype" => "STOCK", "code" => "PETR4", "name" => "Petrobras", "quantity" => 10, "balance" => 400, "status" => "ACTIVE" }
      ]
    )
    @account = @family.accounts.create!(name: "Investments", balance: 0, currency: "BRL", accountable: Investment.new)
    @pluggy_account.ensure_account_provider!(@account)
  end

  def row(id, investment_id, type, amount, date: Date.current, net: amount, quantity: nil, value: nil)
    investment_type = investment_id == "inv-stock" ? "EQUITY" : "FIXED_INCOME"
    { "id" => id, "type" => type, "date" => "#{date.iso8601}T15:00:00.000Z", "amount" => amount, "netAmount" => net,
      "quantity" => quantity, "value" => value, "investmentId" => investment_id, "investmentType" => investment_type }.compact
  end

  def process(rows)
    @pluggy_account.update!(raw_investment_transactions_payload: rows)
    PluggyAccount::Investments::TradesProcessor.new(@pluggy_account.reload).process
  end

  def trade(id)
    @account.entries.find_by!(external_id: "pluggy_invtrade_#{id}")
  end

  test "books applications and redemptions as trades in R$ 1 units" do
    result = process([
      row("buy", "inv-cdb", "BUY", 600),
      row("sell", "inv-lci", "SELL", 500, net: 480)
    ])

    assert_equal 2, result[:trades]

    buy = trade("buy")
    assert_equal BigDecimal("600"), buy.trade.qty
    assert_equal 1, buy.trade.price
    assert_equal BigDecimal("600"), buy.amount
    assert_match(/\APLUGGY:/, buy.trade.security.ticker)

    sell = trade("sell")
    assert_equal BigDecimal("-500"), sell.trade.qty
    assert_equal BigDecimal("-480"), sell.amount
    assert_equal BigDecimal("20"), sell.trade.fee
    assert_equal "LCI 90% CDI", sell.trade.security.name
    assert_not_equal buy.trade.security, sell.trade.security
    assert_not @account.entries.exists?(external_id: "pluggy_invfund_buy"), "fixed income is funded by its application"
  end

  test "books stock trades at Pluggy's quantity and price, each with its funding" do
    process([
      row("stock-buy", "inv-stock", "BUY", 400, quantity: 10, value: 40),
      row("stock-sell", "inv-stock", "SELL", 84, net: 83.5, quantity: 2, value: 42)
    ])

    buy = trade("stock-buy")
    assert_equal "PETR4", buy.trade.security.ticker
    assert_equal BigDecimal("10"), buy.trade.qty
    assert_equal BigDecimal("40"), buy.trade.price
    assert_equal BigDecimal("400"), buy.amount

    sell = trade("stock-sell")
    assert_equal BigDecimal("-2"), sell.trade.qty
    assert_equal BigDecimal("-83.5"), sell.amount

    deposit = @account.entries.find_by!(external_id: "pluggy_invfund_stock-buy")
    assert_equal BigDecimal("-400"), deposit.amount
    assert_equal "funds_movement", deposit.transaction.kind
    assert_equal BigDecimal("83.5"), @account.entries.find_by!(external_id: "pluggy_invfund_stock-sell").amount
    assert_equal 0, Security.find_by(ticker: "PETR4").prices.count, "listed securities get market prices, not R$ 1"
  end

  test "books rollovers, which move value between holdings" do
    process([
      row("old-sell", "inv-lci", "SELL", 500).merge("rollover" => true),
      row("new-buy", "inv-cdb", "BUY", 500).merge("rollover" => true)
    ])

    assert_equal BigDecimal("-500"), trade("old-sell").trade.qty
    assert_equal BigDecimal("500"), trade("new-buy").trade.qty
  end

  test "a real BUY takes over the trade of a made-up application" do
    process([ row("synthetic-inv-cdb", "inv-cdb", "BUY", 1000).merge("synthetic" => true) ])
    entry = trade("synthetic-inv-cdb")

    process([ row("real-buy", "inv-cdb", "BUY", 1000) ])

    assert_equal [ entry.id ], @account.entries.trades.pluck(:id)
    assert_equal "pluggy_invtrade_real-buy", entry.reload.external_id
  end

  test "keeps trades whose rows left Pluggy's window" do
    process([ row("old-sell", "inv-lci", "SELL", 500) ])
    process([])

    assert trade("old-sell")
  end

  test "rebuilds the balance history from today's snapshot" do
    @pluggy_account.update!(raw_holdings_payload: @pluggy_account.raw_holdings_payload.first(1))
    rows = [ row("buy", "inv-cdb", "BUY", 600, date: 10.days.ago.to_date) ]
    @pluggy_account.update!(raw_investment_transactions_payload: rows)
    PluggyAccount::Investments::TransactionsProcessor.new(@pluggy_account).process
    PluggyAccount::Investments::HoldingsProcessor.new(@pluggy_account).process
    PluggyAccount::Investments::TradesProcessor.new(@pluggy_account).process
    @account.update!(balance: 1000, cash_balance: 0)

    Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances

    balance_on = ->(date) { @account.balances.find_by!(date: date) }
    assert_equal BigDecimal("1000"), balance_on.call(Date.current).balance
    assert_equal BigDecimal("1000"), balance_on.call(10.days.ago.to_date).balance
    before = balance_on.call(11.days.ago.to_date)
    assert_equal BigDecimal("400"), before.balance
    assert_equal 0, before.cash_balance
  end

  test "a sold stock's trade keeps the market security it was booked on" do
    petr = Security.create!(ticker: "PETR4.SA", exchange_operating_mic: "BVMF")
    @pluggy_account.update!(raw_holdings_payload: @pluggy_account.raw_holdings_payload.map { |inv| inv.merge("currencyCode" => "BRL") })
    process([ row("stock-sell", "inv-stock", "SELL", 84, quantity: 2, value: 42) ])
    trade("stock-sell").trade.update!(security: petr)

    process([ row("stock-sell", "inv-stock", "SELL", 84, quantity: 2, value: 42) ])

    assert_equal petr, trade("stock-sell").trade.reload.security
  end

  test "the account's reported value moves forward instead of leaving a checkpoint each day" do
    @pluggy_account.update!(current_balance: 1000)
    PluggyAccount::Processor.new(@pluggy_account.reload).process

    travel_to 1.day.from_now do
      @pluggy_account.update!(current_balance: 1100)
      PluggyAccount::Processor.new(@pluggy_account.reload).process

      valuations = @account.entries.valuations
      assert_equal [ [ Date.current, BigDecimal("1100") ] ], valuations.pluck(:date, :amount)
    end
  end
end
