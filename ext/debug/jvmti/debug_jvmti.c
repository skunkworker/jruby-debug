/*
 * debug.rb JVMTI agent.
 *
 * Provides what JRuby's TracePoint fallback cannot: targeted, cheap breakpoints
 * at specific Ruby file:lines, implemented at the JVM level. The Breakpoint
 * callback runs ON the user thread at the stop point (like a TracePoint handler),
 * so the Ruby side captures the real stop in-process with no cross-thread
 * inspection and no self-debug deadlock.
 *
 * Two directions of communication:
 *   - agent -> Ruby: at a stop, stream the Ruby stack (frames + per-frame locals
 *     read from JVM slots) to org.ruby.debug.jvmti.AgentBridge, which forwards to
 *     DEBUGGER__.__jvmti_* . The stop handler runs the debugger console ON this
 *     (stopped) thread and returns when the user continues/steps.
 *   - Ruby -> agent (M5 control channel): RegisterNatives wires the native methods
 *     of org.ruby.debug.jvmti.Agent so Ruby drives breakpoints and stepping at
 *     runtime (addBreakpoint/removeBreakpoint/enableStep/disableStep), replacing
 *     the old hardcoded file=,line= agent option.
 *
 * Build (macOS):
 *   cc -x c++ -std=c++11 -shared -fPIC \
 *      -I"$JH/include" -I"$JH/include/darwin" \
 *      -o libdebug_jvmti.dylib ext/debug/jvmti/debug_jvmti.c
 * Run:
 *   jruby -J-agentpath:/abs/libdebug_jvmti.dylib -Xjit.threshold=0 app.rb
 * (file=,line= options are still honored for the standalone spike.)
 */
#include <jvmti.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

static jvmtiEnv *g_jvmti = NULL;
static int g_dbg = 0;  /* JVMTI_DEBUG=1 -> verbose agent tracing */
#define DBG(...) do { if (g_dbg) fprintf(stderr, __VA_ARGS__); } while (0)

/* ---- breakpoint registry --------------------------------------------------
 * Ruby owns the logical breakpoint set; the agent mirrors it here so the JVM
 * callbacks are self-contained. A breakpoint is "active" once Ruby adds it and
 * "bound" once a matching class is prepared and SetBreakpoint succeeds (pending
 * until then -- ClassPrepare binds it on load). */
#define MAX_BP 256
typedef struct {
    int       id;            /* Ruby-visible id (>0); 0 == free slot */
    char      file[1024];    /* target Ruby source (suffix-matched) */
    int       line;
    jmethodID method;        /* set when bound */
    jlocation location;      /* set when bound */
    int       bound;
} bp_t;
static bp_t g_bps[MAX_BP];
static int  g_next_id = 1;

/* ---- stepping state -------------------------------------------------------
 * Single-step granularity is one Ruby line. Mode selects depth handling:
 *   0 INTO  -> next Ruby line anywhere
 *   1 OVER  -> next Ruby line at depth <= the depth where the step began
 *   2 OUT   -> next Ruby line at depth <  the depth where the step began */
#define STEP_NONE -1
#define STEP_INTO 0
#define STEP_OVER 1
#define STEP_OUT  2
static int g_step_mode = STEP_NONE;
static int g_step_base_depth = 0;
static int g_step_last_line = -1;
/* `step` is armed from inside the stop handler (which runs on this thread). The
 * handler's own frames must unwind before a step may stop, else we'd stop on the
 * handler's trailing lines. Gate on the total frame count at arm time: ignore
 * step events until the stack drops below it (back out to the user frame). */
static int g_step_arm_frames = 0;
static int g_step_unwound = 1;
/* Clean user Ruby depth captured at the stop point (before the handler runs, so
 * it excludes handler frames); the base for step over/out depth comparisons. */
static int g_stop_depth = 0;

/* Debugger's own lib path; frames under it are "internal" and never a stop
 * point for stepping (otherwise `step` lands inside the debugger's upcall). */
static char g_skip_prefix[1024] = {0};

static void check(jvmtiError err, const char *what) {
    if (err != JVMTI_ERROR_NONE) {
        fprintf(stderr, "[jvmti] ERROR %d at %s\n", (int)err, what);
    }
}

