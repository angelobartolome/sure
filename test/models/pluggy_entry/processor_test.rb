require "test_helper"

class PluggyEntry::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @pluggy_account = @pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "acc-1", kind: "bank", name: "Nubank - Checking 6789", currency: "BRL",
      institution_metadata: { name: "Nubank" }
    )
    @account = @family.accounts.create!(name: "Nubank", balance: 0, currency: "BRL", accountable: Depository.new(subtype: "checking"))
    @pluggy_account.ensure_account_provider!(@account)

    @groceries = @family.categories.create!(name: "Compras", color: "#407706", lucide_icon: "shopping-cart")
    @lookup = PluggyEntry::CategoryLookup.new(
      family: @family,
      pluggy_names: { "08000000" => "Compras", "08010000" => "Compras online", "04000000" => "Transferência mesma titularidade" }
    )
    @today = Date.new(2026, 12, 1)
  end

  def process(overrides = {})
    data = {
      id: "tx-1", accountId: "acc-1", date: "2026-11-20T00:00:00.000Z", description: "Compra débito PADARIA PAO DOURADO",
      amount: -25.5, currencyCode: "BRL", type: "DEBIT", status: "POSTED", categoryId: "08010000"
    }.merge(overrides)
    PluggyEntry::Processor.new(data, pluggy_account: @pluggy_account, category_lookup: @lookup, today: @today).process
  end

  test "imports a debit as an outflow with a readable name and the bank text in notes" do
    entry = process

    assert_equal "pluggy_tx-1", entry.external_id
    assert_equal "pluggy", entry.source
    assert_equal BigDecimal("25.5"), entry.amount
    assert_equal "BRL", entry.currency
    assert_equal Date.new(2026, 11, 20), entry.date
    assert_equal "Padaria Pao Dourado", entry.name
    assert_equal "Compra débito PADARIA PAO DOURADO", entry.notes
  end

  test "direction comes from type, not from the sign of amount" do
    card_purchase = process(id: "tx-card", amount: 75, type: "DEBIT")
    deposit = process(id: "tx-pix", amount: 3000, type: "CREDIT", description: "Pix recebido MARIA SILVA", categoryId: "01000000")

    assert_equal BigDecimal("75"), card_purchase.amount
    assert_equal BigDecimal("-3000"), deposit.amount
    assert_equal "Pix de Maria Silva", deposit.name
  end

  test "uses the Pluggy group as the category when the family has one with that name" do
    entry = process

    assert_equal @groceries.id, entry.transaction.category_id
    assert_equal "08010000", entry.transaction.extra.dig("pluggy", "category_id")
    assert_equal "Compras", entry.transaction.extra.dig("pluggy", "category")
    assert_equal "Compras online", entry.transaction.extra.dig("pluggy", "subcategory")
  end

  test "honors the category matcher switch" do
    @account.update!(enable_category_matcher: false)
    lookup = PluggyEntry::CategoryLookup.new(family: @family, pluggy_names: { "08000000" => "Compras" }, enabled: @account.enable_category_matcher?)
    entry = PluggyEntry::Processor.new(
      { id: "tx-2", date: "2026-11-20", description: "X", amount: -1, type: "DEBIT", categoryId: "08010000" },
      pluggy_account: @pluggy_account, category_lookup: lookup, today: @today
    ).process

    assert_nil entry.transaction.category_id
  end

  test "marks own money and leaves it uncategorized and of standard kind" do
    entry = process(id: "tx-own", description: "Transferência enviada|Fulano de Tal", amount: -500, categoryId: "04000000")

    assert_equal "transfer", entry.transaction.extra.dig("pluggy", "own_money")
    assert_nil entry.transaction.category_id
    assert_equal "standard", entry.transaction.kind
  end

  test "books the account-currency amount of a foreign purchase and keeps the original as fx" do
    entry = process(id: "tx-usd", description: "NETFLIX.COM", amount: 12.99, amountInAccountCurrency: 71.45, currencyCode: "USD")

    assert_equal BigDecimal("71.45"), entry.amount
    assert_equal "BRL", entry.currency
    assert_equal "USD", entry.transaction.extra.dig("pluggy", "fx_from")
    assert_equal "12.99", entry.transaction.extra.dig("pluggy", "fx_amount")
  end

  test "pending settles in place under the same id" do
    pending = process(status: "PENDING", amount: -25)
    assert pending.transaction.pending?

    posted = process(status: "POSTED", amount: -25.5)

    assert_equal pending.id, posted.id
    assert_not posted.reload.transaction.pending?
    assert_equal BigDecimal("25.5"), posted.amount
  end

  test "books a card's open-bill charges, which Open Finance marks PENDING" do
    @pluggy_account.update!(kind: "credit")
    entry = process(status: "PENDING", creditCardMetadata: { billPostDate: "2026-11-12", billForecastDate: "2026-12" })

    assert_equal false, entry.transaction.extra.dig("pluggy", "pending")
    assert_equal true, entry.transaction.extra.dig("pluggy", "unbilled")
    assert_includes Entry.excluding_pending, entry
  end

  test "keeps a card transaction pending when it names no bill" do
    @pluggy_account.update!(kind: "credit")
    entry = process(status: "PENDING", creditCardMetadata: { cardNumber: "2292" })

    assert_equal true, entry.transaction.extra.dig("pluggy", "pending")
  end

  test "skips future-dated installments until their date" do
    assert_nil process(id: "tx-future", date: "2027-01-10T00:00:00.000Z", status: "PENDING",
                       creditCardMetadata: { installmentNumber: 3, totalInstallments: 6 })
    assert_not @account.entries.exists?(external_id: "pluggy_tx-future")
  end

  test "adds the installment to the name and to extra" do
    entry = process(id: "tx-inst", description: "Mercadolivre*Mercadol", creditCardMetadata: { installmentNumber: 2, totalInstallments: 6 })

    assert_equal "Mercado Livre (2/6)", entry.name
    assert_equal "2/6", entry.transaction.extra.dig("pluggy", "installment")
  end

  test "keeps the name the user edited" do
    entry = process
    entry.update!(name: "Café da manhã")
    entry.mark_user_modified!

    process(amount: -26)

    assert_equal "Café da manhã", entry.reload.name
  end

  test "creates a merchant only when Pluggy names one" do
    with_merchant = process(id: "tx-m", merchant: { name: "IFOOD.COM AGENCIA DE RESTAURANTES ONLINE S.A." })
    without = process(id: "tx-n")

    assert_equal "iFood", with_merchant.transaction.merchant&.name
    assert_nil without.transaction.merchant
  end
end
