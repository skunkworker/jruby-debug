# Running debug.rb on JRuby

This is a port of `debug.rb` to **JRuby** (developed and tested against
**jruby-10.0.6.0**, which is Ruby 3.4 compatible). Upstream `debug.rb` depends on
a CRuby C extension and several MRI-only internals, so it does not load on JRuby
at all. This port makes the gem load and provides as much of the debugger as is
practical on JRuby.

## Quick start

JRuby evaluates line/step events only with the `--debug` flag, so run the
debuggee with it:

```console
$ jruby --debug -Ipath/to/debug/lib -rdebug/session your_script.rb
```

`binding.break` (and `binding.b`) work as usual:

```ruby
def charge(amount, rate)
  total = amount * rate
  binding.break        # stops here; inspect locals, step, continue
  total
end
```

## What works

| Capability | Status |
|---|---|
| Loading the gem; `binding.break` / `debugger`; REPL | ✅ |
| Stepping: `s` / `n` / `finish` / `c` | ✅ |
| Line breakpoints `b file:line` (stop, source, navigation) | ✅ |
| Backtrace `bt`, `frame`, `up` / `down` | ✅ |
| Source listing `list` | ✅ |
| Local-variable inspection / `eval` / `p` / `pp` at the **stopped** frame | ✅ (via `binding.break` and while stepping) |
| Method / `catch` / `watch` breakpoints | ✅ |
| Remote debugging (UDS/TCP), DAP (VSCode), CDP (Chrome) | ✅ (pure-Ruby, no native dep) |

## Limitations

* **`--debug` is required** for line/step events (a JRuby constraint).
* **No per-frame bindings for arbitrary frames.** CRuby uses `rb_debug_inspector`
  to materialise a `Binding` for *every* stack frame. JRuby has no equivalent, so
  the debugger attaches a real binding only to the **stopped (top) frame** (from
  the triggering TracePoint or from `binding.break`). Outer frames are fully
  navigable (`bt`, `frame`, source) but their locals are not inspectable. Local
  inspection for plain `b file:line` breakpoints is also limited.
* **No `RubyVM::InstructionSequence`.** Line breakpoints therefore use a global
  `:line` TracePoint matching `(path, line)` instead of an iseq-targeted one, with
  a "nearest executable line" window to emulate CRuby's resolution. Method-argument
  display on backtraces and iseq-based features are unavailable.
* **No object-allocation tracing** (`info -d` / `keep_alloc_site`), no record &
  replay, no Ractor support.

The first two limitations are lifted on the **JVMTI tier** below.

## JVMTI tier (optional, JVM-aware)

When the native JVMTI agent is loaded, JRuby gains capabilities the C-extension
debugger on CRuby cannot match, *without* `--debug`. These work through the
**normal console** (`b file:line`, `bt`, `frame N`, `p`, `s`/`n`/`finish`, `c`):

* **Targeted breakpoints** at a Ruby `file:line` set directly in JVM bytecode
  (no process-global `:line` TracePoint, no per-line scan). `b file:line` in a
  session registers with the agent; the stop enters the real console.
* **Outer-frame locals.** Every frame's locals are read straight from the JVM's
  local-variable slots, so `frame N; p <local>` works for **outer** frames too --
  the data CRuby gets from `rb_debug_inspector`, obtained here with no deadlock.
* **Single-stepping** (`s`/`n`/`finish`) at Ruby-line granularity, routed to the
  agent.
* **Backtrace parameter values** (`Klass#meth(arg=val)`) are shown, derived from
  the receiver's method signature paired with the JVMTI-captured locals.
* **DAP (VS Code) works.** A JVMTI stop flows through the gem's DAP front-end:
  `rdbg --open app.rb` lets VS Code attach and a breakpoint produces a `stopped`
  event with a stack trace and per-frame variables (incl. outer frames). Two
  JRuby fixes make this work: the DAP server uses `UNIXServer` (JRuby's
  `Socket.unix_server_loop` rejects PF_UNIX sockets), and `irb/completion` is
  optional (it pulls in `prism`, which some JRuby setups lack -- only REPL
  tab-completion is lost).

The pieces:

* `ext/debug/jvmti/debug_jvmti.c` -- the `-agentpath` agent. On a stop it runs on
  the **user thread** (like a TracePoint handler) and streams the Ruby stack
  (frames + per-frame locals) to Ruby; it exposes a Ruby->agent control channel
  via `RegisterNatives`.