/* Swallow any pending JNI exception (callbacks must not leave one set). */
static inline void clear_ex(JNIEnv *jni) {
    if (jni->ExceptionCheck()) jni->ExceptionClear();
}

/* Map a bytecode location to its Ruby line via the method's line-number table. */
static int line_for(jvmtiEnv *jvmti, jmethodID m, jlocation loc) {
    jint c = 0; jvmtiLineNumberEntry *t = NULL;
    if (jvmti->GetLineNumberTable(m, &c, &t) != JVMTI_ERROR_NONE || !t) return -1;
    int line = -1;
    for (jint i = 0; i < c; i++) {
        if (t[i].start_location <= loc) line = t[i].line_number; else break;
    }
    jvmti->Deallocate((unsigned char *)t);
    return line;
}

/* Is this method's declaring class backed by a .rb source file? */
static int is_ruby_frame(jvmtiEnv *jvmti, jmethodID method, char *file_out, size_t file_cap) {
    jclass klass = NULL;
    if (jvmti->GetMethodDeclaringClass(method, &klass) != JVMTI_ERROR_NONE || !klass) return 0;
    char *src = NULL;
    if (jvmti->GetSourceFileName(klass, &src) != JVMTI_ERROR_NONE || !src) return 0;
    size_t sl = strlen(src);
    int rb = (sl > 3) && (strcmp(src + sl - 3, ".rb") == 0);
    if (rb && file_out) { strncpy(file_out, src, file_cap - 1); file_out[file_cap - 1] = 0; }
    jvmti->Deallocate((unsigned char *)src);
    return rb;
}

/* A user Ruby frame is a Ruby frame not under the debugger's own lib path. */
static int is_user_ruby_frame(jvmtiEnv *jvmti, jmethodID method, char *file_out, size_t file_cap) {
    char fbuf[1024];
    if (!is_ruby_frame(jvmti, method, fbuf, sizeof(fbuf))) return 0;
    if (g_skip_prefix[0] && strncmp(fbuf, g_skip_prefix, strlen(g_skip_prefix)) == 0) return 0;
    if (file_out) { strncpy(file_out, fbuf, file_cap - 1); file_out[file_cap - 1] = 0; }
    return 1;
}

/* Does this class's source file match `target` (suffix / basename match, since
 * JRuby stores a realpath and the user may give a relative path)? */
static int source_matches(jvmtiEnv *jvmti, jclass klass, const char *target) {
    char *src = NULL;
    if (jvmti->GetSourceFileName(klass, &src) != JVMTI_ERROR_NONE || !src) return 0;
    size_t sl = strlen(src), tl = strlen(target);
    int match = (sl <= tl) && (strcmp(target + (tl - sl), src) == 0);
    if (!match) {
        const char *base = strrchr(target, '/');
        base = base ? base + 1 : target;
        match = (strcmp(src, base) == 0) || (strstr(target, src) != NULL);
    }
    jvmti->Deallocate((unsigned char *)src);
    return match;
}

/* Read the Ruby locals of frame at `depth` and hand each to AgentBridge.onLocal. */
static void report_locals(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread, jint depth,
                          jmethodID method, jclass bridge, jmethodID onLocal) {
    jint vcount = 0; jvmtiLocalVariableEntry *vt = NULL;
    if (jvmti->GetLocalVariableTable(method, &vcount, &vt) != JVMTI_ERROR_NONE || !vt) return;
    for (jint k = 0; k < vcount; k++) {
        int is_iruby = vt[k].signature && strstr(vt[k].signature, "IRubyObject") != NULL;
        if (is_iruby && bridge && onLocal && vt[k].name) {
            jobject val = NULL;
            if (jvmti->GetLocalObject(thread, depth, vt[k].slot, &val) == JVMTI_ERROR_NONE) {
                jstring jn = jni->NewStringUTF(vt[k].name);
                jni->CallStaticVoidMethod(bridge, onLocal, (jint)depth, jn, val);
                clear_ex(jni);
                jni->DeleteLocalRef(jn);
                if (val) jni->DeleteLocalRef(val);
            }
        }
        jvmti->Deallocate((unsigned char *)vt[k].name);
        jvmti->Deallocate((unsigned char *)vt[k].signature);
        jvmti->Deallocate((unsigned char *)vt[k].generic_signature);
    }
    jvmti->Deallocate((unsigned char *)vt);
}

