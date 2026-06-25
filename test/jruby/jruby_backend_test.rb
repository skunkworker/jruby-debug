# frozen_string_literal: true

require 'test/unit'
require 'rbconfig'
require 'tempfile'
require 'tmpdir'
require 'timeout'

# Tests for the JRuby native backend of debug.rb.
#
# These only run on JRuby; on other engines the whole suite is skipped so it is
# safe to include in the default test run. Run directly with:
#
#   jruby -Itest -Ilib test/jruby/jruby_backend_test.rb
#
module DEBUGGER__
  JRUBY = (RUBY_ENGINE == 'jruby')

  # ---- Unit tests: the native backend surface --------------------------------
  class JRubyBackendTest < Test::Unit::TestCase
    def setup
      omit 'JRuby-only tests' unless JRUBY
      require 'debug/session'
    end

    # -- smoke: the gem and backend load -------------------------------------

    def test_session_loads
      assert defined?(DEBUGGER__::SESSION_NAME) || defined?(DEBUGGER__::Session),
             'debug/session should load on JRuby'
    end

    def test_backend_selected
      assert_include [:java, :ruby], DEBUGGER__::JRUBY_NATIVE_BACKEND
    end

    def test_so_version_matches_version
      assert_equal DEBUGGER__::VERSION, DEBUGGER__::SO_VERSION
    end

    def test_frame_depth_is_positive_integer
      d = DEBUGGER__.frame_depth
      assert_kind_of Integer, d
      assert_operator d, :>, 0
    end

    def test_capture_frames_returns_frame_infos
      frames = sample_capture
      assert_kind_of Array, frames
      assert_operator frames.length, :>=, 1
      assert_kind_of DEBUGGER__::FrameInfo, frames.first
    end

    def test_capture_frames_have_locations
      frames = sample_capture
      loc = frames.first.location
      assert_respond_to loc, :path
      assert_respond_to loc, :lineno
      assert_kind_of Integer, loc.lineno
    end

    def test_capture_frames_skips_path_prefix
      # Skipping this very file's directory must drop the frame created here.
      here = __dir__
      frames = DEBUGGER__.capture_frames(here)
      assert(frames.none? { |f| (f.location.absolute_path || f.location.path).to_s.start_with?(here) },
             'frames under the skip prefix should be filtered out')
    end

    # -- engine capability flags ---------------------------------------------

    def test_rubyvm_instruction_sequence_absent
      refute defined?(RubyVM::InstructionSequence),
             'JRuby should not define RubyVM::InstructionSequence'
    end

    def test_have_iseq_is_false
      refute DEBUGGER__::HAVE_ISEQ, 'HAVE_ISEQ must be false without RubyVM::InstructionSequence'
    end

    def test_support_tracepoint_event_line
      assert DEBUGGER__.support_tracepoint_event?(:line)
    end

    # -- negative: unsupported features fail predictably ---------------------

    def test_script_compiled_event_unsupported
      refute DEBUGGER__.support_tracepoint_event?(:script_compiled),
             'JRuby TracePoint should not support :script_compiled'
    end

    def test_each_iseq_raises_not_implemented
      assert_raise(NotImplementedError) { ObjectSpace.each_iseq { } }
    end

    def test_count_iseq_raises_not_implemented
      assert_raise(NotImplementedError) { ObjectSpace.count_iseq }
    end

    private

    def sample_capture
      # Wrap so there is a definite caller frame to capture.
      DEBUGGER__.capture_frames(File.expand_path('does-not-exist'))
    end
  end

  # ---- Unit tests: line-breakpoint fallback wiring ---------------------------
  class JRubyLineBreakpointTest < Test::Unit::TestCase
    def setup
      omit 'JRuby-only tests' unless JRUBY
      require 'debug/session'
    end

    def test_nearest_line_window_defined
      assert_kind_of Integer, DEBUGGER__::LineBreakpoint::NEAREST_LINE_WINDOW
      assert_operator DEBUGGER__::LineBreakpoint::NEAREST_LINE_WINDOW, :>, 0
    end

    def test_global_line_hit_exact_and_window
      bp = build_bp(line: 10, oneshot: false)
      assert bp.global_line_hit?(10), 'exact line should hit'
      refute bp.global_line_hit?(11), 'non-oneshot must require exact line'

      one = build_bp(line: 10, oneshot: true)
      assert one.global_line_hit?(10), 'oneshot exact line should hit'
      assert one.global_line_hit?(11), 'oneshot should hit within the nearest-line window'
      refute one.global_line_hit?(10 + DEBUGGER__::LineBreakpoint::NEAREST_LINE_WINDOW + 1),
             'oneshot must not hit beyond the window'
    end

    private

    # Build a LineBreakpoint without going through SESSION/activation.
    def build_bp(line:, oneshot:)
      bp = DEBUGGER__::LineBreakpoint.allocate
      bp.instance_variable_set(:@line, line)
      bp.instance_variable_set(:@oneshot, oneshot)
      bp
    end
  end

  # ---- Integration: drive a real debug session in a subprocess ---------------
  class JRubyConsoleSmokeTest < Test::Unit::TestCase
    def setup
      omit 'JRuby-only tests' unless JRUBY
    end

    LIB = File.expand_path('../../lib', __dir__)

    # binding.break must stop and expose the current frame's local variables.
    def test_binding_break_inspects_current_frame
      out = run_debuggee(<<~RUBY, %w[p\ amount p\ rate c])
        require 'debug/session'
        DEBUGGER__::start no_sigint_hook: true, nonstop: true
        def charge(amount, rate)
          total = amount * rate
          binding.break
          total
        end
        charge(100, 3)
      RUBY

      assert_match(/=>\s*100\b/, out, "p amount should print the argument value\n#{out}")
      assert_match(/=>\s*3\b/, out, "p rate should print the argument value\n#{out}")
    end

    # Stepping must keep working and preserve local inspection.
    def test_step_and_inspect
      out = run_debuggee(<<~RUBY, %w[s p\ total c])
        require 'debug/session'
        DEBUGGER__::start no_sigint_hook: true, nonstop: true
        def calc(a)
          total = a + 1
          binding.break
          total * 2
        end
        calc(41)
      RUBY

      assert_match(/=>\s*42\b/, out, "stepped frame should still see local `total`\n#{out}")
    end

    # `eval`/`p` of arbitrary expressions must work at the stop point.
    def test_eval_expression
      out = run_debuggee(<<~RUBY, %w[p\ 6\ *\ 7 c])
        require 'debug/session'
        DEBUGGER__::start no_sigint_hook: true, nonstop: true
        x = 1
        binding.break
        x
      RUBY

      assert_match(/=>\s*42\b/, out, "expression eval should work\n#{out}")
    end

    # backtrace must list the user frames in order.
    def test_backtrace_lists_frames
      out = run_debuggee(<<~RUBY, %w[bt c])
        require 'debug/session'
        DEBUGGER__::start no_sigint_hook: true, nonstop: true
        def inner; binding.break; end
        def outer; inner; end
        outer
      RUBY

      assert_match(/#0/, out, "backtrace should number frames\n#{out}")
      assert_match(/inner/, out, "backtrace should mention the inner frame\n#{out}")
    end

    private

    # Run a debuggee script under `jruby --debug`, feeding debugger commands on
    # stdin, and return the combined output. Uses pipes (no PTY) which the
    # console supports headless.
    def run_debuggee(script, commands, timeout: 30)
      Tempfile.create(['debuggee', '.rb']) do |f|
        f.write(script)
        f.flush

        env = { 'RUBY_DEBUG_NO_COLOR' => 'true', 'NO_COLOR' => '1' }
        cmd = [RbConfig.ruby, '--debug', '-I', LIB, f.path]

        out = +''
        IO.popen([env, *cmd, { err: [:child, :out] }], 'r+') do |io|
          commands.each { |c| io.puts(c) }
          io.close_write
          begin
            Timeout.timeout(timeout) { out << io.read }
          rescue Timeout::Error
            Process.kill('KILL', io.pid) rescue nil
          end
        end
        out
      end
    end
  end

  # ---- Unit tests: prebuilt agent packaging/resolution (#4) -------------------
  # Pure logic -- no agent build, no JDK needed -- so these run anywhere on JRuby.
  class JRubyAgentBuilderTest < Test::Unit::TestCase
    def setup
      omit 'JRuby-only tests' unless JRUBY
      require 'debug/jruby/agent_builder'
      @b = DEBUGGER__::JVMTI::AgentBuilder
    end

    def test_ext_matches_os
      assert_equal(@b.darwin? ? 'dylib' : 'so', @b.ext)
    end

    def test_platform_slug_shape
      assert_match(/\A[\w.]+-[\w.]+\z/, @b.platform_slug,
                   "platform_slug should be <arch>-<os>: #{@b.platform_slug}")
      assert_equal "libdebug_jvmti-#{@b.platform_slug}.#{@b.ext}", @b.platform_libname
    end

    def test_arch_and_os_slugs_normalized
      assert_includes %w[aarch64 x86_64 x86], @b.arch_slug if RbConfig::CONFIG['host_cpu'] =~ /arm64|aarch64|x86_64|amd64|x86|i[3-6]86/
      assert_includes %w[darwin linux windows], @b.os_slug if RbConfig::CONFIG['host_os'] =~ /darwin|linux|mswin|mingw|cygwin/
    end

    # The platform-specific binary shipped next to the gem (lib/debug) is
    # preferred over a tmp/ build and over the legacy generic name.
    def test_search_paths_ordering
      with_env('RUBY_DEBUG_JVMTI_AGENT', nil) do
        paths = @b.search_paths
        plat_lib = paths.index { |p| p.end_with?("lib/debug/#{@b.platform_libname}") }
        plat_tmp = paths.index { |p| p.end_with?("tmp/#{@b.platform_libname}") }
        gen_lib  = paths.index { |p| p.end_with?("lib/debug/libdebug_jvmti.#{@b.ext}") }
        assert plat_lib, "shipped platform binary should be a candidate: #{paths.inspect}"
        assert plat_lib < plat_tmp, "lib/debug platform binary should outrank tmp/: #{paths.inspect}"
        assert plat_lib < gen_lib,  "platform-specific should outrank the generic name: #{paths.inspect}"
      end
    end

    # An explicit RUBY_DEBUG_JVMTI_AGENT override is the highest-precedence
    # candidate and is the one #prebuilt returns when it exists.
    def test_env_override_takes_precedence
      Dir.mktmpdir('agent_env') do |dir|
        f = File.join(dir, 'custom_agent.so')
        File.write(f, '')
        with_env('RUBY_DEBUG_JVMTI_AGENT', f) do
          assert_equal f, @b.search_paths.first
          assert_equal f, @b.prebuilt
        end
      end
    end

    private

    def with_env(key, val)
      old = ENV[key]
      val.nil? ? ENV.delete(key) : ENV[key] = val
      yield
    ensure
      old.nil? ? ENV.delete(key) : ENV[key] = old
    end
  end
end
