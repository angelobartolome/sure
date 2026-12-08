require "test_helper"

class PluggyItemTest < ActiveSupport::TestCase
  ITEM_A = "11111111-1111-4111-8111-111111111111".freeze
  ITEM_B = "22222222-2222-4222-8222-222222222222".freeze

  setup do
    @item = pluggy_items(:one)
  end

  test "parses item ids with optional labels, one per line or comma-separated" do
    @item.item_ids = "#{ITEM_A}:Corretora\n#{ITEM_B.upcase} , #{ITEM_A}"

    assert @item.valid?
    assert_equal [ { id: ITEM_A, label: "Corretora" }, { id: ITEM_B, label: nil } ], @item.item_configs
  end

  test "rejects entries that are not Pluggy item ids" do
    @item.item_ids = "#{ITEM_A}\nnot-an-id:Bank"

    assert_not @item.valid?
    assert_includes @item.errors[:item_ids].join, "not-an-id:Bank"
  end

  test "an item is healthy only when updated successfully" do
    assert PluggyItem.item_healthy?(status: "UPDATED", executionStatus: "SUCCESS")
    assert PluggyItem.item_healthy?(status: "UPDATED", executionStatus: "PARTIAL_SUCCESS")
    assert_not PluggyItem.item_healthy?(status: "LOGIN_ERROR", executionStatus: "ERROR")
    assert_not PluggyItem.item_healthy?(status: "UPDATED", executionStatus: "ERROR")
  end

  test "warns about stale items, which can still report UPDATED" do
    now = Time.utc(2026, 12, 1, 12)
    warnings = PluggyItem.item_warnings({ id: ITEM_A, status: "UPDATED", executionStatus: "SUCCESS", lastUpdatedAt: "2026-08-11T10:00:00Z" }, label: "Corretora", now: now)

    assert_equal [ "item_stale" ], warnings.map { |w| w[:code] }
    assert_includes warnings.first[:message], "Corretora"
    assert_includes warnings.first[:message], "112"
  end

  test "warns when consent expires within 14 days or has expired" do
    now = Time.utc(2026, 12, 1, 12)
    expiring = PluggyItem.item_warnings({ status: "UPDATED", consentExpiresAt: "2026-12-10T00:00:00Z" }, label: "Nubank", now: now)
    expired = PluggyItem.item_warnings({ status: "UPDATED", consentExpiresAt: "2026-11-10T00:00:00Z" }, label: "Nubank", now: now)
    distant = PluggyItem.item_warnings({ status: "UPDATED", consentExpiresAt: "2027-06-01T00:00:00Z", lastUpdatedAt: "2026-11-30T21:00:00Z" }, now: now)

    assert_equal [ "consent_expiring" ], expiring.map { |w| w[:code] }
    assert_equal [ "consent_expired" ], expired.map { |w| w[:code] }
    assert_empty distant
  end

  test "broadcasts when a sync completes" do
    @item.family.expects(:broadcast_sync_complete).once

    @item.broadcast_sync_complete
  end

  test "is listed among the family's provider connections" do
    keys = ProviderConnectionStatus.for_family(@item.family).map { |connection| connection[:provider] }

    assert_includes keys, "pluggy"
  end
end