/* Try to bind one (still-unbound) breakpoint against an already-prepared class. */
static void bind_in_class(jvmtiEnv *jvmti, jclass klass, bp_t *bp) {
    if (bp->bound || !source_matches(jvmti, klass, bp->file)) return;
    DBG("[jvmti] source matched for bp#%d %s:%d\n", bp->id, bp->file, bp->line);
    jint mcount = 0; jmethodID *methods = NULL;
    if (jvmti->GetClassMethods(klass, &mcount, &methods) != JVMTI_ERROR_NONE) return;
    for (jint i = 0; i < mcount && !bp->bound; i++) {
        jint lcount = 0; jvmtiLineNumberEntry *table = NULL;
        if (jvmti->GetLineNumberTable(methods[i], &lcount, &table) != JVMTI_ERROR_NONE) continue;
        for (jint j = 0; j < lcount; j++) {
            if (table[j].line_number == bp->line) {
                jvmtiError e = jvmti->SetBreakpoint(methods[i], table[j].start_location);
                DBG("[jvmti] SetBreakpoint bp#%d line %d err=%d\n", bp->id, bp->line, (int)e);
                if (e == JVMTI_ERROR_NONE) {
                    bp->method = methods[i];
                    bp->location = table[j].start_location;
                    bp->bound = 1;
                }
                break;
            }
        }
        jvmti->Deallocate((unsigned char *)table);
    }
    jvmti->Deallocate((unsigned char *)methods);
}

/* Scan all loaded classes to bind a breakpoint whose class is already prepared
 * (the common case: the file is required before the user sets the breakpoint). */
static void bind_against_loaded(jvmtiEnv *jvmti, bp_t *bp) {
    jint count = 0; jclass *classes = NULL;
    if (jvmti->GetLoadedClasses(&count, &classes) != JVMTI_ERROR_NONE) return;
    for (jint i = 0; i < count && !bp->bound; i++) bind_in_class(jvmti, classes[i], bp);
    jvmti->Deallocate((unsigned char *)classes);
}

/* Stream the whole Ruby stack (frames + locals) to Ruby, then let Ruby's stop
 * handler run the console on this thread. Returns when the handler returns.
 * bp_id is the breakpoint that fired (>0), or -1 for a step stop. */
static void report_stop(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread,
                        const char *file, int line, int bp_id) {
    jclass bridge = jni->FindClass("org/ruby/debug/jvmti/AgentBridge");
    clear_ex(jni);
    if (!bridge) return;
    jmethodID onFrame = jni->GetStaticMethodID(bridge, "onFrame", "(ILjava/lang/String;ILjava/lang/String;)V");
    jmethodID onLocal = jni->GetStaticMethodID(bridge, "onLocal", "(ILjava/lang/String;Ljava/lang/Object;)V");
    jmethodID onBegin = jni->GetStaticMethodID(bridge, "onStackBegin", "(Ljava/lang/String;II)V");
    jmethodID onEnd   = jni->GetStaticMethodID(bridge, "onStackEnd", "()V");
    clear_ex(jni);
    if (!(onFrame && onLocal && onBegin && onEnd)) return;

    jstring f = jni->NewStringUTF(file);
    jni->CallStaticVoidMethod(bridge, onBegin, f, (jint)line, (jint)bp_id);
    clear_ex(jni);
    jni->DeleteLocalRef(f);

    jint depth_count = 0;
    if (jvmti->GetFrameCount(thread, &depth_count) == JVMTI_ERROR_NONE) {
        char fbuf[1024];
        for (jint d = 0; d < depth_count; d++) {
            jmethodID m = NULL; jlocation loc = 0;
            if (jvmti->GetFrameLocation(thread, d, &m, &loc) != JVMTI_ERROR_NONE) continue;
            if (!is_ruby_frame(jvmti, m, fbuf, sizeof(fbuf))) continue;
            int fline = line_for(jvmti, m, loc);
            char *mn = NULL; jvmti->GetMethodName(m, &mn, NULL, NULL);
            jstring jf = jni->NewStringUTF(fbuf);
            jstring jm = jni->NewStringUTF(mn ? mn : "");
            jni->CallStaticVoidMethod(bridge, onFrame, (jint)d, jf, (jint)fline, jm);
            clear_ex(jni);
            jni->DeleteLocalRef(jf); jni->DeleteLocalRef(jm);
            if (mn) jvmti->Deallocate((unsigned char *)mn);
            report_locals(jvmti, jni, thread, d, m, bridge, onLocal);
        }
    }

    /* onStackEnd runs the Ruby stop handler (console). While it runs, Ruby may
     * call back into Agent.enableStep/addBreakpoint/etc. */
    jni->CallStaticVoidMethod(bridge, onEnd);
    clear_ex(jni);
}

