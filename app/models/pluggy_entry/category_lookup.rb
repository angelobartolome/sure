# frozen_string_literal: true

# Pluggy's category as a hint: the top-level group in Portuguese ("Supermercado",
# "Transporte"), matched by name to the family's own categories. Only exact matches
# (ignoring case and accents) set a category; everything else is left to Sure's rules
# and AI categorization. Respects the account's "category matcher" switch.
class PluggyEntry::CategoryLookup
  def initialize(family:, pluggy_names:, enabled: true)
    @family = family
    @pluggy_names = pluggy_names || {}
    @enabled = enabled
  end

  # Portuguese name of the Pluggy group of a category id ("19050000" -> "Transporte").
  def group_name(category_id)
    group_id = Pluggy::Mapping.category_group_id(category_id)
    group_id && @pluggy_names[group_id]
  end

  def subcategory_name(category_id)
    return nil if category_id.blank? || category_id.to_s == Pluggy::Mapping.category_group_id(category_id)

    @pluggy_names[category_id.to_s]
  end

  # The family category whose name equals the Pluggy group's, or nil.
  def category_id_for(category_id)
    return nil unless @enabled

    name = group_name(category_id)
    name && family_categories[self.class.normalize(name)]
  end

  def self.normalize(name)
    I18n.transliterate(name.to_s).downcase.squish
  end

  private

    def family_categories
      @family_categories ||= @family.categories.each_with_object({}) do |category, index|
        index[self.class.normalize(category.name)] ||= category.id
      end
    end
end
