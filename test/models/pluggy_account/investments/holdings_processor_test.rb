require "test_helper"

class PluggyAccount::Investments::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @pluggy_account = pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "investments:item-1", kind: "investments", name: "Avenue - Investments", currency: "USD"
    )
    @processor = PluggyAccount::Investments::HoldingsProcessor.new(@pluggy_account)
  end

  def position(ticker, currency: "USD")
    PluggyAccount::Investments::Positions::Position.new(key: "ticker:#{ticker}", name: ticker, ticker: ticker, listed: true, currency: currency)
  end

  test "resolves US share classes with a dash and ignores a match with another ticker" do
    Security::Resolver.expects(:new).with("BRK-B", exchange_operating_mic: nil)
      .returns(stub(resolve: Security.create!(ticker: "BRKC", exchange_operating_mic: "ARCX")))

    security = @processor.security_for(position("BRK.B"))

    assert_equal "BRK.B", security.ticker
    assert security.offline
  end

  test "ignores a match on another exchange" do
    Security::Resolver.expects(:new).returns(stub(resolve: Security.create!(ticker: "PRIO3.BA", exchange_operating_mic: "XBUE")))

    assert_equal "PRIO3", @processor.security_for(position("PRIO3", currency: "BRL")).ticker
  end

  test "keeps the market security a position was matched to, and drops snapshots on another one" do
    account = @family.accounts.create!(name: "Clear", balance: 0, currency: "BRL", accountable: Investment.new)
    @pluggy_account.ensure_account_provider!(account)
    @pluggy_account.update!(currency: "BRL", raw_holdings_payload: [
      { "id" => "inv-petr", "type" => "EQUITY", "subtype" => "STOCK", "code" => "PETR4", "name" => "Petrobras", "quantity" => 10, "balance" => 400, "currencyCode" => "BRL", "status" => "ACTIVE" }
    ])
    processor = PluggyAccount::Investments::HoldingsProcessor.new(@pluggy_account.reload)
    petr = Security.create!(ticker: "PETR4.SA", exchange_operating_mic: "BVMF")
    offline = Security.create!(ticker: "PETR4", exchange_operating_mic: "BVMF", offline: true)
    prefix = "pluggy_holding_#{Digest::SHA256.hexdigest("ticker:PETR4")[0, 16]}_"
    account.holdings.create!(security: petr, date: 2.days.ago.to_date, qty: 10, price: 40, amount: 400, currency: "BRL", external_id: "#{prefix}old")
    account.holdings.create!(security: offline, date: 1.day.ago.to_date, qty: 10, price: 40, amount: 400, currency: "BRL", external_id: "#{prefix}#{1.day.ago.to_date.iso8601}")
    account.holdings.create!(security: offline, date: 3.days.ago.to_date, qty: 10, price: 40, amount: 400, currency: "BRL")
    Security::Resolver.expects(:new).never

    processor.process

    assert_equal [ petr.id ], account.holdings.reload.pluck(:security_id).uniq
  end

  test "takes the resolved ticker with an exchange suffix" do
    petr = Security.create!(ticker: "PETR4.SA", exchange_operating_mic: "BVMF")
    Security::Resolver.expects(:new).with("PETR4", exchange_operating_mic: "BVMF").returns(stub(resolve: petr))

    assert_equal petr, @processor.security_for(position("PETR4", currency: "BRL"))
  end
end
