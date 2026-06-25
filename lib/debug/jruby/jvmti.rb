# frozen_string_literal: true

# JRuby JVMTI control tier for debug.rb (M5).
#
# When the native JVMTI agent (ext/debug/jvmti/debug_jvmti.c) is loaded into the
# JVM (via `-agentpath`, injected by exe/rdbg on JRuby), this module is the Ruby
# side of the control channel. It lets the debugger:
#
#   * add/remove *targeted* breakpoints at a Ruby file:line (cheap, precise --
#     no process-global `:line` TracePoint, no `jruby --debug`), and
#   * single-step (into/over/out) at Ruby-line granularity,
#
# all driven from Ruby through org.ruby.debug.jvmti.Agent (Ruby -> agent), while
# the agent streams the stopped stack back through org.ruby.debug.jvmti.AgentBridge
# -> DEBUGGER__.__jvmti_* (agent -> Ruby). The stop handler runs ON the stopped
# user thread, so there is no cross-thread inspection and no self-debug deadlock.
#
# This module is the foundation the interactive console wiring (M6) builds on. It
# is self-contained and degrades to a no-op when the agent is absent (plain JRuby
# or CRuby), so requiring it is always safe; `available?` gates activation.

module DEBUGGER__
  module JVMTI
    # Step modes (mirror org.ruby.debug.jvmti.Agent / the native agent).
    STEP_INTO = 0
    STEP_OVER = 1
    STEP_OUT  = 2

    class << self
      # The org.ruby.debug.jvmti.Agent Java class, or nil if the JAR/agent are
      # unavailable. Memoized; nil is a valid "not available" answer.
      def agent
        return @agent if defined?(@agent)
        @agent =
          begin
            org.ruby.debug.jvmti.Agent
          rescue StandardError, NameError
            nil
          end
      end

      # True when the native agent is loaded and its control channel is live.
      def available?
        a = agent
        !!a && a.isAvailable
      rescue StandardError
        false
      end

      # One-time setup: tell the agent which path prefix is debugger-internal so
      # `step` never stops inside the debugger's own Ruby (the upcall path).
      def configure!
        return false unless available?
        agent.setSkipPrefix(File.expand_path('../..', __dir__)) # .../lib/debug -> .../lib
        true
      end

      # Register a breakpoint at path:line. Returns an opaque id (> 0) or nil.
      # The agent binds it immediately if the file's class is already loaded,
      # otherwise on ClassPrepare (pending) -- the breakpoint still fires.
      def add_breakpoint(path, line)
        return nil unless available?
        id = agent.addBreakpoint(File.expand_path(path), Integer(line))
        id && id > 0 ? id : nil
      end

      # Remove a previously added breakpoint. Returns true if it existed.
      def remove_breakpoint(id)
        return false unless available? && id
        agent.removeBreakpoint(Integer(id))
      end

      # Whether breakpoint `id` is bound to JVM bytecode (vs. pending because its
      # class isn't loaded yet, or unbindable because the code is interpreted).
      def bound?(id)
        return false unless available? && id
        agent.breakpointBound(Integer(id))
      end

      def clear_breakpoints
        agent.clearAll if available?
      end

      # Begin single-stepping the current (stopped) thread. mode is :in/:over/:out
      # or a STEP_* constant.
      def step(mode = :in)
        return unless available?
        agent.step(step_mode(mode))
      end

      # Stop single-stepping (used on `continue`).
      def continue
        agent.stopStepping if available?
      end

      # Java-awareness: live instance count of a JVM class by dotted name (e.g.
      # "org.jruby.RubyString"), read straight from the heap. JRuby disables
      # ObjectSpace by default, so this is the only way the debugger can answer
      # "how many of these are alive". Returns an Integer, or nil if the agent
      # isn't available or no class with that name is loaded.
      def count_instances(class_name)
        return nil unless available?
        n = agent.countInstances(class_name.to_s)
        n && n >= 0 ? n : nil
      end

      # Java-awareness: a live-heap class histogram. Returns up to `top` entries
      # as [class_name, count, bytes], most instances first, or nil if the agent
      # isn't available. Like count_instances, this is an ObjectSpace-style query
      # JRuby otherwise can't answer.
      def heap_histogram(top = 25)
        return nil unless available?
        raw = agent.heapHistogram(Integer(top))
        return nil unless raw
        raw.each_line.map do |line|
          count, bytes, sig = line.chomp.split("\t", 3)
          next unless sig
          [pretty_class_name(sig), count.to_i, bytes.to_i]
        end.compact
      end

      # "Lorg/jruby/RubyString;" -> "org.jruby.RubyString"; "[I" -> "int[]" etc.
      def pretty_class_name(sig)
        depth = 0
        depth += 1 while sig[depth] == '['
        base = sig[depth..]
        name =
          case base[0]
          when 'L' then base[1..-2].tr('/', '.')
          when 'Z' then 'boolean'
          when 'B' then 'byte'
          when 'C' then 'char'
          when 'S' then 'short'
          when 'I' then 'int'
          when 'J' then 'long'
          when 'F' then 'float'
          when 'D' then 'double'
          else base
          end
        name + ('[]' * depth)
      end

      # Register the block invoked at every stop with a Stop (see below). The
      # block runs on the stopped user thread; calling step/continue from it
      # controls what happens when it returns.
      def on_stop(&block)
        @on_stop = block
      end

      def handler
        @on_stop
      end

      # --- agent -> Ruby upcalls (called by AgentBridge) --------------------
      # The agent streams a stop as: begin, (frame, *locals)..., end.

      def stack_begin(file, line, bp_id = -1)
        @raw_frames = []
        @stop_at = [file.to_s, line.to_i, bp_id.to_i]
      end

      # The gem registers the LineBreakpoint behind each agent id so the stop
      # handler can apply its condition/oneshot/commands.
      def register_breakpoint(id, bp)
        (@bp_registry ||= {})[Integer(id)] = bp if id
      end

      def unregister_breakpoint(id)
        @bp_registry&.delete(Integer(id)) if id
      end

      def breakpoint_for(id)
        id && id > 0 ? @bp_registry&.[](id) : nil
      end

      def frame(depth, file, line, method)
        @raw_frames << { depth: depth.to_i, file: file.to_s, line: line.to_i,
                         method: method.to_s, locals: {} }
      end

      def frame_local(depth, name, value)
        fr = @raw_frames.find { |f| f[:depth] == depth.to_i }
        fr[:locals][name.to_s] = value if fr
      end

      def stack_end
        stop = Stop.new(@stop_at[0], @stop_at[1], clean_frames(@raw_frames), @stop_at[2])
        @on_stop ? @on_stop.call(stop) : continue
      rescue Exception => e # rubocop:disable Lint/RescueException
        # A stop handler must never throw back into the JVMTI callback.
        $stderr.puts "DEBUGGER__::JVMTI stop handler error: #{e.class}: #{e.message}"
        continue
      end

      # Build DEBUGGER__::FrameInfo objects from a Stop so the existing console
      # (bt / frame / list / p / info locals) renders the JVMTI stop -- including
      # OUTER-frame locals. iseq is nil (JRuby), so FrameInfo derives name/type
      # from the location label and locals from _local_variables / binding.
      def frame_infos(stop)
        n = stop.frames.size
        stop.frames.each_with_index.map do |fr, i|
          loc = Location.new(fr.path, fr.line, fr.name)
          lvars = fr.locals.reject { |k, _| k == 'self' }.transform_keys(&:to_sym)
          FrameInfo.new(loc,            # location
                        fr.locals['self'], # self (receiver, if captured)
                        fr.binding,     # binding (synthetic; read-eval)
                        nil,            # iseq (none on JRuby)
                        nil,            # class
                        n - i,          # frame_depth (deeper => larger)
                        nil, nil,       # has_return_value, return_value
                        nil, nil,       # has_raised_exception, raised_exception
                        nil,            # show_line
                        lvars,          # _local_variables (from JVMTI slots)
                        fr.name,        # _callee
                        nil)            # dupped_binding
        end
      end

      # Turn raw JVMTI frames into clean Ruby frames: drop the debugger's own
      # frames, JRuby's synthetic wrappers (`**` kwargs, script bootstraps) and
      # frames with no line info; extract the Ruby method name.
      def clean_frames(raw)
        lib = File.expand_path('../..', __dir__) # .../lib
        raw.reject { |f|
          m = f[:method]
          f[:file].start_with?(lib) || m.include?('**') || m.include?('{}') ||
            m == 'run' || m.include?('script') || f[:line] <= 0
        }.map { |f| Frame.new(f[:file], f[:line], ruby_method_name(f[:method]), f[:locals]) }
      end

      # JRuby's synthetic JVM method name looks like "<sep> def NAME #N" with a
      # possibly non-ASCII separator; take the ASCII identifier after "def".
      def ruby_method_name(jvm_method)
        words = jvm_method.to_s.scan(/[A-Za-z_]\w*/)
        i = words.index('def')
        (i && words[i + 1]) || '<main>'
      end

      private

      def step_mode(mode)
        case mode
        when :in, STEP_INTO   then STEP_INTO
        when :over, STEP_OVER then STEP_OVER
        when :out, STEP_OUT   then STEP_OUT
        else Integer(mode)
        end
      end
    end

    # One Ruby frame at a stop. `locals` maps name => live value. `binding`
    # lazily builds a Binding pre-populated with the locals so `eval`/`p <local>`
    # work for *reading* at the stop point (writes don't propagate to the real
    # frame -- a documented JVMTI-tier limitation; see JRUBY.md).
    Frame = Struct.new(:path, :line, :name, :locals) do
      def binding
        @binding ||= begin
          b = TOPLEVEL_BINDING.dup
          locals.each do |k, v|
            next if k == 'self'
            begin
              b.local_variable_set(k.to_sym, v)
            rescue NameError, ArgumentError
              # skip names that aren't valid local identifiers
            end
          end
          b
        end
      end

      def to_s
        "#{name} at #{path}:#{line}"
      end
    end

    # A whole stop: the triggering file/line, the cleaned Ruby frames (innermost
    # first), and the breakpoint id that fired (>0) or -1 for a step stop.
    Stop = Struct.new(:path, :line, :frames, :bp_id) do
      def location
        "#{path}:#{line}"
      end
    end

    # Duck-types the slice of Thread::Backtrace::Location that FrameInfo reads
    # (path/absolute_path/lineno/label/base_label) so JVMTI frames render in the
    # existing console without a real backtrace location.
    Location = Struct.new(:path, :lineno, :label) do
      def absolute_path; path; end
      def base_label; label; end
      def to_s; "#{path}:#{lineno}:in '#{label}'"; end
    end
  end
end
