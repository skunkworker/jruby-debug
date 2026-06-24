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
end-to-end console smoke tests (`binding.break`, stepping, eval, backtrace). The
whole file is omitted on non-JRuby engines.

```console
$ jruby -S rake compile
$ jruby -S rake test_jruby
```
