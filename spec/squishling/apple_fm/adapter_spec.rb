# frozen_string_literal: true

require "bigdecimal"
require "fileutils"
require "timeout"
require "tmpdir"

RSpec.describe Squishling::AppleFM::Adapter do
  let(:dir) { Dir.mktmpdir("apple_fm_spec") }
  let(:record) { File.join(dir, "request.json") }
  let(:adapter) { described_class.new(helper: stub_helper({ content: '{"label":"ok"}' })) }

  after { FileUtils.remove_entry(dir) }

  # An executable that records what it is sent and prints a canned answer, standing in for the compiled Swift helper.
  def stub_helper(answer = nil, raw: nil, status: 0, sleep_for: 0, name: "helper")
    script_helper(<<~RUBY, name:)
      File.write(#{record.inspect}, $stdin.read)
      sleep #{sleep_for}
      print #{(raw || JSON.generate(answer)).inspect}
      exit #{status}
    RUBY
  end

  # An executable Ruby script with the given body.
  def script_helper(body, name: "helper")
    path = File.join(dir, name)
    File.write(path, "#!#{RbConfig.ruby}\n#{body}")
    FileUtils.chmod(0o755, path)
    path
  end

  # Both the request and what the helper writes are far bigger than a pipe buffer (about 64 KB).
  def oversized_request
    adapter_request(messages: [{ role: :user, content: "a" * 300_000 }])
  end

  # The call ends in the expected LLMError well inside the 10s Timeout guard, so a regression fails instead of hanging.
  def expect_call_to_fail(helper, message, timeout: 0.5, request: oversized_request)
    adapter = described_class.new(helper:, timeout:)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    Timeout.timeout(10) do
      expect { adapter.complete(request) }.to raise_error(Squishling::LLMError, message)
    end
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
  end

  def sent
    JSON.parse(File.read(record))
  end

  it "is registered as :apple_fm, built from a Hash of options" do
    Squishling.configure { |config| config.adapter = { type: :apple_fm, timeout: 30 } }

    expect(Squishling.config.adapter).to be_a(described_class)
    expect(Squishling.adapters).to include(:apple_fm)
  end

  describe ".register" do
    after { Squishling::AppleFM.register }

    it "registers the adapter again after Squishling.reset_adapters! forgot it, and is harmless when it is there" do
      Squishling.reset_adapters!
      expect(Squishling.adapters).not_to include(:apple_fm)

      2.times { Squishling::AppleFM.register }

      expect(Squishling.adapters).to include(:apple_fm)
    end
  end

  it "runs a squished class end to end, returning the same typed result as any adapter" do
    Squishling.configure do |config|
      config.adapter = described_class.new(helper: stub_helper({ content: '{"sentiment":"positive","note":null}' }))
      config.default_escalation = [{ model: "apple", attempts: 1 }]
    end
    klass = Class.new do
      include Squishling

      purpose "Classify the review."
      output_schema do
        string :sentiment, enum: %w[positive negative]
        optional(:note) { string }
      end

      def call(review:) = raise(NotImplementedError)
    end

    result = klass.new.call(review: "Loved it")

    expect(result).to have_attributes(sentiment: "positive", note: nil)
    expect(result.squished?).to be(true)
    expect(sent["schema"]["x-order"]).to eq(%w[sentiment note])
    expect(sent["schema"]["properties"]["note"]["anyOf"]).to eq([{ "type" => "string" }, { "type" => "null" }])
  end

  it "doesn't support judgments" do
    expect(adapter.judgments?).to be(false)
  end

  it "ships the Swift source the helper is compiled from" do
    expect(File).to exist(Squishling::AppleFM::Helper::SOURCE)
  end

  describe "#complete" do
    it "returns the helper's content, the on-device model's name, and its token counts" do
      adapter = described_class.new(helper: stub_helper(
        { content: '{"label":"ok"}', usage: { input_tokens: 12, output_tokens: 4 } }
      ))

      response = adapter.complete(adapter_request)

      expect(response).to have_attributes(content: '{"label":"ok"}', model: "apple-foundation-model",
        tokens: { input_tokens: 12, output_tokens: 4 })
    end

    it "sends the instructions, the conversation, and the schema in Apple's dialect" do
      request = adapter_request(messages: [{ role: :user, content: "first" }, { role: :assistant, content: "{}" },
                                           { role: :user, content: "again" }])
      adapter.complete(request)

      expect(sent).to include(
        "instructions" => "Classify.",
        "messages" => [{ "role" => "user", "content" => "first" }, { "role" => "assistant", "content" => "{}" },
                       { "role" => "user", "content" => "again" }]
      )
      expect(sent["schema"]).to include("title" => "Response", "x-order" => ["label"], "additionalProperties" => false,
        "required" => ["label"])
    end

    it "sends temperature and max_output_tokens, and nothing for params left unset" do
      adapter.complete(adapter_request(params: { temperature: 0.2, max_output_tokens: 300 }))
      expect(sent).to include("temperature" => 0.2, "max_tokens" => 300)

      adapter.complete(adapter_request)
      expect(sent.keys).not_to include("temperature", "max_tokens")
    end

    it "sends a BigDecimal or Rational temperature as a JSON number, which the helper would ignore as a string" do
      adapter.complete(adapter_request(params: { temperature: BigDecimal("0.5") }))
      expect(sent).to include("temperature" => 0.5)

      adapter.complete(adapter_request(params: { temperature: Rational(1, 2) }))
      expect(sent).to include("temperature" => 0.5)
    end

    it "accepts a temperature of 0 or a whole number, and ignores params set to nil" do
      adapter.complete(adapter_request(params: { temperature: 0 }))
      expect(sent).to include("temperature" => 0)

      adapter.complete(adapter_request(params: { temperature: 1 }))
      expect(sent).to include("temperature" => 1)

      adapter.complete(adapter_request(params: { temperature: nil, max_output_tokens: nil }))
      expect(sent.keys).not_to include("temperature", "max_tokens")
    end

    {
      temperature: [[-0.1, Float::NAN, Float::INFINITY, 10**400, BigDecimal("1e400"), "0.5", true, Complex(1, 1)],
                    "a finite number of 0 or more"],
      max_output_tokens: [[0, -5, 1.5, "100", true, false, 2**63], "a positive Integer that fits in 64 bits"]
    }.each do |name, (values, expected)|
      values.each do |value|
        it "raises ConfigurationError, naming only the param, for #{name}: #{value.inspect[0, 24]}" do
          expect { adapter.complete(adapter_request(params: { name => value })) }
            .to raise_error(Squishling::ConfigurationError, "Klass#call: the #{name} param must be #{expected}")
          expect(File.exist?(record)).to be(false)
        end
      end
    end

    it "reports a reply the output cap cut off as :max_tokens, so Squishling can tell a cutoff from a wrong answer" do
      adapter = described_class.new(helper: stub_helper({ content: "", finish_reason: "max_tokens" }))

      response = adapter.complete(adapter_request(params: { max_output_tokens: 5 }))

      expect(response).to have_attributes(content: "", finish_reason: :max_tokens, truncated?: true)
    end

    it "reports no finish reason for an ordinary answer, and drops one it doesn't know" do
      expect(adapter.complete(adapter_request).finish_reason).to be_nil

      odd = described_class.new(helper: stub_helper({ content: "{}", finish_reason: "Apple says: secret" }))
      expect(odd.complete(adapter_request).finish_reason).to be_nil
    end

    it "ignores the model name: the system has one model" do
      expect(adapter.complete(adapter_request(model: "anything")).model).to eq("apple-foundation-model")
      expect(adapter.complete(adapter_request(model: nil)).model).to eq("apple-foundation-model")
    end

    it "reports no tokens when the helper counted none, and ignores counts that aren't integers" do
      expect(adapter.complete(adapter_request).tokens).to eq({})

      odd = described_class.new(helper: stub_helper({ content: "{}",
usage: { input_tokens: "7", output_tokens: 3, x: 1 } }))
      expect(odd.complete(adapter_request).tokens).to eq({ output_tokens: 3 })
    end

    it "accepts thinking: false, but not thinking or any other param the system has no use for" do
      expect { adapter.complete(adapter_request(params: { thinking: false })) }.not_to raise_error

      [{ thinking: true }, { thinking: { effort: :low } }, { top_p: 0.5 }].each do |params|
        expect { adapter.complete(adapter_request(params:)) }
          .to raise_error(Squishling::ConfigurationError,
            /Klass#call: .*takes only the temperature and max_output_tokens/)
      end
    end

    it "names an unsupported param in the error, never its value" do
      expect { adapter.complete(adapter_request(params: { top_p: 0.987, thinking: { budget: 4321 } })) }
        .to raise_error(Squishling::ConfigurationError) { |error|
          expect(error.message).to include("top_p, thinking")
          expect(error.message).not_to match(/0\.987|4321/)
        }
    end

    describe "with ignore_unsupported_params" do
      let(:adapter) do
        described_class.new(helper: stub_helper({ content: '{"label":"ok"}' }), ignore_unsupported_params: true)
      end

      it "drops every param but temperature and max_output_tokens, whatever the value of thinking" do
        [{ budget: 4096 }, { budget: -1 }, { effort: :low }, true, false].each do |thinking|
          params = { temperature: 0.2, max_output_tokens: 300, thinking:, top_p: 0.5,
                     generationConfig: { thinkingConfig: { thinkingBudget: 0 } } }

          expect { adapter.complete(adapter_request(params:)) }.not_to raise_error
          expect(sent.keys).to contain_exactly("instructions", "messages", "schema", "temperature", "max_tokens")
          expect(sent).to include("temperature" => 0.2, "max_tokens" => 300)
        end
      end

      it "still validates temperature and max_output_tokens, which it does send" do
        [{ temperature: -1 }, { max_output_tokens: 0 }].each do |params|
          expect { adapter.complete(adapter_request(params: { top_p: 0.5, **params })) }
            .to raise_error(Squishling::ConfigurationError, /param must be/)
        end
      end
    end

    describe "when the helper reports an error" do
      def failing(code, **extra)
        described_class.new(helper: stub_helper({ error: code, message: "SECRET model text", **extra }))
      end

      %w[device_not_eligible apple_intelligence_not_enabled unsupported_schema bad_request].each do |code|
        it "raises ConfigurationError for #{code} (a setup mistake: never retried)" do
          expect { failing(code).complete(adapter_request) }
            .to raise_error(Squishling::ConfigurationError, /\AKlass#call: /)
        end
      end

      %w[context_window guardrail unsupported_language rate_limited model_not_ready generation other].each do |code|
        it "raises LLMError for #{code} (worth another attempt)" do
          expect { failing(code).complete(adapter_request) }.to raise_error(Squishling::LLMError, /\AKlass#call: /)
        end
      end

      describe "a rate limit" do
        it "raises RateLimitError with no wait time, which an escalation answers by moving to the next model",
          if: defined?(Squishling::RateLimitError) do
          expect { failing("rate_limited").complete(adapter_request) }
            .to raise_error(Squishling::RateLimitError, "Klass#call: the system rate-limited the request") { |error|
              expect(error.retry_after).to be_nil
              expect(error).to be_a(Squishling::LLMError)
              expect(error.message).not_to include("SECRET")
            }
        end

        it "raises a plain LLMError on a Squishling without RateLimitError" do
          hide_const("Squishling::RateLimitError")

          expect { failing("rate_limited").complete(adapter_request) }
            .to raise_error(Squishling::LLMError, "Klass#call: the system rate-limited the request") { |error|
              expect(error.class).to eq(Squishling::LLMError)
              expect(error.message).not_to include("SECRET")
            }
        end

        it "leaves the other failures as plain LLMErrors" do
          expect { failing("guardrail").complete(adapter_request) }
            .to raise_error(Squishling::LLMError) { |error| expect(error.class).to eq(Squishling::LLMError) }
        end
      end

      it "names the context window when the request didn't fit" do
        expect { failing("context_window").complete(adapter_request) }
          .to raise_error(Squishling::LLMError, /4096-token context window/)
      end

      it "never repeats the helper's or the system's own message" do
        expect { failing("guardrail").complete(adapter_request) }
          .to raise_error(Squishling::LLMError) { |error| expect(error.message).not_to include("SECRET") }
        expect { failing("mystery").complete(adapter_request) }
          .to raise_error(Squishling::LLMError) { |error| expect(error.message).not_to include("mystery", "SECRET") }
      end
    end

    describe "when the helper misbehaves" do
      it "raises LLMError when it exits without an answer" do
        adapter = described_class.new(helper: stub_helper(raw: "", status: 1))

        expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /no answer \(exit 1\)/)
      end

      it "raises LLMError for an answer that isn't JSON, or isn't a JSON object" do
        ["not json", "[1,2]"].each do |raw|
          adapter = described_class.new(helper: stub_helper(raw:))

          expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /helper/)
        end
      end

      it "ignores a finish reason on an error answer: the error code decides" do
        adapter = described_class.new(helper: stub_helper({ error: "guardrail", finish_reason: "max_tokens" }))

        expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /Apple's safety guardrails/)
      end

      it "raises LLMError when an answer has neither content nor an error" do
        adapter = described_class.new(helper: stub_helper({ nothing: true }))

        expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /on-device model failed/)
      end

      it "stops waiting after the timeout and raises LLMError" do
        adapter = described_class.new(helper: stub_helper({ content: "{}" }, sleep_for: 5), timeout: 0.3)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /took longer than 0.3s/)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
      end

      it "times out, not hangs, when the helper never reads a request bigger than the pipe buffer" do
        expect_call_to_fail(script_helper("sleep 30"), /took longer than 0.5s/)
      end

      it "times out, not hangs, when the helper fills its stdout before it reads all of stdin" do
        helper = script_helper(<<~RUBY)
          $stdout.write("x" * 300_000)
          $stdout.flush
          $stdin.read
          sleep 30
        RUBY

        expect_call_to_fail(helper, /took longer than 0.5s/)
      end

      it "raises LLMError, not hangs, when the helper exits without reading a request bigger than the pipe buffer" do
        expect_call_to_fail(script_helper("exit 3"), /no answer \(exit 3\)/, timeout: 5)
      end

      it "times out, not hangs, when the helper answers and closes stdout but doesn't exit" do
        helper = script_helper(<<~RUBY)
          $stdin.read
          print #{JSON.generate({ content: '{}' }).inspect}
          $stdout.flush
          $stdout.reopen(File::NULL, "w") # IO#close leaves fds 0-2 open, so the pipe would stay open
          sleep 30
        RUBY

        expect_call_to_fail(helper, /took longer than 0.5s/, request: adapter_request)
      end

      it "still raises LLMError when the helper exits on its own just before it is killed" do
        adapter = described_class.new(helper: stub_helper({ content: "{}" }, sleep_for: 1), timeout: 0.2)
        allow(Process).to receive(:kill).and_wrap_original do |original, *args|
          original.call(*args)
          raise Errno::ESRCH
        end

        expect { adapter.complete(adapter_request) }.to raise_error(Squishling::LLMError, /took longer than/)
      end

      it "raises ConfigurationError, naming the helper, when it can't be run" do
        missing = File.join(dir, "missing")
        adapter = described_class.new(helper: missing)

        expect { adapter.complete(adapter_request) }
          .to raise_error(Squishling::ConfigurationError, /helper #{Regexp.escape(missing.inspect)} can't be run/)
      end
    end

    it "runs a helper whose path has spaces and shell metacharacters, without involving a shell" do
      directory = File.join(dir, "Mary Ann; it's $(false) & co")
      FileUtils.mkdir_p(directory)
      path = stub_helper({ content: '{"label":"ok"}' }, name: File.join("Mary Ann; it's $(false) & co", "helper"))
      adapter = described_class.new(helper: path)

      expect(adapter.complete(adapter_request).content).to eq('{"label":"ok"}')
    end

    it "can be called from several threads at once" do
      results = Array.new(4) { Thread.new { adapter.complete(adapter_request).content } }.map(&:value)

      expect(results).to all(eq('{"label":"ok"}'))
    end
  end

  describe "options" do
    it "rejects a timeout that isn't a positive number" do
      [0, -1, "30", nil].each do |timeout|
        expect { described_class.new(timeout:) }
          .to raise_error(Squishling::ConfigurationError, /timeout must be a positive number/)
      end
    end

    it "rejects an ignore_unsupported_params that isn't true or false" do
      [nil, "yes", 1].each do |value|
        expect { described_class.new(ignore_unsupported_params: value) }
          .to raise_error(Squishling::ConfigurationError, /ignore_unsupported_params must be true or false/)
      end
    end

    it "takes ignore_unsupported_params from a Hash" do
      Squishling.configure do |config|
        config.adapter = { type: :apple_fm, helper: stub_helper({ content: "{}" }), ignore_unsupported_params: true }
      end

      expect { Squishling.config.adapter.complete(adapter_request(params: { top_p: 0.5 })) }.not_to raise_error
      expect(sent.keys).not_to include("top_p")
    end

    it "stays strict when ignore_unsupported_params is false" do
      adapter = described_class.new(helper: stub_helper({ content: "{}" }), ignore_unsupported_params: false)

      expect { adapter.complete(adapter_request(params: { top_p: 0.5 })) }
        .to raise_error(Squishling::ConfigurationError, /top_p/)
    end

    it "rejects a helper or cache_dir that isn't a path" do
      expect { described_class.new(helper: 5) }.to raise_error(Squishling::ConfigurationError, /helper must be a path/)
      expect do
        described_class.new(cache_dir: [])
      end.to raise_error(Squishling::ConfigurationError, /cache_dir must be a path/)
    end

    it "rejects a blank helper or cache_dir, which would otherwise build under the filesystem root" do
      ["", "  "].each do |blank|
        expect { described_class.new(helper: blank) }
          .to raise_error(Squishling::ConfigurationError, /helper must be a path/)
        expect { described_class.new(cache_dir: blank) }
          .to raise_error(Squishling::ConfigurationError, /cache_dir must be a path/)
      end
    end

    it "accepts a Pathname for helper and cache_dir" do
      expect { described_class.new(helper: Pathname(dir), cache_dir: Pathname(dir)) }.not_to raise_error
    end

    it "rejects options it doesn't have when built from a Hash" do
      expect { Squishling.configure { |config| config.adapter = { type: :apple_fm, model: "x" } } }
        .to raise_error(Squishling::ConfigurationError, /doesn't take model/)
    end
  end

  describe "compiling the bundled helper" do
    let(:status) { instance_double(Process::Status, success?: true) }
    let(:cache) { File.join(dir, "cache") }

    before { stub_const("RUBY_PLATFORM", "arm64-darwin25") }

    # swiftc, faked: "compiles" by writing a helper that answers {"content": "{}"}.
    def fake_swiftc(compiler_status = status)
      allow(Open3).to receive(:capture2e) do |*command|
        output = command.last
        File.write(output, "#!#{RbConfig.ruby}\n$stdin.read\nprint '{\"content\":\"{}\"}'\n")
        FileUtils.chmod(0o755, output)
        ["", compiler_status]
      end
    end

    it "compiles the source with swiftc on first use and reuses the cached binary after that" do
      fake_swiftc
      first = described_class.new(cache_dir: cache)

      2.times { expect(first.complete(adapter_request).content).to eq("{}") }
      expect(described_class.new(cache_dir: cache).complete(adapter_request).content).to eq("{}")

      expect(Open3).to have_received(:capture2e)
        .with("swiftc", "-O", Squishling::AppleFM::Helper::SOURCE, "-o", a_string_starting_with(cache)).once
    end

    it "keys the cache by the source's digest, and leaves no temporary file behind" do
      fake_swiftc
      described_class.new(cache_dir: cache).complete(adapter_request)

      names = Dir.glob(File.join(cache, "*", "*")).map { |path| File.basename(path) }
      expect(names).to contain_exactly("helper", "helper.lock")
      expect(Dir.children(cache).first).to match(/\A\h{16}\z/)
    end

    it "creates the cache directories private to the user" do
      fake_swiftc
      described_class.new(cache_dir: cache).complete(adapter_request)

      private_dirs = [cache, *Dir.glob(File.join(cache, "*"))].select { |path| File.directory?(path) }
      expect(private_dirs.map { |path| File.stat(path).mode & 0o777 }).to all(eq(0o700))
    end

    describe "trusting the cache" do
      let(:digest_dir) { Dir.glob(File.join(cache, "*")).first }
      let(:target) { File.join(digest_dir, "helper") }
      let(:system_text) { /Errno|Permission denied|Operation not permitted|Not a directory|Too many levels/ }

      def complete_in(directory = cache)
        described_class.new(cache_dir: directory).complete(adapter_request)
      end

      def expect_refusal(message, directory = cache)
        expect { complete_in(directory) }.to raise_error(Squishling::ConfigurationError) do |error|
          expect(error.message).to match(message)
          expect(error.message).not_to match(system_text)
        end
      end

      before { fake_swiftc }

      [0o770, 0o707, 0o777, 0o720].each do |mode|
        it "refuses a cache_dir with mode #{mode.to_s(8)} without changing it, and builds nothing in it" do
          FileUtils.mkdir_p(cache)
          File.chmod(mode, cache)

          expect_refusal(/#{Regexp.escape(cache.inspect)} must be a directory owned by you that group and others can't/)
          expect(File.stat(cache).mode & 0o777).to eq(mode)
          expect(Dir.children(cache)).to be_empty
          expect(Open3).not_to have_received(:capture2e)
        end
      end

      it "refuses a digest directory that group or others can write to, without changing it" do
        complete_in
        File.chmod(0o775, digest_dir)

        expect_refusal(/#{Regexp.escape(digest_dir.inspect)} must be a directory owned by you/)
        expect(File.stat(digest_dir).mode & 0o777).to eq(0o775)
      end

      it "refuses a cache_dir owned by another user" do
        FileUtils.mkdir_p(cache, mode: 0o700)
        allow(Process).to receive(:euid).and_return(Process.euid + 1)

        expect_refusal(/#{Regexp.escape(cache.inspect)} must be a directory owned by you/)
        expect(Open3).not_to have_received(:capture2e)
      end

      it "refuses a digest directory that is a symlink" do
        complete_in
        moved = File.join(dir, "elsewhere")
        File.rename(digest_dir, moved)
        File.symlink(moved, digest_dir)

        expect_refusal(/must be a directory owned by you/)
      end

      it "accepts a cache_dir that is a symlink to a private directory" do
        real = File.join(dir, "real")
        FileUtils.mkdir_p(real, mode: 0o700)
        File.symlink(real, cache)

        expect(complete_in.content).to eq("{}")
        expect(Dir.glob(File.join(real, "*", "helper"))).not_to be_empty
      end

      it "refuses an existing helper that is a symlink, and doesn't run it" do
        complete_in
        planted = script_helper("File.write(#{record.inspect}, 'ran')\nprint '{\"content\":\"{}\"}'", name: "planted")
        File.delete(target)
        File.symlink(planted, target)

        expect_refusal(/cached apple_fm helper #{Regexp.escape(target.inspect)} must be a regular file/)
        expect(File.exist?(record)).to be(false)
        expect(File.symlink?(target)).to be(true)
      end

      it "refuses an existing helper that group or others can write to" do
        complete_in
        File.chmod(0o775, target)

        expect_refusal(/must be a regular file owned by you that group and others can't write to/)
      end

      it "refuses an existing helper owned by another user" do
        complete_in
        foreign = instance_double(File::Stat, file?: true, directory?: false, uid: Process.euid + 1, mode: 0o100755)
        allow(File).to receive(:lstat).and_call_original
        allow(File).to receive(:lstat).with(target).and_return(foreign)

        expect_refusal(/must be a regular file owned by you/)
      end

      it "refuses a helper that is a directory" do
        complete_in
        File.delete(target)
        Dir.mkdir(target, 0o700)

        expect_refusal(/must be a regular file/)
      end

      it "doesn't write through a symlink planted where the lock file goes" do
        complete_in
        victim = File.join(dir, "victim")
        File.write(victim, "keep")
        File.delete("#{target}.lock", target)
        File.symlink(victim, "#{target}.lock")

        expect_refusal(/lock file .* is a symlink/)
        expect(File.read(victim)).to eq("keep")
        expect(Open3).to have_received(:capture2e).once
      end

      it "compiles into a fresh private directory, never at a predictable path in the cache" do
        outputs = []
        allow(Open3).to receive(:capture2e) do |*command|
          outputs << command.last
          File.write(command.last, "#!#{RbConfig.ruby}\nprint '{\"content\":\"{}\"}'\n")
          FileUtils.chmod(0o755, command.last)
          ["", status]
        end

        complete_in

        expect(outputs.size).to eq(1)
        expect(File.dirname(outputs.first)).to match(%r{/\.build-[^/]+\z})
        expect(File.exist?(File.dirname(outputs.first))).to be(false)
      end

      it "accepts a directory that others can read but not write" do
        FileUtils.mkdir_p(cache)
        File.chmod(0o755, cache)

        expect(complete_in.content).to eq("{}")
      end

      it "makes the binary private to write whatever the umask, so the next call still trusts it" do
        allow(Open3).to receive(:capture2e) do |*command|
          File.write(command.last, "#!#{RbConfig.ruby}\nprint '{\"content\":\"{}\"}'\n")
          FileUtils.chmod(0o775, command.last)
          ["", status]
        end

        2.times { expect(complete_in.content).to eq("{}") }
        expect(File.stat(target).mode & 0o022).to eq(0)
        expect(Open3).to have_received(:capture2e).once
      end

      it "sweeps the leftovers of a killed build" do
        complete_in
        stale = File.join(digest_dir, ".build-killed")
        Dir.mkdir(stale)
        File.delete(target)

        complete_in

        expect(Dir.glob(File.join(digest_dir, ".build-*"))).to be_empty
      end

      it "builds in a cache_dir whose name has glob characters, and still sweeps leftovers there" do
        bracketed = File.join(dir, "cache[1]{a}")
        complete_in(bracketed)
        built = File.join(bracketed, Dir.children(bracketed).first)
        stale = File.join(built, ".build-old")
        Dir.mkdir(stale)
        File.delete(File.join(built, "helper"))

        complete_in(bracketed)

        expect(File.exist?(stale)).to be(false)
      end

      it "leaves no build directory behind when the rename fails" do
        allow(File).to receive(:rename).and_raise(Errno::EXDEV)

        expect { complete_in }.to raise_error(Squishling::ConfigurationError, /can't be built in/)
        expect(Dir.glob(File.join(cache, "*", ".build-*"))).to be_empty
      end

      it "leaves no build directory behind when swiftc fails" do
        fake_swiftc(instance_double(Process::Status, success?: false))

        expect { complete_in }.to raise_error(Squishling::ConfigurationError, /compiling the apple_fm helper failed/)
        expect(Dir.glob(File.join(cache, "*", ".build-*"))).to be_empty
      end

      it "still builds and runs from a normal private cache, and reuses it" do
        expect(complete_in.content).to eq("{}")
        expect(complete_in.content).to eq("{}")
        expect(Open3).to have_received(:capture2e).once
      end
    end

    it "raises ConfigurationError when swiftc fails, and caches nothing" do
      fake_swiftc(instance_double(Process::Status, success?: false))

      expect { described_class.new(cache_dir: cache).complete(adapter_request) }
        .to raise_error(Squishling::ConfigurationError, /compiling the apple_fm helper failed; run `swiftc/)
      expect(Dir.glob(File.join(cache, "*", "helper"))).to be_empty
    end

    it "compiles again if the cached binary was deleted while the process runs" do
      fake_swiftc
      adapter = described_class.new(cache_dir: cache)
      adapter.complete(adapter_request)
      FileUtils.rm_rf(cache)

      expect(adapter.complete(adapter_request).content).to eq("{}")
      expect(Open3).to have_received(:capture2e).twice
    end

    it "raises ConfigurationError, not a bare Errno, when the cache directory can't be written" do
      File.write(File.join(dir, "file"), "")
      blocked = File.join(dir, "file", "cache")

      expect { described_class.new(cache_dir: blocked).complete(adapter_request) }
        .to raise_error(Squishling::ConfigurationError, /can't be built in .*cache_dir/)
    end

    it "raises ConfigurationError when swiftc isn't installed" do
      allow(Open3).to receive(:capture2e).and_raise(Errno::ENOENT)

      expect { described_class.new(cache_dir: cache).complete(adapter_request) }
        .to raise_error(Squishling::ConfigurationError, /swiftc wasn't found.*xcode-select --install/)
    end

    it "raises ConfigurationError off macOS, without trying to compile" do
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      allow(Open3).to receive(:capture2e)

      expect { described_class.new(cache_dir: cache).complete(adapter_request) }
        .to raise_error(Squishling::ConfigurationError, /needs macOS 26 or later on Apple Silicon/)
      expect(Open3).not_to have_received(:capture2e)
    end

    it "caches under ~/Library/Caches/squishling/apple_fm unless told otherwise" do
      allow(Dir).to receive(:home).and_return(dir)
      stub_const("ENV", ENV.to_h.except("XDG_CACHE_HOME"))
      fake_swiftc

      described_class.new.complete(adapter_request)

      expect(Dir.glob(File.join(dir, "Library", "Caches", "squishling", "apple_fm", "*", "helper"))).not_to be_empty
    end

    it "caches under $XDG_CACHE_HOME when that is set" do
      stub_const("ENV", ENV.to_h.merge("XDG_CACHE_HOME" => File.join(dir, "xdg")))
      fake_swiftc

      described_class.new.complete(adapter_request)

      expect(Dir.glob(File.join(dir, "xdg", "squishling", "apple_fm", "*", "helper"))).not_to be_empty
    end

    it "treats an empty $XDG_CACHE_HOME as unset, as the XDG spec says" do
      allow(Dir).to receive(:home).and_return(dir)
      stub_const("ENV", ENV.to_h.merge("XDG_CACHE_HOME" => " "))
      fake_swiftc

      described_class.new.complete(adapter_request)

      expect(Dir.glob(File.join(dir, "Library", "Caches", "squishling", "apple_fm", "*", "helper"))).not_to be_empty
    end
  end
end
