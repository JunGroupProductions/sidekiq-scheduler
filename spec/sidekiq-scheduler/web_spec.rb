require 'sidekiq-scheduler/web'
require 'rack/test'

describe Sidekiq::Web do
  include Rack::Test::Methods

  let(:app) { Sidekiq::Web }

  let(:enabled_job_name) { 'Foo Job' }
  let(:disabled_job_name) { 'Bar Job' }
  let(:jobs) do
    {
      enabled_job_name => {
        'class' => 'FooClass',
        'cron' => '0 * * * * US/Eastern',
        'args' => [42],
        'description' => 'Does foo things.',
        'enabled' => true
      },

      disabled_job_name => {
        'class' => 'BarClass',
        'every' => '1h',
        'args' => ['foo', 'bar'],
        'queue' => 'special',
        'enabled' => false
      }
    }
  end

  before do
    env 'rack.session', { csrf: File.read('spec/support/.session.key') }
    env 'HTTP_X_CSRF_TOKEN', File.read('spec/support/.session.key')
    # Sidekiq 8.1+ treats non-GET requests as unsafe unless this header is set (browser sends it
    # automatically). Rack::Test does not, so POSTs would return 403 without it.
    env 'HTTP_SEC_FETCH_SITE', 'same-origin'

    Sidekiq.redis(&:flushall)
    Sidekiq.schedule = jobs

    if Gem::Version.new(Sidekiq::VERSION) >= Gem::Version.new('8.0.0')
      Sidekiq::Web.configure do |c|
        # Remove CSRF protection
        if Gem::Version.new(Sidekiq::VERSION) >= Gem::Version.new('8.0.5')
          # See: https://github.com/sidekiq/sidekiq/commit/01bc5c963d9927ff27c62b118196972486a8f9a4
          c[:csrf] = false
        else
          # See: https://github.com/sidekiq/sidekiq/blob/0a1bce30e562357e0bb60ce84d78fe5d8446bed9/test/webext_test.rb#L37
          c.middlewares.clear
        end
      end
    end
  end

  describe 'GET /' do
    subject { get '/' }

    it { is_expected.to be_successful }

    describe 'response body' do
      subject do
        get '/'
        last_response.body
      end

      it 'shows the recurring jobs tab' do
        is_expected.to match(/Recurring Jobs/)
        is_expected.to match(%r{recurring-jobs})
      end
    end
  end

  describe 'GET /recurring-jobs' do
    subject { get '/recurring-jobs' }

    context 'when the next execution time is not setted' do
      it { is_expected.to be_successful }

      describe 'response body' do
        subject do
          get '/recurring-jobs'
          last_response.body
        end

        it 'shows schedule' do
          is_expected.to match(/Foo Job/)
          is_expected.to match(/FooClass/)
          is_expected.to match(/0 \* \* \* \* US\/Eastern/)
          is_expected.to match(/default/)
          is_expected.to match(/\[42\]/)
          is_expected.to match(/Does foo things\./)

          is_expected.to match(/Bar Job/)
          is_expected.to match(/BarClass/)
          is_expected.to match(/1h/)
          is_expected.to match(/special/)
          is_expected.to match(/\["foo", "bar"\]/)

          is_expected.to match(/Enqueue now/)
        end

        it 'shows the New rule button' do
          is_expected.to match(%r{action="/recurring-jobs/new"})
          is_expected.to match(/New rule/)
        end

        it 'shows an Edit button per job' do
          is_expected.to match(%r{action="/recurring-jobs/Foo%20Job/edit"})
          is_expected.to match(%r{action="/recurring-jobs/Bar%20Job/edit"})
          is_expected.to match(/value="Edit"/)
        end

        it 'shows a Delete button per job' do
          is_expected.to match(%r{action="/recurring-jobs/Foo%20Job/destroy"})
          is_expected.to match(%r{action="/recurring-jobs/Bar%20Job/destroy"})
          is_expected.to match(/value="Delete"/)
        end
      end
    end

    context 'when the next execution time is setted' do
      before { SidekiqScheduler::Utils.update_job_next_time(enabled_job_name, '2016-07-11T13:29:47Z') }

      it { is_expected.to be_successful }

      describe 'response body' do
        subject do
          get '/recurring-jobs'
          last_response.body
        end

        it { is_expected.to match(/2016-07-11T13:29:47Z/) }
      end
    end
  end

  describe '/recurring-jobs/:name/toggle' do
    subject { post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/toggle" }

    it 'toggles job enabled flag' do
      expect { subject }.to change { SidekiqScheduler::Scheduler.job_enabled?(enabled_job_name) }.from(true).to(false)
    end

    it 'reloads the schedule' do
      expect(Sidekiq).to receive(:reload_schedule!)

      subject
    end
  end

  describe 'GET /recurring-jobs/:name/enqueue' do
    subject { post "/recurring-jobs/#{ERB::Util.url_encode(job_name)}/enqueue" }

    let(:job_name) { enabled_job_name }
    let(:job) { jobs[job_name] }

    before { SidekiqScheduler::Scheduler.instance = SidekiqScheduler::Scheduler.new }

    it 'enqueues particular job' do
      expect(SidekiqScheduler::Scheduler.instance).to receive(:enqueue_job).with(job)
      subject
    end
  end

  describe '/recurring-jobs/toggle-all' do
    context 'with «disable all» button' do
      subject { post '/recurring-jobs/toggle-all', action: 'disable' }

      it 'toggles jobs enabled flag to false' do
        subject

        expect(SidekiqScheduler::Scheduler.job_enabled?(enabled_job_name)).to be(false)
        expect(SidekiqScheduler::Scheduler.job_enabled?(disabled_job_name)).to be(false)
      end
    end

    context 'with «enable all» button' do
      subject { post '/recurring-jobs/toggle-all', action: 'enable' }

      it 'toggles jobs enabled flag to true' do
        subject

        expect(SidekiqScheduler::Scheduler.job_enabled?(enabled_job_name)).to be(true)
        expect(SidekiqScheduler::Scheduler.job_enabled?(disabled_job_name)).to be(true)
      end
    end
  end

  describe 'POST /recurring-jobs/new' do
    subject { post '/recurring-jobs/new' }

    it 'renders an empty form' do
      subject

      expect(last_response).to be_successful
      expect(last_response.body).to match(/New Recurring Job/)
      expect(last_response.body).to match(%r{action="/recurring-jobs/create"})
      # Default config seed shows queue=default and enabled=true. The JSON quote
      # characters are HTML-escaped inside the textarea (&quot;).
      expect(last_response.body).to match(/queue&quot;: &quot;default/)
      expect(last_response.body).to match(/enabled&quot;: true/)
    end
  end

  describe 'POST /recurring-jobs/create' do
    let(:new_name) { 'New_Job-1' }
    let(:valid_config) do
      {
        'class' => 'NewJobClass',
        'cron' => '*/5 * * * *',
        'queue' => 'low',
        'args' => [1, 2],
        'enabled' => true
      }
    end

    context 'with a valid name and JSON config' do
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(valid_config) }

      it 'persists the schedule in Redis' do
        expect { subject }.to change { Sidekiq.get_schedule(new_name) }.from(nil).to(valid_config)
      end

      it 'sets the enabled state in Redis' do
        subject

        expect(SidekiqScheduler::RedisManager.get_job_state(new_name)).to eq(JSON.generate(enabled: true))
      end

      it 'redirects to the list' do
        subject

        expect(last_response).to be_redirect
        expect(last_response.location).to match(%r{/recurring-jobs\z})
      end
    end

    context 'when "enabled" is omitted from the config' do
      let(:config_without_enabled) { valid_config.tap { |c| c.delete('enabled') } }
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(config_without_enabled) }

      it 'defaults the state to enabled' do
        subject

        expect(SidekiqScheduler::RedisManager.get_job_state(new_name)).to eq(JSON.generate(enabled: true))
      end
    end

    context 'when "enabled" is the string "false"' do
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(valid_config.merge('enabled' => 'false')) }

      it 'coerces it to a boolean false in both the schedule and the state' do
        subject

        expect(Sidekiq.get_schedule(new_name)).to include('enabled' => false)
        expect(SidekiqScheduler::RedisManager.get_job_state(new_name)).to eq(JSON.generate(enabled: false))
      end
    end

    context 'with an invalid JSON config' do
      subject { post '/recurring-jobs/create', name: new_name, config: 'not-json' }

      it 'returns 422 and re-renders the form with errors' do
        subject

        expect(last_response.status).to eq(422)
        expect(last_response.body).to match(/Config is not valid JSON/)
        expect(last_response.body).to match(/New Recurring Job/)
      end

      it 'does not write the schedule to Redis' do
        expect { subject }.not_to change { Sidekiq.get_schedule(new_name) }.from(nil)
      end
    end

    context 'when "class" is missing' do
      let(:bad_config) { valid_config.tap { |c| c.delete('class') } }
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(bad_config) }

      it 'returns 422 with a class error' do
        subject

        expect(last_response.status).to eq(422)
        # Apostrophes around 'class' are HTML-escaped to &#39; in the response.
        expect(last_response.body).to match(/Config must include a non-empty/)
      end
    end

    context 'when no trigger key is present' do
      let(:bad_config) { valid_config.tap { |c| c.delete('cron') } }
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(bad_config) }

      it 'returns 422 with a trigger error' do
        subject

        expect(last_response.status).to eq(422)
        expect(last_response.body).to match(/exactly one trigger key/)
      end
    end

    context 'when two trigger keys are present' do
      let(:bad_config) { valid_config.merge('every' => '5m') }
      subject { post '/recurring-jobs/create', name: new_name, config: JSON.generate(bad_config) }

      it 'returns 422 with a trigger error' do
        subject

        expect(last_response.status).to eq(422)
        expect(last_response.body).to match(/only one trigger key/)
      end
    end

    context 'with an invalid name' do
      subject { post '/recurring-jobs/create', name: 'has spaces', config: JSON.generate(valid_config) }

      it 'returns 422 with a name error' do
        subject

        expect(last_response.status).to eq(422)
        expect(last_response.body).to match(/Name may only contain/)
      end
    end

    context 'with an empty name' do
      subject { post '/recurring-jobs/create', name: '', config: JSON.generate(valid_config) }

      it 'returns 422 with a name-required error' do
        subject

        expect(last_response.status).to eq(422)
        expect(last_response.body).to match(/Name is required/)
      end
    end
  end

  describe 'POST /recurring-jobs/:name/edit' do
    subject { post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/edit" }

    it 'pre-populates the form with the existing config' do
      subject

      expect(last_response).to be_successful
      expect(last_response.body).to match(/Edit Recurring Job/)
      expect(last_response.body).to match(%r{action="/recurring-jobs/Foo%20Job/update"})
      expect(last_response.body).to match(/FooClass/)
      # The cron expression value is preserved (JSON quotes are HTML-escaped).
      expect(last_response.body).to match(%r{0 \* \* \* \* US/Eastern})
      expect(last_response.body).to match(/readonly/)
    end

    context 'when the rule does not exist' do
      subject { post '/recurring-jobs/does-not-exist/edit' }

      it 'redirects to the list' do
        subject

        expect(last_response).to be_redirect
        expect(last_response.location).to match(%r{/recurring-jobs\z})
      end
    end
  end

  describe 'POST /recurring-jobs/:name/update' do
    let(:updated_config) do
      {
        'class' => 'UpdatedFooClass',
        'every' => '10m',
        'queue' => 'critical',
        'args' => [99],
        'enabled' => false
      }
    end

    subject do
      post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/update", config: JSON.generate(updated_config)
    end

    it 'overwrites the schedule in Redis' do
      expect { subject }.to change { Sidekiq.get_schedule(enabled_job_name) }.to(updated_config)
    end

    it 'updates the enabled state in Redis' do
      subject

      expect(SidekiqScheduler::RedisManager.get_job_state(enabled_job_name)).to eq(JSON.generate(enabled: false))
    end

    it 'redirects to the list' do
      subject

      expect(last_response).to be_redirect
    end

    context 'with an invalid config' do
      subject { post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/update", config: '{not json}' }

      it 'returns 422 without changing the schedule' do
        existing_config = Sidekiq.get_schedule(enabled_job_name)
        subject

        expect(last_response.status).to eq(422)
        expect(Sidekiq.get_schedule(enabled_job_name)).to eq(existing_config)
      end
    end

    context 'when the form submits a different "name" param' do
      subject do
        post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/update",
             name: 'attacker-supplied-name',
             config: JSON.generate(updated_config)
      end

      it 'ignores the form name and uses the URL name' do
        subject

        expect(Sidekiq.get_schedule(enabled_job_name)).to eq(updated_config)
        expect(Sidekiq.get_schedule('attacker-supplied-name')).to be_nil
      end
    end

    context 'when the rule does not yet exist (upsert)' do
      let(:fresh_name) { 'Fresh_Job' }

      subject { post "/recurring-jobs/#{fresh_name}/update", config: JSON.generate(updated_config) }

      it 'creates the schedule' do
        expect { subject }.to change { Sidekiq.get_schedule(fresh_name) }.from(nil).to(updated_config)
      end
    end
  end

  describe 'POST /recurring-jobs/:name/destroy' do
    subject { post "/recurring-jobs/#{ERB::Util.url_encode(enabled_job_name)}/destroy" }

    it 'removes the schedule from Redis' do
      expect { subject }.to change { Sidekiq.get_schedule(enabled_job_name) }.to(nil)
    end

    it 'redirects to the list' do
      subject

      expect(last_response).to be_redirect
      expect(last_response.location).to match(%r{/recurring-jobs\z})
    end

    it 'is a no-op for a non-existent rule' do
      expect { post '/recurring-jobs/does-not-exist/destroy' }.not_to raise_error
      expect(last_response).to be_redirect
    end
  end

  describe 'SidekiqScheduler::Web.parse_and_validate_config' do
    it 'accepts a valid config' do
      parsed, errors = SidekiqScheduler::Web.parse_and_validate_config(
        JSON.generate('class' => 'Foo', 'cron' => '* * * * *')
      )

      expect(errors).to be_empty
      expect(parsed).to eq('class' => 'Foo', 'cron' => '* * * * *')
    end

    it 'rejects malformed JSON' do
      parsed, errors = SidekiqScheduler::Web.parse_and_validate_config('{garbage')

      expect(parsed).to be_nil
      expect(errors.first).to match(/not valid JSON/)
    end

    it 'rejects non-Hash payloads' do
      parsed, errors = SidekiqScheduler::Web.parse_and_validate_config('[1, 2, 3]')

      expect(parsed).to be_nil
      expect(errors).to include('Config must be a JSON object')
    end

    it 'rejects when class is empty' do
      _, errors = SidekiqScheduler::Web.parse_and_validate_config(
        JSON.generate('class' => '   ', 'cron' => '* * * * *')
      )

      expect(errors.first).to match(/non-empty 'class'/)
    end

    it 'rejects ambiguous enabled values' do
      _, errors = SidekiqScheduler::Web.parse_and_validate_config(
        JSON.generate('class' => 'Foo', 'cron' => '* * * * *', 'enabled' => 'maybe')
      )

      expect(errors.first).to match(/'enabled' must be a boolean/)
    end
  end

  describe 'SidekiqScheduler::Web.enabled_flag' do
    it 'returns true when enabled is missing' do
      expect(SidekiqScheduler::Web.enabled_flag('class' => 'Foo')).to be(true)
    end

    it 'returns the boolean when enabled is present' do
      expect(SidekiqScheduler::Web.enabled_flag('enabled' => false)).to be(false)
      expect(SidekiqScheduler::Web.enabled_flag('enabled' => true)).to be(true)
    end

    it 'returns true for a non-Hash input' do
      expect(SidekiqScheduler::Web.enabled_flag(nil)).to be(true)
      expect(SidekiqScheduler::Web.enabled_flag('whatever')).to be(true)
    end
  end
end