/* Count only user Ruby frames on the thread's stack (logical Ruby depth). */
static int ruby_depth(jvmtiEnv *jvmti, jthread thread) {
    jint n = 0;
    if (jvmti->GetFrameCount(thread, &n) != JVMTI_ERROR_NONE) return 0;
    int depth = 0; char fbuf[1024];
    for (jint d = 0; d < n; d++) {
        jmethodID m = NULL; jlocation loc = 0;
        if (jvmti->GetFrameLocation(thread, d, &m, &loc) != JVMTI_ERROR_NONE) continue;
        if (is_user_ruby_frame(jvmti, m, fbuf, sizeof(fbuf))) depth++;
    }
    return depth;
}

static void JNICALL
cb_class_prepare(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread, jclass klass) {
    if (g_dbg) {
        char *src = NULL;
        if (jvmti->GetSourceFileName(klass, &src) == JVMTI_ERROR_NONE && src) {
            size_t sl = strlen(src);
            if (sl > 3 && strcmp(src + sl - 3, ".rb") == 0)
                fprintf(stderr, "[jvmti] ClassPrepare src=%s\n", src);
            jvmti->Deallocate((unsigned char *)src);
        }
    }
    for (int i = 0; i < MAX_BP; i++) {
        if (g_bps[i].id && !g_bps[i].bound) bind_in_class(jvmti, klass, &g_bps[i]);
    }
}

static void JNICALL
cb_single_step(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread,
               jmethodID method, jlocation location) {
    if (g_step_mode == STEP_NONE) return;
    /* Wait until the stop handler has unwound before allowing a stop. */
    if (!g_step_unwound) {
        jint fc = 0;
        if (jvmti->GetFrameCount(thread, &fc) == JVMTI_ERROR_NONE && fc < g_step_arm_frames)
            g_step_unwound = 1;
        else
            return;
    }
    char fbuf[1024];
    /* Only ever stop on a *user* Ruby line; debugger-internal frames (the upcall
     * path) are stepped through silently. */
    if (!is_user_ruby_frame(jvmti, method, fbuf, sizeof(fbuf))) return;
    int line = line_for(jvmti, method, location);
    if (line < 0 || line == g_step_last_line) return;

    if (g_step_mode != STEP_INTO) {
        int depth = ruby_depth(jvmti, thread);
        if (g_step_mode == STEP_OVER && depth > g_step_base_depth) return;
        if (g_step_mode == STEP_OUT  && depth >= g_step_base_depth) return;
    }

    g_step_last_line = line;
    /* Disable stepping while the console runs; the next command re-enables it. */
    jvmti->SetEventNotificationMode(JVMTI_DISABLE, JVMTI_EVENT_SINGLE_STEP, thread);
    g_step_mode = STEP_NONE;
    g_stop_depth = ruby_depth(jvmti, thread);
    report_stop(jvmti, jni, thread, fbuf, line, -1);
}

