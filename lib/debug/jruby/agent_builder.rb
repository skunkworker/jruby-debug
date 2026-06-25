# frozen_string_literal: true

require 'rbconfig'

# Locates or builds the native JVMTI agent (ext/debug/jvmti/debug_jvmti.c).
#
# The agent is a per-platform shared library that must be loaded at JVM startup
# (`-J-agentpath`), so exe/rdbg resolves it *before* relaunching. Resolution
# order (see #prebuilt / #ensure!):
#   1. a prebuilt binary shipped in the gem for this OS/arch
#      (`lib/debug/libdebug_jvmti-<arch>-<os>.<ext>`), produced by the release CI
#      matrix; this is the common, toolchain-free path.
#   2. a previously-cached on-demand build (`$XDG_CACHE_HOME/debug/`).
#   3. an on-demand build from the source shipped in the gem, when a C++ compiler
#      and JDK headers are available.
# All three callers (exe/rdbg, Rakefile, tests) go through here so the recipe and
# naming live in one place. Returns nil (never raises) when the agent can't be
# made available, so the caller degrades to the TracePoint tier.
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

      # OS family token for the packaged agent name. JRuby reports a bare
      # "darwin"/"linux" (no version suffix), but normalize defensively.
      def os_slug
        case RbConfig::CONFIG['host_os']
        when /darwin/  then 'darwin'
        when /linux/   then 'linux'
        when /mswin|mingw|cygwin/ then 'windows'
        else RbConfig::CONFIG['host_os'].sub(/\d+(\.\d+)*\z/, '')
        end
      end

      # CPU token for the packaged agent name. `host_cpu` mirrors the JVM's
      # `os.arch`, which is exactly the arch the agent must match (it loads into
      # the JVM), so a JRuby under Rosetta correctly resolves the x86_64 agent.
      def arch_slug
        case RbConfig::CONFIG['host_cpu']
        when /arm64|aarch64/   then 'aarch64'
        when /x86_64|amd64/    then 'x86_64'
        when /i[3-6]86|x86/    then 'x86'
        else RbConfig::CONFIG['host_cpu']
        end
      end

      # "<arch>-<os>", e.g. "aarch64-darwin" / "x86_64-linux". Build and runtime
      # both run JRuby on the same machine, so these agree by construction.
      def platform_slug
        "#{arch_slug}-#{os_slug}"
      end

      # The packaged, platform-specific agent filename shipped in the gem.
      def platform_libname
        "libdebug_jvmti-#{platform_slug}.#{ext}"
      end

      def source
        File.expand_path('../../../ext/debug/jvmti/debug_jvmti.c', __dir__)
      end

      # Ordered candidate paths for a prebuilt agent, most specific first: an
      # explicit override (RUBY_DEBUG_JVMTI_AGENT), the platform-specific binary
      # shipped next to the gem (preferred), the legacy generic name, then local
      # `tmp/` builds (rake compile_agent / tests). Existence is not checked here;
      # see #prebuilt.
      def search_paths
        libdir = File.expand_path('..', __dir__) # lib/debug
        tmpdir = File.expand_path('../../tmp', libdir)
        [ENV['RUBY_DEBUG_JVMTI_AGENT'],
         File.join(libdir, platform_libname),
         File.join(tmpdir, platform_libname),
         File.join(libdir, "libdebug_jvmti.#{ext}"),
         File.join(tmpdir, "libdebug_jvmti.#{ext}")].compact
      end

      # The first candidate from #search_paths that exists, or nil for none.
      def prebuilt
        search_paths.find { |f| File.exist?(f) }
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
