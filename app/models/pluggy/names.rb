# Turns Brazilian bank text ("Compra débito CASA DAS TINTAS", "Mercadolivre*Mercadol",
# "Pix enviado FULANO") into readable payee names and short descriptions.
# Pure functions; see docs/providers/pluggy.md, "Names".
module Pluggy::Names
  # Short words that stay upper case (brands, acronyms); other all-caps words are title-cased.
  ACRONYMS = %w[TIM XP BRB BTG IOF CDB RDB LCI LCA BB C6 BV OI UOL IBM HP BMW AWS PIX TED DOC SP RJ MG USA EUA CEA].to_set.freeze
  PARTICLES = %w[de da do das dos e em para com].to_set.freeze

  # Known merchants that banks spell many ways. Checked against the whole text, first match wins.
  ALIASES = [
    [ /mercado\s*livre|mercadolivre|mercadol\b|melimais/i, "Mercado Livre" ],
    [ /appleads|apple\s*ads/i, "Apple Ads" ],
    [ /apple\.?com|\Aapple\b/i, "Apple" ],
    [ /youtube/i, "YouTube" ],
    [ /google\s*workspace/i, "Google Workspace" ],
    [ /spotify/i, "Spotify" ],
    [ /ifood/i, "iFood" ],
    [ /netflix/i, "Netflix" ],
    [ /reddit.*ads/i, "Reddit Ads" ],
    [ /amazon/i, "Amazon" ],
    [ /\buber\b/i, "Uber" ]
  ].freeze

  # Leading bank phrasing, with the wording used for the description ({payee} is replaced).
  ACTIONS = [
    [ /\A(sa[ií]da|entrada)\s+/i, "{rest}" ],
    [ /\Aestorno\s+de\s+compra\s+(no\s+)?(d[eé]bito|cr[eé]dito)\s*-?\s*/i, "Estorno {payee}" ],
    [ /\Acompra\s+(no\s+)?(d[eé]bito|cr[eé]dito)\s+/i, "{payee}" ],
    [ /\Ad[eé]bito\s+autom[aá]tico\s+(da\s+)?/i, "Débito automático {payee}" ],
    [ /\Apagamento\s+efetuado\s*\|?\s*/i, "Pagamento para {payee}" ],
    [ /\Apix\s+enviado\s+/i, "Pix para {payee}" ],
    [ /\Apix\s+recebido\s+/i, "Pix de {payee}" ],
    [ /\Ated\s+enviada\s+(ted\s+)?/i, "TED para {payee}" ],
    [ /\Ated\s+recebida\s+(ted\s+)?/i, "TED de {payee}" ],
    [ /\Atransfer[eê]ncia\s+enviada\s*\|?\s*/i, "Transferência para {payee}" ],
    [ /\Atransfer[eê]ncia\s+recebida\s*\|?\s*/i, "Transferência de {payee}" ]
  ].freeze

  LEGAL_SUFFIX = /[\s,.-]+(s\.?\s?a\.?|s\/a|ltda\.?|dtvm|eireli|epp|institui[cç][aã]o de pagamento|sociedade de cr[eé]dito.*)\.?\z/i

  UNKNOWN_PAYEE = "(desconhecido)".freeze

  module_function

  def title_case(text)
    if text.match?(/[a-z]/)
      # Mixed case: trust it, but write particles the same way everywhere ("Em" -> "em") so
      # one payee spelled two ways by the bank still ends up as one name.
      return text.gsub(/(?<=\S\s)(De|Da|Do|Das|Dos|E|Em|Para|Com)(?=\s)/) { |word| word.downcase }
    end

    text.downcase.split(/\s+/).each_with_index.map do |word, index|
      if ACRONYMS.include?(word.upcase)
        word.upcase
      elsif index.positive? && PARTICLES.include?(word)
        word
      else
        word[0].to_s.upcase + word[1..].to_s
      end
    end.join(" ")
  end

  # Readable name for a merchant or person, from any bank-provided text.
  def clean_name(raw)
    text = raw.to_s.gsub(/\s+/, " ").strip
    text = text[(text.rindex("|") + 1)..].strip if text.include?("|")
    text = strip_action(text).first.sub(/\Apix\s+/i, "")

    ALIASES.each { |pattern, name| return name if pattern.match?(text) }

    # Card processors: "DM*Spotify" (short processor code, keep what follows) vs
    # "Clubelivro* Mensal" (brand first).
    if (processor = text.match(/\A([A-Za-z0-9]{1,4})\s*\*\s*(.+)\z/))
      text = processor[2]
    elsif text.include?("*")
      text = text[0, text.index("*")]
    end

    text = text.sub(/\A[\d.\-\/]+\s*/, "").sub(/_part\d+\z/i, "").strip # leading codes, e.g. "123.4567ORION"
    text = text.sub(LEGAL_SUFFIX, "").strip while LEGAL_SUFFIX.match?(text)
    text = text[0, text.index(",")].strip if text.length > 30 && text.include?(",")
    text = text.sub(/[\s,.\-]+\z/, "").strip

    title_case(text).presence || raw.to_s.strip
  end

  # The payee for a Pluggy transaction (a hash with Pluggy's camelCase keys).
  def payee_name(transaction, institution: nil)
    tx = transaction.with_indifferent_access
    description = tx[:description].to_s.strip
    return institution.present? ? "Rendimentos #{institution}" : "Rendimentos" if interest?(tx)
    return "IOF" if description.match?(/\AIOF\b/i)

    merchant = tx.dig(:merchant, :name).to_s.strip.presence || tx.dig(:merchant, :businessName).to_s.strip.presence
    return clean_name(merchant) if merchant

    party = tx[:type] == "CREDIT" ? tx.dig(:paymentData, :payer) : tx.dig(:paymentData, :receiver)
    party_name = party.is_a?(Hash) ? party.with_indifferent_access[:name].to_s.strip : ""
    return clean_name(party_name) if party_name.present?

    description.present? ? clean_name(description) : UNKNOWN_PAYEE
  end

  # A short description in plain Portuguese; the bank's original text goes into the notes.
  def describe(transaction, payee)
    tx = transaction.with_indifferent_access
    original = (tx[:description].to_s.strip.presence || tx[:descriptionRaw].to_s.strip).gsub(/\s+/, " ")

    text =
      if (match = original.match(/\AIOF de volta de\s+(.+)\z/i))
        "IOF estorno - #{clean_name(match[1])}"
      elsif original.match?(/\AIOF de compra internacional/i)
        "IOF compra internacional"
      elsif (match = original.match(/\AIOF de\s+"?(.+?)"?\z/i))
        "IOF - #{clean_name(match[1])}"
      elsif interest?(tx)
        "Rendimentos"
      else
        rest, template = strip_action(original)
        if template == "{rest}"
          clean_name(rest)
        elsif template
          template.sub("{payee}", payee)
        elsif original.present?
          merchant_text?(original) ? clean_name(original) : original
        else
          payee
        end
      end

    number = tx.dig(:creditCardMetadata, :installmentNumber)
    total = tx.dig(:creditCardMetadata, :totalInstallments)
    text += " (#{number}/#{total})" if number.present? && total.to_i > 1
    text
  end

  def strip_action(text)
    ACTIONS.each do |pattern, template|
      return [ text.sub(pattern, ""), template ] if pattern.match?(text)
    end
    [ text, nil ]
  end

  # Bank text that is a merchant token rather than a sentence: shouted, processor-coded or a known brand.
  def merchant_text?(text)
    !text.match?(/[a-z]/) || text.include?("*") || text.include?("|") || ALIASES.any? { |pattern, _| pattern.match?(text) }
  end

  def interest?(tx)
    tx[:type] == "CREDIT" && tx[:categoryId].to_s.start_with?("0306")
  end
end
