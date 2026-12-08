# frozen_string_literal: true

# Called by Syncable#broadcast_sync_complete once a Pluggy item's sync has finished,
# so the accounts page refreshes without a reload.
class PluggyItem::SyncCompleteEvent
  attr_reader :pluggy_item

  def initialize(pluggy_item)
    @pluggy_item = pluggy_item
  end

  def broadcast
    pluggy_item.accounts.each(&:broadcast_sync_complete)
    pluggy_item.family.broadcast_sync_complete
  end
end
