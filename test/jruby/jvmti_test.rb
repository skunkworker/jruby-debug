# frozen_string_literal: true

require 'test/unit'
require 'rbconfig'
require 'tempfile'
require 'timeout'
require 'fileutils'

# Tests for the JRuby JVMTI control tier (M5): the Ruby <-> native-agent control
# channel (DEBUGGER__::JVMTI + org.ruby.debug.jvmti.Agent + debug_jvmti.c).
#
# These only run on JRuby AND only when the native agent can be built (a C/C++
# compiler plus the JDK's jvmti.h are available); otherwise every test is
# omitted, so the file is safe in the default run. Each test drives a real
# subprocess:
#
#   jruby -J-agentpath:<agent> -Xjit.threshold=0 -r<preload> <app>
#
# where <preload> requires the gem, registers a DEBUGGER__::JVMTI.on_stop handler
# that prints structured `OUT:` lines, and the test asserts on them.
#
#   jruby -Itest -Ilib test/jruby/jvmti_test.rb
module DEBUGGER__
  module JVMTITestSupport
    REPO   = File.expand_path('../..', __dir__)
    LIB    = File.join(REPO, 'lib')
    AGENT_SRC = File.join(REPO, 'ext', 'debug', 'jvmti', 'debug_jvmti.c')
    JAR    = File.join(LIB, 'debug', 'debug.jar')

    module_function

    def jruby?
      RUBY_ENGINE == 'jruby'
    end

    # Build the agent once into tmp/, reuse it. Returns the dylib/so path, or nil
    # if it cannot be built (no compiler / no headers) -> tests omit. Uses the
    # shared AgentBuilder so the build recipe isn't duplicated here.
    def agent_lib
      return @agent_lib if defined?(@agent_lib)
      @agent_lib =
        if jruby?
          require_relative '../../lib/debug/jruby/agent_builder'
          DEBUGGER__::JVMTI::AgentBuilder.build(File.join(REPO, 'tmp', "libdebug_jvmti.#{DEBUGGER__::JVMTI::AgentBuilder.ext}"))
        end
    end

    # Standard preload prelude: require the gem so DEBUGGER__::JVMTI is set up
    # with the agent detected. `body` registers the handler and breakpoints.
    def preload(body)
      <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require 'debug/jruby/native'
        J = DEBUGGER__::JVMTI
        STDOUT.sync = true
        def emit(tag, msg = ''); puts "OUT:\#{tag}:\#{msg}"; end
        #{body}
      RUBY
    end

    # Run `app` (which starts a real debug session) under the agent, feeding the
    # debugger `commands` on stdin. Returns combined, ANSI-stripped output.
    def run_console(app, commands, timeout: 60)
      lib = agent_lib
      raise 'agent not built' unless lib
      Dir.mktmpdir('jvmti_con') do |dir|
        appf = File.join(dir, 'app.rb')
        File.write(appf, app)
        cmd = [RbConfig.ruby, "-J-agentpath:#{lib}", '-Xjit.threshold=0', '-I', LIB, appf]
        env = { 'RUBY_DEBUG_NO_COLOR' => 'true', 'NO_COLOR' => '1', 'JVMTI_DEBUG' => nil }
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
        out.gsub(/\e\[[0-9;?]*[a-zA-Z]/, '') # strip ANSI
      end
    end

    # Run `app` as the main script with `preload_body` injected via -r, under the
    # agent. Returns combined stdout+stderr.
    def run_jvmti(app, preload_body, with_agent: true, timeout: 60)
      lib = agent_lib
      raise 'agent not built' if with_agent && !lib

      Dir.mktmpdir('jvmti') do |dir|
        pre = File.join(dir, 'preload.rb')
        appf = File.join(dir, 'app.rb')
        File.write(pre, preload(preload_body))
        File.write(appf, app)

        cmd = [RbConfig.ruby]
        cmd << "-J-agentpath:#{lib}" if with_agent
        cmd += ['-Xjit.threshold=0', "-r#{pre}", appf]

        out = +''
        IO.popen([{ 'JVMTI_DEBUG' => nil }, *cmd, { err: [:child, :out] }], 'r') do |io|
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

  class JVMTIControlChannelTest < Test::Unit::TestCase
    include JVMTITestSupport

    def setup
      omit 'JRuby-only' unless JVMTITestSupport.jruby?
      omit 'native agent could not be built' unless JVMTITestSupport.agent_lib
    end

    APP = <<~APP
      def calc(a)
        b = a + 1
        c = b * 2
        c + 100
      end
      def run
        x = calc(41)
        puts "result=\#{x}"
      end
      run
    APP

    # The agent is live and the control channel reports its availability.
    def test_agent_available
      out = run_jvmti("puts 'done'", <<~RUBY)
        emit('available', J.available?)
      RUBY
      assert_match(/OUT:available:true/, out, out)
    end

    # A dynamically-added breakpoint fires on the user thread with correct locals.
    def test_dynamic_breakpoint_with_locals
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop do |stop|
          f = stop.frames.first
          emit('stop', "\#{stop.line} a=\#{f.locals['a']} b=\#{f.locals['b']}")
          J.continue
        end
        J.add_breakpoint(ARGV[0] || $0, 3)
      RUBY
      assert_match(/OUT:stop:3 a=41 b=42/, out, out)
      assert_match(/result=184/, out, out)
    end

    # step :in advances to the next Ruby line and sees the newly-bound local.
    def test_step_into
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop do |stop|
          f = stop.frames.first
          emit('stop', "\#{stop.line} c=\#{f.locals['c'].inspect}")
          if (@n ||= 0) < 1 then @n += 1; J.step(:in) else J.continue end
        end
        J.add_breakpoint($0, 3)
      RUBY
      # First stop line 3 (c nil), stepped stop line 4 (c=84).
      assert_match(/OUT:stop:3 c=nil/, out, out)
      assert_match(/OUT:stop:4 c=84/, out, out)
    end

    # Inner-frame stop still exposes OUTER-frame locals -- the headline capability
    # the TracePoint tier cannot provide.
    def test_outer_frame_locals
      app = <<~APP
        def inner(m)
          product = m * 10
          product
        end
        def outer(n)
          label = "x"
          inner(n + 1)
        end
        outer(5)
      APP
      out = run_jvmti(app, <<~RUBY)
        J.on_stop do |stop|
          names = stop.frames.map(&:name)
          outer = stop.frames.find { |fr| fr.name == 'outer' }
          emit('frames', names.join(','))
          emit('outer', "n=\#{outer&.locals&.[]('n')}")
          J.continue
        end
        J.add_breakpoint($0, 2)
      RUBY
      # Stopped in `inner`, yet the OUTER frame's local `n` (=5, from outer(5)) is
      # visible -- the capability the TracePoint tier cannot provide. (Which exact
      # locals appear depends on the JVM local-variable table's live ranges.)
      assert_match(/OUT:frames:inner,outer/, out, out)
      assert_match(/OUT:outer:n=5/, out, out)
    end

    # Frame#binding lets the console eval read a local at the stop point.
    def test_frame_binding_eval
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop do |stop|
          b = stop.frames.first.binding
          emit('eval', b.eval('a * 2'))
          J.continue
        end
        J.add_breakpoint($0, 3)
      RUBY
      assert_match(/OUT:eval:82/, out, out)
    end

    # Two breakpoints both fire.
    def test_multiple_breakpoints
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop do |stop|
          emit('stop', stop.line)
          J.continue
        end
        J.add_breakpoint($0, 2)
        J.add_breakpoint($0, 4)
      RUBY
      assert_match(/OUT:stop:2/, out, out)
      assert_match(/OUT:stop:4/, out, out)
    end

    # A removed breakpoint never fires.
    def test_remove_breakpoint
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop { |stop| emit('stop', stop.line); J.continue }
        id = J.add_breakpoint($0, 3)
        emit('removed', J.remove_breakpoint(id))
      RUBY
      assert_match(/OUT:removed:true/, out, out)
      refute_match(/OUT:stop:/, out, "removed breakpoint must not fire\n#{out}")
      assert_match(/result=184/, out, out)
    end

    # A breakpoint added before the target's class is prepared is registered
    # pending and binds on ClassPrepare (here: the bp is added in the -r preload,
    # before the main script's class is parsed/prepared, then fires on run).
    def test_pending_breakpoint_binds_on_class_prepare
      out = run_jvmti(APP, <<~RUBY)
        J.on_stop { |stop| emit('stop', "\#{stop.line} a=\#{stop.frames.first.locals['a']}"); J.continue }
        emit('pending', J.add_breakpoint($0, 2)) # added before app.rb's class prepares
      RUBY
      assert_match(/OUT:pending:\d+/, out, out)
      assert_match(/OUT:stop:2 a=41/, out, out)
    end

    # step :over does not descend into a called method.
    def test_step_over
      app = <<~APP
        def helper(z); z + 1; end
        def main
          a = 1
          b = helper(a)
          c = b + 1
          c
        end
        main
      APP
      out = run_jvmti(app, <<~RUBY)
        J.on_stop do |stop|
          emit('stop', "\#{stop.line} \#{stop.frames.first.name}")
          if (@n ||= 0) < 1 then @n += 1; J.step(:over) else J.continue end
        end
        J.add_breakpoint($0, 4) # b = helper(a)
      RUBY
      # After step-over from line 4 we land on line 5 still in `main`, not inside helper.
      assert_match(/OUT:stop:4 main/, out, out)
      assert_match(/OUT:stop:5 main/, out, "step :over should stay in main\n#{out}")
    end

    # Java-awareness (#6): live instance count read from the heap via JVMTI --
    # a capability JRuby's disabled ObjectSpace can't provide. Counts a known set
    # of strings, and reports nil for an unloaded class name.
    def test_count_instances
      out = run_jvmti("puts 'done'", <<~RUBY)
        $keep = Array.new(2000) { |i| "jvmti_count_marker_\#{i}" }
        emit('strings', (J.count_instances('org.jruby.RubyString') || 0) >= 2000)
        emit('missing', J.count_instances('com.nonexistent.Nope').inspect)
      RUBY
      assert_match(/OUT:strings:true/, out, "should count >= 2000 live RubyStrings\n#{out}")
      assert_match(/OUT:missing:nil/, out, "an unloaded class name yields nil\n#{out}")
    end

    # Java-awareness (#6): a live-heap class histogram, sorted by instance count,
    # with prettified class names. java.lang.String is always present and plentiful.
    def test_heap_histogram
      out = run_jvmti("puts 'done'", <<~RUBY)
        $keep = Array.new(3000) { |i| "jvmti_histo_marker_\#{i}" }
        rows = J.heap_histogram(10)
        emit('rows', rows.is_a?(Array) && !rows.empty?)
        s = rows.find { |name, _c, _b| name == 'java.lang.String' }
        emit('string_row', (s && s[1] >= 3000 && s[2] > 0) ? true : false)
        emit('sorted', rows.each_cons(2).all? { |a, b| a[1] >= b[1] })
      RUBY
      assert_match(/OUT:rows:true/, out, "histogram should be a non-empty array\n#{out}")
      assert_match(/OUT:string_row:true/, out, "java.lang.String row should count the markers with bytes\n#{out}")
      assert_match(/OUT:sorted:true/, out, "rows should be sorted by instance count desc\n#{out}")
    end
  end

  # ---- Console integration (M6): b file:line -> real console -----------------
  class JVMTIConsoleIntegrationTest < Test::Unit::TestCase
    include JVMTITestSupport

    def setup
      omit 'JRuby-only' unless JVMTITestSupport.jruby?
      omit 'native agent could not be built' unless JVMTITestSupport.agent_lib
    end

    # A nested app that stops in `inner` via a JVMTI breakpoint set through the
    # normal session API (LineBreakpoint -> agent).
    APP = <<~APP
      require 'debug/session'
      DEBUGGER__.start no_sigint_hook: true, nonstop: true
      def inner(m)
        product = m * 10
        product + 1
      end
      def outer(n)
        label = "tag"
        inner(n + 1)
      end
      DEBUGGER__::SESSION.add_line_breakpoint(__FILE__, 4)
      puts "RESULT=\#{outer(5)}"
    APP

    # `b file:line` (via the session API) fires through the agent and enters the
    # real console; `bt` lists the user frames, `p` reads the current frame.
    def test_console_breakpoint_backtrace_and_locals
      out = run_console(APP, %w[bt p\ m c])
      assert_match(/#0\s+.*inner.*at .*:4/, out, out)
      assert_match(/#1\s+.*outer.*at .*:9/, out, out)
      assert_match(/=>\s*6\b/, out, "p m should be 6\n#{out}")
      assert_match(/RESULT=61/, out, out)
    end

    # The headline capability: from an inner-frame stop, switch to the OUTER
    # frame and read its local -- impossible on the TracePoint tier.
    def test_console_outer_frame_local
      out = run_console(APP, ['frame 1', 'p n', 'c'])
      assert_match(/=>\s*5\b/, out, "outer frame local n should be 5\n#{out}")
      assert_match(/RESULT=61/, out, out)
    end

    # Stepping through the console advances the stop and exposes the new local.
    def test_console_step
      out = run_console(APP, ['s', 'p product', 'c'])
      assert_match(/:5/, out, "step should advance to line 5\n#{out}")
      assert_match(/=>\s*60\b/, out, "after step, product should be 60\n#{out}")
      assert_match(/RESULT=61/, out, out)
    end

    # `c` with no breakpoint hit runs the program to completion.
    def test_console_continue_completes
      out = run_console(APP, %w[c])
      assert_match(/RESULT=61/, out, out)
    end

    # Core console commands (info locals, list, up/down navigation) work at a
    # JVMTI stop -- parity with the CRuby console.
    def test_console_info_list_and_navigation
      out = run_console(APP, ['info', 'list', 'up', 'p n', 'down', 'p m', 'c'])
      assert_match(/m = 6/, out, "info should list the current frame's locals\n#{out}")
      assert_match(/def inner/, out, "list should show source\n#{out}")
      assert_match(/#1\s+.*outer/, out, "up should move to the outer frame\n#{out}")
      assert_match(/=>\s*5\b/, out, "outer frame n should be 5 after up\n#{out}")
      assert_match(/=>\s*6\b/, out, "down should return to inner (m=6)\n#{out}")
      assert_match(/RESULT=61/, out, out)
    end

    # Backtraces show method parameter values (Klass#meth(arg=val)) derived from
    # the receiver's signature + JVMTI-captured locals.
    def test_console_backtrace_parameter_values
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        class Calc
          def inner(m)
            product = m * 10
            product + 1
          end
          def outer(n)
            inner(n + 1)
          end
        end
        DEBUGGER__::SESSION.add_line_breakpoint(__FILE__, 5)
        puts "R=\#{Calc.new.outer(5)}"
      APP
      out = run_console(app, %w[bt c])
      assert_match(/#inner\(m=6\)/, out, "inner frame should show m=6\n#{out}")
      assert_match(/#outer\(n=5\)/, out, "outer frame should show n=5\n#{out}")
    end

    # An optional/keyword parameter the caller omits holds JRuby's UndefinedValue
    # sentinel in its slot; inspecting it throws. AgentBridge.onLocal drops it, so
    # the backtrace and `info locals` show only the bound params/locals cleanly
    # (#2). The passed args still render with their values.
    def test_console_optional_keyword_not_passed_is_omitted
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        def kinds(a, b = 2, k:, kk: 9)
          marker = a
          marker
        end
        DEBUGGER__::SESSION.add_line_breakpoint(__FILE__, 5)
        puts "R=\#{kinds(1, 20, k: 7)}"
      APP
      out = run_console(app, %w[bt info\ locals c])
      assert_match(/#kinds\(a=1, b=20, k=7\)/, out,
                   "passed params should render; the omitted kw `kk` must not appear\n#{out}")
      assert_match(/a = 1/, out, "info locals should list the bound params\n#{out}")
      assert_match(/k = 7/, out, "info locals should list the passed keyword\n#{out}")
      refute_match(/UndefinedValue|kk\s*=/, out,
                   "the unpassed keyword's sentinel must be dropped, not inspected\n#{out}")
      assert_match(/R=1/, out, out)
    end

    # Java-awareness (#6): `info instances <JVM class>` reports a live heap count
    # via JVMTI (JRuby disables ObjectSpace, so this is otherwise unavailable).
    def test_console_info_instances
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        $keep = Array.new(2000) { |i| "info_instances_marker_\#{i}" }
        def here
          x = 1
          binding.break
          x
        end
        here
        puts "DONE"
      APP
      out = run_console(app, ['info instances org.jruby.RubyString',
                              'info instances com.nonexistent.Nope', 'c'])
      assert_match(/\d+ live instances of org\.jruby\.RubyString/, out,
                   "should report a live RubyString count\n#{out}")
      assert_match(/no loaded JVM class named com\.nonexistent\.Nope/, out,
                   "an unloaded class name should be reported\n#{out}")
      assert_match(/DONE/, out, out)
    end

    # Java-awareness (#6): `info heap N` prints a top-N live-heap class histogram.
    def test_console_info_heap
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        $keep = Array.new(3000) { |i| "info_heap_marker_\#{i}" }
        def here
          x = 1
          binding.break
          x
        end
        here
        puts "DONE"
      APP
      out = run_console(app, ['info heap 5', 'c'])
      assert_match(/INSTANCES\s+BYTES\s+CLASS/, out, "should print a histogram header\n#{out}")
      assert_match(/\d+\s+\d+\s+java\.lang\.String/, out, "java.lang.String should appear with a count\n#{out}")
      assert_match(/DONE/, out, out)
    end

    # A method/loop app for conditional + oneshot breakpoints.
    LOOP_APP = <<~APP
      require 'debug/session'
      DEBUGGER__.start no_sigint_hook: true, nonstop: true
      def visit(n)
        v = n * 2
        v
      end
      __BP__
      total = 0
      (1..5).each { |k| total += visit(k) }
      puts "TOTAL=\#{total}"
    APP

    # A conditional breakpoint only stops when its condition holds.
    def test_console_conditional_breakpoint
      app = LOOP_APP.sub('__BP__',
        "DEBUGGER__::SESSION.add_line_breakpoint(__FILE__, 4, cond: 'n == 3')")
      out = run_console(app, %w[p\ n c])
      assert_match(/=>\s*3\b/, out, "conditional bp should stop only when n==3\n#{out}")
      assert_match(/TOTAL=30/, out, out)
    end

    # A oneshot (tbreak) breakpoint stops exactly once.
    def test_console_oneshot_breakpoint
      app = LOOP_APP.sub('__BP__',
        "DEBUGGER__::SESSION.add_line_breakpoint(__FILE__, 4, oneshot: true)")
      out = run_console(app, %w[p\ n c])
      stops = out.scan(/\(rdbg\) p n/).size
      assert_equal 1, stops, "oneshot breakpoint should stop exactly once\n#{out}"
      assert_match(/TOTAL=30/, out, out)
    end

    # `binding.break` on the JVMTI tier (#1). No `b file:line`, no `--debug`: the
    # oneshot lands in the user's frame (the line after `binding.break`) and the
    # real caller binding stashed by Kernel#debugger is injected for the top
    # frame, so locals/eval/backtrace-params work even though the frame is the
    # currently-executing (LVT-less) method.
    BINDING_BREAK_APP = <<~APP
      require 'debug/session'
      DEBUGGER__.start no_sigint_hook: true, nonstop: true
      def charge(amount, rate)
        total = amount * rate
        binding.break
        total
      end
      puts "R=\#{charge(3, 4)}"
    APP

    def test_console_binding_break_stops_with_locals
      out = run_console(BINDING_BREAK_APP, ['p total', 'info locals', 'bt', 'c'])
      assert_match(/#0\s+.*charge.*at .*:6/, out, "binding.break should stop at the user frame\n#{out}")
      assert_match(/=>\s*12\b/, out, "p total should read the stashed binding (12)\n#{out}")
      assert_match(/total = 12/, out, "info locals should list the frame's locals\n#{out}")
      assert_match(/#charge\(amount=3, rate=4\)/, out, "backtrace should show parameter values\n#{out}")
      assert_match(/R=12/, out, out)
    end

    # `binding.b(do:)` runs its command at the stop and auto-continues.
    def test_console_binding_break_do_command
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        def calc(a)
          y = a * 2
          binding.b(do: "p y")
          y
        end
        puts "R=\#{calc(5)}"
      APP
      out = run_console(app, [])
      assert_match(/=>\s*10\b/, out, "do: command should print y=10\n#{out}")
      assert_match(/R=10/, out, out)
    end

    # `binding.break` inside a loop re-arms its oneshot and stops on each call.
    def test_console_binding_break_refires_in_loop
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        def f(i)
          v = i * 10
          binding.break
          v
        end
        2.times { |i| f(i) }
        puts "DONE"
      APP
      out = run_console(app, ['p v', 'c', 'p v', 'c'])
      assert_match(/=>\s*0\b/, out, "first hit: v=0\n#{out}")
      assert_match(/=>\s*10\b/, out, "second hit: v=10\n#{out}")
      assert_match(/DONE/, out, out)
    end

    # `binding.break(up_level: 1)` targets an *ancestor* frame. The stashed
    # binding (the binding.break site) is NOT injected then -- it's the wrong
    # frame -- so the ancestor frame's locals come from the agent instead.
    def test_console_binding_break_up_level
      app = <<~APP
        require 'debug/session'
        DEBUGGER__.start no_sigint_hook: true, nonstop: true
        def inner(b)
          binding.break(up_level: 1)
          b
        end
        def outer(a)
          z = a + 100
          inner(a * 2)
          z
        end
        puts "R=\#{outer(5)}"
      APP
      out = run_console(app, ['p z', 'c'])
      assert_match(/#0\s+.*outer.*at .*:10/, out, "up_level:1 should stop in the outer frame\n#{out}")
      assert_match(/=>\s*105\b/, out, "outer frame local z should read 105\n#{out}")
      assert_match(/R=105/, out, out)
    end
  end

  # ---- Negative tests --------------------------------------------------------
  class JVMTINegativeTest < Test::Unit::TestCase
    include JVMTITestSupport

    def setup
      omit 'JRuby-only' unless JVMTITestSupport.jruby?
      omit 'native agent could not be built' unless JVMTITestSupport.agent_lib
    end

    # Without -agentpath the control channel is unavailable and degrades to
    # no-ops -- the gem must not crash.
    def test_agent_absent_degrades_gracefully
      out = run_jvmti(<<~APP, <<~RUBY, with_agent: false)
        puts 'app-ran'
      APP
        emit('available', J.available?)
        emit('add', J.add_breakpoint($0, 1).inspect)
        emit('remove', J.remove_breakpoint(123))
        emit('instances', J.count_instances('org.jruby.RubyString').inspect)
        emit('heap', J.heap_histogram.inspect)
        J.step(:in)      # must be a safe no-op
        J.continue       # must be a safe no-op
        emit('survived', true)
      RUBY
      assert_match(/OUT:available:false/, out, out)
      assert_match(/OUT:add:nil/, out, out)
      assert_match(/OUT:remove:false/, out, out)
      assert_match(/OUT:instances:nil/, out, "count_instances must no-op to nil without the agent\n#{out}")
      assert_match(/OUT:heap:nil/, out, "heap_histogram must no-op to nil without the agent\n#{out}")
      assert_match(/OUT:survived:true/, out, out)
      assert_match(/app-ran/, out, out)
    end

    # Removing an unknown id returns false, not an error.
    def test_remove_unknown_id_is_false
      out = run_jvmti("puts 'ok'", <<~RUBY)
        emit('remove', J.remove_breakpoint(999999))
      RUBY
      assert_match(/OUT:remove:false/, out, out)
      assert_match(/\bok\b/, out, out)
    end

    # A breakpoint on a non-executable / non-existent line never fires but does
    # not hang or crash the program.
    def test_breakpoint_on_dead_line_never_fires
      out = run_jvmti(<<~APP, <<~RUBY)
        def f(x); x; end
        puts f(7)
      APP
        J.on_stop { |s| emit('stop', s.line); J.continue }
        emit('id', J.add_breakpoint($0, 999).inspect)  # line 999 doesn't exist
      RUBY
      assert_match(/OUT:id:\d+/, out, out) # registered (pending) but...
      refute_match(/OUT:stop:/, out, "dead-line breakpoint must not fire\n#{out}")
      assert_match(/\b7\b/, out, out)       # program still completes
    end

    # An exception raised inside the stop handler must not crash the JVMTI
    # callback: the agent continues and the program completes.
    def test_handler_exception_is_contained
      out = run_jvmti(<<~APP, <<~RUBY)
        def g(x); y = x + 1; y; end
        puts g(10)
      APP
        J.on_stop { |s| raise 'boom in handler' }
        J.add_breakpoint($0, 1)
      RUBY
      assert_match(/stop handler error.*boom in handler/, out, out)
      assert_match(/\b11\b/, out, "program must still complete after handler error\n#{out}")
    end

    # A breakpoint in interpreted code (a required-file method JRuby never
    # compiles) is reported unbound -- documenting the JVMTI-tier boundary and
    # ensuring the gem can warn instead of failing silently.
    def test_interpreted_line_reported_unbound
      Dir.mktmpdir('jvmti_interp') do |dir|
        lib = File.join(dir, 'interplib.rb')
        File.write(lib, <<~LIB)
          module InterpLib
            def self.twice(v)
              r = v * 2
              r
            end
          end
        LIB
        app = <<~APP
          require #{lib.inspect}
          puts InterpLib.twice(21)
        APP
        out = run_jvmti(app, <<~RUBY)
          J.on_stop { |s| emit('stop', s.line); J.continue }
          id = J.add_breakpoint(#{lib.inspect}, 3)
          # The interpreted method may never load a class; give it a beat, then check.
          InterpLib rescue nil
          emit('bound', J.bound?(id))
        RUBY
        assert_match(/OUT:bound:false/, out, "interpreted-line bp should be unbound\n#{out}")
        refute_match(/OUT:stop:/, out, "interpreted-line bp must not fire\n#{out}")
        assert_match(/\b42\b/, out, out)
      end
    end

    # add_breakpoint with a bogus line type is rejected without raising.
    def test_add_breakpoint_validates_line
      out = run_jvmti("puts 'ok'", <<~RUBY)
        begin
          emit('bad', J.add_breakpoint($0, 'not-a-line').inspect)
        rescue => e
          emit('err', e.class)
        end
      RUBY
      # Integer('not-a-line') raises ArgumentError inside add_breakpoint; the
      # tier surfaces it as an error rather than a silent mis-set breakpoint.
      assert_match(/OUT:(bad:nil|err:ArgumentError)/, out, out)
      assert_match(/\bok\b/, out, out)
    end
  end
end
