require "test_helper"

class Provider::PluggyTest < ActiveSupport::TestCase
  BASE = "https://api.pluggy.ai".freeze

  setup do
    @provider = Provider::Pluggy.new("client-id", "client-secret")
    @auth = stub_request(:post, "#{BASE}/auth")
      .with(body: { clientId: "client-id", clientSecret: "client-secret" }.to_json)
      .to_return(status: 200, body: { apiKey: "key-1" }.to_json)
  end

  def json(name)
    file_fixture("pluggy/#{name}.json").read
  end

  test "next cursor keeps the date filters it leaves out" do
    base = { "accountId" => "a", "dateFrom" => "2026-01-01", "dateTo" => "2026-12-01" }

    assert_equal "/v2/transactions?accountId=a&dateFrom=2026-01-01&dateTo=2026-12-01&after=XYZ",
      Provider::Pluggy.next_transactions_path("?accountId=a&after=XYZ", base)
    assert_equal "/v2/transactions?accountId=a&dateFrom=2026-01-01&dateTo=2026-11-30&after=XYZ",
      Provider::Pluggy.next_transactions_path("https://api.pluggy.ai/v2/transactions?after=XYZ&dateTo=2026-11-30", base)
    assert_equal "/v2/transactions?accountId=a&dateFrom=2026-01-01&dateTo=2026-12-01&after=XYZ",
      Provider::Pluggy.next_transactions_path("XYZ", base)
    assert_nil Provider::Pluggy.next_transactions_path(nil, base)
  end

  test "follows the /v2 cursor with the original date filters" do
    account_id = "aaaaaaaa-0000-4000-8000-000000000001"
    first = stub_request(:get, "#{BASE}/v2/transactions")
      .with(query: { accountId: account_id, dateFrom: "2026-11-01", dateTo: "2026-12-01" }, headers: { "X-API-KEY" => "key-1" })
      .to_return(status: 200, body: json("transactions_page_1"))
    second = stub_request(:get, "#{BASE}/v2/transactions")
      .with(query: { accountId: account_id, dateFrom: "2026-11-01", dateTo: "2026-12-01", after: "CURSOR2" })
      .to_return(status: 200, body: json("transactions_page_2"))

    transactions = @provider.get_transactions(account_id, date_from: Date.new(2026, 11, 1), date_to: Date.new(2026, 12, 1))

    assert_equal %w[tx-0001 tx-0002 tx-0003], transactions.map { |tx| tx[:id] }
    assert_requested first
    assert_requested second
    assert_requested @auth, times: 1 # the API key is reused
  end

  test "requests page-numbered lists without paging params first, then the other pages" do
    stub_request(:get, "#{BASE}/investments?itemId=item-1")
      .to_return(status: 200, body: { total: 2, totalPages: 2, page: 1, results: [ { id: "inv-1" } ] }.to_json)
    stub_request(:get, "#{BASE}/investments?itemId=item-1&page=2")
      .to_return(status: 200, body: { total: 2, totalPages: 2, page: 2, results: [ { id: "inv-2" } ] }.to_json)

    assert_equal %w[inv-1 inv-2], @provider.get_investments("item-1").map { |inv| inv[:id] }
  end

  test "refreshes the API key once on a 401" do
    auth = stub_request(:post, "#{BASE}/auth")
      .to_return({ status: 200, body: { apiKey: "key-1" }.to_json }, { status: 200, body: { apiKey: "key-2" }.to_json })
    stub_request(:get, "#{BASE}/items/item-1").with(headers: { "X-API-KEY" => "key-1" }).to_return(status: 401, body: "{}")
    stub_request(:get, "#{BASE}/items/item-1").with(headers: { "X-API-KEY" => "key-2" }).to_return(status: 200, body: json("item"))

    assert_equal "UPDATED", @provider.get_item("item-1")[:status]
    assert_requested auth, times: 2
  end

  test "waits Retry-After on a 429 and retries" do
    stub_request(:get, "#{BASE}/items/item-1")
      .to_return({ status: 429, headers: { "Retry-After" => "2" }, body: "{}" }, { status: 200, body: json("item") })
    @provider.expects(:sleep).with(2).once

    assert_equal "UPDATED", @provider.get_item("item-1")[:status]
  end

  test "reports an expired client secret as its own error type" do
    stub_request(:post, "#{BASE}/auth")
      .to_return(status: 401, body: { code: 401, codeDescription: "CLIENT_SECRET_EXPIRED", message: "Client secret expired" }.to_json)

    error = assert_raises(Provider::Pluggy::Error) { @provider.get_item("item-1") }
    assert_equal :client_secret_expired, error.error_type
    assert_not_includes error.message, "client-secret"
  end

  test "raises not_found for an unknown item" do
    stub_request(:get, "#{BASE}/items/missing").to_return(status: 404, body: { message: "Item not found" }.to_json)

    error = assert_raises(Provider::Pluggy::Error) { @provider.get_item("missing") }
    assert_equal :not_found, error.error_type
  end
end