static void JNICALL
cb_breakpoint(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread,
              jmethodID method, jlocation location) {
    char fbuf[1024];
    int line = is_ruby_frame(jvmti, method, fbuf, sizeof(fbuf)) ? line_for(jvmti, method, location) : -1;
    g_step_last_line = line;
    g_stop_depth = ruby_depth(jvmti, thread);
    /* Identify which registered breakpoint fired (match method + location). */
    int bp_id = -1;
    for (int i = 0; i < MAX_BP; i++) {
        if (g_bps[i].id && g_bps[i].bound &&
            g_bps[i].method == method && g_bps[i].location == location) {
            bp_id = g_bps[i].id; break;
        }
    }
    report_stop(jvmti, jni, thread, line >= 0 ? fbuf : "", line, bp_id);
}

/* ---- Ruby -> agent native methods (org.ruby.debug.jvmti.Agent) ------------ */

static jboolean JNICALL n_available(JNIEnv *jni, jclass cls) {
    return g_jvmti != NULL ? JNI_TRUE : JNI_FALSE;
}

static jint JNICALL n_addBreakpoint(JNIEnv *jni, jclass cls, jstring jfile, jint line) {
    if (!g_jvmti || !jfile) return -1;
    const char *file = jni->GetStringUTFChars(jfile, NULL);
    if (!file) return -1;
    int slot = -1;
    for (int i = 0; i < MAX_BP; i++) { if (!g_bps[i].id) { slot = i; break; } }
    if (slot < 0) { jni->ReleaseStringUTFChars(jfile, file); return -1; }

    bp_t *bp = &g_bps[slot];
    memset(bp, 0, sizeof(*bp));
    bp->id = g_next_id++;
    bp->line = (int)line;
    strncpy(bp->file, file, sizeof(bp->file) - 1);
    jni->ReleaseStringUTFChars(jfile, file);

    bind_against_loaded(g_jvmti, bp);  /* pending until ClassPrepare otherwise */
    DBG("[jvmti] addBreakpoint id=%d %s:%d bound=%d\n", bp->id, bp->file, bp->line, bp->bound);
    return bp->id;
}

static jboolean JNICALL n_breakpointBound(JNIEnv *jni, jclass cls, jint id) {
    for (int i = 0; i < MAX_BP; i++)
        if (g_bps[i].id == (int)id) return g_bps[i].bound ? JNI_TRUE : JNI_FALSE;
    return JNI_FALSE;
}

static jboolean JNICALL n_removeBreakpoint(JNIEnv *jni, jclass cls, jint id) {
    if (!g_jvmti) return JNI_FALSE;
    for (int i = 0; i < MAX_BP; i++) {
        if (g_bps[i].id == (int)id) {
            if (g_bps[i].bound) g_jvmti->ClearBreakpoint(g_bps[i].method, g_bps[i].location);
            memset(&g_bps[i], 0, sizeof(g_bps[i]));
            return JNI_TRUE;
        }
    }
    return JNI_FALSE;
}

static void JNICALL n_clearAllBreakpoints(JNIEnv *jni, jclass cls) {
    if (!g_jvmti) return;
    for (int i = 0; i < MAX_BP; i++) {
        if (g_bps[i].id && g_bps[i].bound)
            g_jvmti->ClearBreakpoint(g_bps[i].method, g_bps[i].location);
        memset(&g_bps[i], 0, sizeof(g_bps[i]));
    }
}

static void JNICALL n_setSkipPrefix(JNIEnv *jni, jclass cls, jstring jprefix) {
    g_skip_prefix[0] = 0;
    if (!jprefix) return;
    const char *p = jni->GetStringUTFChars(jprefix, NULL);
    if (p) { strncpy(g_skip_prefix, p, sizeof(g_skip_prefix) - 1); jni->ReleaseStringUTFChars(jprefix, p); }
    DBG("[jvmti] skip prefix = %s\n", g_skip_prefix);
}

static void JNICALL n_enableStep(JNIEnv *jni, jclass cls, jint mode) {
    if (!g_jvmti) return;
    jthread thread = NULL;
    if (g_jvmti->GetCurrentThread(&thread) != JVMTI_ERROR_NONE || !thread) return;
    g_step_mode = (int)mode;
    g_step_base_depth = g_stop_depth;  /* clean user depth captured at the stop */
    /* g_step_last_line is the line we stopped on; keep it so we move off it. */
    g_step_unwound = 0;
    g_step_arm_frames = 0;
    g_jvmti->GetFrameCount(thread, &g_step_arm_frames);
    g_jvmti->SetEventNotificationMode(JVMTI_ENABLE, JVMTI_EVENT_SINGLE_STEP, thread);
}

