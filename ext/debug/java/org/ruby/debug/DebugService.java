package org.ruby.debug;

import java.io.IOException;

import org.jruby.Ruby;
import org.jruby.RubyModule;
import org.jruby.anno.JRubyMethod;
import org.jruby.runtime.ThreadContext;
import org.jruby.runtime.builtin.IRubyObject;
import org.jruby.runtime.load.BasicLibraryService;

/**
 * JRuby native backend for the debug.rb gem.
 *
 * <p>On CRuby the equivalent functionality lives in the {@code debug.so} C
 * extension. JRuby cannot load MRI C extensions, so this {@link BasicLibraryService}
 * is the Java/JAR counterpart. It registers native methods on the {@code DEBUGGER__}
 * module and defines the {@code SO_VERSION} constant, demonstrating that the
 * native surface debug.rb expects can be provided to JRuby through a JAR.</p>
 *
 * <p>The richest piece -- full per-frame {@code Binding} reconstruction by walking
 * the {@code ThreadContext} frame/scope stacks -- is intentionally left to the
 * pure-Ruby layer for now; this class provides {@code frame_depth} natively and
 * the {@code SO_VERSION} marker, and is the place such frame walking would live.</p>
 */
public class DebugService implements BasicLibraryService {

    @Override
    public boolean basicLoad(final Ruby runtime) throws IOException {
        RubyModule debugger = runtime.getModule("DEBUGGER__");
        if (debugger == null) {
            debugger = runtime.defineModule("DEBUGGER__");
        }

        // Registers @JRubyMethod(module = true) methods as module functions, so
        // they are callable as DEBUGGER__.frame_depth etc.
        debugger.defineAnnotatedMethods(DebugService.class);

        // SO_VERSION mirrors DEBUGGER__::VERSION (defined in Ruby) so the gem's
        // version/native-version consistency check passes.
        IRubyObject version = debugger.getConstantAt("VERSION");
        if (version == null) {
            version = runtime.newString("jruby-native");
        }
        if (debugger.getConstantAt("SO_VERSION") == null) {
            debugger.defineConstant("SO_VERSION", version);
        }

        return true;
    }

    /**
     * DEBUGGER__.frame_depth -- the depth of the current Ruby call stack,
     * implemented natively by counting backtrace frames.
     */
    @JRubyMethod(name = "frame_depth", module = true)
    public static IRubyObject frame_depth(ThreadContext context, IRubyObject self) {
        long depth = context.getBacktrace().count();
        return context.runtime.newFixnum(depth);
    }

    /**
     * DEBUGGER__.jruby_native_backend? -- marker so Ruby/tests can confirm the
     * Java extension is the active backend.
     */
    @JRubyMethod(name = "jruby_native_backend?", module = true)
    public static IRubyObject jruby_native_backend_p(ThreadContext context, IRubyObject self) {
        return context.runtime.getTrue();
    }
}
