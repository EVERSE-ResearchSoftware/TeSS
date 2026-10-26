require 'net/http'
require 'json'

module Apicuron
  class Client
    class Error < StandardError
      attr_reader :orcid_failure_indices

      def initialize(message = nil, orcid_failure_indices: [])
        @orcid_failure_indices = orcid_failure_indices
        super(message)
      end
    end

    def submit(reports)
      api_key = Rails.application.config.secrets.apicuron_api_key
      raise Error, 'APICURON API key is missing' if api_key.blank?

      uri = URI(ApicuronReport.configuration.fetch('endpoint'))
      raise Error, 'APICURON endpoint must use HTTPS' unless uri.is_a?(URI::HTTPS)

      request = Net::HTTP::Post.new(uri)
      request['accept'] = '*/*'
      request['version'] = '2'
      request['authorization'] = "bearer #{api_key}"
      request['Content-Type'] = 'application/json'
      request.body = { reports: reports, delete_all: ["string"] }.to_json # can use `resource_id` as a 'global field' to avoid repetition, as mentionned in https://apicuron.org/docs/developer-guide/integration#global-fields
      # request.body = { reports: reports, delete_all: ["dev-everse-tess"] }.to_json # can use `resource_id` as a 'global field' to avoid repetition, as mentionned in https://apicuron.org/docs/developer-guide/integration#global-fields
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 30,
                                write_timeout: 30) { |http| http.request(request) }
      return if response.is_a?(Net::HTTPSuccess)

      failed_indices = orcid_failure_indices(response, reports)
      raise Error.new("APICURON returned HTTP #{response.code}: #{response.body}. Body: #{request.body}.",
                      orcid_failure_indices: failed_indices)
    end

    private

    def orcid_failure_indices(response, reports)
      return [] unless response.code == '400'

      payload = JSON.parse(response.body)
      Array(payload['message']).filter_map do |message|
        match = message.match(/reports\.(\d+)\.Failed Orcid Checksum validation on \([^)]+\)/i) if message.is_a?(String)
        match[1].to_i if match && match[1].to_i < reports.length
      end.uniq
    rescue JSON::ParserError
      []
    end
  end
end
