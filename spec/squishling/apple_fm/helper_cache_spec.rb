# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe Squishling::AppleFM::HelperCache do
  let(:dir) { Dir.mktmpdir("apple_fm_cache_spec") }
  let(:cache_dir) { File.join(dir, "cache") }
  let(:source) { File.join(dir, "helper.swift").tap { |path| File.write(path, "// the source\n") } }
  let(:status) { instance_double(Process::Status, success?: true) }
  let(:cache) { described_class.new(cache_dir, source) }
  let(:digest_directory) { File.join(cache_dir, Digest::SHA256.file(source).hexdigest[0, 16]) }
  let(:target) { File.join(digest_directory, "helper") }
  let(:unavailable) { Squishling::AppleFM::Helper::Unavailable }
  # What a refusal must never carry: the system's or the compiler's own words.
  let(:system_text) { /Errno|Permission denied|Operation not permitted|Not a directory|Too many levels|compiler says/ }

  before { stub_const("RUBY_PLATFORM", "arm64-darwin25") }

  after { FileUtils.chmod_R(0o700, dir) && FileUtils.remove_entry(dir) }

  # swiftc, faked: "compiles" by writing an executable at the -o path.
  def fake_swiftc(compiler_status = status, output_text: "")
    allow(Open3).to receive(:capture2e) do |*command|
      File.write(command.last, "#!/bin/sh\n")
      FileUtils.chmod(0o755, command.last)
      [output_text, compiler_status]
    end
  end

  def expect_refusal(message)
    expect_clean_refusal(unavailable, message, system_text) { cache.executable }
  end

  describe "#binary_path" do
    it "is <cache_dir>/<16 hex of the source's digest>/helper, and touches nothing on disk" do
      expect(cache.binary_path).to eq(target)
      expect(target).to match(%r{/cache/\h{16}/helper\z})
      expect(File.exist?(cache_dir)).to be(false)
    end

    it "changes when the source changes, so an old build is never reused for new source" do
      before_edit = cache.binary_path
      File.write(source, "// another source\n")

      expect(cache.binary_path).not_to eq(before_edit)
    end
  end

  describe "#executable" do
    before { fake_swiftc }

    it "builds on first use and returns the path, private to the user" do
      expect(cache.executable).to eq(target)
      expect(File.executable?(target)).to be(true)
      expect(File.stat(target).mode & 0o777).to eq(0o755)
      expect([cache_dir, digest_directory].map { |path| File.stat(path).mode & 0o777 }).to all(eq(0o700))
    end

    it "reuses a trusted binary without compiling again, even from another instance" do
      cache.executable
      described_class.new(cache_dir, source).executable

      expect(Open3).to have_received(:capture2e).once
    end

    it "compiles the given source with swiftc, as an argv array, into a directory of its own" do
      cache.executable

      expect(Open3).to have_received(:capture2e)
        .with("swiftc", "-O", source, "-o", %r{\A#{Regexp.escape(digest_directory)}/\.build-[^/]+/helper\z})
    end

    it "leaves only the binary and its lock file behind" do
      cache.executable

      expect(Dir.children(digest_directory)).to contain_exactly("helper", "helper.lock")
    end

    it "builds a binary that isn't executable yet (a previous build that was cut short) instead of running it" do
      cache.executable
      File.chmod(0o644, target)

      cache.executable

      expect(Open3).to have_received(:capture2e).twice
      expect(File.executable?(target)).to be(true)
    end

    it "doesn't build twice when another process finished the build while this one waited for the lock" do
      FileUtils.mkdir_p(digest_directory, mode: 0o700)
      allow(File).to receive(:open).and_wrap_original do |original, *args, &block|
        next original.call(*args, &block) unless args.first == "#{target}.lock"

        # The other process's build lands before our flock returns.
        File.write(target, "#!/bin/sh\n")
        FileUtils.chmod(0o755, target)
        original.call(*args, &block)
      end

      expect(cache.executable).to eq(target)
      expect(Open3).not_to have_received(:capture2e)
    end

    it "sweeps the leftovers of a killed build before building" do
      FileUtils.mkdir_p(File.join(digest_directory, ".build-killed"), mode: 0o700)

      cache.executable

      expect(Dir.glob(".build-*", base: digest_directory)).to be_empty
    end

    it "accepts a cache_dir that is a symlink to a private directory" do
      real = File.join(dir, "real")
      FileUtils.mkdir_p(real, mode: 0o700)
      File.symlink(real, cache_dir)

      expect(cache.executable).to eq(target)
      expect(File.exist?(File.join(real, File.basename(digest_directory), "helper"))).to be(true)
    end

    it "accepts directories that others can read but not write" do
      FileUtils.mkdir_p(cache_dir)
      File.chmod(0o755, cache_dir)

      expect(cache.executable).to eq(target)
    end
  end

  describe "#executable off macOS" do
    before { stub_const("RUBY_PLATFORM", "x86_64-linux") }

    it "raises Unavailable before creating anything or running a compiler" do
      allow(Open3).to receive(:capture2e)

      expect_refusal(/needs macOS 26 or later/)
      expect(File.exist?(cache_dir)).to be(false)
      expect(Open3).not_to have_received(:capture2e)
    end
  end

  describe "refusing a cache it can't trust" do
    before { fake_swiftc }

    [0o770, 0o707, 0o777, 0o720, 0o702].each do |mode|
      it "refuses a cache_dir with mode #{mode.to_s(8)}, leaves it as it was, and creates nothing in it" do
        FileUtils.mkdir_p(cache_dir)
        File.chmod(mode, cache_dir)

        expect_refusal(/#{Regexp.escape(cache_dir.inspect)} must be a directory owned by you/)
        expect(File.stat(cache_dir).mode & 0o777).to eq(mode)
        expect(Dir.children(cache_dir)).to be_empty
        expect(Open3).not_to have_received(:capture2e)
      end
    end

    it "refuses a cache_dir that is a file" do
      File.write(cache_dir, "not a directory")

      expect { cache.executable }.to raise_error(unavailable, /can't be built in|must be a directory/)
    end

    it "refuses a cache_dir owned by another user, whatever its mode" do
      FileUtils.mkdir_p(cache_dir, mode: 0o700)
      foreign = instance_double(File::Stat, directory?: true, uid: Process.euid + 1, mode: 0o040700)
      allow(File).to receive(:stat).and_call_original
      allow(File).to receive(:stat).with(cache_dir).and_return(foreign)

      expect_refusal(/#{Regexp.escape(cache_dir.inspect)} must be a directory owned by you/)
      expect(Open3).not_to have_received(:capture2e)
    end

    it "refuses a digest directory that group or others can write to, and doesn't repair it" do
      FileUtils.mkdir_p(digest_directory)
      File.chmod(0o775, digest_directory)

      expect_refusal(/#{Regexp.escape(digest_directory.inspect)} must be a directory owned by you/)
      expect(File.stat(digest_directory).mode & 0o777).to eq(0o775)
    end

    it "refuses a digest directory that is a symlink, even to a private directory" do
      elsewhere = File.join(dir, "elsewhere")
      FileUtils.mkdir_p([cache_dir, elsewhere], mode: 0o700)
      File.symlink(elsewhere, digest_directory)

      expect_refusal(/must be a directory owned by you/)
      expect(Dir.children(elsewhere)).to be_empty
    end

    it "refuses an existing helper that is a symlink and never follows it" do
      cache.executable
      planted = File.join(dir, "planted")
      File.write(planted, "#!/bin/sh\n")
      FileUtils.chmod(0o755, planted)
      File.delete(target)
      File.symlink(planted, target)

      expect_refusal(/cached apple_fm helper #{Regexp.escape(target.inspect)} must be a regular file/)
      expect(File.symlink?(target)).to be(true)
    end

    [0o775, 0o757, 0o777].each do |mode|
      it "refuses an existing helper with mode #{mode.to_s(8)} and doesn't replace it" do
        cache.executable
        File.chmod(mode, target)

        expect_refusal(/must be a regular file owned by you that group and others can't write to/)
        expect(File.stat(target).mode & 0o777).to eq(mode)
        expect(Open3).to have_received(:capture2e).once
      end
    end

    it "refuses an existing helper that is a directory" do
      FileUtils.mkdir_p(target, mode: 0o700)

      expect_refusal(/must be a regular file/)
    end

    it "refuses a lock file that is a symlink, and doesn't write through it" do
      FileUtils.mkdir_p(digest_directory, mode: 0o700)
      victim = File.join(dir, "victim")
      File.write(victim, "keep")
      File.symlink(victim, "#{target}.lock")

      expect_refusal(/lock file .* is a symlink/)
      expect(File.read(victim)).to eq("keep")
      expect(Open3).not_to have_received(:capture2e)
    end
  end

  describe "when the build fails" do
    it "raises Unavailable without echoing the compiler's output, and caches nothing" do
      fake_swiftc(instance_double(Process::Status, success?: false), output_text: "compiler says: /secret/path")

      expect_refusal(/compiling the apple_fm helper failed; run `swiftc -O .* -o .*` to see why/)
      expect(File.exist?(target)).to be(false)
      expect(Dir.glob(".build-*", base: digest_directory)).to be_empty
    end

    it "says to install the tools when swiftc isn't there" do
      allow(Open3).to receive(:capture2e).and_raise(Errno::ENOENT)

      expect_refusal(/swiftc wasn't found; install Xcode or run `xcode-select --install`/)
      expect(Dir.glob(".build-*", base: digest_directory)).to be_empty
    end

    it "turns a failure to write the cache into a message naming cache_dir:, with no system text" do
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "blocker"), "a file")
      blocked = described_class.new(File.join(dir, "blocker", "cache"), source)

      expect_clean_refusal(unavailable, /can't be built in .*give the adapter a writable cache_dir:/, system_text) do
        blocked.executable
      end
    end

    it "leaves no scratch directory when the rename fails" do
      fake_swiftc
      allow(File).to receive(:rename).and_raise(Errno::EXDEV)

      expect { cache.executable }.to raise_error(unavailable, /can't be built in/)
      expect(Dir.glob(".build-*", base: digest_directory)).to be_empty
      expect(File.exist?(target)).to be(false)
    end
  end

  describe "a umask that would leave the binary group-writable" do
    it "sets the mode itself, so the next call still trusts what this one built" do
      allow(Open3).to receive(:capture2e) do |*command|
        File.write(command.last, "#!/bin/sh\n")
        FileUtils.chmod(0o775, command.last)
        ["", status]
      end

      2.times { expect(cache.executable).to eq(target) }
      expect(File.stat(target).mode & 0o022).to eq(0)
      expect(Open3).to have_received(:capture2e).once
    end
  end
end
