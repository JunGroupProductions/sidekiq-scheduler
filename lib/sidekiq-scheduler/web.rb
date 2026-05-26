require 'sidekiq-scheduler'
require 'json'
require 'erb'

require_relative 'job_presenter'

module SidekiqScheduler
  # Hook into *Sidekiq::Web* app which adds a new '/recurring-jobs' page
  module Web
    VIEW_PATH = File.expand_path(SidekiqAdapter::SIDEKIQ_GTE_8_0_0 ? '../../../web/views' : '../../../web/views/sidekiq73', __FILE__)

    # Schedule name shape we accept from the UI: alnum plus `_-:.`. Keeps Redis
    # hash field names sane and avoids surprises in URLs.
    NAME_REGEXP = /\A[A-Za-z0-9_\-:.]+\z/.freeze

    # Exactly one of these must be present in a valid rule config. We don't
    # validate the trigger value itself (cron expression, duration, etc.) --
    # rufus-scheduler does that at runtime.
    TRIGGER_KEYS = %w[cron every interval at in].freeze

    module Helpers
      def sidekiq_scheduler_fetch_route_param(key)
        if SidekiqAdapter::SIDEKIQ_GTE_8_0_0
          route_params(key)
        else
          route_params[key]
        end
      end

      def sidekiq_scheduler_fetch_url_param(key)
        if SidekiqAdapter::SIDEKIQ_GTE_8_0_0
          url_params(key)
        else
          params[key]
        end
      end
    end

    # Parses and structurally validates a JSON rule config submitted from the
    # form. Returns [parsed_config_or_nil, errors_array]. Does not attempt to
    # constantize the class name or validate trigger values -- that is left to
    # the scheduler at runtime.
    def self.parse_and_validate_config(raw)
      parsed =
        begin
          JSON.parse(raw.to_s)
        rescue JSON::ParserError => e
          return [nil, ["Config is not valid JSON: #{e.message}"]]
        end

      unless parsed.is_a?(Hash)
        return [nil, ['Config must be a JSON object']]
      end

      parsed = parsed.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
      errors = []

      class_value = parsed['class']
      unless class_value.is_a?(String) && !class_value.strip.empty?
        errors << "Config must include a non-empty 'class' string"
      end

      present_triggers = TRIGGER_KEYS & parsed.keys
      if present_triggers.empty?
        errors << "Config must include exactly one trigger key (#{TRIGGER_KEYS.join(', ')})"
      elsif present_triggers.size > 1
        errors << "Config must include only one trigger key, found: #{present_triggers.join(', ')}"
      end

      if parsed.key?('enabled')
        coerced = coerce_boolean(parsed['enabled'])
        if coerced.nil?
          errors << "Config 'enabled' must be a boolean (true or false)"
        else
          parsed['enabled'] = coerced
        end
      end

      return [nil, errors] if errors.any?

      [parsed, []]
    end

    # Coerces common truthy/falsy representations to a real boolean. Returns
    # nil if the value can't be unambiguously interpreted.
    def self.coerce_boolean(value)
      case value
      when true, false then value
      when 'true', :true then true
      when 'false', :false then false
      end
    end

    # Validates the rule name. Returns an array of error strings (empty if OK).
    def self.validate_name(name)
      return ['Name is required'] if name.nil? || name.to_s.strip.empty?
      return ["Name may only contain letters, numbers, and the characters '_-:.'"] unless name.match?(NAME_REGEXP)

      []
    end

    # Returns the boolean enabled flag a rule should publish to the
    # schedules_state hash. Defaults to true when absent / unparseable, to match
    # SidekiqScheduler::Scheduler.job_enabled?'s "absent key means enabled"
    # convention.
    def self.enabled_flag(parsed_config)
      return true unless parsed_config.is_a?(Hash)

      value = parsed_config['enabled']
      return value if value == true || value == false

      true
    end

    def self.registered(app)
      app.helpers(Helpers)

      app.get '/recurring-jobs' do
        @presented_jobs = JobPresenter.build_collection(Sidekiq.schedule!)

        erb File.read(File.join(VIEW_PATH, 'recurring_jobs.erb'))
      end

      app.post '/recurring-jobs/:name/enqueue' do
        schedule = Sidekiq.get_schedule(sidekiq_scheduler_fetch_route_param(:name))
        SidekiqScheduler::Scheduler.instance.enqueue_job(schedule)
        redirect "#{root_path}recurring-jobs"
      end

      app.post '/recurring-jobs/:name/toggle' do
        Sidekiq.reload_schedule!

        SidekiqScheduler::Scheduler.instance.toggle_job_enabled(sidekiq_scheduler_fetch_route_param(:name))
        redirect "#{root_path}recurring-jobs"
      end

      app.post '/recurring-jobs/toggle-all' do
        SidekiqScheduler::Scheduler.instance.toggle_all_jobs(sidekiq_scheduler_fetch_url_param(:action) == 'enable')
        redirect "#{root_path}recurring-jobs"
      end

      app.post '/recurring-jobs/new' do
        @title = 'New Recurring Job'
        @existing_rule = false
        @form_action = "#{root_path}recurring-jobs/create"
        @name = ''
        @config = { 'queue' => 'default', 'enabled' => true }
        @errors = []

        erb File.read(File.join(VIEW_PATH, 'recurring_job.erb'))
      end

      app.post '/recurring-jobs/create' do
        name = sidekiq_scheduler_fetch_url_param(:name).to_s.strip
        raw_config = sidekiq_scheduler_fetch_url_param(:config).to_s

        name_errors = SidekiqScheduler::Web.validate_name(name)
        parsed_config, config_errors = SidekiqScheduler::Web.parse_and_validate_config(raw_config)
        errors = name_errors + config_errors

        if errors.any?
          @title = 'New Recurring Job'
          @existing_rule = false
          @form_action = "#{root_path}recurring-jobs/create"
          @name = name
          @config = parsed_config || raw_config
          @errors = errors

          body = erb File.read(File.join(VIEW_PATH, 'recurring_job.erb'))
          throw :halt, [422, env['response_headers'], [body]]
        end

        Sidekiq.set_schedule(name, parsed_config)
        SidekiqScheduler::RedisManager.set_job_state(name, enabled: SidekiqScheduler::Web.enabled_flag(parsed_config))
        Sidekiq.reload_schedule!

        Sidekiq.logger.info("sidekiq-scheduler: created recurring job #{name.inspect}")

        redirect "#{root_path}recurring-jobs"
      end

      app.post '/recurring-jobs/:name/edit' do
        name = sidekiq_scheduler_fetch_route_param(:name)
        config = Sidekiq.get_schedule(name)

        if config.nil?
          redirect "#{root_path}recurring-jobs"
        else
          @title = 'Edit Recurring Job'
          @existing_rule = true
          @form_action = "#{root_path}recurring-jobs/#{ERB::Util.url_encode(name)}/update"
          @name = name
          @config = config
          @errors = []

          erb File.read(File.join(VIEW_PATH, 'recurring_job.erb'))
        end
      end

      app.post '/recurring-jobs/:name/update' do
        # URL is authoritative for the name on update; ignore any form-submitted name.
        name = sidekiq_scheduler_fetch_route_param(:name)
        raw_config = sidekiq_scheduler_fetch_url_param(:config).to_s

        parsed_config, config_errors = SidekiqScheduler::Web.parse_and_validate_config(raw_config)

        if config_errors.any?
          @title = 'Edit Recurring Job'
          @existing_rule = true
          @form_action = "#{root_path}recurring-jobs/#{ERB::Util.url_encode(name)}/update"
          @name = name
          @config = parsed_config || raw_config
          @errors = config_errors

          body = erb File.read(File.join(VIEW_PATH, 'recurring_job.erb'))
          throw :halt, [422, env['response_headers'], [body]]
        end

        Sidekiq.set_schedule(name, parsed_config)
        SidekiqScheduler::RedisManager.set_job_state(name, enabled: SidekiqScheduler::Web.enabled_flag(parsed_config))
        Sidekiq.reload_schedule!

        Sidekiq.logger.info("sidekiq-scheduler: updated recurring job #{name.inspect}")

        redirect "#{root_path}recurring-jobs"
      end

      app.post '/recurring-jobs/:name/destroy' do
        name = sidekiq_scheduler_fetch_route_param(:name)
        Sidekiq.remove_schedule(name)
        Sidekiq.reload_schedule!

        Sidekiq.logger.info("sidekiq-scheduler: removed recurring job #{name.inspect}")

        redirect "#{root_path}recurring-jobs"
      end
    end
  end
end

require_relative 'extensions/web'