* `ext/debug/java/org/ruby/debug/jvmti/Agent.java` -- the Ruby->agent control
  surface (`addBreakpoint`/`removeBreakpoint`/`enableStep`/`disableStep`),
  degrading to no-ops when the agent isn't loaded.
* `ext/debug/java/org/ruby/debug/jvmti/AgentBridge.java` -- the agent->Ruby
  callbacks (`onStackBegin`/`onFrame`/`onLocal`/`onStackEnd`).
* `lib/debug/jruby/jvmti.rb` -- `DEBUGGER__::JVMTI`, the Ruby tier: breakpoint
  registry, step control, and a stop handler that assembles `Stop`/`Frame`
  objects (and `FrameInfo`s for the console). `DEBUGGER__::JRUBY_JVMTI_TIER` is
  true when the agent is live.
* Console wiring: `breakpoint.rb` `setup_jvmti_breakpoint` registers `b file:line`
  with the agent; `session.rb` sets `JVMTI.on_stop` to `ThreadClient#on_jvmti_stop`,
  which calls `suspend(jvmti_frames:)` so the existing console renders the stop
  and routes `s`/`n`/`finish`/`c` back to the agent.

Build and run:

```console
$ rdbg your_script.rb             # zero-config: builds + loads the agent on JRuby
```

On JRuby, `rdbg` resolves the agent via `DEBUGGER__::JVMTI::AgentBuilder`
(`#search_paths` is the ordered candidate list): an explicit
`RUBY_DEBUG_JVMTI_AGENT`, a **prebuilt binary shipped in the gem for this OS/arch**
(`lib/debug/libdebug_jvmti-<arch>-<os>.<ext>`, produced by the release CI matrix),
a local `tmp/` build, a previously-cached build (`$XDG_CACHE_HOME/debug/`), or it
**builds it on demand** from the source shipped in the gem (needs a C++ compiler +
a JDK with `jvmti.h`). It then relaunches with `-J-agentpath:… -Xjit.threshold=0`
(the latter force-compiles Ruby methods so they carry JVM line/local tables). If
the agent can't be made available, `rdbg` falls back to the TracePoint tier and
adds `--debug` automatically. To prebuild for local use: `jruby -S rake
compile_agent`; to build the packaged, platform-named binary the gem ships:
`jruby -S rake package_agent`.

The arch/OS slug (`AgentBuilder.platform_slug`, e.g. `aarch64-darwin`) comes from
`host_cpu`/`host_os`, which mirror the JVM's `os.arch`/OS — exactly what the agent
must match, since it loads into that JVM (so a JRuby under Rosetta resolves the
`x86_64` agent). The release CI matrix (`.github/workflows/jruby.yml`) runs `rake
package_agent` on each target and uploads the binary; a release gathers them into
`lib/debug/` and `debug.gemspec` bundles any present into the `java`-platform gem.

JVMTI-tier limitations: lines in **interpreted** code (small/required-file
methods JRuby never compiles to JVM bytecode) have no JVM location, so a
breakpoint there cannot bind/fire on this tier -- `DEBUGGER__::JVMTI.bound?(id)`
reports it and the debugger warns rather than failing silently (use the `--debug`
TracePoint tier for those). Locals reflect the JVM local-variable table's live
ranges (a variable may not appear before its first assignment's range); writing
to a local via `eval` does not propagate to the real frame (reads work).
Conditional and oneshot (`tbreak`) breakpoints and `pre`/`do` commands work for
**method**-level lines; a breakpoint inside a **block** maps to the block's
enclosing line and block parameters are not captured, so block-local conditions
don't evaluate (use a method-level line). Stop-the-world for other threads is not
yet done (M6.4).

### DAP / VS Code

The JVMTI tier works through the gem's **DAP front-end**, so VS Code (or any DAP
client) can debug JRuby — not just the CLI console. A JVMTI breakpoint flows all
the way through DAP: a `stopped` event, a `stackTrace` of the Ruby frames, and
per-frame `variables` (including **outer** frames), driven by the same agent stop
that feeds the console.

Run it like CRuby:

```console
$ rdbg --open your_script.rb       # opens a DAP server; attach from VS Code
```

`rdbg --open` auto-injects the JVMTI agent on JRuby (same as plain `rdbg`), opens
the DAP server, and the program runs until a breakpoint set by the client fires.
Verified end-to-end (`test/jruby/jvmti_dap_test.rb`): set a breakpoint via the DAP
`setBreakpoints` request, run, and the stop reports `reason: "breakpoint"`, the
stopped frame in `stackTrace`, and its locals in `variables` (e.g. `a=3`, `b=4`).

