package org.ruby.debug.jvmti;

/**
 * Ruby -> agent control channel (M5).
 *
 * <p>The native JVMTI agent (ext/debug/jvmti/debug_jvmti.c) wires the {@code n*}
 * native methods below via {@code RegisterNatives} when this class is prepared.
 * They let the Ruby debugger drive the agent at runtime -- adding/removing
 * breakpoints and controlling single-stepping -- instead of the old hardcoded
 * {@code file=,line=} agent option.</p>
 *
 * <p>When the agent is not loaded (plain JRuby run, or CRuby), the class still
 * loads but the native methods are unlinked; {@link #isAvailable()} returns
 * false and the debugger falls back to the TracePoint tier. Every entry point is
 * guarded so a missing agent degrades gracefully rather than raising
 * {@link UnsatisfiedLinkError} into Ruby.</p>
 */
public final class Agent {
    private Agent() {}

    // Step modes, mirrored in the native agent.
    public static final int STEP_INTO = 0;
    public static final int STEP_OVER = 1;
    public static final int STEP_OUT  = 2;

    // --- raw native methods (linked by the agent's RegisterNatives) ---------
    private static native boolean nAvailable();
    private static native int     nAddBreakpoint(String file, int line);
    private static native boolean nRemoveBreakpoint(int id);
    private static native boolean nBreakpointBound(int id);
    private static native void    nClearAllBreakpoints();
    private static native void    nSetSkipPrefix(String prefix);
    private static native void    nEnableStep(int mode);
    private static native void    nDisableStep();
    private static native long    nCountInstances(String className);
    private static native String  nHeapHistogram(int topN);

    private static volatile boolean linked = false;

    /**
     * Whether the native JVMTI agent is loaded and its control channel is live.
     * Safe to call always: if the natives are not registered this returns false
     * instead of throwing.
     */
    public static boolean isAvailable() {
        if (linked) return true;
        try {
            boolean ok = nAvailable();
            linked = ok;
            return ok;
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    /** Add a breakpoint at file:line. Returns a positive id, or -1 on failure. */
    public static int addBreakpoint(String file, int line) {
        if (!isAvailable()) return -1;
        try {
            return nAddBreakpoint(file, line);
        } catch (UnsatisfiedLinkError e) {
            return -1;
        }
    }

    /** Remove a previously added breakpoint by id. Returns false if unknown. */
    public static boolean removeBreakpoint(int id) {
        if (!isAvailable()) return false;
        try {
            return nRemoveBreakpoint(id);
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    /**
     * Whether breakpoint `id` is bound to JVM bytecode (vs. pending). A
     * breakpoint in interpreted code -- which JRuby never compiles to a JVM
     * method with a line table -- stays unbound and cannot fire on this tier.
     */
    public static boolean breakpointBound(int id) {
        if (!isAvailable()) return false;
        try {
            return nBreakpointBound(id);
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    /** Remove all breakpoints. */
    public static void clearAll() {
        if (!isAvailable()) return;
        try {
            nClearAllBreakpoints();
        } catch (UnsatisfiedLinkError e) {
            // no-op
        }
    }

    /**
     * Tell the agent which path prefix is debugger-internal. Frames under it are
     * never a stop point for stepping, so `step` lands on the next user line
     * instead of inside the debugger's own upcall.
     */
    public static void setSkipPrefix(String prefix) {
        if (!isAvailable()) return;
        try {
            nSetSkipPrefix(prefix);
        } catch (UnsatisfiedLinkError e) {
            // no-op
        }
    }

    /** Begin single-stepping the current thread with the given STEP_* mode. */
    public static void step(int mode) {
        if (!isAvailable()) return;
        try {
            nEnableStep(mode);
        } catch (UnsatisfiedLinkError e) {
            // no-op
        }
    }

    /** Stop single-stepping the current thread (e.g. on `continue`). */
    public static void stopStepping() {
        if (!isAvailable()) return;
        try {
            nDisableStep();
        } catch (UnsatisfiedLinkError e) {
            // no-op
        }
    }

    /**
     * Live instance count of the loaded JVM class named {@code className} (dotted
     * FQN, e.g. "org.jruby.RubyString"), by walking the heap via JVMTI -- a
     * capability JRuby's disabled ObjectSpace otherwise denies. Returns -1 if the
     * agent isn't available or no such class is loaded.
     */
    public static long countInstances(String className) {
        if (!isAvailable()) return -1;
        try {
            return nCountInstances(className);
        } catch (UnsatisfiedLinkError e) {
            return -1;
        }
    }

    /**
     * Heap class histogram: the {@code topN} classes with the most live
     * instances, as "count\tbytes\tLsignature;" lines. Returns null if the agent
     * isn't available.
     */
    public static String heapHistogram(int topN) {
        if (!isAvailable()) return null;
        try {
            return nHeapHistogram(topN);
        } catch (UnsatisfiedLinkError e) {
            return null;
        }
    }
}
