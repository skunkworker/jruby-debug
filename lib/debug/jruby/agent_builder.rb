# frozen_string_literal: true

require 'rbconfig'

# Locates or builds the native JVMTI agent (ext/debug/jvmti/debug_jvmti.c).
#
# The agent is a per-platform shared library that must be loaded at JVM startup
# (`-J-agentpath`), so exe/rdbg resolves it *before* relaunching. Rather than
# ship per-OS/arch binaries, we build it on demand from the source that ships in
# the gem, when a C++ compiler and JDK headers are available, caching the result.
# All three callers (exe/rdbg, Rakefile, tests) go through here so the build
# recipe lives in one place. Returns nil (never raises) when it can't build, so
# the caller degrades to the TracePoint tier.
module DEBUGGER__
  module JVMTI
    module AgentBuilder
      module_function

      def darwin?
        RbConfig::CONFIG['host_os'] =~ /darwin/
      end

      def ext
        darwin? ? 'dylib' : 'so'
      end

      def source
        File.expand_path('../../../ext/debug/jvmti/debug_jvmti.c', __dir__)
      end

      # A prebuilt agent shipped/placed next to the gem, in tmp/, or pointed to by
      # RUBY_DEBUG_JVMTI_AGENT. nil if none.
      def prebuilt
        libdir = File.expand_path('..', __dir__) # lib/debug
        [ENV['RUBY_DEBUG_JVMTI_AGENT'],
         File.join(libdir, "libdebug_jvmti.#{ext}"),
         File.expand_path("../../tmp/libdebug_jvmti.#{ext}", libdir)].compact
          .find { |f| File.exist?(f) }
      end

      # A JDK home that actually has jvmti.h ($JAVA_HOME, then the running JVM).
      def java_home
        candidates = [ENV['JAVA_HOME']]
        candidates << Java::JavaLang::System.getProperty('java.home') if defined?(Java)
        candidates.compact.find { |h| File.exist?(File.join(h, 'include', 'jvmti.h')) }
      end

      def default_dest
        cache = ENV['XDG_CACHE_HOME'] || File.join(Dir.home, '.cache')
        File.join(cache, 'debug', "libdebug_jvmti.#{ext}")
      end

      # Compile the agent to `dest`. Returns dest on success, nil otherwise.
      def build(dest = default_dest)
        jh = java_home
        return nil unless jh && File.exist?(source)
        inc = File.join(jh, 'include')
        require 'fileutils'
        FileUtils.mkdir_p(File.dirname(dest))
        cc = ENV['CC'] || 'cc'
        ok = system(cc, '-x', 'c++', '-std=c++11', '-shared', '-fPIC',
                    "-I#{inc}", "-I#{File.join(inc, darwin? ? 'darwin' : 'linux')}",
                    '-o', dest, source, out: File::NULL, err: File::NULL)
        ok && File.exist?(dest) ? dest : nil
      end

      # The agent path to use: a prebuilt one, a previously-cached build, or a
      # fresh build. nil if the agent can't be made available.
      def ensure!
        prebuilt || (File.exist?(default_dest) ? default_dest : build)
      end
    end
  end
end
