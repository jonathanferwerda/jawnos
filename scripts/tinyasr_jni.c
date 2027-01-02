/* tinyasr_jni.c - the JNI bridge between the Android app and libtinyasr (job
 * 00001325, parent 00001311).
 *
 * Built into libjawn_tinyasr.so by `scripts/tinyasr_build.pl --android`: the
 * tinyasr Rust crate (github.com/dkaraush/tinyasr, Apache-2.0) compiles to
 * libtinyasr.a for aarch64-linux-android with the NDK toolchain, and this file
 * is the only C glue libjawn_tinyasr.so adds. The Java class
 * com.jawnos.app.JawnTinyAsr calls these functions; its pure helpers live in
 * JawnTinyAsrPacks.java.
 *
 * Division of labour: the Java side owns the model cache under
 * files/tinyasr/, the microphone (AudioRecord 16 kHz mono PCM16), the JSON
 * event loop and the page's JS protocol (window.jawnSpeechState /
 * window.jawnSpeechResult, the same callbacks JawnSpeech uses). This file owns
 * tinyasr_models and tinyasr_session lifetimes, the big-core pin and the
 * 16-bit -> float sample conversion tinyasr takes.
 *
 * Threads (tinyasr.h): pin the calling thread to the big cores, then give
 * tinyasr that many threads, on the thread that will call it. The Java
 * capture worker thread is the only thread that calls session functions, and
 * nativeSessionNew does the pin and tinyasr_set_threads there before creating
 * the session. Model loading (nativeLoad) does not pin and can run on any
 * thread; no session or file may be running while threads are set.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <jni.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tinyasr.h"

/* Pin this thread to the CPU cluster whose capacity is within 10% of the
 * largest (tinyasr.h's snippet), returning that many cores (0: unknown). */
static int pin_to_big_cores(void) {
	int cap[CPU_SETSIZE], n = 0, max = 0, big = 0;
	for (; n < CPU_SETSIZE; n++) {
		char path[64];
		snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/cpu_capacity", n);
		FILE *f = fopen(path, "r");
		if (f == NULL) break;
		if (fscanf(f, "%d", &cap[n]) != 1) cap[n] = 0;
		fclose(f);
		if (cap[n] > max) max = cap[n];
	}
	cpu_set_t set;
	CPU_ZERO(&set);
	for (int i = 0; i < n; i++) {
		if (max > 0 && cap[i] * 10 >= max * 9) {
			CPU_SET(i, &set);
			big++;
		}
	}
	if (big > 0) sched_setaffinity(0, sizeof set, &set);
	return big;
}

/* UTF-8 -> UTF-16 Java string. NewStringUTF takes modified UTF-8, which fails
 * on 4-byte sequences (emoji, rare scripts) and NUL bytes; a transcript is
 * UTF-8 JSON from the model, so decode it properly. */
static jstring utf8_jstring(JNIEnv *env, const char *s) {
	if (s == NULL) return NULL;
	size_t n = strlen(s);
	jchar *out = (jchar *) malloc((n + 2) * sizeof(jchar));
	if (out == NULL) return NULL;
	size_t o = 0, i = 0;
	const unsigned char *p = (const unsigned char *) s;
	while (i < n) {
		unsigned char c = p[i];
		uint32_t cp;
		size_t need;
		if (c < 0x80) { cp = c; need = 0; i++; }
		else if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; need = 1; i++; }
		else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; need = 2; i++; }
		else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; need = 3; i++; }
		else { cp = 0xFFFD; need = 0; i++; }
		int bad = 0;
		for (size_t k = 0; k < need; k++) {
			if (i >= n || (p[i] & 0xC0) != 0x80) { bad = 1; break; }
			cp = (cp << 6) | (p[i] & 0x3F);
			i++;
		}
		if (bad) cp = 0xFFFD;
		if (cp >= 0x10000) {
			cp -= 0x10000;
			out[o++] = (jchar) (0xD800 + (cp >> 10));
			out[o++] = (jchar) (0xDC00 + (cp & 0x3FF));
		}
		else {
			out[o++] = (jchar) cp;
		}
	}
	jstring result = (*env)->NewString(env, out, (jsize) o);
	free(out);
	return result;
}

static void throw_state(JNIEnv *env, const char *message) {
	jclass cls = (*env)->FindClass(env, "java/lang/IllegalStateException");
	if (cls == NULL) return;
	(*env)->ThrowNew(env, cls, (message != NULL && message[0] != '\0') ? message : "tinyasr failed");
	(*env)->DeleteLocalRef(env, cls);
}

static jlong models_ptr(const tinyasr_models *m) {
	return (jlong) (intptr_t) m;
}

static tinyasr_models *models_from(jlong handle) {
	return (tinyasr_models *) (intptr_t) handle;
}

static tinyasr_session *session_from(jlong handle) {
	return (tinyasr_session *) (intptr_t) handle;
}

JNIEXPORT jint JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeVersion(JNIEnv *env, jclass cls) {
	(void) env;
	(void) cls;
	return (jint) tinyasr_version();
}

