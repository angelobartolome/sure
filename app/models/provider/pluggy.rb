# HTTP client for the Pluggy API (https://docs.pluggy.ai). Read-only.
#
# Pluggy quirks handled here (see docs/providers/pluggy.md, "Pluggy API"):
# - API keys from POST /auth live 2 hours: cached for 110 minutes, refreshed once on a 401.
# - /v2/transactions pages with a `next` cursor that comes back WITHOUT the date filters;
#   the original query is kept and `next` overrides it (next_transactions_path).
# - Page-numbered endpoints are requested once without paging params, then page=2..totalPages.
# - 429 responses are retried after Retry-After seconds.
class Provider::Pluggy
  include HTTParty
  extend SslConfigurable

  DEFAULT_BASE_URL = "https://api.pluggy.ai".freeze
  API_KEY_TTL = 110.minutes
  MAX_RATE_LIMIT_RETRIES = 3
  MAX_RATE_LIMIT_DELAY = 60
  MAX_PAGES = 500

  headers "User-Agent" => "Sure Finance Pluggy Client"
  default_options.merge!({ timeout: 120 }.merge(httparty_ssl_options))

  class Error < StandardError
    attr_reader :error_type, :status

    def initialize(message, error_type = :fetch_failed, status: nil)
      super(message)
      @error_type = error_type
      @status = status
    end
  end

  attr_reader :client_id, :client_secret, :base_url

  def initialize(client_id, client_secret, base_url: DEFAULT_BASE_URL)
    @client_id = client_id
    @client_secret = client_secret
    @base_url = base_url
  end

  # Turns the `next` value of a /v2/transactions page into the path of the following request.
  # Pluggy documents `next` as a query string ("?accountId=...&after=..."); a full URL or a
  # bare cursor are accepted too. The original filters are kept and `next` overrides them.
  def self.next_transactions_path(next_value, base_query)
    return nil if next_value.blank?

    query = base_query.transform_keys(&:to_s)
    if next_value.start_with?("http", "/", "?")
      uri = URI.parse(next_value.start_with?("?") ? "/v2/transactions#{next_value}" : next_value)
      URI.decode_www_form(uri.query.to_s).each { |key, value| query[key] = value }
    else
      query["after"] = next_value
    end
    "/v2/transactions?#{URI.encode_www_form(query)}"
  end

  def get_item(item_id)
    get("/items/#{encode(item_id)}")
  end

  def get_accounts(item_id)
    get_all_pages("/accounts?#{URI.encode_www_form(itemId: item_id)}")
  end

  def get_investments(item_id)
    get_all_pages("/investments?#{URI.encode_www_form(itemId: item_id)}")
  end

  def get_investment_transactions(investment_id)
    get_all_pages("/investments/#{encode(investment_id)}/transactions")
  end

  # Category tree (id, description, descriptionTranslated, parentId); not paged.
  def get_categories
    body = get("/categories")
    body.is_a?(Hash) ? Array(body[:results]) : Array(body)
  end

  # Transactions of one account between two dates (inclusive), following the /v2 cursor.
  def get_transactions(account_id, date_from:, date_to:)
    base_query = { "accountId" => account_id.to_s, "dateFrom" => date_from.to_date.iso8601, "dateTo" => date_to.to_date.iso8601 }
    path = "/v2/transactions?#{URI.encode_www_form(base_query)}"
    results = []
    pages = 0

    while path
      raise Error.new("Too many transaction pages for account #{account_id}", :fetch_failed) if (pages += 1) > MAX_PAGES

      body = get(path)
      results.concat(Array(body[:results]))
      path = self.class.next_transactions_path(body[:next], base_query)
    end

    results
  end

  private

    def encode(value)
      ERB::Util.url_encode(value.to_s)
    end

    def get_all_pages(path)
      first = get(path)
      return first if first.is_a?(Array)

      results = Array(first[:results])
      total_pages = first[:totalPages].to_i
      raise Error.new("Too many pages for #{path.split("?").first}", :fetch_failed) if total_pages > MAX_PAGES
      separator = path.include?("?") ? "&" : "?"
      (2..total_pages).each do |page|
        results.concat(Array(get("#{path}#{separator}page=#{page}")[:results]))
      end
      results
    end

    def get(path, auth_retried: false, rate_limit_attempt: 0)
      response = self.class.get("#{base_url}#{path}", headers: { "X-API-KEY" => api_key, "Accept" => "application/json" })

      if response.code == 401 && !auth_retried
        @api_key = nil
        return get(path, auth_retried: true, rate_limit_attempt: rate_limit_attempt)
      end

      if response.code == 429 && rate_limit_attempt < MAX_RATE_LIMIT_RETRIES
        wait_for_rate_limit(response)
        return get(path, auth_retried: auth_retried, rate_limit_attempt: rate_limit_attempt + 1)
      end

      parse!(response, operation: "GET #{path.split("?").first}")
    rescue *Provider::HttpTransport::TRANSPORT_ERRORS => e
      raise Error.new("Pluggy request failed: #{e.class}", :network_error)
    end

    def api_key
      return @api_key if @api_key && @api_key_created_at && Time.current - @api_key_created_at < API_KEY_TTL

      response = self.class.post(
        "#{base_url}/auth",
        headers: { "Content-Type" => "application/json", "Accept" => "application/json" },
        body: { clientId: client_id, clientSecret: client_secret }.to_json
      )
      body = parse!(response, operation: "POST /auth", auth: true)
      @api_key_created_at = Time.current
      @api_key = body[:apiKey].presence || raise(Error.new("Pluggy did not return an API key", :unauthorized))
    end

    def wait_for_rate_limit(response)
      delay = response.headers&.[]("retry-after").to_i
      delay = MAX_RATE_LIMIT_DELAY if delay <= 0
      sleep([ delay, MAX_RATE_LIMIT_DELAY ].min)
    end

    def parse!(response, operation:, auth: false)
      return JSON.parse(response.body.presence || "{}", symbolize_names: true) if response.code.between?(200, 299)

      # Never include credentials; Pluggy's error bodies carry a code and a message only.
      body = (JSON.parse(response.body, symbolize_names: true) rescue {})
      detail = [ body[:code], body[:codeDescription], body[:message] ].compact.join(" ").truncate(300)

      error_type =
        if auth && detail.include?("CLIENT_SECRET_EXPIRED")
          :client_secret_expired
        elsif response.code.in?([ 401, 403 ])
          :unauthorized
        elsif response.code == 404
          :not_found
        elsif response.code == 429
          :rate_limited
        elsif response.code.between?(500, 599)
          :server_error
        else
          :fetch_failed
        end

      raise Error.new("Pluggy #{operation} failed (#{response.code}) #{detail}".strip, error_type, status: response.code)
    end
end
