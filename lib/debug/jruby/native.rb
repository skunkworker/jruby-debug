# frozen_string_literal: true

# JRuby native backend for debug.rb.
#
# CRuby loads `debug/debug.so` (a C extension) for the few methods that need VM
# internals: DEBUGGER__.capture_frames, .frame_depth and the SO_VERSION constant.
# JRuby cannot load MRI C extensions, so this file provides the same surface:
#
#   * Pure-Ruby implementations of capture_frames / frame_depth that report frame
#     *locations* (Thread::Backtrace::Location). They carry no per-frame bindings;
#     instead the debugger attaches the stopped frame's binding from the
#     triggering TracePoint / from binding.break (see ThreadClient#suspend), so
#     local-variable inspection and `eval` work at the stop point and while
#     stepping. Outer frames remain navigable (backtrace/source).
#
#   * An optional compiled Java extension (debug/debug.jar, class
#     org.ruby.debug.DebugService). When present it is loaded and may override
#     frame_depth (and defines a native SO_VERSION), demonstrating the Java/JAR
#     path. JRUBY_NATIVE_BACKEND records which tier is active (:java or :ruby).
#
# DEBUGGER__::FrameInfo is already defined (frame_info.rb) before this require.

require_relative '../version'

module DEBUGGER__
  # --- Pure-Ruby implementations (always defined) -------------------------

  # Mirror of the C extension's DEBUGGER__.capture_frames, locations only.
  # `skip_path_prefix` (always the debugger's own lib/debug dir) drops the
  # debugger's internal frames from the captured stack.
  def self.capture_frames skip_path_prefix
    skip = skip_path_prefix && File.expand_path(skip_path_prefix)
    locs = caller_locations(1)
    total = locs.length
    result = []

    locs.each_with_index do |loc, i|
      path = loc.absolute_path || loc.path
      next if skip && path && path.start_with?(skip)

      result << FrameInfo.new(
        loc,         # location
        nil,         # self    (no per-frame self in pure Ruby)
        nil,         # binding (injected for the top frame by ThreadClient#suspend)
        nil,         # iseq    (JRuby has none)
        nil,         # class
        total - i,   # frame_depth (monotonic: deeper => larger)
        nil, nil,    # has_return_value, return_value
        nil, nil,    # has_raised_exception, raised_exception
        nil,         # show_line
        nil, nil,    # _local_variables, _callee
        nil          # dupped_binding
      )
    end

    result
  end

  def self.frame_depth
    caller_locations(1).length
  end

  # --- Optional Java extension --------------------------------------------

  module JRubySupport
    module_function

    # Load and activate the compiled Java extension, if built. Returns true on
    # success. It may redefine frame_depth and defines a native SO_VERSION.
    def load_java_extension
      require 'jruby'
      require_relative '../debug.jar'
      org.ruby.debug.DebugService.new.basicLoad(JRuby.runtime)
      true
    rescue LoadError, NameError, StandardError => e
      warn "DEBUGGER__: Java extension unavailable (#{e.class}: #{e.message})." if $DEBUG
      false
    end
  end

  JRUBY_NATIVE_BACKEND = JRubySupport.load_java_extension ? :java : :ruby

  # --- JVMTI agent entry points -------------------------------------------
  # The native JVMTI agent (org.ruby.debug.jvmti.AgentBridge) calls these ON the
  # user thread at a breakpoint stop, streaming the Ruby-level stack: a begin, a
  # sequence of (frame, its locals) read directly from JVM slots via JVMTI, then
  # an end. We assemble them into a Ruby backtrace with per-frame locals — the
  # data CRuby's debugger shows, obtained on JRuby without deadlock and without
  # --debug. M5 will route the assembled stack into the real suspend/console flow.
  if RUBY_ENGINE == 'jruby'
    JVMTI_FRAMES = []  # accumulated during a stop: [{depth:, file:, line:, method:, locals:{}}]

    def self.__jvmti_stack_begin(file, line)
      JVMTI_FRAMES.clear
      @jvmti_stop = { file: file.to_s, line: line.to_i }
    end

    def self.__jvmti_frame(depth, file, line, method)
      JVMTI_FRAMES << { depth: depth.to_i, file: file.to_s, line: line.to_i,
                        method: method.to_s, locals: {} }
    end

    # value is the live IRubyObject read from the frame's JVM slot.
    def self.__jvmti_frame_local(depth, name, value)
      fr = JVMTI_FRAMES.find { |f| f[:depth] == depth.to_i }
      fr[:locals][name.to_s] = value if fr
    end

    # JRuby compiles each Ruby method into several JVM methods (a primary one, a
    # `**` keyword-args wrapper, a def-line stub) plus script/run bootstraps.
    # Turn the raw JVMTI frames into a clean Ruby backtrace: keep one frame per
    # logical Ruby frame (the one carrying locals / the real line), drop wrappers
    # and bootstraps, and extract the Ruby method name.
    def self.__jvmti_clean_frames
      here = File.expand_path('../..', __dir__) # .../lib  (debugger's own code)
      JVMTI_FRAMES.reject { |f|
        m = f[:method]
        f[:file].start_with?(here) ||
          m.include?('**') || m.include?('{}') || m == 'run' ||
          m.include?('script') || f[:line] <= 0
      }.map { |f|
        f.merge(name: jvmti_ruby_method_name(f[:method]))
      }
    end

    # JRuby's synthetic JVM method name looks like "<emoji> def NAME #N" with a
    # non-ASCII separator, so extract the ASCII identifier right after "def".
    def self.jvmti_ruby_method_name(jvm_method)
      words = jvm_method.to_s.scan(/[A-Za-z_]\w*/)
      i = words.index('def')
      (i && words[i + 1]) || '<main>'
    end

    def self.__jvmti_stack_end
      frames = __jvmti_clean_frames
      # Spike demonstration of full-stack capture with per-frame locals. M5 routes
      # `frames` into the real suspend/console flow; until then only print under
      # $DEBUG so it doesn't spam stderr.
      if $DEBUG
        $stderr.puts "[jvmti] stack @ #{@jvmti_stop[:file]}:#{@jvmti_stop[:line]} (#{frames.size} ruby frames)"
        frames.each_with_index do |f, i|
          locs = f[:locals].reject { |k, _| k == 'self' }
                           .map { |k, v| "#{k}=#{v.inspect}" }.join(', ')
          $stderr.puts "  ##{i} #{f[:name]} at #{f[:file]}:#{f[:line]}  {#{locs}}"
        end
      end
      frames
    rescue Exception => e # rubocop:disable Lint/RescueException
      $stderr.puts "[jvmti] __jvmti_stack_end error: #{e.class}: #{e.message}"
    end
  end

  SO_VERSION = VERSION unless defined?(SO_VERSION)

  # ObjectSpace.each_iseq / count_iseq have no JRuby equivalent (no CRuby iseq).
  # The breakpoint code avoids these on JRuby; these guarded shims are a safety
  # net so any stray caller fails loudly rather than with NoMethodError.
  unless ObjectSpace.respond_to?(:each_iseq)
    def ObjectSpace.each_iseq(*)
      raise NotImplementedError, "ObjectSpace.each_iseq is not available on #{RUBY_ENGINE}"
    end

    def ObjectSpace.count_iseq
      raise NotImplementedError, "ObjectSpace.count_iseq is not available on #{RUBY_ENGINE}"
    end
  end
end
