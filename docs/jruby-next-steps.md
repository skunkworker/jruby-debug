# JRuby port — next steps

Forward-looking roadmap for the JRuby support in this gem. For *what already
works* and the design, see [`JRUBY.md`](../JRUBY.md); this file is only the
backlog. Ordered by value-to-effort.

## Current state (baseline)

Two JRuby tiers exist:

- **TracePoint tier** (`:java` / `:ruby`) — the shipped default. Needs
  `jruby --debug`; uses a process-global `:line` TracePoint for breakpoints.
- **JVMTI tier** — opt-in native agent (`ext/debug/jvmti/debug_jvmti.c`),
  auto-built/loaded by `rdbg` on JRuby. Gives targeted breakpoints, full console
  (`bt`/`frame`/`up`/`down`/`p`/`info`/`list`), **outer-frame locals**, step
  into/over/finish, conditional + oneshot breakpoints, backtrace parameter
  values, and **DAP / VS Code** — all without `--debug`.

Done so far: milestones M1–M6.6, plus DAP/VS Code. Of the backlog below,
**items 1, 2, 4, 5, and 7 are done** (`binding.break` on the JVMTI tier, backtrace
param polish, per-OS/arch prebuilt agents, CDP / Chrome DevTools, CI hardening),
and **6 (Java-awareness) is in progress** — its live-heap queries (`info
instances` and `info heap`) have landed. **Remaining: 3 (stop-the-world, on hold)
and the rest of 6** (reference analysis, field watchpoints, unified stepping).

