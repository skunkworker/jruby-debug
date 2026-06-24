/*
 * debug.rb JVMTI agent (spike).
 *
 * Provides what JRuby's TracePoint fallback cannot: a targeted, cheap breakpoint
 * at a specific Ruby file:line, implemented at the JVM level. The Breakpoint
 * callback runs ON the user thread at the stop point (like a TracePoint handler),
 * so the Ruby side can capture the real binding in-process with no cross-thread
 * inspection and no self-debug deadlock.
 *
 * Spike scope: load, request capabilities, on ClassPrepare bind a breakpoint at a
 * target file:line passed via agent options, and log when it fires.
 *
 * Build (macOS):
 *   cc -shared -fPIC -I"$JAVA_HOME/include" -I"$JAVA_HOME/include/darwin" \
 *      -o libdebug_jvmti.dylib ext/debug/jvmti/debug_jvmti.c
 * Run:
 *   jruby -J-agentpath:/abs/libdebug_jvmti.dylib=file=/abs/app.rb,line=4 app.rb
 */
#include <jvmti.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

static jvmtiEnv *g_jvmti = NULL;
static char g_target_file[1024] = {0};
static int  g_target_line = -1;

/* remember the bound breakpoint so we can clear it after the first hit (spike:
   avoids the "fires on every execution" storm before stepping/stop logic exists) */
static jmethodID g_bp_method = NULL;
static jlocation g_bp_location = 0;
static int       g_bp_bound = 0;

/* single-step demo state: after a breakpoint, step to the next few Ruby lines */
static int g_step_remaining = 0;
static int g_step_last_line = -1;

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

/* Does this class's source file match the target (suffix match on basename/path)? */
static int source_matches(jvmtiEnv *jvmti, jclass klass) {
    char *src = NULL;
    if (jvmti->GetSourceFileName(klass, &src) != JVMTI_ERROR_NONE || !src) return 0;
    /* JRuby stores the realpath; match by suffix so basename or full path both work */
    size_t sl = strlen(src), tl = strlen(g_target_file);
    int match = (sl <= tl) && (strcmp(g_target_file + (tl - sl), src) == 0);
    if (!match) {
        /* also try: target endsWith src basename */
        const char *base = strrchr(g_target_file, '/');
        base = base ? base + 1 : g_target_file;
        match = (strcmp(src, base) == 0) || (strstr(g_target_file, src) != NULL);
    }
    jvmti->Deallocate((unsigned char *)src);
    return match;
}

static void JNICALL
cb_class_prepare(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread, jclass klass) {
    if (!source_matches(jvmti, klass)) return;

    jint mcount = 0; jmethodID *methods = NULL;
    if (jvmti->GetClassMethods(klass, &mcount, &methods) != JVMTI_ERROR_NONE) return;

    for (jint i = 0; i < mcount; i++) {
        jint lcount = 0; jvmtiLineNumberEntry *table = NULL;
        if (jvmti->GetLineNumberTable(methods[i], &lcount, &table) != JVMTI_ERROR_NONE) continue;
        for (jint j = 0; j < lcount; j++) {
            if (table[j].line_number == g_target_line) {
                jvmtiError e = jvmti->SetBreakpoint(methods[i], table[j].start_location);
                if (e == JVMTI_ERROR_NONE && !g_bp_bound) {
                    g_bp_method = methods[i];
                    g_bp_location = table[j].start_location;
                    g_bp_bound = 1;
                }
                char *mname = NULL;
                jvmti->GetMethodName(methods[i], &mname, NULL, NULL);
                fprintf(stderr, "[jvmti] bound breakpoint at line %d in method '%s' (err=%d)\n",
                        g_target_line, mname ? mname : "?", (int)e);
                if (mname) jvmti->Deallocate((unsigned char *)mname);
            }
        }
        jvmti->Deallocate((unsigned char *)table);
    }
    jvmti->Deallocate((unsigned char *)methods);
}

/* Fires on every bytecode of a stepping thread; we report only when execution
   reaches a new Ruby line in a Ruby frame (step granularity = Ruby line). This
   is the primitive `step`/`next`/`finish` build on (next/finish add frame-depth
   checks via GetFrameCount). */
static void JNICALL
cb_single_step(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread,
               jmethodID method, jlocation location) {
    char fbuf[1024];
    if (!is_ruby_frame(jvmti, method, fbuf, sizeof(fbuf))) return;
    int line = line_for(jvmti, method, location);
    if (line < 0 || line == g_step_last_line) return;   /* same line / no info */
    g_step_last_line = line;

    char *mn = NULL; jvmti->GetMethodName(method, &mn, NULL, NULL);
    fprintf(stderr, "[jvmti] step -> %s:%d in %s\n", fbuf, line, mn ? mn : "?");
    if (mn) jvmti->Deallocate((unsigned char *)mn);

    if (--g_step_remaining <= 0) {
        jvmti->SetEventNotificationMode(JVMTI_DISABLE, JVMTI_EVENT_SINGLE_STEP, thread);
    }
}

