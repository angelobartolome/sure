module Family::PluggyConnectable
  extend ActiveSupport::Concern

  included do
    has_many :pluggy_items, dependent: :destroy
  end
end