Known gaps carried in `JRUBY.md`: interpreted-line breakpoints, block-line
breakpoints, write-back of `eval`'d locals, stop-the-world (M6.4, attempted +
reverted), and console-native `binding.break` (#2, attempted + reverted).

## Backlog

### 1. `binding.break` on the JVMTI tier — **done**
`binding.break` / `binding.b` / `debugger` now stop on the pure JVMTI tier (no
`--debug`), with full locals/`eval`/`info locals`/backtrace params at the stop,
plus `do:`/`pre:` commands, loop re-firing, and `up_level`. See `JRUBY.md`
"binding.break on the JVMTI tier".

The two problems that sank the first attempt were solved as the design suggested:
- **Call-site resolution.** The JRuby path resolves the user frame with
  `caller_locations(up_level + 1, 1)` and sets the oneshot on its next line,
  rather than CRuby's trampoline-through-the-debugger's-own-line + frame-skip
  (which can't bind — `session.rb` is interpreted). Gated on `JRUBY_JVMTI_TIER`,
  and the CRuby statement is kept byte-for-byte on one line (it is
  position-sensitive); `debugger_method_test` + the console suite stay green on
  CRuby.
- **LVT-less current frame.** The real caller binding stashed by `Kernel#debugger`
  is injected for the top frame at the stop (`ThreadClient#suspend`), but only
  when `up_level == 0` (otherwise it is the wrong frame; the ancestor's locals
  then come from the agent).

Residual gap (documented under `JRUBY.md` "Known shortcomings"): *stepping* within
the `binding.break` method itself shows no locals for that frame, because the
agent can't read the JVM local-variable table of a method that was already
executing when the oneshot was added. The initial stop has full locals.

### 2. Backtrace parameter values — polish — **done**
Method **body**-line stops show `Klass#meth(arg=val)` for all passed parameters.
The polish here fixed a real bug: an optional/keyword parameter the caller omits
holds JRuby's internal `UndefinedValue` sentinel in its slot, and inspecting it
**threw a Java exception** that corrupted both the backtrace and `info locals`.
`AgentBridge.onLocal` now drops the sentinel (Java-side `instanceof`), so such a
parameter is simply absent (as an unbound local is on CRuby).

Two cases remain *by design* (documented in `JRUBY.md` "Known shortcomings") and
were left rather than chase a fragile, single-platform agent change: a stop
*exactly at the `def` line* shows no arg values (the JIT prologue hasn't copied
the incoming args into their IRubyObject slots yet, so JVMTI can't read them —
`info locals` is empty there too), and **block** parameters aren't captured (a
block stop maps to the enclosing method frame). Reading raw incoming-argument
slots in the C agent would address the first, but it's risky relative to the value
and only testable on one OS/arch in this environment.

### 3. Stop-the-world (M6.4, retry)
**Status:** the JVMTI suspend primitive is built and works in isolation, but the
integration deadlocks (`JRUBY.md` "M6.4 investigation"). The blocker is reliably
identifying *only* the user worker threads: `Thread.list` includes infra threads
(`Finalizer`) and a transient console/IO thread whose suspension hangs the
console.
**Next:** enumerate user threads via JRuby's thread service
(`runtime.getThreadService.getActiveRubyThreads`) mapped to `java.lang.Thread`s,
plus an explicit infra denylist; prefer cooperative parking over hard
`SuspendThread`; gate behind a multi-threaded soak test. Only worth it once
multi-threaded JRuby debugging is in demand.

### 4. Per-OS/arch prebuilt agent artifacts (packaging) — **done**
`AgentBuilder` now resolves a per-OS/arch prebuilt binary
(`lib/debug/libdebug_jvmti-<arch>-<os>.<ext>`, slug from `host_cpu`/`host_os` =
the JVM's `os.arch`/OS) ahead of build-on-demand, exposed as an ordered
`#search_paths`. `rake package_agent` builds that platform-named binary;
`debug.gemspec` bundles any `lib/debug/libdebug_jvmti-*.{dylib,so}` into the
`java`-platform gem (gitignored so they're never committed); the release CI matrix
(see #7) produces them per target. A user on a shipped platform gets the JVMTI
tier with no toolchain; everyone else still falls back to build-on-demand.
Resolution + slug + precedence are unit-tested in `jruby_backend_test.rb`.

### 5. CDP (Chrome DevTools) on JRuby — **done**
The DAP fixes (UNIXServer, optional `irb/completion`) also carry the CDP
front-end (`server_cdp.rb`), which shares `server.rb`. Verified end-to-end on the
JVMTI tier by `test/jruby/jvmti_cdp_test.rb` (the CDP analogue of
`jvmti_dap_test.rb`): GET `/json` discovery → WebSocket upgrade → boot handshake
→ `Debugger.setBreakpointByUrl` → a JVMTI stop surfaces as `Debugger.paused`
with the stopped Ruby frame in `callFrames` and the frame's locals via
`Runtime.getProperties`. No CDP-specific JRuby fix was needed. One behavioural
difference from CRuby: `rdbg -O` does **not** stop at program entry on the JVMTI
tier (no `--debug` TracePoint to land the initial stop) — the program runs to the
first JVMTI breakpoint instead.

### 6. Java-awareness features (the differentiators) — **in progress**
Capabilities the CRuby debugger categorically cannot have, sketched in the plan's
Part B.

**Done — live-heap queries (instances-of + class histogram).**
`info instances <JVM FQN>` reports a live instance count, and `info heap [N]`
reports the top-N classes by live instance count (and total shallow bytes), both
read straight from the heap via JVMTI `IterateThroughHeap` (agent
`nCountInstances` / `nHeapHistogram` → `Agent.*` → `JVMTI.count_instances` /
`heap_histogram` → `Session#show_jvmti_instances` / `#show_jvmti_heap`). These
matter on JRuby specifically because `ObjectSpace` is disabled by default, so the
counts are otherwise unavailable. They count **JVM types** (every Ruby object of a
user class shares `org.jruby.RubyObject`, since Ruby ivars aren't distinct JVM
fields), so they're for JRuby core types and your own Java classes, not
per-Ruby-class instances. Both are bounded/synchronous — no events or thread
suspension, the lowest-risk slice.

**Remaining ideas, roughly by effort:**
- **Field watchpoints** via JVMTI `SetFieldModificationWatch`. Note the caveat
  found while doing the above: a Ruby `@ivar` is *not* a distinct JVM field
  (JRuby stores ivars in a dynamic table / `var0..var9` slots), so this watches
  **Java** fields cleanly but can't straightforwardly back a Ruby `watch @ivar`.
- **Reference analysis**: GC-root chains / retained size (`whoreferences`) via
  `FollowReferences` — more involved (reference graph walk + object→Ruby mapping).
- **Ruby↔Java unified stepping** and **Java exception breakpoints** — the latter
  is noisy/risky on JRuby (every Ruby `raise`, `break`, `next` is a Java exception
  event), so it needs careful class-name filtering and perf care.

Each new piece is macOS-tested only for now (see `JRUBY.md` "Platform support").

### 7. CI hardening — **done**
`.github/workflows/jruby.yml` now runs three jobs: **test** (jruby-9.4/10.0/10.1 ×
{ubuntu, macos} — `rake test_jruby`, which includes the DAP and CDP front-end
tests via the `test/jruby/*_test.rb` glob), **package-agent** (per-OS/arch matrix:
`rake package_agent`, asserts the binary resolves via `AgentBuilder.prebuilt`, and
uploads it as an artifact — the #4 release piece), and **build-on-demand-smoke** (a
clean tree with *no* prebuilt agent, so `rdbg` must compile it from source, then
drives a real `binding.break` session — verifying the `install → build → debug`
path end-to-end). The smoke's shell asserts were validated locally against real
`rdbg` output; the matrix itself can only be exercised on GitHub Actions.

## Recommended order

Items 1, 2, 4, 5, and 7 are done — the tier now has `binding.break`, DAP, and CDP,
ships prebuilt per-platform agents with a CI matrix, and is verified end-to-end.
**6 (Java-awareness)** is now the active focus and its first feature — a heap
instance count (`info instances`) — has landed; continue with the remaining
Java-awareness ideas in that item (reference analysis is the next clear value
step; field watchpoints are cleanest for Java fields, not Ruby ivars). Hold
**3 (stop-the-world)** until there's a concrete multi-threaded use case (deadlock
risk is documented). New Java-awareness work is macOS-tested only for now
(`JRUBY.md` "Platform support").