Two JRuby-specific fixes were needed (they were blocking **all** DAP on JRuby, not
just the JVMTI tier):

* **UNIX-domain-socket server** (`lib/debug/server.rb`): the gem used
  `Socket.unix_server_loop`, which on JRuby raises
  `TypeError: not an INET or INET6 address` for a `PF_UNIX` socket. The new
  `unix_domain_server_loop` uses `UNIXServer` on JRuby (same
  `|sock, client_address|` yield contract, one connection at a time) and keeps
  `Socket.unix_server_loop` on CRuby. This unblocks the default `rdbg --open`
  (UNIX socket); a TCP port (`rdbg --open --port=N`) already worked.
* **Optional `irb/completion`** (`lib/debug/server_dap.rb`): `require
  'irb/completion'` pulls in `prism`, which some JRuby setups don't ship, crashing
  the DAP server thread on load. It's now `require`d under `rescue LoadError`, and
  its only use — the DAP `completions` request (REPL tab-completion) — is guarded
  with `defined?(IRB::InputCompletor)`. Only tab-completion degrades when `prism`
  is absent; everything else (stops, stack, variables, stepping) works.

Both fixes are engine-guarded, so CRuby's DAP path is unchanged (its UNIX-socket
protocol tests still pass). Stepping, conditional/oneshot breakpoints, and the
interpreted-line and stop-the-world limitations above apply over DAP too. The
console-only `binding.break` gap (above) also applies — set a `b file:line`
breakpoint from the client instead.

### CDP / Chrome DevTools

The JVMTI tier also works through the gem's **CDP front-end** (`server_cdp.rb`),
so Chrome DevTools (or any CDP client) can debug JRuby. CDP shares `server.rb`
and `server_dap.rb` with DAP, so the same two JRuby fixes (UNIX-domain server,
optional `irb/completion`) unblock it — **no CDP-specific change was needed**.

Run it over TCP like CRuby:

```console
$ rdbg --open --port=12345 your_script.rb   # then point Chrome's inspector at it
```

Verified end-to-end (`test/jruby/jvmti_cdp_test.rb`, the CDP analogue of the DAP
test): GET `/json` discovery, a WebSocket upgrade on `/<uuid>`, the boot
handshake (`Runtime.enable` / `Debugger.enable` / `runIfWaitingForDebugger`), and
a `Debugger.setBreakpointByUrl` whose JVMTI stop arrives as a `Debugger.paused`
event — the stopped frame appears in `callFrames` (e.g. `add` at the breakpoint
line) and the frame's locals come back from `Runtime.getProperties` over the
`local` scope (e.g. `a`, `b`).

One behavioural difference from CRuby: `rdbg -O` does **not** stop at program
entry on the JVMTI tier (there is no `--debug` TracePoint to land the initial
stop), so the program runs to the first JVMTI breakpoint instead of pausing at
`<main>` first. The interpreted-line and stop-the-world limitations above apply
over CDP too.

### `binding.break` on the JVMTI tier

`binding.break` / `binding.b` (and the `debugger` keyword) stop on the **pure
JVMTI tier**, with no `--debug` and no manual `b file:line`. At the stop the
frame's locals, `eval`/`p`, `info locals`, and backtrace parameter values all
work, and `do:` / `pre:` commands and re-firing in a loop behave as on CRuby.

How it differs from CRuby internally: CRuby sets the oneshot at `Kernel#debugger`'s
*own* next line and frame-skips to the user frame at stop time. That trampoline
can't bind on the JVMTI tier — the debugger's source file is interpreted — so the
JRuby path instead resolves the real call site with `caller_locations(up_level +
1, 1)` and sets the oneshot on the user frame's next line. Because that line is
in the *currently-executing* method, whose JVM local-variable table the agent
can't read, the real caller binding stashed by `Kernel#debugger` is injected for
the top frame so reads/eval work there. Both changes are gated on
`JRUBY_JVMTI_TIER`, so the position-sensitive CRuby path is byte-for-byte
unchanged (the full `debugger_method_test` suite still passes on CRuby).

`binding.break(up_level: N)` with `N > 0` targets an ancestor frame; the stashed
binding (the `binding.break` site) is *not* injected then — it is the wrong
frame — so the ancestor's locals come from the agent instead (which works when
that frame is JRuby-compiled). The only residual gap is the stepping caveat under
"Known shortcomings": stepping within the `binding.break` method itself shows no
locals for that frame.

