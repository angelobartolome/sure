require "test_helper"

class PluggyAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Pluggy", client_id: "id", client_secret: "secret")
    @pluggy_account = @pluggy_item.pluggy_accounts.create!(pluggy_account_id: "acc-1", kind: "bank", name: "Nubank", currency: "BRL")
    @account = @family.accounts.create!(name: "Nubank", balance: 0, currency: "BRL", accountable: Depository.new(subtype: "checking"))
    @pluggy_account.ensure_account_provider!(@account)
    travel_to Time.utc(2026, 12, 1, 15)
  end

  def tx(id, date)
    { "id" => id, "date" => "#{date}T00:00:00.000Z", "description" => "Compra débito LOJA #{id}", "amount" => -10, "type" => "DEBIT", "status" => "POSTED" }
  end

  def sync(transactions, healthy: true)
    @pluggy_account.store_transactions_window!(transactions: transactions, from: Date.new(2026, 11, 1), to: Date.new(2026, 12, 1), item_healthy: healthy)
    PluggyAccount::Transactions::Processor.new(@pluggy_account.reload).process
  end

  def ids
    @account.entries.where(source: "pluggy").order(:external_id).pluck(:external_id)
  end

  test "imports the window and is idempotent" do
    sync([ tx("a", "2026-11-10"), tx("b", "2026-11-12") ])
    sync([ tx("a", "2026-11-10"), tx("b", "2026-11-12") ])

    assert_equal %w[pluggy_a pluggy_b], ids
  end

  test "deletes an entry Pluggy re-created under a new id" do
    sync((1..9).map { |n| tx("t#{n}", "2026-11-1#{n}") })
    sync((1..8).map { |n| tx("t#{n}", "2026-11-1#{n}") } + [ tx("t9-new", "2026-11-19") ])

    assert_includes ids, "pluggy_t9-new"
    assert_not_includes ids, "pluggy_t9"
  end

  test "deletes nothing when the item is unhealthy or the response is empty" do
    sync([ tx("a", "2026-11-10"), tx("b", "2026-11-12") ])

    sync([ tx("a", "2026-11-10") ], healthy: false)
    assert_includes ids, "pluggy_b"

    sync([])
    assert_equal %w[pluggy_a pluggy_b], ids
  end

  test "keeps entries at the window edges, where UTC and local dates disagree" do
    sync([ tx("edge-start", "2026-11-02"), tx("edge-end", "2026-12-01"), tx("mid", "2026-11-15") ])
    sync([ tx("mid", "2026-11-15") ])

    assert_equal %w[pluggy_edge-end pluggy_edge-start pluggy_mid], ids
  end

  test "keeps entries the user edited" do
    sync([ tx("a", "2026-11-10"), tx("b", "2026-11-12") ])
    @account.entries.find_by(external_id: "pluggy_b").mark_user_modified!

    sync([ tx("a", "2026-11-10") ])

    assert_includes ids, "pluggy_b"
  end

  test "refuses mass deletions beyond the cap and logs why" do
    sync((10..29).map { |n| tx("t#{n}", "2026-11-#{n}") })

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, 1 do
      sync([ tx("t10", "2026-11-10") ])
    end
    assert_equal 20, ids.size
  end
end
