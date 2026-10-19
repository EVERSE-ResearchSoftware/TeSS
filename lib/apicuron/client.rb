require 'net/http'

module Apicuron
  class Client
    class Error < StandardError; end

    def submit(reports)
      api_key = ENV['APICURON_API_KEY'].presence || Rails.application.config.secrets.apicuron_api_key
      raise Error, 'APICURON API key is missing' if api_key.blank?

      uri = URI(ApicuronReport.configuration.fetch('endpoint'))
      raise Error, 'APICURON endpoint must use HTTPS' unless uri.is_a?(URI::HTTPS)

      request = Net::HTTP::Post.new(uri)
      request['accept'] = '*/*'
      request['version'] = '2'
      request['authorization'] = "bearer #{api_key}"
      request['Content-Type'] = 'application/json'
      request.body = { reports: reports }.to_json
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 30,
                                write_timeout: 30) { |http| http.request(request) }
      raise Error, "APICURON returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
    end
  end
end