static void JNICALL n_disableStep(JNIEnv *jni, jclass cls) {
    if (!g_jvmti) return;
    jthread thread = NULL;
    g_step_mode = STEP_NONE;
    if (g_jvmti->GetCurrentThread(&thread) == JVMTI_ERROR_NONE && thread)
        g_jvmti->SetEventNotificationMode(JVMTI_DISABLE, JVMTI_EVENT_SINGLE_STEP, thread);
}

/* ---- heap query (Java-awareness) ------------------------------------------
 * Count live instances of a JVM class by walking the heap. This is a capability
 * JRuby otherwise denies the debugger: ObjectSpace is disabled by default, so
 * `ObjectSpace.each_object` / instance counts don't work -- but JVMTI sees every
 * live object. Bounded, synchronous, no events/threads suspended. */
static jint JNICALL count_heap_cb(jlong class_tag, jlong size, jlong *tag_ptr,
                                  jint length, void *user_data) {
    (*(jlong *)user_data)++;
    return JVMTI_VISIT_OBJECTS;
}

/* Live instance count of the loaded class named `jname` (dotted FQN, e.g.
 * "org.jruby.RubyString"); the klass filter restricts the walk to exact
 * instances of that class. Returns the count, or -1 if no such class is loaded. */
static jlong JNICALL n_countInstances(JNIEnv *jni, jclass cls, jstring jname) {
    if (!g_jvmti || !jname) return -1;
    const char *name = jni->GetStringUTFChars(jname, NULL);
    if (!name) return -1;

    /* Dotted FQN -> JVM type signature "Lpkg/Class;". */
    char sig[1024];
    size_t n = strlen(name);
    if (n == 0 || n + 3 >= sizeof(sig)) { jni->ReleaseStringUTFChars(jname, name); return -1; }
    sig[0] = 'L';
    for (size_t i = 0; i < n; i++) sig[i + 1] = (name[i] == '.') ? '/' : name[i];
    sig[n + 1] = ';'; sig[n + 2] = 0;
    jni->ReleaseStringUTFChars(jname, name);

    /* Find the already-loaded class with that signature (no force-load). */
    jint ccount = 0; jclass *classes = NULL;
    if (g_jvmti->GetLoadedClasses(&ccount, &classes) != JVMTI_ERROR_NONE) return -1;
    jclass target = NULL;
    for (jint i = 0; i < ccount && !target; i++) {
        char *csig = NULL;
        if (g_jvmti->GetClassSignature(classes[i], &csig, NULL) == JVMTI_ERROR_NONE && csig) {
            if (strcmp(csig, sig) == 0) target = classes[i];
            g_jvmti->Deallocate((unsigned char *)csig);
        }
    }
    if (!target) { g_jvmti->Deallocate((unsigned char *)classes); return -1; }

    jlong count = 0;
    jvmtiHeapCallbacks hcbs; memset(&hcbs, 0, sizeof(hcbs));
    hcbs.heap_iteration_callback = count_heap_cb;
    g_jvmti->IterateThroughHeap(0, target, &hcbs, &count);  /* target still valid */
    g_jvmti->Deallocate((unsigned char *)classes);
    DBG("[jvmti] countInstances %s -> %ld\n", sig, (long)count);
    return count;
}

/* Per-class tallies for the histogram, indexed by class tag (1..nclasses). */
typedef struct { jlong *counts; jlong *bytes; jlong max_tag; } histo_t;

static jint JNICALL histo_heap_cb(jlong class_tag, jlong size, jlong *tag_ptr,
                                  jint length, void *user_data) {
    histo_t *h = (histo_t *)user_data;
    if (class_tag >= 1 && class_tag <= h->max_tag) {
        h->counts[class_tag]++;
        h->bytes[class_tag] += size;
    }
    return JVMTI_VISIT_OBJECTS;
}

