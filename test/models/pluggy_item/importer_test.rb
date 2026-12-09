require "test_helper"

class PluggyItem::ImporterTest < ActiveSupport::TestCase
  ITEM_ID = "11111111-1111-4111-8111-111111111111".freeze
  CHECKING_ID = "aaaaaaaa-0000-4000-8000-000000000001".freeze

  setup do
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret", item_ids: ITEM_ID)
    @provider = Provider::Pluggy.new("id", "secret")
    @today = Date.new(2026, 12, 1)
    travel_to Time.utc(2026, 12, 1, 15)

    @provider.stubs(:get_categories).returns(fixture("categories")[:results])
    @provider.stubs(:get_item).with(ITEM_ID).returns(fixture("item"))
    @provider.stubs(:get_accounts).with(ITEM_ID).returns(fixture("accounts")[:results])
    @provider.stubs(:get_investments).with(ITEM_ID).returns(fixture("investments")[:results])
    @provider.stubs(:get_investment_transactions).returns([])
  end

  def fixture(name)
    JSON.parse(file_fixture("pluggy/#{name}.json").read, symbolize_names: true)
  end

  def import
    PluggyItem::Importer.new(@pluggy_item, pluggy_provider: @provider, today: @today).import
  end

  def link(pluggy_account, accountable)
    account = @family.accounts.create!(name: pluggy_account.name, balance: 0, currency: "BRL", accountable: accountable)
    pluggy_account.ensure_account_provider!(account)
    account
  end

  test "creates accounts named after the bank behind Meu Pluggy, plus one investments account" do
    result = import

    assert result[:success]
    names = @pluggy_item.pluggy_accounts.order(:name).pluck(:name, :kind)
    assert_equal [
      [ "Nubank - Card gold-classic 4417", "credit" ],
      [ "Nubank - Checking 6789", "bank" ],
      [ "Nubank - Investments", "investments" ]
    ], names

    investments = @pluggy_item.pluggy_accounts.find_by(kind: "investments")
    assert_equal BigDecimal("3400.30"), investments.current_balance # net values; closed position excluded
    assert_equal "Compras", @pluggy_item.reload.raw_institution_payload.dig("categories", "08000000")
    assert_equal true, @pluggy_item.item_snapshots.dig(ITEM_ID, "healthy")
  end

  test "values investments gross when the connection is set to" do
    @pluggy_item.update!(investment_value_net: false)
    import

    investments = @pluggy_item.pluggy_accounts.find_by(kind: "investments")
    assert_equal BigDecimal("3430.00"), investments.current_balance
  end

  test "names accounts in the family's locale" do
    @family.update!(locale: "pt-BR")
    import

    assert_equal [
      "Nubank - Cartão gold-classic 4417",
      "Nubank - Conta corrente 6789",
      "Nubank - Investimentos"
    ], @pluggy_item.pluggy_accounts.order(:name).pluck(:name)
  end

  test "the label from the settings wins over the bank code" do
    @pluggy_item.update!(item_ids: "#{ITEM_ID}:Banco Roxo")
    import

    assert @pluggy_item.pluggy_accounts.exists?(name: "Banco Roxo - Checking 6789")
  end

  test "fetches transactions only for linked accounts: a year first, then a 30-day window" do
    import
    checking = @pluggy_item.pluggy_accounts.find_by(pluggy_account_id: CHECKING_ID)
    link(checking, Depository.new(subtype: "checking"))

    @provider.expects(:get_transactions).with(CHECKING_ID, date_from: Date.new(2025, 12, 1), date_to: @today).returns([]).once
    import
    assert_equal Date.new(2025, 12, 1), checking.reload.history_synced_from

    @provider.expects(:get_transactions).with(CHECKING_ID, date_from: Date.new(2026, 11, 1), date_to: @today).returns([]).once
    import
  end

  test "records the item as unhealthy, warns, and logs each warning once" do
    @provider.stubs(:get_item).with(ITEM_ID).returns(fixture("item").merge(lastUpdatedAt: "2026-08-11T10:00:00.000Z"))

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, 1 do
      result = import
      assert_equal [ "item_stale" ], result[:warnings].map { |w| w[:code] }
    end

    assert_no_difference -> { DebugLogEntry.where(provider_key: "pluggy").count } do
      import
    end
  end

  test "an empty investments list does not zero an account that had positions" do
    import
    investments = @pluggy_item.pluggy_accounts.find_by(kind: "investments")
    balance = investments.current_balance

    @provider.stubs(:get_investments).with(ITEM_ID).returns([])
    result = import

    assert_equal balance, investments.reload.current_balance
    assert_equal 4, Array(investments.raw_holdings_payload).size
    assert_includes result[:warnings].map { |w| w[:code] }, "investments_missing"
  end

  test "keeps going when one item fails and reports the error" do
    other = "22222222-2222-4222-8222-222222222222"
    @pluggy_item.update!(item_ids: "#{other}\n#{ITEM_ID}")
    @provider.stubs(:get_item).with(other).raises(Provider::Pluggy::Error.new("Pluggy GET /items failed (404)", :not_found, status: 404))

    result = import

    assert_not result[:success]
    assert_equal 1, result[:errors].size
    assert @pluggy_item.pluggy_accounts.exists?(pluggy_account_id: CHECKING_ID)
  end

  test "authentication errors stop the import" do
    @provider.stubs(:get_categories).raises(Provider::Pluggy::Error.new("expired", :client_secret_expired, status: 401))

    assert_raises(Provider::Pluggy::Error) { import }
  end

  test "end to end: transactions, balances and investments" do
    import
    accounts = @pluggy_item.pluggy_accounts.index_by(&:kind)
    checking = link(accounts["bank"], Depository.new(subtype: "checking"))
    card = link(accounts["credit"], CreditCard.new)
    investments = link(accounts["investments"], Investment.new(subtype: "brokerage"))

    page_1 = fixture("transactions_page_1")[:results]
    page_2 = fixture("transactions_page_2")[:results]
    @provider.stubs(:get_transactions).with(CHECKING_ID, anything).returns(page_1 + page_2)
    @provider.stubs(:get_transactions).with("aaaaaaaa-0000-4000-8000-000000000002", anything).returns([])
    @provider.stubs(:get_investment_transactions).with("inv-cdb-1").returns(fixture("investment_transactions")[:results])
    stock_buy = { id: "invtx-amzn-buy", type: "BUY", date: "#{5.days.ago.to_date.iso8601}T14:00:00.000Z", amount: 200, quantity: 1, value: 200 }
    @provider.stubs(:get_investment_transactions).with("inv-stock-1").returns([ stock_buy ])
    Security::Resolver.any_instance.stubs(:resolve).raises(StandardError, "offline in tests")

    import
    @pluggy_item.reload.process_accounts

    assert_equal %w[Padaria\ Pao\ Dourado Pix\ de\ Maria\ Silva Transferência\ para\ Fulano\ de\ Tal], checking.entries.where(entryable_type: "Transaction").order(:date, :name).pluck(:name)
    assert_equal BigDecimal("1520.35"), checking.reload.balance
    assert_equal BigDecimal("3480.9"), card.reload.balance # amount owed, as Sure stores liabilities

    assert_equal BigDecimal("3400.30"), investments.reload.balance
    contribution = investments.entries.find_by(external_id: "pluggy_invtx_invtx-buy-1")
    assert_equal BigDecimal("-1000"), contribution.amount
    assert_equal "Investment - CDB 100% CDI", contribution.name
    assert_equal "investment_contribution", contribution.transaction.kind
    assert_nil investments.entries.find_by(external_id: "pluggy_invtx_invtx-tax-1")
    assert_nil investments.entries.find_by(external_id: "pluggy_invtx_invtx-old-buy") # before the window

    holdings = investments.holdings.where(date: Date.current).includes(:security).index_by { |h| h.security.ticker }
    assert_equal 2, holdings.size
    assert_equal BigDecimal("400"), holdings["AMZN"].amount
    cdb = holdings.values.find { |h| h.security.ticker.start_with?("PLUGGY:") }
    assert_equal BigDecimal("3000.30"), cdb.amount
    assert cdb.security.offline

    amzn = investments.entries.find_by!(external_id: "pluggy_invtrade_invtx-amzn-buy")
    assert_equal [ BigDecimal("1"), BigDecimal("200") ], [ amzn.trade.qty, amzn.trade.price ]
    assert_equal BigDecimal("-200"), investments.entries.find_by!(external_id: "pluggy_invfund_invtx-amzn-buy").amount
    assert investments.entries.exists?(external_id: "pluggy_invtrade_invtx-buy-1")

    # A second run changes nothing
    assert_no_difference -> { Entry.where(source: "pluggy").count } do
      import
      @pluggy_item.reload.process_accounts
    end
  end

  test "books investment movements in the family's locale" do
    @family.update!(locale: "pt-BR")
    import
    investments = link(@pluggy_item.pluggy_accounts.find_by(kind: "investments"), Investment.new(subtype: "brokerage"))
    @provider.stubs(:get_investment_transactions).with("inv-cdb-1").returns(fixture("investment_transactions")[:results])
    @provider.stubs(:get_investment_transactions).with("inv-stock-1").returns([])
    Security::Resolver.any_instance.stubs(:resolve).raises(StandardError, "offline in tests")

    import
    @pluggy_item.reload.process_accounts

    assert_equal "Aplicação - CDB 100% CDI", investments.entries.find_by(external_id: "pluggy_invtx_invtx-buy-1").name
  end

  test "skips rollovers and makes up applications Pluggy leaves out, across the whole history" do
    cdb = ->(id, issued, extra = {}) {
      { id: id, type: "FIXED_INCOME", subtype: "CDB", itemId: ITEM_ID, rate: 100, rateType: "CDI", issueDate: issued,
        status: "ACTIVE", balance: 6000, currencyCode: "BRL" }.merge(extra)
    }
    @provider.stubs(:get_investments).with(ITEM_ID).returns([
      cdb.call("inv-matured", "2024-08-05T03:00:00.000Z", status: "TOTAL_WITHDRAWAL", balance: 0),
      cdb.call("inv-rolled", "2026-08-05T03:00:00.000Z"),
      cdb.call("inv-no-movements", "2026-09-12T03:00:00.000Z", amountOriginal: 5856.23)
    ])
    @provider.stubs(:get_investment_transactions).with("inv-matured").returns([
      { id: "matured-sell", type: "SELL", date: "2026-08-05T03:00:00.000Z", amount: 6140.59, netAmount: 5932.72 }
    ])
    @provider.stubs(:get_investment_transactions).with("inv-rolled").returns([
      { id: "rolled-buy", type: "BUY", date: "2026-08-05T03:00:00.000Z", amount: 5932.72 }
    ])
    @provider.stubs(:get_investment_transactions).with("inv-no-movements").returns([])
    import
    investments = link(@pluggy_item.pluggy_accounts.find_by(kind: "investments"), Investment.new(subtype: "brokerage"))
    Security::Resolver.any_instance.stubs(:resolve).raises(StandardError, "offline in tests")

    import
    @pluggy_item.reload.process_accounts

    application = investments.entries.find_by!(external_id: "pluggy_invtx_synthetic-inv-no-movements")
    assert_equal [ application ], investments.entries.where(entryable_type: "Transaction").to_a
    assert_equal BigDecimal("-5856.23"), application.amount
    assert_equal Date.new(2026, 9, 12), application.date

    # Later syncs keep the application and the rollover, though both are older than the 30-day window
    assert_no_difference -> { investments.entries.count } do
      import
      @pluggy_item.reload.process_accounts
    end
    payload = @pluggy_item.pluggy_accounts.find_by(kind: "investments").raw_investment_transactions_payload
    assert_equal %w[matured-sell rolled-buy synthetic-inv-no-movements], payload.map { |row| row["id"] }.sort
  end
end
