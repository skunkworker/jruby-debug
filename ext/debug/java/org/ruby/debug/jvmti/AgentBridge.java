package org.ruby.debug.jvmti;

import org.jruby.Ruby;
import org.jruby.RubyModule;
import org.jruby.runtime.ThreadContext;
import org.jruby.runtime.builtin.IRubyObject;

/**
 * Bridge called by the native JVMTI agent (ext/debug/jvmti/debug_jvmti.c) from
 * its Breakpoint callback. Runs on the user thread at the stop point, so it can
 * enter the Ruby debugger in-process where the real binding is available.
 *
 * The agent invokes {@link #onBreakpoint} via JNI (CallStaticVoidMethod). This
 * forwards to DEBUGGER__.__jvmti_hit(file, line), which reuses the gem's existing
 * suspend/console flow.
 */
public final class AgentBridge {
    private AgentBridge() {}

    private static void call(String method, IRubyObject[] args) {
        try {
            Ruby runtime = Ruby.getGlobalRuntime();
            if (runtime == null) return;
            RubyModule debugger = runtime.getModule("DEBUGGER__");
            if (debugger == null) return;
            debugger.callMethod(runtime.getCurrentContext(), method, args);
        } catch (Throwable t) {
            // Never let an exception propagate back into the JVMTI callback.
            System.err.println("[jvmti] AgentBridge." + method + " error: " + t);
        }
    }

    /** Stop point reached at file:line; begins a fresh stack report. */
    public static void onStackBegin(String file, int line) {
        Ruby r = Ruby.getGlobalRuntime();
        call("__jvmti_stack_begin", new IRubyObject[]{ r.newString(file), r.newFixnum(line) });
    }

    /** One Ruby frame: stack depth, source file, line, method name. */
    public static void onFrame(int depth, String file, int line, String method) {
        Ruby r = Ruby.getGlobalRuntime();
        call("__jvmti_frame", new IRubyObject[]{
            r.newFixnum(depth), r.newString(file), r.newFixnum(line), r.newString(method) });
    }

    /** One Ruby local of the current frame: the live IRubyObject from its slot. */
    public static void onLocal(int depth, String name, Object value) {
        Ruby r = Ruby.getGlobalRuntime();
        IRubyObject v = (value instanceof IRubyObject) ? (IRubyObject) value : r.getNil();
        call("__jvmti_frame_local", new IRubyObject[]{ r.newFixnum(depth), r.newString(name), v });
    }

    /** Stack report complete; the debugger may now stop. */
    public static void onStackEnd() {
        call("__jvmti_stack_end", new IRubyObject[]{});
    }
}
