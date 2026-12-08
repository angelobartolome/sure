require "test_helper"

class PluggyAccount::Investments::TransactionsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @pluggy_account = @pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "investments:item-1", kind: "investments", name: "Corretora - Investments", currency: "BRL",
      raw_holdings_payload: [
        { "id" => "inv-cdb", "type" => "FIXED_INCOME", "subtype" => "CDB", "itemId" => "item-1", "rate" => 100, "rateType" => "CDI", "balance" => 1000, "status" => "ACTIVE" },
        { "id" => "inv-stock", "type" => "EQUITY", "subtype" => "STOCK", "code" => "PETR4", "name" => "Petrobras", "quantity" => 10, "balance" => 400, "status" => "ACTIVE" }
      ]
    )
    @account = @family.accounts.create!(name: "Investments", balance: 0, currency: "BRL", accountable: Investment.new)
    @pluggy_account.ensure_account_provider!(@account)
  end

  def movements(rows)
    @pluggy_account.update!(raw_investment_transactions_payload: rows)
    PluggyAccount::Investments::TransactionsProcessor.new(@pluggy_account.reload).process
  end

  def row(id, investment_id, type, amount)
    investment_type = investment_id == "inv-stock" ? "EQUITY" : "FIXED_INCOME"
    { "id" => id, "type" => type, "date" => "2026-11-06T03:00:00.000Z", "amount" => amount, "netAmount" => amount,
      "investmentId" => investment_id, "investmentType" => investment_type }
  end

  test "books fixed-income applications but not stock trades" do
    result = movements([ row("cdb-buy", "inv-cdb", "BUY", 1000), row("stock-sell", "inv-stock", "SELL", 416) ])

    assert_equal 1, result[:imported]
    assert @account.entries.exists?(external_id: "pluggy_invtx_cdb-buy")
    assert_not @account.entries.exists?(external_id: "pluggy_invtx_stock-sell")
  end

  test "removes stock movements booked before, keeping edited ones and fixed income" do
    adapter = Account::ProviderImportAdapter.new(@account)
    book = ->(id, investment_id) {
      adapter.import_transaction(external_id: "pluggy_invtx_#{id}", amount: 100, currency: "BRL", date: Date.new(2026, 11, 6),
                                 name: "Resgate", source: "pluggy", extra: { "pluggy" => { "investment_id" => investment_id } })
    }
    book.call("old-stock", "inv-stock")
    book.call("edited-stock", "inv-stock").mark_user_modified!
    book.call("old-cdb", "inv-cdb")

    result = movements([])

    assert_equal 1, result[:removed]
    assert_equal %w[pluggy_invtx_edited-stock pluggy_invtx_old-cdb], @account.entries.order(:external_id).pluck(:external_id)
  end

  test "does not book rollovers and removes earlier bookings of them" do
    adapter = Account::ProviderImportAdapter.new(@account)
    adapter.import_transaction(external_id: "pluggy_invtx_old-sell", amount: 500, currency: "BRL", date: Date.new(2026, 11, 6),
                               name: "Resgate", source: "pluggy", extra: { "pluggy" => { "investment_id" => "inv-old" } })

    result = movements([
      row("old-sell", "inv-old", "SELL", 500).merge("rollover" => true),
      row("new-buy", "inv-cdb", "BUY", 500).merge("rollover" => true),
      row("cash-buy", "inv-cdb", "BUY", 200)
    ])

    assert_equal 1, result[:removed]
    assert_equal 1, result[:imported]
    assert_equal %w[pluggy_invtx_cash-buy], @account.entries.pluck(:external_id)
  end

  test "books a made-up application, and the real BUY takes it over later" do
    movements([ row("synthetic-inv-cdb", "inv-cdb", "BUY", 1000).merge("synthetic" => true) ])
    entry = @account.entries.find_by!(external_id: "pluggy_invtx_synthetic-inv-cdb")
    assert_equal true, entry.transaction.extra.dig("pluggy", "from_position")

    movements([ row("real-buy", "inv-cdb", "BUY", 1000) ])

    assert_equal [ entry.id ], @account.entries.pluck(:id)
    entry.reload
    assert_equal "pluggy_invtx_real-buy", entry.external_id
    assert_nil entry.transaction.extra.dig("pluggy", "from_position")
  end
end