### Java-awareness: live-heap queries

The JVMTI tier can answer questions the CRuby debugger categorically can't — it
sees the JVM. These matter on JRuby specifically because **`ObjectSpace` is
disabled by default** there (the gem already guards `ObjectSpace.each_object`), so
`ObjectSpace`-style "what's alive?" questions are otherwise unanswerable. Two
commands read straight from the live heap:

```console
(rdbg) info instances org.jruby.RubyString    # count of one class
23415 live instances of org.jruby.RubyString
(rdbg) info heap 5                             # top-N class histogram
   INSTANCES           BYTES  CLASS
      102793         2467032  java.lang.String
       60040         2433024  java.lang.Object[]
       47277         1512864  java.util.concurrent.ConcurrentHashMap$Node
       43769         1400608  java.util.HashMap$Node
       33789         2050728  int[]
```

* **`info instances <FQN>`** finds the loaded class by signature and walks the
  heap with JVMTI `IterateThroughHeap` *filtered to that class* (capability
  `can_tag_objects`).
* **`info heap [N]`** tags every loaded class, walks the *whole* heap once
  bucketing objects by class tag, then reports the top N by instance count (with
  total shallow bytes); class tags are cleared afterward. Array/primitive
  signatures are prettified (`[I` → `int[]`).

Both walks are bounded and synchronous — no events, no thread suspension — the
lowest-risk slice of Java-awareness. They take **JVM** class names (dotted,
fully-qualified): every Ruby object of a user class shares `org.jruby.RubyObject`
(Ruby ivars aren't distinct JVM fields), so these count **JVM types** — JRuby core
types (`org.jruby.RubyString`, `RubyArray`, …) and your own Java classes — not
per-Ruby-class instances. On a non-JVMTI engine the commands say they're
JRuby-only. Plumbing: native `nCountInstances` / `nHeapHistogram` →
`Agent.countInstances` / `Agent.heapHistogram` → `DEBUGGER__::JVMTI.count_instances`
/ `heap_histogram` → `info instances` / `info heap`
(`Session#show_jvmti_instances` / `#show_jvmti_heap`).

## Platform support

The JVMTI tier (the native agent and everything in this section) is **currently
developed and tested on macOS (arm64) only**. Linux is exercised on CI — the
`package-agent` matrix builds the `.so` and the `build-on-demand-smoke` job runs a
real session — but is not yet hand-verified, so treat non-macOS as best-effort for
now. The shipped **TracePoint tier** (`--debug`, no agent) is engine-portable and
unaffected. Windows is untried.

## Architecture

* `lib/debug/frame_info.rb` selects the native backend by `RUBY_ENGINE`: the C
  extension on CRuby, or `lib/debug/jruby/native.rb` on JRuby.
* `lib/debug/jruby/native.rb` provides pure-Ruby `DEBUGGER__.capture_frames`
  (locations) and `frame_depth`, plus the `SO_VERSION` constant. It optionally
  loads the Java extension.
* `ext/debug/java/org/ruby/debug/DebugService.java` is a JRuby
  `BasicLibraryService` packaged as `lib/debug/debug.jar`. When present it
  registers native `DEBUGGER__` methods (e.g. `frame_depth`) and the `SO_VERSION`
  constant. `DEBUGGER__::JRUBY_NATIVE_BACKEND` is `:java` when the jar is loaded,
  `:ruby` otherwise.
* JRuby-safety guards live in `session.rb` (`:script_compiled` /
  `support_tracepoint_event?`), `breakpoint.rb` (the global `:line` fallback),
  `config.rb` and `thread_client.rb` (objspace guards). `binding.break` stashes
  the caller's binding in `Kernel#debugger` so the stop can use it.

## Building the Java extension

Requires a JDK (tested with OpenJDK 21).

```console
$ jruby -S rake compile      # builds lib/debug/debug.jar
```

The gem still works without the jar (it falls back to the `:ruby` tier); the jar
demonstrates the native Java path and provides a native `frame_depth`.

## Packaging

`debug.gemspec` builds a `java`-platform gem (no C extension, ships the jar) when
`RUBY_PLATFORM == 'java'` or `BUILD_JAVA_GEM` is set, and the normal C-extension
gem otherwise. The `java` gem also bundles any prebuilt JVMTI agents present as
`lib/debug/libdebug_jvmti-*.{dylib,so}` (the release CI matrix builds them with
`rake package_agent` and drops them there before packaging; they're gitignored so
they're never committed). A user on a shipped OS/arch gets the JVMTI tier with no
toolchain; everyone else falls back to build-on-demand.

## Tests

`test/jruby/jruby_backend_test.rb` covers the backend surface, the engine
capability flags, the negative cases (unsupported iseq/`:script_compiled`),
end-to-end console smoke tests (`binding.break`, stepping, eval, backtrace), and
the prebuilt-agent resolution logic (`AgentBuilder` platform slug + `#search_paths`
ordering + `RUBY_DEBUG_JVMTI_AGENT` precedence).

`test/jruby/jvmti_test.rb` covers the JVMTI tier: the control channel
(dynamic/pending breakpoints, locals, outer-frame locals, step into/over,
multiple/removed breakpoints, `Frame#binding` eval), **console integration**
(`b file:line` -> stop -> `bt`/`p`/`frame N; p <outer_local>`/`s`/`c`),
**`binding.break`** (stop with locals/`info locals`/backtrace params, `do:`
command, re-firing in a loop, and `up_level`), backtrace parameter values
(including an omitted optional keyword being dropped, not shown as the
`UndefinedValue` sentinel), the **live-heap queries** (`count_instances` /
`heap_histogram` via the control channel and `info instances` / `info heap`
through the console), and negative cases (agent-absent graceful degradation —
including `count_instances` / `heap_histogram` → nil, unknown breakpoint id,
dead-line breakpoint, interpreted-line reported unbound, contained handler
exception, line validation). It self-builds the agent and omits when JRuby/JDK
headers/compiler are unavailable.

`test/jruby/jvmti_dap_test.rb` and `test/jruby/jvmti_cdp_test.rb` drive the JVMTI
tier through the **DAP** and **CDP** front-ends respectively: each launches a
debuggee under `rdbg --open` (auto-injecting the agent), connects a minimal
protocol client (UNIX socket for DAP, HTTP `/json` + WebSocket for CDP), sets a
breakpoint, and asserts the JVMTI stop surfaces with the right frame and locals.

These files are omitted on non-JRuby engines.

```console
$ jruby -S rake compile          # debug.jar
$ jruby -S rake compile_agent    # native JVMTI agent (optional; needs a JDK)
$ jruby -S rake package_agent    # platform-named agent for the gem (CI release)
$ jruby -S rake test_jruby       # runs the JRuby test files
```

`.github/workflows/jruby.yml` runs three jobs on every push/PR: **test** (the
matrix above × {ubuntu, macos} — `rake test_jruby`, including the DAP/CDP front-end
tests), **package-agent** (builds + uploads the per-OS/arch agent and asserts it
resolves via `AgentBuilder.prebuilt`), and **build-on-demand-smoke** (a clean tree
with no prebuilt agent, so `rdbg` must compile it from source, then drives a real
`binding.break` session end-to-end — the `install → build → debug` path).

## Known shortcomings (JVMTI tier)

These are inherent to how JRuby compiles Ruby to the JVM and how JVMTI exposes
it. Keep them in mind before relying on the tier in a given scenario.

* **Interpreted code can't be trapped.** Small methods and methods in
  `require`d files are run by JRuby's interpreter (AST), not compiled to a JVM
  method with a line table — even under `-Xcompile.mode=FORCE`. A breakpoint
  there never binds (`DEBUGGER__::JVMTI.bound?(id)` is false) and the debugger
  warns. The main script and methods JRuby compiles do work. For interpreted
  lines, use the `--debug` TracePoint tier (run without the agent).
* **Block-line breakpoints are imprecise.** A breakpoint inside a block maps to
  the block's enclosing line and block parameters are not captured, so
  block-local conditions don't evaluate. Set the breakpoint on a method-level
  line instead.
* **Locals follow the JVM local-variable table's live ranges.** A variable may
  not appear before its first assignment's range; and `eval`-ing an assignment
  to a local does not propagate back to the real frame (reads work, writes
  don't). An optional/keyword parameter the caller *omits* holds JRuby's internal
  `UndefinedValue` sentinel in its slot (inspecting it throws); `AgentBridge`
  drops it, so such a parameter is simply absent from locals and the backtrace
  rather than shown — like an unbound local on CRuby.
* **Backtrace parameter values at method entry / for blocks.** `Klass#meth(arg=val)`
  is derived from the JVMTI-captured locals (see "What works"). Two cases still
  show no value: a stop *exactly at the `def` line* (the prologue hasn't copied
  the incoming args into their slots yet, so they aren't live) and **block**
  parameters (a block stop maps to the enclosing method frame; see above).
  Method **body**-line stops show all passed parameters.
* **No stop-the-world.** Other threads keep running while one thread is stopped
  (see the M6.4 investigation below).
* **`binding.break` stepping caveat.** `binding.break` / `binding.b` now stop on
  the pure JVMTI tier (no `--debug`) — see "binding.break on the JVMTI tier"
  below. One residual limitation: after the initial stop, *stepping* (`s`/`n`)
  within that same `binding.break` method shows no locals for it, because the
  agent can't read the JVM local-variable table of a method that was already
  executing when the oneshot was added. The first stop has full locals (from the
  injected real binding); stepping into a freshly-entered method restores them.

## M6.4 investigation: stop-the-world (attempted, reverted)

Stop-the-world — pausing other user threads while one thread is stopped — was
built end-to-end and then **reverted** because the integration deadlocks. This
section records the design, what worked, and exactly why, so a future attempt
doesn't start from scratch.

### Why the gem's own mechanism doesn't apply

On CRuby/`--debug`, the gem pauses other threads with a process-global `:line`
TracePoint (`Session#thread_stopper`) that makes each other thread run
`ThreadClient#on_pause` when it next hits a line. On the JVMTI tier there is no
`--debug`, so that TracePoint never fires and worker threads are never even
registered as `ThreadClient`s (no `:thread_begin` events either). So the tier
needs a different mechanism: JVMTI `SuspendThread`/`ResumeThread`.

### What was built (and worked in isolation)

* Agent natives `nSuspendOthers([Ljava/lang/Thread;)V` / `nResumeAll()V`, plus
  the `can_suspend` capability; suspended threads tracked as JNI global refs and
  resumed on continue.
* `Agent.suspendOthers(Thread[])` / `resumeAll()`, and Ruby
  `DEBUGGER__::JVMTI.suspend_others(threads)` / `resume_others`.
* Ruby `Thread` → backing `java.lang.Thread` via
  `JRuby.reference(t).java_send(:getNativeThread)` (the method is overloaded, so
  the zero-arg form must be dispatched explicitly with `java_send`).
* Wired into `Session#stop_all_threads` / `restart_all_threads` (the gem's own
  subsession hooks), gated on the tier, with an escape hatch env var.

**In isolation it works:** suspending *only* a known worker thread and then
sleeping on the main thread froze the worker's shared counter exactly (measured
delta = 0). The native suspend/resume path is correct.

### Why it was reverted — the deadlock

The blocker is **identifying the safe set of threads to suspend**. Because the
gem doesn't track worker threads on this tier, the set has to be derived from
`Thread.list`. At an actual stop, `Thread.list` contains more than the user's
worker threads:

* infrastructure threads such as `Finalizer`, and
* a **transient console/IO thread that only exists during the stop** (not
  present when you enumerate threads before the breakpoint).

Suspending that transient console/IO thread hangs the session: the console can
no longer read the next command (tracing showed `stop_all_threads` suspending 3
threads, then no further progress). Suspending `Finalizer` is independently
unsafe. This is the same self-debug deadlock class that made the in-process JDI
approach unviable (see Part A of the plan): hard-suspending a thread that holds a
lock the debugger itself needs.

Excluding the debugger's known management threads (`@session_server`,
`@ui.reader_thread`) and `@th_clients` marked management was **not sufficient** —
the problematic thread isn't tracked there, and the transient thread varies per
run, so a static denylist is fragile.

### What a future attempt needs

* A **reliable enumeration of just the user's Ruby worker threads**, e.g. via
  JRuby's thread service (`runtime.getThreadService.getActiveRubyThreads`) mapped
  to `java.lang.Thread`s, rather than `Thread.list`; plus an explicit denylist of
  JVM/JRuby infra threads (`Finalizer`, `Reference Handler`, `Signal Dispatcher`,
  the agent/console/IO threads, JIT/GC threads).
* Verification that no suspended thread holds a lock the console path
  (reline/IO/`puts`) needs — ideally suspend lazily/cooperatively (ask threads to
  park at a safe point) instead of hard `SuspendThread`, or only suspend threads
  that are demonstrably running user Ruby code.
* A **multi-threaded test soak** (the regression that bit here only appears with a
  live worker thread and only intermittently, because the transient thread is
  timing-dependent). The reverted code froze a worker counter correctly in the
  best case but hung in the general case.

Until then, other threads keep running during a stop. For multi-threaded
debugging on JRuby, the `--debug` TracePoint tier (no agent) provides working
stop-the-world.
