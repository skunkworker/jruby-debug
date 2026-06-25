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

Done so far: M1–M6.3b, M6.5 (build-on-demand packaging), M6.6 (parity audit),
plus follow-ups #1 (`binding.break` on the JVMTI tier), #3 (DAP/VS Code), and #5
(CDP / Chrome DevTools). (An earlier, separate #1 — backtrace param values — also
landed.)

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

### 2. Backtrace parameter values — polish *(largely done in #1)*
Method-level frames already show `Klass#meth(arg=val)`. Remaining: a value is
missing at a *method-entry* stop (the parameter slot isn't live yet) and block
parameters aren't captured. Could special-case method-entry by reading the
incoming-argument slots, or accept and document.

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

### 4. Per-OS/arch prebuilt agent artifacts (packaging)
Build-on-demand (`AgentBuilder`) covers the common case, but `gem install` on a
box without a C++ toolchain or JDK headers falls back to the TracePoint tier.
**Next:** a CI matrix that builds `libdebug_jvmti.{dylib,so}` per OS/arch and
ships them (or a `java`-platform variant that bundles them), with the
build-on-demand path as the fallback.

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

### 6. Java-awareness features (the differentiators)
Capabilities the CRuby debugger categorically cannot have, sketched in the plan's
Part B:
- **Field watchpoints** via JVMTI `SetFieldModificationWatch` — a real `watch`
  with no polling.
- **Heap / reference analysis**: retained size, GC-root chains
  (`whoreferences`), instances-of.
- **Ruby↔Java unified stepping** and Java exception breakpoints.
These are exploratory and would distinguish the JRuby debugger rather than just
match CRuby.

### 7. CI hardening
`.github/workflows/jruby.yml` builds the agent on jruby-9.4/10.0/10.1 + JDK 21
and runs both tiers. **Next:** a Linux agent-build + `rdbg app.rb` smoke in a
clean container so the install → build-on-demand → debug path is verified
end-to-end, and confirm the DAP test runs on CI.

## Recommended order

With **5 (CDP)** and **1 (`binding.break`)** done, the remaining contained,
shippable items are **4 (per-OS/arch prebuilt agents)** and **7 (CI hardening)** —
both make the tier easier to *install and trust* rather than adding capability.
Hold **3 (stop-the-world)** until there's a concrete multi-threaded use case
(deadlock risk is documented). **6 (Java-awareness)** is the long-term
differentiator.
