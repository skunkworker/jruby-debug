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

  # --- JVMTI control tier --------------------------------------------------
  # The native JVMTI agent calls the __jvmti_* entry points below ON the user
  # thread at a stop, streaming the Ruby stack (a begin, then (frame, *locals),
  # then an end). DEBUGGER__::JVMTI assembles them and runs the stop handler.
  # JRUBY_JVMTI_TIER is true when the agent is loaded; otherwise the debugger
  # uses the global :line TracePoint tier. The agent -> Ruby surface is kept on
  # DEBUGGER__ (where the agent's AgentBridge looks it up) and just delegates.
  if RUBY_ENGINE == 'jruby'
    require_relative 'jvmti'

    JRUBY_JVMTI_TIER = JVMTI.available?
    JVMTI.configure! if JRUBY_JVMTI_TIER

    def self.__jvmti_stack_begin(file, line, bp_id); JVMTI.stack_begin(file, line, bp_id); end
    def self.__jvmti_frame(depth, file, line, method); JVMTI.frame(depth, file, line, method); end
    def self.__jvmti_frame_local(depth, name, value); JVMTI.frame_local(depth, name, value); end
    def self.__jvmti_stack_end; JVMTI.stack_end; end
  else
    JRUBY_JVMTI_TIER = false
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
