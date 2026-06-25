# frozen_string_literal: true

require 'test/unit'
require 'rbconfig'
require 'socket'
require 'json'
require 'timeout'
require 'tmpdir'
require 'securerandom'

# CDP (Chrome DevTools) smoke test for the JRuby JVMTI tier (#5).
#
# Companion to jvmti_dap_test.rb. Launches a debuggee under `rdbg -O --port`
# (which auto-injects the JVMTI agent on JRuby), speaks the CDP protocol over a
# WebSocket the way Chrome does (HTTP /json discovery -> WS upgrade -> boot
# handshake -> setBreakpointByUrl -> resume), and asserts that a JVMTI stop flows
# through the gem's CDP front-end: a `Debugger.paused` event whose `callFrames`
# name the stopped Ruby method, and `Runtime.getProperties` over the frame's
# local scope yielding the frame's locals.
#
# The CDP front-end shares server.rb (UNIXServer fix) and server_dap.rb (optional
# irb/completion) with the DAP path; this verifies the WebSocket front-end too.
#
# Omitted unless on JRuby with a buildable agent.
module DEBUGGER__
  class JVMTICdpTest < Test::Unit::TestCase
    REPO = File.expand_path('../..', __dir__)
    LIB  = File.join(REPO, 'lib')

    def setup
      omit 'JRuby-only' unless RUBY_ENGINE == 'jruby'
      require_relative '../../lib/debug/jruby/agent_builder'
      @agent = DEBUGGER__::JVMTI::AgentBuilder.build(
        File.join(REPO, 'tmp', "libdebug_jvmti.#{DEBUGGER__::JVMTI::AgentBuilder.ext}"))
      omit 'native agent could not be built' unless @agent
    end

    def test_cdp_breakpoint_stop_and_variables
      Dir.mktmpdir('jvmti_cdp') do |dir|
        app = File.join(dir, 'app.rb')
        # sleep first so the client can connect + set the breakpoint before add().
        File.write(app, "sleep 2\ndef add(a, b)\n  sum = a + b\n  sum * 2\nend\nputs \"R=\#{add(3, 4)}\"\n")
        port = free_port

        env = { 'RUBY_DEBUG_NO_COLOR' => 'true' }
        log = File.join(dir, 'debuggee.log')
        pid = spawn(env, RbConfig.ruby, File.join(REPO, 'exe', 'rdbg'),
                    '-O', "--port=#{port}", app, out: log, err: [:child, :out])

        result = {}
        begin
          Timeout.timeout(40) do
            # 1) discover the WebSocket UUID via GET /json (HTTP front-end)
            uuid = nil
            40.times do
              uuid = (discover_uuid(port) rescue nil)
              break if uuid
              sleep 0.3
            end
            flunk("CDP server never answered GET /json:\n#{File.read(log) rescue ''}") unless uuid

            # 2) WebSocket upgrade on /<uuid>
            sock = TCPSocket.new('127.0.0.1', port)
            ws = WSClient.new(sock)
            ws.handshake(port, uuid)

            inbox = []
            mutex = Mutex.new
            reader = Thread.new { loop { m = ws.recv rescue break; mutex.synchronize { inbox << m } } }
            find = ->(pred) { mutex.synchronize { inbox.find(&pred) } }

            id = 0
            # 3) boot handshake (subset of what Chrome sends)
            ws.send(id: id += 1, method: 'Runtime.enable', params: {})
            ws.send(id: id += 1, method: 'Debugger.enable', params: {})
            ws.send(id: id += 1, method: 'Runtime.runIfWaitingForDebugger', params: {})
            sleep 0.5

            # 4) set a breakpoint on line 3 (`sum = a + b`) and activate
            ws.send(id: id += 1, method: 'Debugger.setBreakpointsActive', params: { active: true })
            ws.send(id: id += 1, method: 'Debugger.setBreakpointByUrl',
                    params: { lineNumber: 2, url: app, columnNumber: 0, condition: '' })
            sleep 0.6

            # If the debuggee paused at entry, resume so the program reaches add().
            if (p0 = find.call(->(m) { m['method'] == 'Debugger.paused' }))
              result[:entry_pause] = p0.dig('params', 'reason')
              ws.send(id: id += 1, method: 'Debugger.resume', params: {})
            end

            # 5) wait for the breakpoint stop
            paused = nil
            Timeout.timeout(15) do
              loop do
                paused = find.call(->(m) {
                  m['method'] == 'Debugger.paused' &&
                    (m.dig('params', 'callFrames') || []).any? { |f| f['functionName'].to_s.include?('add') }
                })
                break if paused
                sleep 0.1
              end
            end

            frames = paused.dig('params', 'callFrames') || []
            result[:frames] = frames.map { |f| "#{f['functionName']}@#{f.dig('location', 'lineNumber')}" }

            # 6) read the locals of the top frame via Runtime.getProperties
            local_scope = frames.first['scopeChain'].find { |s| s['type'] == 'local' }
            obj_id = local_scope.dig('object', 'objectId')
            ws.send(id: gp = (id += 1), method: 'Runtime.getProperties',
                    params: { objectId: obj_id, ownProperties: false,
                              accessorPropertiesOnly: false, generatePreview: true })
            props = nil
            Timeout.timeout(10) do
              loop do
                props = find.call(->(m) { m['id'] == gp && m.key?('result') })
                break if props
                sleep 0.1
              end
            end
            names = (props.dig('result', 'result') || []).map { |p| p['name'] }
            result[:locals] = names

            ws.send(id: id += 1, method: 'Debugger.resume', params: {})
            reader.kill
            sock.close rescue nil
          end
        rescue => e
          flunk("#{e.class}: #{e.message}\nresult=#{result.inspect}\n--- debuggee log ---\n#{File.read(log) rescue ''}")
        ensure
          Process.kill('KILL', pid) rescue nil
        end

        $stderr.puts "CDP result=#{result.inspect}" if ENV['JVMTI_CDP_DEBUG']
        assert(result[:frames]&.any? { |f| f.start_with?('add@') },
               "Debugger.paused should list the `add` frame; result=#{result.inspect}")
        assert_includes(result[:locals] || [], 'a',
                        "getProperties should expose local `a`; result=#{result.inspect}")
        assert_includes(result[:locals] || [], 'b',
                        "getProperties should expose local `b`; result=#{result.inspect}")
      end
    end

    private

    def free_port
      s = TCPServer.new('127.0.0.1', 0)
      port = s.addr[1]
      s.close
      port
    end

    # GET /json -> [{ id: <uuid>, webSocketDebuggerUrl: ... }, ...]
    def discover_uuid(port)
      Socket.tcp('127.0.0.1', port) do |sock|
        sock.print "GET /json HTTP/1.1\r\n"
        sock.close_write
        loop do
          line = sock.gets or break
          if line =~ /Content-Length: (\d+)/
            raise unless sock.read(2) == "\r\n"
            body = JSON.parse(sock.read($1.to_i))
            return body[0]['id']
          end
        end
      end
      nil
    end

    # Minimal CDP WebSocket client (RFC6455 text frames, client-masked).
    class WSClient
      def initialize(sock)
        @sock = sock
      end

      def handshake(port, uuid)
        key = [SecureRandom.bytes(16)].pack('m0')
        @sock.print "GET /#{uuid} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n" \
                    "Connection: Upgrade\r\nUpgrade: websocket\r\n" \
                    "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{key}\r\n\r\n"
        res = +''
        res << @sock.readpartial(1) until res.end_with?("\r\n\r\n")
        raise "handshake failed: #{res.inspect}" unless res.include?('101')
      end

      def send(**msg)
        payload = JSON.generate(msg)
        bytes = payload.bytes
        out = [0b1000_0001] # FIN + text opcode
        len = bytes.size
        mask_bit = 0b1000_0000
        if len < 126
          out << (mask_bit | len)
        elsif len < 2**16
          out << (mask_bit | 126)
          out.concat [len].pack('n').bytes
        else
          out << (mask_bit | 127)
          out.concat [len].pack('Q>').bytes
        end
        mkey = 4.times.map { rand(256) }
        out.concat mkey
        bytes.each_with_index { |b, i| out << (b ^ mkey[i % 4]) }
        @sock.write out.pack('C*')
      end

      def recv
        b0 = @sock.getbyte or return nil
        opcode = b0 & 0x0f
        return nil if opcode == 8 # close
        b1 = @sock.getbyte
        len = b1 & 0x7f
        if len == 126
          len = @sock.read(2).unpack1('n')
        elsif len == 127
          len = @sock.read(8).unpack1('Q>')
        end
        masked = (b1 & 0x80) == 0x80
        mkey = masked ? @sock.read(4).bytes : nil
        data = @sock.read(len)
        data = data.bytes.each_with_index.map { |b, i| b ^ mkey[i % 4] }.pack('C*') if masked
        JSON.parse(data)
      end
    end
  end
end
