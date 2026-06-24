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

On JRuby, `rdbg` resolves the agent via `DEBUGGER__::JVMTI::AgentBuilder`: a
prebuilt one (next to `lib/debug/`, in `tmp/`, or `RUBY_DEBUG_JVMTI_AGENT`), a
previously-cached build (`$XDG_CACHE_HOME/debug/`), or it **builds it on demand**
from the source shipped in the gem (needs a C++ compiler + a JDK with `jvmti.h`).
It then relaunches with `-J-agentpath:… -Xjit.threshold=0` (the latter
force-compiles Ruby methods so they carry JVM line/local tables). If the agent
can't be built, `rdbg` falls back to the TracePoint tier and adds `--debug`
automatically. To prebuild explicitly: `jruby -S rake compile_agent`.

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
don't evaluate (use a method-level line). Stop-the-world for other threads and
per-platform agent packaging are not yet done (M6.4–M6.5).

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
gem otherwise.

## Tests

`test/jruby/jruby_backend_test.rb` covers the backend surface, the engine
capability flags, the negative cases (unsupported iseq/`:script_compiled`), and
end-to-end console smoke tests (`binding.break`, stepping, eval, backtrace).

`test/jruby/jvmti_test.rb` covers the JVMTI tier: the control channel
(dynamic/pending breakpoints, locals, outer-frame locals, step into/over,
multiple/removed breakpoints, `Frame#binding` eval), **console integration**
(`b file:line` -> stop -> `bt`/`p`/`frame N; p <outer_local>`/`s`/`c`), and
negative cases (agent-absent graceful degradation, unknown breakpoint id,
dead-line breakpoint, interpreted-line reported unbound, contained handler
exception, line validation). It self-builds the agent and omits when JRuby/JDK
headers/compiler are unavailable.

Both files are omitted on non-JRuby engines.

```console
$ jruby -S rake compile          # debug.jar
$ jruby -S rake compile_agent    # native JVMTI agent (optional; needs a JDK)
$ jruby -S rake test_jruby       # runs both test files
```
