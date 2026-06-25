package org.ruby.debug.jvmti;

import org.jruby.Ruby;
import org.jruby.RubyModule;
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

    // Invoke DEBUGGER__.<method> with raw args, converting String/Integer to
    // Ruby objects (IRubyObject passed through, anything else -> nil).
    private static void call(String method, Object... rawArgs) {
        try {
            Ruby runtime = Ruby.getGlobalRuntime();
            if (runtime == null) return;
            RubyModule debugger = runtime.getModule("DEBUGGER__");
            if (debugger == null) return;
            IRubyObject[] args = new IRubyObject[rawArgs.length];
            for (int i = 0; i < rawArgs.length; i++) {
                Object a = rawArgs[i];
                if (a instanceof IRubyObject) args[i] = (IRubyObject) a;
                else if (a instanceof String)  args[i] = runtime.newString((String) a);
                else if (a instanceof Integer) args[i] = runtime.newFixnum((Integer) a);
                else if (a instanceof Long)    args[i] = runtime.newFixnum((Long) a);
                else                           args[i] = runtime.getNil();
            }
            debugger.callMethod(runtime.getCurrentContext(), method, args);
        } catch (Throwable t) {
            // Never let an exception propagate back into the JVMTI callback.
            System.err.println("[jvmti] AgentBridge." + method + " error: " + t);
        }
    }

    /**
     * Stop point reached at file:line; begins a fresh stack report. bpId is the
     * breakpoint that fired (>0), or -1 for a step stop.
     */
    public static void onStackBegin(String file, int line, int bpId) {
        call("__jvmti_stack_begin", file, line, bpId);
    }

    /** One Ruby frame: stack depth, source file, line, method name. */
    public static void onFrame(int depth, String file, int line, String method) {
        call("__jvmti_frame", depth, file, line, method);
    }

    /** One Ruby local of the current frame: the live IRubyObject from its slot. */
    public static void onLocal(int depth, String name, Object value) {
        // An optional/keyword parameter the caller didn't pass holds JRuby's
        // internal UndefinedValue sentinel in its slot (not a real value). It is
        // an IRubyObject but any Ruby dispatch on it (e.g. #inspect) throws, so
        // drop it here -- the variable is simply "not set", as CRuby reports it.
        if (value instanceof org.jruby.ir.operands.UndefinedValue) return;
        call("__jvmti_frame_local", depth, name, value);
    }

    /** Stack report complete; the debugger may now stop. */
    public static void onStackEnd() {
        call("__jvmti_stack_end");
    }
}
