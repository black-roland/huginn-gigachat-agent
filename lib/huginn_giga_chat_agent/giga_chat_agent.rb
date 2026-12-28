# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require 'securerandom'

module Agents
  class GigaChatAgent < Agent
    include WebRequestConcern
    include FormConfigurable

    can_dry_run!
    no_bulk_receive!
    default_schedule 'never'

    description <<~MD
      GigaChat Agent предоставляет интеграцию с языковыми моделями GigaChat от Сбера через Huginn.

      ### Основные параметры
      `credentials`: Ключ авторизации для GigaChat API (обязательно)<br>
      `scope`: Версия API ('GIGACHAT_API_PERS', 'GIGACHAT_API_B2B' или 'GIGACHAT_API_CORP')<br>
      `model`: Название модели (по умолчанию 'GigaChat')<br>

      ### Настройки генерации
      `system_prompt`: Системный промпт (по умолчанию 'Выдели основные мысли из статьи.')<br>
      `user_prompt`: Пользовательский промпт с поддержкой Liquid (обязательно)<br>
      `temperature`: Креативность ответов (0-2, по умолчанию 0.1)<br>
      `max_tokens`: Максимальное количество токенов (по умолчанию 2000)<br>
      `session_id`: Необязательный идентификатор сессии для кэширования контекста<br>
    MD

    event_description <<~MD
      События содержат оригинальный payload с добавленным ответом модели:
      ```json
      {
        "completion": {
          "text": "Ответ модели",
          "usage": {
            "prompt_tokens": 10,
            "completion_tokens": 20,
            "total_tokens": 30,
            "precached_prompt_tokens": 5
          },
          "model": "GigaChat"
        }
      }
      ```
    MD

    form_configurable :credentials, type: :string
    form_configurable :scope, type: :array, values: ['GIGACHAT_API_PERS', 'GIGACHAT_API_B2B', 'GIGACHAT_API_CORP']
    form_configurable :model, type: :string
    form_configurable :system_prompt, type: :text
    form_configurable :user_prompt, type: :text
    form_configurable :temperature, type: :number, html_options: { min: 0, max: 2, step: 0.1 }
    form_configurable :max_tokens, type: :number
    form_configurable :session_id, type: :string
    form_configurable :expected_receive_period_in_days, type: :number, html_options: { min: 1 }

    def default_options
      {
        'credentials' => '',
        'scope' => 'GIGACHAT_API_PERS',
        'model' => 'GigaChat-Max',
        'system_prompt' => 'Выдели основные мысли из статьи.',
        'user_prompt' => '{{message}}',
        'temperature' => 0.3,
        'max_tokens' => 2000,
        'session_id' => '',
        'expected_receive_period_in_days' => '2'
      }
    end

    def validate_options
      errors.add(:base, "credentials обязателен") unless options['credentials'].present?
      errors.add(:base, "scope обязателен") unless options['scope'].present?
      errors.add(:base, "user_prompt обязателен") unless options['user_prompt'].present?

      if options['temperature'].present?
        temp = options['temperature'].to_f
        errors.add(:base, "temperature должен быть между 0 и 2") unless temp.between?(0, 2)
      end

      if options['max_tokens'].present?
        errors.add(:base, "max_tokens должен быть положительным числом") unless options['max_tokens'].to_i > 0
      end
    end

    def working?
      last_receive_at && last_receive_at > interpolated['expected_receive_period_in_days'].to_i.days.ago && !recent_error_logs?
    end

    def receive(incoming_events)
      incoming_events.each do |event|
        handle_event(event)
      end
    end

    private

    def handle_event(event)
      interpolate_with(event) do
        token = get_access_token
        return unless token

        response = send_completion_request(
          system_prompt: interpolated['system_prompt'],
          user_prompt: interpolated['user_prompt'],
          temperature: interpolated['temperature'].to_f,
          max_tokens: interpolated['max_tokens'].to_i,
          token: token,
          session_id: interpolated['session_id']
        )

        if response && response['choices']
          create_completion_event(event.payload, response)
          log "Запрос к GigaChat успешен: #{response.inspect}"
        elsif response
          error "Не удалось получить ответ от GigaChat: неожиданный ответ без choices: #{response.inspect}"
        end
      end
    rescue => e
      error "Ошибка обработки события: #{e.message}\n#{e.backtrace.join("\n")}"
    end

    def get_access_token
      response = faraday.post(
        "https://ngw.devices.sberbank.ru:9443/api/v2/oauth",
        { scope: interpolated['scope'] }.to_query,
        {
          'Content-Type' => 'application/x-www-form-urlencoded',
          'Accept' => 'application/json',
          'RqUID' => SecureRandom.uuid,
          'Authorization' => "Basic #{interpolated['credentials']}"
        }
      )

      if response.success?
        JSON.parse(response.body)['access_token']
      else
        error "Не удалось получить токен доступа: #{response.body}"
        nil
      end
    end

    def send_completion_request(system_prompt:, user_prompt:, temperature:, max_tokens:, token:, session_id:)
      request_body = {
        model: interpolated['model'],
        messages: [
          { role: 'system', content: system_prompt },
          { role: 'user', content: user_prompt }
        ],
        temperature: temperature,
        max_tokens: max_tokens,
        stream: false
      }

      headers = {
        'Content-Type' => 'application/json',
        'Accept' => 'application/json',
        'Authorization' => "Bearer #{token}",
        'X-Request-ID' => SecureRandom.uuid
      }

      headers['X-Session-ID'] = session_id if session_id.present?

      response = faraday.post(
        "https://gigachat.devices.sberbank.ru/api/v1/chat/completions",
        request_body.to_json,
        headers
      ) do |req|
        req.options[:open_timeout] = 5
        req.options[:timeout] = 30
      end

      unless response.success?
        body = response.body
        body_text = case body
                    when String
                      body.presence || "(пусто)"
                    when nil
                      "(пусто)"
                    else
                      body.inspect
                    end
        error "Не удалось получить ответ от GigaChat: HTTP #{response.status}, X-Request-ID: #{headers['X-Request-ID']}, тело: #{body_text}"
        return nil
      end

      JSON.parse(response.body)
    end

    def faraday
      ca_file = File.join(File.dirname(__FILE__), '..', '..', 'certs', 'russian_trusted_root_ca.cer')
      unless File.exist?(ca_file)
        error "Файл сертификата russian_trusted_root_ca.cer не найден в репозитории"
        return super
      end

      faraday_options = {
        ssl: {
          verify: true,
          ca_file: ca_file
        }
      }

      @faraday ||= Faraday.new(faraday_options) { |builder|
        if parse_body?
          builder.response :json
        end

        builder.response :character_encoding,
                         force_encoding: interpolated['force_encoding'].presence,
                         default_encoding:,
                         unzip: interpolated['unzip'].presence

        builder.headers = headers if headers.length > 0

        builder.headers[:user_agent] = user_agent

        builder.proxy = interpolated['proxy'].presence

        unless boolify(interpolated['disable_redirect_follow'])
          require 'faraday/follow_redirects'
          builder.response :follow_redirects
        end

        builder.request :multipart
        builder.request :url_encoded

        if boolify(interpolated['disable_url_encoding'])
          builder.options.params_encoder = DoNotEncoder
        end

        builder.options.timeout = (Delayed::Worker.max_run_time.seconds - 2).to_i

        if userinfo = basic_auth_credentials
          builder.request :authorization, :basic, *userinfo
        end

        builder.request :gzip

        case backend = faraday_backend
        when :typhoeus
          require "faraday/#{backend}"
          builder.adapter backend, accept_encoding: nil
        when :httpclient, :em_http
          require "faraday/#{backend}"
          builder.adapter backend
        end
      }
    end

    def create_completion_event(original_payload, response)
      choice = response['choices'][0]
      text = choice['message']['content']
      usage = response['usage']

      completion_data = {
        'text' => text,
        'usage' => {
          'prompt_tokens' => usage['prompt_tokens'],
          'completion_tokens' => usage['completion_tokens'],
          'total_tokens' => usage['total_tokens'],
          'precached_prompt_tokens' => usage['precached_prompt_tokens'] || 0
        },
        'model' => response['model']
      }

      create_event payload: original_payload.merge('completion' => completion_data)
    end
  end
end
