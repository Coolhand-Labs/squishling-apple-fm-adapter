# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "tmpdir"

module Squishling
  module AppleFM
    # Where the compiled helper lives, and the only code that builds it. The binary sits at a predictable path
    # (<cache_dir>/<digest of the source>/helper) and is later run, so nothing is trusted unless only this user can
    # change it: both directories must be owned by the effective user and closed to group and others, and an existing
    # binary must be a regular file (not a symlink) that is owned by the user and closed the same way. What fails
    # these checks raises Helper::Unavailable and is never repaired: the directories may be somebody else's, so they
    # are not chmod-ed, and a file somebody else could have written is not run or replaced. (The directories above
    # cache_dir are not examined.) Messages are fixed text that names the path; nothing from the system or the
    # compiler is echoed.
    #
    # The build runs under a file lock (opened without following a symlink) in a fresh, private directory of its own,
    # because swiftc writes the output path itself; the finished binary is renamed into place, so nobody runs a
    # half-written file.
    class HelperCache
      def initialize(cache_dir, source)
        @cache_dir = cache_dir
        @source = source
      end

      # The path of a trusted compiled helper, built first if there is none. Raises Helper::Unavailable.
      def executable
        unless Helper.macos?
          raise Helper::Unavailable, "Apple's on-device model needs macOS 26 or later on Apple Silicon"
        end

        directory = prepare_directory
        target = File.join(directory, "helper")
        compile(directory, target) unless usable?(target)
        target
      rescue SystemCallError
        raise Helper::Unavailable, "the apple_fm helper can't be built in #{@cache_dir.inspect}; give the adapter a " \
                                   "writable cache_dir:"
      end

      # Where the binary built from the current source lives (or will live), without looking at or creating anything.
      def binary_path
        File.join(digest_directory, "helper")
      end

      private

      def digest_directory
        File.join(@cache_dir, Digest::SHA256.file(@source).hexdigest[0, 16])
      end

      # Creates what is missing (mode 0700) and checks what is there. The cache_dir is checked before anything goes
      # in it, so nothing is created inside a directory that others can write to.
      def prepare_directory
        FileUtils.mkdir_p(@cache_dir, mode: 0o700)
        verify_directory(@cache_dir, File.stat(@cache_dir)) # a symlink to a private directory is fine
        directory = digest_directory
        FileUtils.mkdir_p(directory, mode: 0o700)
        verify_directory(directory, File.lstat(directory)) # a symlink here is not
        directory
      end

      def verify_directory(path, stat)
        return if stat.directory? && only_mine?(stat)

        raise Helper::Unavailable, "the apple_fm helper cache #{path.inspect} must be a directory owned by you that " \
                                   "group and others can't write to; use a private cache_dir: or fix its owner " \
                                   "and permissions"
      end

      # True when a binary is already there and trusted and runnable. Raises when something is there that isn't
      # trustworthy: it is not replaced, because whoever made it may be able to put it back.
      def usable?(target)
        stat = File.lstat(target)
        unless stat.file? && only_mine?(stat)
          raise Helper::Unavailable, "the cached apple_fm helper #{target.inspect} must be a regular file owned by " \
                                     "you that group and others can't write to; remove it or use a private cache_dir:"
        end
        File.executable?(target)
      rescue Errno::ENOENT
        false
      end

      def only_mine?(stat)
        stat.uid == Process.euid && stat.mode.nobits?(0o022)
      end

      # Under a file lock so that concurrent processes build once.
      def compile(directory, target)
        File.open("#{target}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          next if usable?(target)

          build_in_scratch(directory, target)
        end
      rescue Errno::ELOOP
        raise Helper::Unavailable, "the apple_fm helper's lock file #{"#{target}.lock".inspect} is a symlink; remove " \
                                   "it or use a private cache_dir:"
      end

      # swiftc writes its output path itself, so that is a file in a directory that is new and ours (mktmpdir makes it
      # 0700 and fails if the name exists, whatever it is). Its mode is set here, not left to swiftc and the umask: a
      # umask of 002 would leave a group-writable binary that the next call refuses. The binary is moved out of the
      # directory, and the directory removed. Leftovers of a killed build are swept first (the lock means none is live).
      def build_in_scratch(directory, target)
        Dir.glob(".build-*", base: directory).each { |stale| FileUtils.rm_rf(File.join(directory, stale)) }
        Dir.mktmpdir(".build-", directory) do |scratch|
          output = File.join(scratch, "helper")
          swiftc(output)
          File.chmod(0o755, output)
          File.rename(output, target)
        end
      end

      def swiftc(output)
        command = ["swiftc", "-O", @source, "-o", output]
        _, status = Open3.capture2e(*command)
        return if status.success?

        raise Helper::Unavailable, "compiling the apple_fm helper failed; run `#{command.join(' ')}` to see why " \
                                   "(it needs Xcode 26 or later, or its Command Line Tools)"
      rescue Errno::ENOENT
        raise Helper::Unavailable, "swiftc wasn't found; install Xcode or run `xcode-select --install`"
      end
    end
  end
end
