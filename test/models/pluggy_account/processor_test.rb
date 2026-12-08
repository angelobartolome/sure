require "test_helper"

class PluggyAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @card = pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "card-1", kind: "credit", name: "Nubank - Card", currency: "BRL", current_balance: 11739.96
    )
    @account = @family.accounts.create!(name: "Card", balance: 0, currency: "BRL", accountable: CreditCard.new)
    @card.ensure_account_provider!(@account)
  end

  def tx(id, date, amount, type: "DEBIT", status: "POSTED")
    { "id" => id, "date" => "#{date.iso8601}T15:00:00.000Z", "description" => id, "amount" => amount, "type" => type,
      "status" => status, "currencyCode" => "BRL" }
  end

  test "a card's balance leaves out installments dated after today" do
    today = Pluggy::Mapping.today
    @card.store_transactions_window!(
      transactions: [
        tx("today", today, 100),
        tx("installment-2", today + 1.month, 1240.2),
        tx("installment-3", today + 2.months, 167.43),
        tx("refund", today + 1.month, 7.4, type: "CREDIT")
      ],
      from: today - 30.days, to: today, item_healthy: true
    )

    assert_equal BigDecimal("1400.23"), @card.future_charges

    PluggyAccount::Processor.new(@card.reload).process

    assert_equal BigDecimal("10339.73"), @account.reload.balance
    assert_equal [ "pluggy_today" ], @account.entries.where(entryable_type: "Transaction").pluck(:external_id)
  end
end