JNIEXPORT jlong JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeLoad(JNIEnv *env, jclass cls, jstring asr, jstring vad, jstring para) {
	(void) cls;
	const char *asr_path = (*env)->GetStringUTFChars(env, asr, NULL);
	const char *vad_path = (*env)->GetStringUTFChars(env, vad, NULL);
	const char *para_path = para != NULL ? (*env)->GetStringUTFChars(env, para, NULL) : NULL;
	char err[512];
	err[0] = '\0';
	tinyasr_models *m = NULL;
	if (asr_path == NULL || vad_path == NULL) {
		throw_state(env, "the model paths could not be read");
	}
	else {
		m = tinyasr_load_file(asr_path, vad_path, err, sizeof err);
		if (m == NULL) {
			throw_state(env, err);
		}
		else if (para_path != NULL && para_path[0] != '\0') {
			char perr[512];
			perr[0] = '\0';
			if (!tinyasr_set_para_file(m, para_path, perr, sizeof perr)) {
				/* paragraphing is optional: a missing or bad .tpar leaves the
				 * model usable without it */
				(void) perr;
			}
		}
	}
	if (asr_path != NULL) (*env)->ReleaseStringUTFChars(env, asr, asr_path);
	if (vad_path != NULL) (*env)->ReleaseStringUTFChars(env, vad, vad_path);
	if (para_path != NULL) (*env)->ReleaseStringUTFChars(env, para, para_path);
	return m != NULL ? models_ptr(m) : 0;
}

JNIEXPORT jobjectArray JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeLanguageCodes(JNIEnv *env, jclass cls, jlong handle) {
	(void) cls;
	tinyasr_models *m = models_from(handle);
	if (m == NULL) {
		jclass scls = (*env)->FindClass(env, "java/lang/String");
		if (scls == NULL) return NULL;
		return (*env)->NewObjectArray(env, 0, scls, NULL);
	}
	uint32_t count = tinyasr_lang_count(m);
	jclass scls = (*env)->FindClass(env, "java/lang/String");
	if (scls == NULL) return NULL;
	jobjectArray arr = (*env)->NewObjectArray(env, (jsize) count, scls, NULL);
	if (arr == NULL) return NULL;
	for (uint32_t i = 0; i < count; i++) {
		const char *code = tinyasr_lang(m, i);
		jstring js = utf8_jstring(env, code != NULL ? code : "");
		if (js == NULL) continue;
		(*env)->SetObjectArrayElement(env, arr, (jsize) i, js);
		(*env)->DeleteLocalRef(env, js);
	}
	return arr;
}

JNIEXPORT jint JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeChunkMs(JNIEnv *env, jclass cls, jlong handle) {
	(void) env;
	(void) cls;
	return (jint) tinyasr_chunk_ms(models_from(handle));
}

JNIEXPORT void JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeFree(JNIEnv *env, jclass cls, jlong handle) {
	(void) env;
	(void) cls;
	tinyasr_models *m = models_from(handle);
	if (m != NULL) tinyasr_free(m);
}

JNIEXPORT jlong JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeSessionNew(JNIEnv *env, jclass cls, jlong handle, jstring lang, jint threads) {
	(void) cls;
	tinyasr_models *m = models_from(handle);
	if (m == NULL) {
		throw_state(env, "the tinyasr model is not loaded");
		return 0;
	}
	if (lang == NULL) {
		throw_state(env, "no language was given");
		return 0;
	}
	const char *code = (*env)->GetStringUTFChars(env, lang, NULL);
	if (code == NULL) {
		throw_state(env, "the language could not be read");
		return 0;
	}
	/* the model's own threads must be set while no session runs (tinyasr.h):
	 * pin this thread to the big cores, then hand tinyasr that many */
	int big = pin_to_big_cores();
	uint32_t n = threads > 0 ? (uint32_t) threads : (big > 0 ? (uint32_t) big : 1u);
	tinyasr_set_threads(m, n);
	char err[512];
	err[0] = '\0';
	tinyasr_session *s = tinyasr_session_new(m, code, NULL, 0, 0, err, sizeof err);
	(*env)->ReleaseStringUTFChars(env, lang, code);
	if (s == NULL) {
		throw_state(env, err);
		return 0;
	}
	return (jlong) (intptr_t) s;
}

JNIEXPORT jstring JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeSessionPush(JNIEnv *env, jclass cls, jlong handle, jshortArray pcm, jint len) {
	(void) cls;
	tinyasr_session *s = session_from(handle);
	if (s == NULL || pcm == NULL || len <= 0) return NULL;
	jsize available = (*env)->GetArrayLength(env, pcm);
	if (len > available) len = available;
	if (len <= 0) return NULL;
	/* tinyasr takes mono float in [-1, 1]: one 16-bit sample per float */
	float *samples = (float *) malloc((size_t) len * sizeof(float));
	if (samples == NULL) return NULL;
	jshort *raw = (jshort *) malloc((size_t) len * sizeof(jshort));
	if (raw == NULL) { free(samples); return NULL; }
	(*env)->GetShortArrayRegion(env, pcm, 0, len, raw);
	for (jint i = 0; i < len; i++) {
		samples[i] = (float) raw[i] / 32768.0f;
	}
	free(raw);
	const char *events = tinyasr_session_push(s, samples, (size_t) len);
	free(samples);
	if (events == NULL) return NULL;
	return utf8_jstring(env, events);
}

JNIEXPORT jstring JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeSessionFinish(JNIEnv *env, jclass cls, jlong handle) {
	(void) cls;
	tinyasr_session *s = session_from(handle);
	if (s == NULL) return NULL;
	const char *events = tinyasr_session_finish(s);
	if (events == NULL) return NULL;
	return utf8_jstring(env, events);
}

JNIEXPORT void JNICALL Java_com_jawnos_app_JawnTinyAsr_nativeSessionFree(JNIEnv *env, jclass cls, jlong handle) {
	(void) env;
	(void) cls;
	tinyasr_session *s = session_from(handle);
	if (s != NULL) tinyasr_session_free(s);
}
