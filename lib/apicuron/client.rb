require 'net/http'

module Apicuron
  class Client
    class Error < StandardError; end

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
      raise Error, "APICURON returned HTTP #{response.code}: #{response.body}. Body: #{request.body}." unless response.is_a?(Net::HTTPSuccess)
    end
  end
end