/* Heap class histogram: the `topN` classes with the most live instances, as a
 * newline-separated string of "count\tbytes\tLsignature;" lines (Ruby prettifies
 * the signature and formats columns). Tags every loaded class to bucket objects
 * by class during one IterateThroughHeap, then clears the tags. Returns NULL on
 * failure. Bounded + synchronous, like countInstances. */
static jstring JNICALL n_heapHistogram(JNIEnv *jni, jclass cls, jint topN) {
    if (!g_jvmti) return NULL;
    if (topN <= 0) topN = 25;

    jint nclasses = 0; jclass *classes = NULL;
    if (g_jvmti->GetLoadedClasses(&nclasses, &classes) != JVMTI_ERROR_NONE || nclasses <= 0)
        return NULL;

    /* Tag classes 1..nclasses so the heap callback can bucket by class_tag. */
    for (jint i = 0; i < nclasses; i++) g_jvmti->SetTag(classes[i], (jlong)(i + 1));

    histo_t h;
    h.max_tag = nclasses;
    h.counts = (jlong *)calloc((size_t)nclasses + 1, sizeof(jlong));
    h.bytes  = (jlong *)calloc((size_t)nclasses + 1, sizeof(jlong));
    if (!h.counts || !h.bytes) {
        free(h.counts); free(h.bytes);
        for (jint i = 0; i < nclasses; i++) g_jvmti->SetTag(classes[i], 0);
        g_jvmti->Deallocate((unsigned char *)classes);
        return NULL;
    }

    jvmtiHeapCallbacks hcbs; memset(&hcbs, 0, sizeof(hcbs));
    hcbs.heap_iteration_callback = histo_heap_cb;
    g_jvmti->IterateThroughHeap(0, NULL, &hcbs, &h);

    /* Clear the class tags we set (don't leave the heap tagged). */
    for (jint i = 0; i < nclasses; i++) g_jvmti->SetTag(classes[i], 0);

    /* Partial selection of the topN tags by instance count. */
    if (topN > nclasses) topN = nclasses;
    const size_t cap = 512 * (size_t)topN + 1;
    char *out = (char *)malloc(cap);
    size_t off = 0;
    if (out) out[0] = 0;
    char *picked = (char *)calloc((size_t)nclasses + 1, 1); /* tag already emitted */
    for (jint k = 0; k < topN && out && picked; k++) {
        jlong best = 0, best_tag = 0;
        for (jint t = 1; t <= nclasses; t++) {
            if (!picked[t] && h.counts[t] > best) { best = h.counts[t]; best_tag = t; }
        }
        if (best_tag == 0) break;            /* no more non-empty classes */
        picked[best_tag] = 1;
        char *csig = NULL;
        if (g_jvmti->GetClassSignature(classes[best_tag - 1], &csig, NULL) == JVMTI_ERROR_NONE && csig) {
            size_t rem = cap - off;
            int w = snprintf(out + off, rem, "%ld\t%ld\t%s\n",
                             (long)h.counts[best_tag], (long)h.bytes[best_tag], csig);
            g_jvmti->Deallocate((unsigned char *)csig);
            if (w < 0 || (size_t)w >= rem) break;  /* truncated/error: stop cleanly */
            off += (size_t)w;
        }
    }

    free(picked); free(h.counts); free(h.bytes);
    g_jvmti->Deallocate((unsigned char *)classes);
    jstring res = out ? jni->NewStringUTF(out) : NULL;
    free(out);
    return res;
}

/* Register the natives of org.ruby.debug.jvmti.Agent when that class prepares.
 * (Done lazily here because the class isn't loaded at Agent_OnLoad time.) */
