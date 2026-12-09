require "test_helper"

class PluggyItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @pluggy_item = pluggy_items(:one)
    @pluggy_item.update!(family: users(:family_admin).family)
    @checking = pluggy_accounts(:checking)
    @checking.update!(raw_payload: { "type" => "BANK", "subtype" => "CHECKING_ACCOUNT" })
    @card = @pluggy_item.pluggy_accounts.create!(
      pluggy_account_id: "card-1", kind: "credit", name: "Nubank - Card 4417", currency: "BRL",
      current_balance: 800, raw_payload: { "type" => "CREDIT", "subtype" => "CREDIT_CARD" }
    )
  end

  test "creates each selected account with the type its Pluggy kind suggests" do
    assert_difference -> { Account.count }, 2 do
      post complete_account_setup_pluggy_item_path(@pluggy_item), params: { selected_accounts: [ @checking.id, @card.id ] }
    end

    assert_redirected_to accounts_path
    assert_equal "Depository", @checking.reload.account.accountable_type
    assert_equal "checking", @checking.account.accountable.subtype
    assert_equal "CreditCard", @card.reload.account.accountable_type
  end

  test "leaving the credential fields empty keeps the saved credentials" do
    patch pluggy_item_path(@pluggy_item), params: { pluggy_item: { client_id: "", client_secret: "", item_ids: "11111111-1111-4111-8111-111111111111:Corretora" } }

    @pluggy_item.reload
    assert_equal "test-client-id", @pluggy_item.client_id
    assert_equal "test-client-secret", @pluggy_item.client_secret
    assert_equal [ { id: "11111111-1111-4111-8111-111111111111", label: "Corretora" } ], @pluggy_item.item_configs
  end

  test "family members who are not admins cannot change the connection" do
    sign_in users(:family_member)
    @pluggy_item.update!(family: users(:family_member).family)

    patch pluggy_item_path(@pluggy_item), params: { pluggy_item: { client_secret: "attacker-secret" } }
    post complete_account_setup_pluggy_item_path(@pluggy_item), params: { selected_accounts: [ @checking.id ] }

    assert_equal "test-client-secret", @pluggy_item.reload.client_secret
    assert_nil @checking.reload.account_provider
  end

  test "changing how investments are valued resyncs the connection" do
    assert @pluggy_item.investment_value_net?

    assert_enqueued_with(job: SyncJob) do
      patch pluggy_item_path(@pluggy_item), params: { pluggy_item: { investment_value_net: "0" } }
    end
    assert_not @pluggy_item.reload.investment_value_net?
  end

  test "saving without changing how investments are valued does not resync" do
    assert_no_enqueued_jobs(only: SyncJob) do
      patch pluggy_item_path(@pluggy_item), params: { pluggy_item: { name: "Renamed", investment_value_net: "1" } }
    end
  end

  test "lists unlinked Pluggy accounts when adding an account, ignoring external return paths" do
    get select_accounts_pluggy_items_path(accountable_type: "Depository", return_to: "javascript:alert(1)")

    assert_response :success
    assert_includes response.body, @checking.name
    assert_includes response.body, @card.name
    assert_not_includes response.body, "javascript:alert"
  end

  test "links the accounts selected when adding an account" do
    assert_difference -> { Account.count }, 1 do
      post link_accounts_pluggy_items_path, params: { selected_account_ids: [ @checking.id ], accountable_type: "Depository" }
    end

    assert_equal "checking", @checking.reload.account.accountable.subtype
  end
end
