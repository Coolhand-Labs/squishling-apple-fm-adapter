# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe Squishling::AppleFM::Adapter, "#available?" do
  let(:dir) { Dir.mktmpdir("apple_fm_available_spec") }
  let(:cache) { File.join(dir, "cache") }
  let(:bin) { File.join(dir, "bin") }
  let(:macos) { true }

  before do
    stub_const("RUBY_PLATFORM", macos ? "arm64-darwin25" : "x86_64-linux")
    stub_const("ENV", ENV.to_h.merge("PATH" => bin))
    FileUtils.mkdir_p(bin)
  end

  after { FileUtils.remove_entry(dir) }

  def executable(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/bin/sh\n")
    FileUtils.chmod(0o755, path)
    path
  end

  def install_swiftc = executable(File.join(bin, "swiftc"))

  def cached_binary
    digest = Digest::SHA256.file(Squishling::AppleFM::Helper::SOURCE).hexdigest[0, 16]
    executable(File.join(cache, digest, "helper"))
  end

  context "without a helper: path" do
    it "is true on macOS when swiftc is on the PATH" do
      install_swiftc

      expect(described_class.new(cache_dir: cache)).to be_available
    end

    it "is false on macOS with no swiftc and no cached binary" do
      expect(described_class.new(cache_dir: cache)).not_to be_available
    end

    it "is true on macOS with no swiftc when a binary for the current source is cached" do
      cached_binary

      expect(described_class.new(cache_dir: cache)).to be_available
    end

    it "ignores a cached binary built from other source" do
      executable(File.join(cache, "0123456789abcdef", "helper"))

      expect(described_class.new(cache_dir: cache)).not_to be_available
    end

    it "is false for a swiftc that isn't executable, or is a directory" do
      File.write(File.join(bin, "swiftc"), "")
      FileUtils.chmod(0o644, File.join(bin, "swiftc"))
      FileUtils.mkdir_p(File.join(dir, "other", "swiftc"))
      stub_const("ENV", ENV.to_h.merge("PATH" => [bin, File.join(dir, "other")].join(File::PATH_SEPARATOR)))

      expect(described_class.new(cache_dir: cache)).not_to be_available
    end

    it "finds swiftc in any PATH directory, and survives an empty or missing PATH" do
      install_swiftc
      stub_const("ENV", ENV.to_h.merge("PATH" => ["", File.join(dir, "nope"), bin].join(File::PATH_SEPARATOR)))
      expect(described_class.new(cache_dir: cache)).to be_available

      stub_const("ENV", ENV.to_h.except("PATH"))
      expect(described_class.new(cache_dir: cache)).not_to be_available
    end

    it "answers fresh each time, as the compiler comes and goes" do
      adapter = described_class.new(cache_dir: cache)
      expect(adapter).not_to be_available

      install_swiftc
      expect(adapter).to be_available

      FileUtils.rm(File.join(bin, "swiftc"))
      expect(adapter).not_to be_available
    end

    context "when not on macOS" do
      let(:macos) { false }

      it "is false, even with swiftc or a cached binary" do
        install_swiftc
        cached_binary

        expect(described_class.new(cache_dir: cache)).not_to be_available
      end
    end
  end

  context "with a helper: path" do
    it "is true when the path is an executable file, whether or not swiftc exists" do
      expect(described_class.new(helper: executable(File.join(dir, "helper")), cache_dir: cache)).to be_available
    end

    it "is false when the path is missing, not executable, or a directory, even with swiftc installed" do
      install_swiftc
      plain = File.join(dir, "plain")
      File.write(plain, "")
      FileUtils.chmod(0o644, plain)

      [File.join(dir, "missing"), plain, dir].each do |path|
        expect(described_class.new(helper: path, cache_dir: cache)).not_to be_available
      end
    end

    context "when not on macOS" do
      let(:macos) { false }

      it "is false even for an executable helper" do
        expect(described_class.new(helper: executable(File.join(dir, "helper")))).not_to be_available
      end
    end
  end

  describe "what it never does" do
    it "starts no process, writes nothing, and creates no cache directory" do
      install_swiftc
      allow(Open3).to receive(:capture2e)
      allow(Open3).to receive(:popen2)
      allow(Kernel).to receive(:system)
      allow(FileUtils).to receive(:mkdir_p)
      allow(File).to receive(:write)
      adapter = described_class.new(cache_dir: cache)

      expect(adapter).to be_available
      expect(described_class.new(helper: File.join(dir, "missing"), cache_dir: cache)).not_to be_available

      expect(Open3).not_to have_received(:capture2e)
      expect(Open3).not_to have_received(:popen2)
      expect(Kernel).not_to have_received(:system)
      expect(FileUtils).not_to have_received(:mkdir_p)
      expect(File).not_to have_received(:write)
      expect(File).not_to exist(cache)
    end

    it "doesn't raise, and is false, when it can't look at the cache or the helper source" do
      install_swiftc
      adapter = described_class.new(cache_dir: cache)
      allow(Digest::SHA256).to receive(:file).and_raise(Errno::EACCES)

      expect(adapter.available?).to be(false)
    end

    it "doesn't raise for an unreadable cache directory" do
      FileUtils.mkdir_p(cache, mode: 0o000)

      begin
        expect(described_class.new(cache_dir: cache).available?).to be(false)
      ensure
        FileUtils.chmod(0o700, cache)
      end
    end

    it "doesn't raise for a cache_dir under a file" do
      File.write(File.join(dir, "file"), "")

      expect(described_class.new(cache_dir: File.join(dir, "file", "cache")).available?).to be(false)
    end
  end

  # A Squishling candidate list (0.8 and later) skips an adapter that isn't available and uses the next one.
  describe "in a Squishling candidate list" do
    let(:candidates_supported) { Gem::Version.new(Squishling::VERSION) >= Gem::Version.new("0.8") }
    let(:fallback) do
      Class.new(Squishling::Adapter::Base) do
        def complete(_request)
          Squishling::Adapter::Response.new(content: '{"label":"fallback"}', model: "fallback")
        end
      end
    end
    let(:klass) do
      Class.new do
        include Squishling

        purpose "Label the text."
        output_schema { string :label }

        def call(text:) = raise(NotImplementedError)
      end
    end

    before do
      skip "candidate lists need Squishling 0.8 or later" unless candidates_supported

      Squishling.register_adapter(:available_spec_fallback, fallback)
    end

    after do
      Squishling.reset_adapters!
      Squishling::AppleFM.register
    end

    def label_through(*candidates)
      Squishling.configure do |config|
        config.adapter = candidates
        config.default_escalation = [{ model: "apple", attempts: 1 }]
      end
      klass.new.call(text: "hi").label
    end

    it "skips :apple_fm when its helper can't run, and uses the next candidate" do
      expect(label_through({ type: :apple_fm, helper: File.join(dir, "missing") }, :available_spec_fallback))
        .to eq("fallback")
    end

    it "skips :apple_fm off macOS" do
      stub_const("RUBY_PLATFORM", "x86_64-linux")
      helper = executable(File.join(dir, "helper"))

      expect(label_through({ type: :apple_fm, helper: }, :available_spec_fallback)).to eq("fallback")
    end

    it "uses :apple_fm when it is available" do
      helper = executable(File.join(dir, "helper"))
      File.write(helper, "#!#{RbConfig.ruby}\n$stdin.read\nprint '{\"content\":\"{\\\"label\\\":\\\"apple\\\"}\"}'\n")

      expect(label_through({ type: :apple_fm, helper: }, :available_spec_fallback)).to eq("apple")
    end
  end
end