static int g_natives_registered = 0;
static void try_register_natives(jvmtiEnv *jvmti, JNIEnv *jni, jclass klass) {
    if (g_natives_registered) return;
    char *sig = NULL;
    if (jvmti->GetClassSignature(klass, &sig, NULL) != JVMTI_ERROR_NONE || !sig) return;
    if (strcmp(sig, "Lorg/ruby/debug/jvmti/Agent;") == 0) {
        static const JNINativeMethod methods[] = {
            {(char*)"nAvailable",           (char*)"()Z",                   (void*)n_available},
            {(char*)"nAddBreakpoint",       (char*)"(Ljava/lang/String;I)I",(void*)n_addBreakpoint},
            {(char*)"nRemoveBreakpoint",    (char*)"(I)Z",                  (void*)n_removeBreakpoint},
            {(char*)"nBreakpointBound",     (char*)"(I)Z",                  (void*)n_breakpointBound},
            {(char*)"nClearAllBreakpoints", (char*)"()V",                   (void*)n_clearAllBreakpoints},
            {(char*)"nSetSkipPrefix",       (char*)"(Ljava/lang/String;)V", (void*)n_setSkipPrefix},
            {(char*)"nEnableStep",          (char*)"(I)V",                  (void*)n_enableStep},
            {(char*)"nDisableStep",         (char*)"()V",                   (void*)n_disableStep},
            {(char*)"nCountInstances",      (char*)"(Ljava/lang/String;)J", (void*)n_countInstances},
            {(char*)"nHeapHistogram",       (char*)"(I)Ljava/lang/String;", (void*)n_heapHistogram},
        };
        if (jni->RegisterNatives(klass, methods, 10) == 0) g_natives_registered = 1;
        clear_ex(jni);
    }
    jvmti->Deallocate((unsigned char *)sig);
}

static void JNICALL
cb_class_prepare_dispatch(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread, jclass klass) {
    try_register_natives(jvmti, jni, klass);
    cb_class_prepare(jvmti, jni, thread, klass);
}

/* Standalone-spike option support: file=,line= sets one breakpoint up front. */
static void parse_options(const char *options) {
    if (!options) return;
    char buf[2048]; strncpy(buf, options, sizeof(buf) - 1); buf[sizeof(buf)-1] = 0;
    char file[1024] = {0}; int line = -1;
    for (char *tok = strtok(buf, ","); tok; tok = strtok(NULL, ",")) {
        if (strncmp(tok, "file=", 5) == 0) strncpy(file, tok + 5, sizeof(file) - 1);
        else if (strncmp(tok, "line=", 5) == 0) line = atoi(tok + 5);
    }
    if (file[0] && line > 0) {
        g_bps[0].id = g_next_id++;
        g_bps[0].line = line;
        strncpy(g_bps[0].file, file, sizeof(g_bps[0].file) - 1);
    }
}

extern "C" JNIEXPORT jint JNICALL
Agent_OnLoad(JavaVM *vm, char *options, void *reserved) {
    g_dbg = getenv("JVMTI_DEBUG") != NULL;
    if (vm->GetEnv((void **)&g_jvmti, JVMTI_VERSION_1_2) != JNI_OK || !g_jvmti) {
        fprintf(stderr, "[jvmti] cannot get jvmtiEnv\n");
        return JNI_ERR;
    }
    parse_options(options);

    jvmtiCapabilities caps; memset(&caps, 0, sizeof(caps));
    caps.can_generate_breakpoint_events  = 1;
    caps.can_get_line_numbers            = 1;
    caps.can_get_source_file_name        = 1;
    caps.can_generate_single_step_events = 1;
    caps.can_access_local_variables      = 1;
    caps.can_tag_objects                 = 1;  /* IterateThroughHeap (instance count) */
    check(g_jvmti->AddCapabilities(&caps), "AddCapabilities");

    jvmtiEventCallbacks cbs; memset(&cbs, 0, sizeof(cbs));
    cbs.ClassPrepare = cb_class_prepare_dispatch;
    cbs.Breakpoint   = cb_breakpoint;
    cbs.SingleStep   = cb_single_step;
    check(g_jvmti->SetEventCallbacks(&cbs, sizeof(cbs)), "SetEventCallbacks");

    check(g_jvmti->SetEventNotificationMode(JVMTI_ENABLE, JVMTI_EVENT_CLASS_PREPARE, NULL),
          "enable ClassPrepare");
    check(g_jvmti->SetEventNotificationMode(JVMTI_ENABLE, JVMTI_EVENT_BREAKPOINT, NULL),
          "enable Breakpoint");

    fprintf(stderr, "[jvmti] agent ready\n");
    return JNI_OK;
}

extern "C" JNIEXPORT void JNICALL Agent_OnUnload(JavaVM *vm) {}