static void JNICALL
cb_breakpoint(jvmtiEnv *jvmti, JNIEnv *jni, jthread thread,
              jmethodID method, jlocation location) {
    char *mname = NULL;
    jvmti->GetMethodName(method, &mname, NULL, NULL);
    jvmtiThreadInfo ti; memset(&ti, 0, sizeof(ti));
    jvmti->GetThreadInfo(thread, &ti);
    fprintf(stderr, "[jvmti] HIT line=%d method='%s' thread='%s'\n",
            g_target_line, mname ? mname : "?", ti.name ? ti.name : "?");

    /* Spike: clear the breakpoint after the first hit so it does not re-fire
       while we run Ruby in the upcall (the real agent disables around the stop
       and/or drives stepping). */
    if (g_bp_bound) {
        jvmti->ClearBreakpoint(g_bp_method, g_bp_location);
        g_bp_bound = 0;
    }

    /* Walk the FULL stack: for every Ruby frame report (depth, file, line,
       method) and its locals to Ruby, reconstructing a Ruby-level backtrace with
       per-frame locals — entirely from JVMTI, on the user thread, no deadlock. */
    {
        jclass bridge = jni->FindClass("org/ruby/debug/jvmti/AgentBridge");
        clear_ex(jni);
        jmethodID onFrame = bridge ? jni->GetStaticMethodID(
            bridge, "onFrame", "(ILjava/lang/String;ILjava/lang/String;)V") : NULL;
        jmethodID onLocal = bridge ? jni->GetStaticMethodID(
            bridge, "onLocal", "(ILjava/lang/String;Ljava/lang/Object;)V") : NULL;
        jmethodID onHit = bridge ? jni->GetStaticMethodID(
            bridge, "onStackBegin", "(Ljava/lang/String;I)V") : NULL;
        jmethodID onEnd = bridge ? jni->GetStaticMethodID(
            bridge, "onStackEnd", "()V") : NULL;
        clear_ex(jni);

        if (bridge && onHit) {
            jstring f = jni->NewStringUTF(g_target_file);
            jni->CallStaticVoidMethod(bridge, onHit, f, (jint)g_target_line);
            jni->DeleteLocalRef(f);
        }

        jint depth_count = 0;
        if (jvmti->GetFrameCount(thread, &depth_count) == JVMTI_ERROR_NONE) {
            char fbuf[1024];
            for (jint d = 0; d < depth_count; d++) {
                jmethodID m = NULL; jlocation loc = 0;
                if (jvmti->GetFrameLocation(thread, d, &m, &loc) != JVMTI_ERROR_NONE) continue;
                if (!is_ruby_frame(jvmti, m, fbuf, sizeof(fbuf))) continue;
                int line = line_for(jvmti, m, loc);
                char *mn = NULL; jvmti->GetMethodName(m, &mn, NULL, NULL);
                if (bridge && onFrame) {
                    jstring jf = jni->NewStringUTF(fbuf);
                    jstring jm = jni->NewStringUTF(mn ? mn : "");
                    jni->CallStaticVoidMethod(bridge, onFrame, (jint)d, jf, (jint)line, jm);
                    clear_ex(jni);
                    jni->DeleteLocalRef(jf); jni->DeleteLocalRef(jm);
                }
                if (mn) jvmti->Deallocate((unsigned char *)mn);
                report_locals(jvmti, jni, thread, d, m, bridge, onLocal);
            }
        }

        if (bridge && onEnd) jni->CallStaticVoidMethod(bridge, onEnd);
        clear_ex(jni);
    }

    /* M4 demo: after reporting the stop, single-step to the next 3 Ruby lines to
       prove the stepping primitive. The real tier enables/disables this per the
       s/n/finish command via the Ruby->agent control channel (M5). */
    g_step_remaining = 3;
    g_step_last_line = g_target_line;
    jvmti->SetEventNotificationMode(JVMTI_ENABLE, JVMTI_EVENT_SINGLE_STEP, thread);

    if (mname) jvmti->Deallocate((unsigned char *)mname);
    if (ti.name) jvmti->Deallocate((unsigned char *)ti.name);
}

static void parse_options(const char *options) {
    if (!options) return;
    char buf[2048]; strncpy(buf, options, sizeof(buf) - 1); buf[sizeof(buf)-1] = 0;
    for (char *tok = strtok(buf, ","); tok; tok = strtok(NULL, ",")) {
        if (strncmp(tok, "file=", 5) == 0) {
            strncpy(g_target_file, tok + 5, sizeof(g_target_file) - 1);
        } else if (strncmp(tok, "line=", 5) == 0) {
            g_target_line = atoi(tok + 5);
        }
    }
}

extern "C" JNIEXPORT jint JNICALL
Agent_OnLoad(JavaVM *vm, char *options, void *reserved) {
    parse_options(options);
    fprintf(stderr, "[jvmti] Agent_OnLoad file='%s' line=%d\n", g_target_file, g_target_line);

    if (vm->GetEnv((void **)&g_jvmti, JVMTI_VERSION_1_2) != JNI_OK || !g_jvmti) {
        fprintf(stderr, "[jvmti] cannot get jvmtiEnv\n");
        return JNI_ERR;
    }

    jvmtiCapabilities caps; memset(&caps, 0, sizeof(caps));
    caps.can_generate_breakpoint_events  = 1;
    caps.can_get_line_numbers            = 1;
    caps.can_get_source_file_name        = 1;
    caps.can_generate_single_step_events = 1;
    caps.can_access_local_variables      = 1;
    check(g_jvmti->AddCapabilities(&caps), "AddCapabilities");

    jvmtiEventCallbacks cbs; memset(&cbs, 0, sizeof(cbs));
    cbs.ClassPrepare = cb_class_prepare;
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
