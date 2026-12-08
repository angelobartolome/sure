# frozen_string_literal: true

module PluggyItem::Provided
  extend ActiveSupport::Concern

  def pluggy_provider
    return nil unless credentials_configured?

    Provider::Pluggy.new(client_id, client_secret)
  end
end
