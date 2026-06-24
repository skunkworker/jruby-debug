# frozen_string_literal: true

require 'test/unit'
require 'rbconfig'
require 'socket'
require 'json'
require 'timeout'
require 'tmpdir'

# DAP (VS Code) smoke test for the JRuby JVMTI tier (#3).
#
# Launches a debuggee under `rdbg -O` (which auto-injects the JVMTI agent on
# JRuby), connects a minimal DAP client over a UNIX domain socket, sets a
# breakpoint, and asserts that the JVMTI stop flows through the DAP front-end:
# a `stopped` event, a `stackTrace` with the Ruby frame, and `variables` with the
# frame's locals. Exercises two JRuby fixes this relies on -- the UNIXServer-based
# DAP server (Socket.unix_server_loop is broken on JRuby) and optional
# irb/completion (prism may be unavailable).
#
# Omitted unless on JRuby with a buildable agent.
module DEBUGGER__
  class JVMTIDapTest < Test::Unit::TestCase
    REPO = File.expand_path('../..', __dir__)
    LIB  = File.join(REPO, 'lib')

    def setup
      omit 'JRuby-only' unless RUBY_ENGINE == 'jruby'
      require_relative '../../lib/debug/jruby/agent_builder'
      @agent = DEBUGGER__::JVMTI::AgentBuilder.build(
        File.join(REPO, 'tmp', "libdebug_jvmti.#{DEBUGGER__::JVMTI::AgentBuilder.ext}"))
      omit 'native agent could not be built' unless @agent
    end

    def test_dap_breakpoint_stop_and_variables
      Dir.mktmpdir('jvmti_dap') do |dir|
        app = File.join(dir, 'app.rb')
        # sleep first so the client can connect + set the breakpoint before add().
        File.write(app, "sleep 2\ndef add(a, b)\n  sum = a + b\n  sum * 2\nend\nputs \"R=\#{add(3, 4)}\"\n")
        sock_path = File.join(dir, 'dap.sock')

        env = { 'RUBY_DEBUG_NO_COLOR' => 'true' }
        log = File.join(dir, 'debuggee.log')
        pid = spawn(env, RbConfig.ruby, File.join(REPO, 'exe', 'rdbg'),
                    '-O', "--sock-path=#{sock_path}", app, out: log, err: [:child, :out])

        inbox = []
        result = {}
        begin
          Timeout.timeout(40) do
            sock = nil
            40.times { sock = (UNIXSocket.new(sock_path) rescue nil); break if sock; sleep 0.2 }
            flunk("DAP server never accepted a connection:\n#{File.read(log) rescue ''}") unless sock
            Thread.new { loop { m = read_msg(sock) rescue break; inbox << m } }

            seq = 0
            send_req(sock, seq += 1, 'initialize', adapterID: 'ruby', linesStartAt1: true)
            sleep 0.5
            send_req(sock, seq += 1, 'setBreakpoints', source: { path: app }, breakpoints: [{ line: 3 }])
            sleep 0.4
            send_req(sock, seq += 1, 'configurationDone'); sleep 0.3
            send_req(sock, seq += 1, 'attach', {}); sleep 1.5

            stopped = inbox.find { |m| m['event'] == 'stopped' }
            result[:stopped] = stopped&.dig('body', 'reason')
            if stopped
              tid = stopped.dig('body', 'threadId') || 1
              send_req(sock, seq += 1, 'stackTrace', threadId: tid); sleep 0.5
              st = inbox.reverse.find { |m| m['command'] == 'stackTrace' }
              frames = st&.dig('body', 'stackFrames') || []
              result[:frames] = frames.map { |f| "#{f['name']}@#{f['line']}" }
              fid = frames.first&.dig('id')
              if fid
                send_req(sock, seq += 1, 'scopes', frameId: fid); sleep 0.4
                ref = inbox.reverse.find { |m| m['command'] == 'scopes' }&.dig('body', 'scopes')&.first&.dig('variablesReference')
                send_req(sock, seq += 1, 'variables', variablesReference: ref); sleep 0.4
                vars = inbox.reverse.find { |m| m['command'] == 'variables' }&.dig('body', 'variables') || []
                result[:vars] = vars.map { |v| "#{v['name']}=#{v['value']}" }
              end
              send_req(sock, seq += 1, 'continue', threadId: tid); sleep 0.3
            end
            sock.close rescue nil
          end
        ensure
          Process.kill('KILL', pid) rescue nil
        end

        assert_equal 'breakpoint', result[:stopped], "expected a DAP breakpoint stop; result=#{result.inspect}"
        assert(result[:frames]&.any? { |f| f.start_with?('add@') }, "stackTrace should list the `add` frame; #{result.inspect}")
        assert_includes(result[:vars] || [], 'a=3', "variables should show local a=3; #{result.inspect}")
        assert_includes(result[:vars] || [], 'b=4', "variables should show local b=4; #{result.inspect}")
      end
    end

    private

    def send_req(sock, seq, command, args = {})
      s = JSON.dump(seq: seq, type: 'request', command: command, arguments: args)
      sock.write "Content-Length: #{s.bytesize}\r\n\r\n#{s}"
    end

    def read_msg(sock)
      header = +''
      header << sock.readpartial(1) until header.end_with?("\r\n\r\n")
      len = header[/Content-Length: (\d+)/, 1].to_i
      JSON.parse(sock.read(len))
    end
  end
end
