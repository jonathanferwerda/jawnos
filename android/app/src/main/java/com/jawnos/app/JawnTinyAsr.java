package com.jawnos.app;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.pm.PackageManager;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.os.Handler;
import android.os.Looper;
import android.webkit.JavascriptInterface;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.FilterInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Consumer;
import java.util.zip.GZIPInputStream;

/**
 * Offline dictation on the phone through tinyasr (job 00001325, parent
 * 00001311), beside the client-only android:oem recogniser.
 *
 * <p>JawnSpeech in the same directory asks the Android speech recogniser,
 * which on many phones is a network service. This bridge runs the tinyasr
 * INT4 Zipformer library (github.com/dkaraush/tinyasr, Apache-2.0) inside the
 * app through the JNI shim scripts/tinyasr_jni.c (libjawn_tinyasr.so, built by
 * scripts/tinyasr_build.pl --android): nothing leaves the phone while the
 * person speaks. The transcription role names it as android:tinyasr; the
 * manager treats it like android:oem - a client service it cannot run itself -
 * so a clip that reaches the server falls back to whisper/cloud there.
 *
 * <p>Models are not in the APK. The person chooses a language and consents in
 * the dashboard's Dictation card; installAsync downloads the pack and the
 * silero VAD helper from huggingface.co (https only), unpacks them into
 * files/tinyasr/models and writes files/tinyasr/packs.json with the same
 * shape scripts/tinyasr_build.pl writes on a manager (library_version,
 * languages, packs, helpers). The tyniasr version rule is applied on every
 * launch from the cached models.json (JawnTinyAsrPacks.resolve).
 *
 * <p>The page protocol is JawnSpeech's, so both dictation surfaces (the soft
 * keyboard dock and the Guide/Help composer) work unchanged:
 *   window.JawnTinyAsr.start(language), stop(), cancel(), available(),
 *   availableFor(language), languages(), status(), install(language)
 * and this bridge posts window.jawnSpeechState(state, detail) and
 * window.jawnSpeechResult(text, isFinal) - the same callbacks JawnSpeech
 * uses - plus window.jawnTinyAsrState('install', json) for downloads.
 * Audio is 16 kHz mono PCM16 from AudioRecord at VOICE_RECOGNITION, pushed
 * into one tinyasr_session per utterance (partials while speaking, a final at
 * tinyasr's end-of-turn or when the page stops).
 */
public final class JawnTinyAsr {

    private static final int REQ_AUDIO = 7013;
    private static final int RATE = 16000;
    private static final int CHUNK_SAMPLES = 1600;     // 100 ms at 16 kHz
    private static final int MAX_SECONDS = 60;
    private static final double EOU_SENTENCE = 0.5;    // tinyasr.h: > 0.5 the sentence ended
    private static final long MIN_FILE_BYTES = 100_000;
    private static final long MANIFEST_MAX_AGE_MS = 24L * 60 * 60 * 1000;
    private static final String MODELS_LIST_URL =
        "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models.json";

    /** Native observer for the floating overlay, as JawnSpeech.Listener is. */
    public interface Listener {
        void state(String state, String detail);
        void result(String text, boolean isFinal);
    }

    /** Download progress for the dashboard's Dictation card. */
    public interface InstallCallback {
        void onInstall(String code, String state, int percent, String error);
    }

    private static final boolean LOADED;
    private static final String LOAD_ERROR;

    static {
        boolean loaded = false;
        String error = "";
        try {
            System.loadLibrary("jawn_tinyasr");
            loaded = true;
        } catch (UnsatisfiedLinkError e) {
            error = e.getMessage() == null ? "this build has no tinyasr native library" : e.getMessage();
        }
        LOADED = loaded;
        LOAD_ERROR = error;
    }

    private static native int nativeVersion();
    private static native long nativeLoad(String asrPath, String vadPath, String paraPath);
    private static native String[] nativeLanguageCodes(long models);
    private static native int nativeChunkMs(long models);
    private static native void nativeFree(long models);
    private static native long nativeSessionNew(long models, String lang, int threads);
    private static native String nativeSessionPush(long session, short[] pcm, int len);
    private static native String nativeSessionFinish(long session);
    private static native void nativeSessionFree(long session);

    private final Context context;
    private final Consumer<String> js;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private volatile Listener listener;
    private final Object lock = new Object();
    private final Object modelsLock = new Object();
    private Session session;
    private Thread worker;
    private long modelsHandle = 0;
    private String modelsPack = "";
    private String lang = "en-US";
    private boolean wantListen = false;

    public JawnTinyAsr(Context context, Consumer<String> js) {
        this.context = context;
        this.js = js;
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    // ---- native library status ------------------------------------------------

    public static boolean isLoaded() {
        return LOADED;
    }

    /** The native library's error text, or "" when it loaded. */
    public static String error() {
        return LOAD_ERROR;
    }

    public static int libraryVersion() {
        if (!LOADED) return 0;
        try {
            return nativeVersion();
        } catch (Throwable t) {
            return 0;
        }
    }

    // ---- the page protocol ----------------------------------------------------

    private void post(String script) {
        js.accept(script);
    }

    private void state(String state, String detail) {
        post("window.jawnSpeechState && window.jawnSpeechState("
            + JSONObject.quote(state) + ","
            + JSONObject.quote(detail == null ? "" : detail) + ");");
        Listener observer = listener;
        if (observer != null) observer.state(state, detail);
    }

    private void result(String text, boolean isFinal) {
        if (text == null || text.isEmpty()) return;
        post("window.jawnSpeechResult && window.jawnSpeechResult("
            + JSONObject.quote(text) + "," + (isFinal ? "true" : "false") + ");");
        Listener observer = listener;
        if (observer != null) observer.result(text, isFinal);
    }

    @JavascriptInterface
    public boolean available() {
        if (!LOADED) return false;
        try {
            if (!vadFile(context).isFile()) return false;
            return installedPackFor(context, JawnTinyAsrPacks.languageCode(lang)) != null
                || !installedCodes(context).isEmpty()
                || anyPackFile(context) != null;
        } catch (Throwable t) {
            return false;
        }
    }

    @JavascriptInterface
    public boolean availableFor(String language) {
        if (!LOADED) return false;
        try {
            if (!vadFile(context).isFile()) return false;
            return installedPackFor(context, JawnTinyAsrPacks.languageCode(language)) != null;
        } catch (Throwable t) {
            return false;
        }
    }

    @JavascriptInterface
    public String languages() {
        return languagesJson(context);
    }

    @JavascriptInterface
    public String status() {
        return statusJson(context);
    }

    @JavascriptInterface
    public void install(String language) {
        final String code = JawnTinyAsrPacks.languageCode(language);
        installAsync(context, code, new InstallCallback() {
            @Override public void onInstall(String c, String st, int percent, String error) {
                try {
                    JSONObject o = new JSONObject();
                    o.put("code", c);
                    o.put("state", st);
                    o.put("percent", percent);
                    o.put("error", error == null ? "" : error);
                    post("window.jawnTinyAsrState && window.jawnTinyAsrState("
                        + JSONObject.quote(st == null ? "" : st) + ","
                        + JSONObject.quote(o.toString()) + ");");
                } catch (Throwable ignored) { }
            }
        });
    }

    @JavascriptInterface
    public void start(String language) {
        if (language != null && !language.isEmpty()) lang = language;
        ui.post(() -> {
            try {
                if (!LOADED) {
                    wantListen = false;
                    state("error", "unavailable");
                    return;
                }
                if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                        != PackageManager.PERMISSION_GRANTED) {
                    if (!(context instanceof Activity)) {
                        // a Service cannot raise the system dialog; the page's
                        // caller falls back to the recorder
                        wantListen = false;
                        state("error", "permission");
                        return;
                    }
                    wantListen = true;
                    ((Activity) context).requestPermissions(
                        new String[] { Manifest.permission.RECORD_AUDIO }, REQ_AUDIO);
                    return;
                }
                wantListen = true;
                begin();
            } catch (Throwable t) {
                wantListen = false;
                state("error", "unavailable");
            }
        });
    }

    @JavascriptInterface
    public void stop() {
        wantListen = false;
        Session s;
        synchronized (lock) {
            s = session;
            if (s != null) s.stop = true;
        }
        if (s == null) {
            ui.post(() -> state("stopped", ""));
        }
        // the worker posts the final words, then 'stopped'
    }

    @JavascriptInterface
    public void cancel() {
        wantListen = false;
        Session s;
        synchronized (lock) {
            s = session;
            if (s != null) {
                s.discard = true;
                s.stop = true;
            }
        }
        if (s == null) {
            ui.post(() -> state("stopped", ""));
        }
    }

    /** The activity's permission result; true when it was this bridge's ask. */
    public boolean onPermissionResult(int requestCode, String[] permissions, int[] results) {
        if (requestCode != REQ_AUDIO) return false;
        boolean granted = results != null && results.length > 0
            && results[0] == PackageManager.PERMISSION_GRANTED;
        if (granted && wantListen) {
            ui.post(() -> {
                try { begin(); }
                catch (Throwable t) { wantListen = false; state("error", "unavailable"); }
            });
        }
        else {
            wantListen = false;
            state("error", "permission");
        }
        return true;
    }

    public void destroy() {
        wantListen = false;
        Session s;
        Thread w;
        synchronized (lock) {
            s = session;
            session = null;
            if (s != null) {
                s.discard = true;
                s.stop = true;
            }
            w = worker;
        }
        if (w != null && w != Thread.currentThread()) {
            try { w.join(1500); } catch (InterruptedException ignored) { }
        }
        releaseModels();
    }

    // ---- the capture session --------------------------------------------------

    private static final class Session {
        final String code;
        final File pack;
        volatile boolean stop;
        volatile boolean discard;
        volatile boolean failed;

        Session(String code, File pack) {
            this.code = code;
            this.pack = pack;
        }
    }

    private void begin() {
        String code = JawnTinyAsrPacks.languageCode(lang);
        File pack = installedPackFor(context, code);
        if (pack == null) {
            wantListen = false;
            state("error", "language");
            return;
        }
        if (!vadFile(context).isFile()) {
            wantListen = false;
            state("error", "unavailable");
            return;
        }
        Session s = new Session(code, pack);
        Thread previous;
        synchronized (lock) {
            if (session != null) {
                session.discard = true;
                session.stop = true;
            }
            session = s;
            previous = worker;
        }
        final Thread prev = previous;
        Thread t = new Thread(() -> loop(s, prev), "jawn-tinyasr");
        t.setDaemon(true);
        synchronized (lock) { worker = t; }
        t.start();
    }

    private void loop(Session s, Thread previous) {
        AudioRecord record = null;
        long sessionHandle = 0;
        try {
            // one microphone at a time: the previous worker (if any) is
            // stopping; give it a moment so two AudioRecords never compete
            if (previous != null && previous != Thread.currentThread()) {
                try { previous.join(1200); } catch (InterruptedException ignored) { }
            }
            if (s.discard) {
                finishSession(s);
                return;
            }
            long models = acquireModels(s.pack);
            if (models == 0) {
                fail(s, "unavailable");
                return;
            }
            try {
                sessionHandle = nativeSessionNew(models, s.code, 0);
            } catch (IllegalStateException e) {
                // the pack does not carry that language: let the page fall back
                JawnLog.append("tinyasr session: " + e.getMessage());
                fail(s, "language");
                return;
            }
            int min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT);
            if (min <= 0) {
                fail(s, "unavailable");
                return;
            }
            int chunk = Math.max(min / 2, CHUNK_SAMPLES);
            try {
                record = new AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, RATE,
                    AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                    Math.max(min, chunk * 4));
            } catch (Throwable t) {
                fail(s, "unavailable");
                return;
            }
            if (record.getState() != AudioRecord.STATE_INITIALIZED) {
                releaseRecord(record);
                record = null;
                fail(s, "unavailable");
                return;
            }
            record.startRecording();
            state("listening", "");
            Transcript transcript = new Transcript();
            short[] buffer = new short[chunk];
            int total = 0;
            final int cap = RATE * MAX_SECONDS;
            boolean heard = false;
            while (!s.stop && !s.discard && total < cap) {
                int count;
                try {
                    count = record.read(buffer, 0, buffer.length);
                } catch (Throwable t) {
                    break;
                }
                if (count <= 0) {
                    if (count < 0) break;
                    continue;
                }
                total += count;
                if (!heard) {
                    heard = true;
                    state("hearing", "");
                }
                String events = nativeSessionPush(sessionHandle, buffer, count);
                applyEvents(events, transcript, true);
                if (transcript.endOfTurn()) break;
            }
            releaseRecord(record);
            record = null;
            // flush the session for the final words (and tinypar's formatting)
            applyEvents(nativeSessionFinish(sessionHandle), transcript, false);
            if (!s.discard) {
                String text = transcript.finalText();
                if (text != null && !text.isEmpty()) result(text, true);
            }
        } catch (Throwable t) {
            JawnLog.append("tinyasr capture: " + t);
            fail(s, "unavailable");
        } finally {
            releaseRecord(record);
            if (sessionHandle != 0) {
                try { nativeSessionFree(sessionHandle); } catch (Throwable ignored) { }
            }
            finishSession(s);
        }
    }

    /** Clear this session if it is still the current one, then tell the page. */
    private void finishSession(Session s) {
        boolean current;
        synchronized (lock) {
            current = (session == s);
            if (current) session = null;
        }
        // an error state already spoke for this start: no trailing 'stopped'
        if (current && !s.failed) state("stopped", "");
    }

    private void fail(Session s, String detail) {
        s.failed = true;
        state("error", detail);
    }

    private static void releaseRecord(AudioRecord record) {
        if (record == null) return;
        try { record.stop(); } catch (Throwable ignored) { }
        try { record.release(); } catch (Throwable ignored) { }
    }

    private long acquireModels(File pack) {
        synchronized (modelsLock) {
            String path = pack.getAbsolutePath();
            if (modelsHandle != 0 && modelsPack.equals(path)) return modelsHandle;
            if (modelsHandle != 0) {
                try { nativeFree(modelsHandle); } catch (Throwable ignored) { }
                modelsHandle = 0;
                modelsPack = "";
            }
            File vad = vadFile(context);
            if (!vad.isFile()) return 0;
            File para = new File(modelsDir(context), "tinypar.tpar");
            try {
                long handle = nativeLoad(path, vad.getAbsolutePath(),
                    para.isFile() ? para.getAbsolutePath() : "");
                if (handle != 0) {
                    modelsHandle = handle;
                    modelsPack = path;
                }
                return handle;
            } catch (Throwable t) {
                JawnLog.append("tinyasr load: " + t);
                return 0;
            }
        }
    }

    private void releaseModels() {
        synchronized (modelsLock) {
            if (modelsHandle != 0) {
                try { nativeFree(modelsHandle); } catch (Throwable ignored) { }
                modelsHandle = 0;
                modelsPack = "";
            }
        }
    }

    // ---- the event loop -------------------------------------------------------

    private void applyEvents(String json, Transcript transcript, boolean live) {
        if (json == null || json.isEmpty()) return;
        JSONArray events;
        try {
            events = new JSONArray(json);
        } catch (Throwable t) {
            return;
        }
        boolean changed = false;
        for (int i = 0; i < events.length(); i++) {
            JSONObject event = events.optJSONObject(i);
            if (event == null) continue;
            String type = event.optString("type", "");
            if ("commit".equals(type)) {
                transcript.commit(event.optJSONArray("words"));
                changed = true;
            }
            else if ("replace".equals(type)) {
                transcript.replace(event.optJSONArray("words"));
                changed = true;
            }
            else if ("partial".equals(type)) {
                transcript.partial(event.optJSONArray("open"), event.optJSONArray("tail"));
                changed = true;
            }
            else if ("eou".equals(type)) {
                double p = event.optDouble("p", 0);
                // tinyasr.h: p > 0.5 means the sentence ended. An empty pause
                // is not the end of the person's turn: keep listening.
                if (p > EOU_SENTENCE && transcript.shownText().length() > 0) {
                    transcript.eou = true;
                }
            }
        }
        if (!changed || transcript.eou) return;
        String shown = transcript.shownText();
        if (shown.isEmpty()) return;
        if (live && !shown.equals(transcript.lastPosted)) {
            transcript.lastPosted = shown;
            result(shown, false);
        }
    }

    private static final class Transcript {
        private static final class Word {
            final String text;
            final boolean join;

            Word(String text, boolean join) {
                this.text = text;
                this.join = join;
            }
        }

        private final List<Word> committed = new ArrayList<>();
        private final List<Word> open = new ArrayList<>();
        private final List<Word> tail = new ArrayList<>();
        String lastPosted = "";
        boolean eou = false;

        void commit(JSONArray words) {
            add(committed, words);
            open.clear();
            tail.clear();
        }

        void replace(JSONArray words) {
            committed.clear();
            add(committed, words);
            open.clear();
            tail.clear();
        }

        void partial(JSONArray openWords, JSONArray tailWords) {
            open.clear();
            tail.clear();
            add(open, openWords);
            add(tail, tailWords);
        }

        private static void add(List<Word> list, JSONArray words) {
            if (words == null) return;
            for (int i = 0; i < words.length(); i++) {
                JSONObject w = words.optJSONObject(i);
                if (w == null) continue;
                String text = w.optString("text", "");
                if (text.isEmpty()) continue;
                list.add(new Word(text, w.optBoolean("join", false)));
            }
        }

        private static void append(StringBuilder out, List<Word> words) {
            for (Word word : words) {
                // tinyasr's rule: a space between words unless the word's join
                // is true (punctuation, paragraph breaks)
                if (!word.join && out.length() > 0) out.append(' ');
                out.append(word.text);
            }
        }

        String committedText() {
            StringBuilder out = new StringBuilder();
            append(out, committed);
            return out.toString();
        }

        String shownText() {
            StringBuilder out = new StringBuilder();
            append(out, committed);
            append(out, open);
            append(out, tail);
            return out.toString();
        }

        String finalText() {
            String done = committedText();
            return done.isEmpty() ? shownText() : done;
        }

        boolean endOfTurn() {
            return eou;
        }
    }

    // ---- the model cache and downloads -----------------------------------------

    public static File root(Context context) {
        return new File(context.getFilesDir(), "tinyasr");
    }

    public static File modelsDir(Context context) {
        return new File(root(context), "models");
    }

    private static File vadFile(Context context) {
        return new File(modelsDir(context), "silero_vad.onnx");
    }

    private static JSONObject readJson(File file) {
        try {
            if (!file.isFile() || file.length() <= 0) return null;
            String text = new String(readAll(new FileInputStream(file)), StandardCharsets.UTF_8);
            return new JSONObject(text);
        } catch (Throwable t) {
            return null;
        }
    }

    private static byte[] readAll(InputStream in) throws IOException {
        try (InputStream raw = in; ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = raw.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        }
    }

    private static void writeTextAtomic(File dest, String text) throws IOException {
        File dir = dest.getParentFile();
        if (dir != null && !dir.isDirectory()) dir.mkdirs();
        File tmp = new File(dir, dest.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(text.getBytes(StandardCharsets.UTF_8));
        }
        if (dest.exists() && !dest.delete()) {
            // replace anyway: a failed delete leaves a readable old file
        }
        if (!tmp.renameTo(dest)) {
            tmp.delete();
            throw new IOException("could not save " + dest.getName());
        }
    }

    private static File anyPackFile(Context context) {
        File[] files = modelsDir(context).listFiles((dir, name) -> name.endsWith(".tzf"));
        if (files == null) return null;
        for (File f : files) {
            if (f.isFile() && f.length() > MIN_FILE_BYTES) return f;
        }
        return null;
    }

    /**
     * The installed pack for a tinyasr code, from the app's packs.json; a
     * hand-placed single .tzf with no packs.json is used as it is (the
     * session then checks the language against the model's own list).
     */
    private static File installedPackFor(Context context, String code) {
        File models = modelsDir(context);
        JSONObject state = readJson(new File(root(context), "packs.json"));
        if (state != null) {
            JSONObject languages = state.optJSONObject("languages");
            JSONObject packs = state.optJSONObject("packs");
            if (languages != null && packs != null) {
                String base = JawnTinyAsrPacks.baseLanguage(code);
                String packId = languages.optString(code, "");
                if (packId.isEmpty()) packId = languages.optString(base, "");
                if (packId.isEmpty()) {
                    for (Iterator<String> it = languages.keys(); it.hasNext(); ) {
                        String k = it.next();
                        if (k.equalsIgnoreCase(code) || k.equalsIgnoreCase(base)) {
                            packId = languages.optString(k, "");
                            break;
                        }
                    }
                }
                if (!packId.isEmpty()) {
                    JSONObject info = packs.optJSONObject(packId);
                    String file = info != null ? info.optString("file", packId + ".tzf") : packId + ".tzf";
                    File pack = new File(models, file);
                    if (pack.isFile() && pack.length() > MIN_FILE_BYTES) return pack;
                }
            }
        }
        File[] found = models.listFiles((dir, name) -> name.endsWith(".tzf"));
        if (found != null && found.length == 1 && found[0].isFile()
                && found[0].length() > MIN_FILE_BYTES) {
            return found[0];
        }
        return null;
    }

    private static List<String> installedCodes(Context context) {
        List<String> codes = new ArrayList<>();
        File models = modelsDir(context);
        JSONObject state = readJson(new File(root(context), "packs.json"));
        if (state != null) {
            JSONObject languages = state.optJSONObject("languages");
            JSONObject packs = state.optJSONObject("packs");
            if (languages != null && packs != null) {
                for (Iterator<String> it = languages.keys(); it.hasNext(); ) {
                    String code = it.next();
                    String packId = languages.optString(code, "");
                    JSONObject info = packs.optJSONObject(packId);
                    String file = info != null ? info.optString("file", packId + ".tzf") : packId + ".tzf";
                    File pack = new File(models, file);
                    if (pack.isFile() && pack.length() > MIN_FILE_BYTES && !codes.contains(code)) {
                        codes.add(code);
                    }
                }
            }
        }
        return codes;
    }

    private static List<JawnTinyAsrPacks.Entry> loadEntries(Context context, boolean allowNetwork)
            throws IOException {
        File cache = new File(root(context), "models.json");
        long now = System.currentTimeMillis();
        boolean fresh = cache.isFile() && cache.length() > 0
            && (now - cache.lastModified()) < MANIFEST_MAX_AGE_MS;
        JSONArray array = null;
        if (fresh) array = parseEntries(readAll(new FileInputStream(cache)));
        if (array == null && allowNetwork) {
            byte[] body = httpGet(MODELS_LIST_URL, 60000);
            JSONArray parsed = parseEntries(body);
            if (parsed != null) {
                array = parsed;
                File rootDir = root(context);
                if (!rootDir.isDirectory()) rootDir.mkdirs();
                writeBytesAtomic(cache, body);
            }
        }
        if (array == null) {
            throw new IOException("the tinyasr model list is not available"
                + (allowNetwork ? " (check the connection)" : " (no cached models.json)"));
        }
        List<JawnTinyAsrPacks.Entry> entries = new ArrayList<>();
        for (int i = 0; i < array.length(); i++) {
            JSONObject o = array.optJSONObject(i);
            if (o == null) continue;
            String url = o.optString("model", "");
            int version = o.optInt("version", -1);
            JSONArray langs = o.optJSONArray("languages");
            if (url.isEmpty() || version < 0 || langs == null) continue;
            if (!url.startsWith("https://")) continue;
            List<String> codes = new ArrayList<>();
            for (int j = 0; j < langs.length(); j++) {
                String code = langs.optString(j, "");
                if (!code.isEmpty()) codes.add(code);
            }
            entries.add(new JawnTinyAsrPacks.Entry(url, version, codes.toArray(new String[0])));
        }
        return entries;
    }

    private static JSONArray parseEntries(byte[] body) {
        if (body == null || body.length == 0) return null;
        try {
            JSONArray array = new JSONArray(new String(body, StandardCharsets.UTF_8));
            return array.length() > 0 ? array : null;
        } catch (Throwable t) {
            return null;
        }
    }

    private static void writeBytesAtomic(File dest, byte[] body) throws IOException {
        File dir = dest.getParentFile();
        if (dir != null && !dir.isDirectory()) dir.mkdirs();
        File tmp = new File(dir, dest.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(body);
        }
        if (dest.exists()) dest.delete();
        if (!tmp.renameTo(dest)) {
            tmp.delete();
            throw new IOException("could not save " + dest.getName());
        }
    }

    private static byte[] httpGet(String url, int timeoutMs) throws IOException {
        URL u = new URL(url);
        if (!"https".equalsIgnoreCase(u.getProtocol())) {
            throw new IOException("tinyasr models must come over https");
        }
        HttpURLConnection conn = (HttpURLConnection) u.openConnection();
        conn.setConnectTimeout(Math.min(timeoutMs, 20000));
        conn.setReadTimeout(timeoutMs);
        conn.setInstanceFollowRedirects(true);
        conn.setRequestProperty("User-Agent", "JawnOS-Android");
        try {
            int status = conn.getResponseCode();
            if (status != HttpURLConnection.HTTP_OK) {
                throw new IOException("HTTP " + status + " from " + u.getHost());
            }
            return readAll(conn.getInputStream());
        } finally {
            conn.disconnect();
        }
    }

    private static final class Counting extends FilterInputStream {
        long count;

        Counting(InputStream in) {
            super(in);
        }

        @Override public int read(byte[] b, int off, int len) throws IOException {
            int n = super.read(b, off, len);
            if (n > 0) count += n;
            return n;
        }
    }

    private static void report(InstallCallback cb, String code, String state, int percent, String error) {
        if (cb == null) return;
        try { cb.onInstall(code, state, percent, error == null ? "" : error); }
        catch (Throwable ignored) { }
    }

    /** Download one gzipped model file into models/ (unpacked), replacing an old copy. */
    private static void download(Context context, String url, File dest, String code,
                                 InstallCallback cb, int base, int span) throws IOException {
        if (dest.isFile() && dest.length() > MIN_FILE_BYTES) {
            report(cb, code, "download", base + span, "");
            return;
        }
        URL u = new URL(url);
        if (!"https".equalsIgnoreCase(u.getProtocol())) {
            throw new IOException("tinyasr models must come over https");
        }
        File dir = dest.getParentFile();
        if (dir != null && !dir.isDirectory()) dir.mkdirs();
        File part = new File(dir, dest.getName() + ".part");
        HttpURLConnection conn = (HttpURLConnection) u.openConnection();
        conn.setConnectTimeout(20000);
        conn.setReadTimeout(30000);
        conn.setInstanceFollowRedirects(true);
        conn.setRequestProperty("User-Agent", "JawnOS-Android");
        long total;
        try {
            int status = conn.getResponseCode();
            if (status != HttpURLConnection.HTTP_OK) {
                throw new IOException("HTTP " + status + " for " + dest.getName());
            }
            total = conn.getContentLengthLong();
            Counting counting = new Counting(new BufferedInputStream(conn.getInputStream()));
            InputStream in = url.endsWith(".gz")
                ? new GZIPInputStream(counting, 65536)
                : counting;
            int lastPercent = -1;
            long sinceReport = 0;
            try (InputStream src = in; FileOutputStream out = new FileOutputStream(part)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = src.read(buf)) > 0) {
                    out.write(buf, 0, n);
                    sinceReport += n;
                    if (sinceReport >= 262144) {
                        sinceReport = 0;
                        int percent = base;
                        if (total > 0) percent = base + (int) Math.min(span, (counting.count * span) / total);
                        if (percent != lastPercent) {
                            lastPercent = percent;
                            report(cb, code, "download", percent, "");
                        }
                    }
                }
            }
        } catch (IOException e) {
            part.delete();
            throw e;
        } catch (Throwable t) {
            part.delete();
            throw new IOException("could not unpack " + dest.getName() + ": " + t);
        } finally {
            conn.disconnect();
        }
        if (part.length() <= MIN_FILE_BYTES) {
            part.delete();
            throw new IOException("the download of " + dest.getName() + " was too small");
        }
        if (dest.exists()) dest.delete();
        if (!part.renameTo(dest)) {
            part.delete();
            throw new IOException("could not save " + dest.getName());
        }
        report(cb, code, "download", base + span, "");
    }

    private static void writePacksState(Context context, Map<String, JawnTinyAsrPacks.Resolved> resolved,
                                        int libraryVersion) throws Exception {
        File models = modelsDir(context);
        JSONObject state = new JSONObject();
        state.put("library_version", libraryVersion);
        JSONObject languages = new JSONObject();
        JSONObject packs = new JSONObject();
        for (Map.Entry<String, JawnTinyAsrPacks.Resolved> e : resolved.entrySet()) {
            String code = e.getKey();
            JawnTinyAsrPacks.Resolved r = e.getValue();
            if (JawnTinyAsrPacks.isHelper(code) || r.packId.isEmpty()) continue;
            languages.put(code, r.packId);
            JSONObject info = new JSONObject();
            info.put("file", r.packId + ".tzf");
            info.put("url", r.url);
            info.put("version", r.version);
            File pack = new File(models, r.packId + ".tzf");
            info.put("installed", pack.isFile() && pack.length() > MIN_FILE_BYTES);
            packs.put(r.packId, info);
        }
        JSONObject helpers = new JSONObject();
        helpers.put("vad", "silero_vad.onnx");
        if (new File(models, "tinypar.tpar").isFile()) helpers.put("para", "tinypar.tpar");
        if (new File(models, "tinylid.bin").isFile()) helpers.put("lid", "tinylid.bin");
        state.put("languages", languages);
        state.put("packs", packs);
        state.put("helpers", helpers);
        writeTextAtomic(new File(root(context), "packs.json"), state.toString(2));
    }

    /**
     * Download the pack for a language (plus the silero VAD helper and the
     * optional paragraph model) into the app's private storage. Called from
     * the dashboard's Dictation card after the person confirms, or from the
     * page's install(language) bridge method; the consent is the caller's.
     */
    public static void installAsync(final Context context, final String language,
                                    final InstallCallback cb) {
        final Context app = context.getApplicationContext() != null
            ? context.getApplicationContext() : context;
        final String code = JawnTinyAsrPacks.languageCode(language);
        Thread thread = new Thread(() -> {
            String state = "error";
            int percent = 0;
            String error = "";
            try {
                if (!LOADED) {
                    throw new IOException("this build has no tinyasr native library");
                }
                int libVersion = nativeVersion();
                File models = modelsDir(app);
                if (!models.isDirectory()) models.mkdirs();
                List<JawnTinyAsrPacks.Entry> entries = loadEntries(app, true);
                Map<String, JawnTinyAsrPacks.Resolved> resolved =
                    JawnTinyAsrPacks.resolve(entries, libVersion);
                JawnTinyAsrPacks.Resolved pack = resolved.get(code);
                if (pack == null || pack.packId.isEmpty()) {
                    pack = resolved.get(JawnTinyAsrPacks.baseLanguage(code));
                }
                if (pack == null || pack.packId.isEmpty()) {
                    throw new IOException("no tinyasr pack names the language " + code);
                }
                state = "download";
                report(cb, code, state, 0, "");
                JawnTinyAsrPacks.Resolved vad = resolved.get("silero-vad");
                if (vad == null || vad.url.isEmpty()) {
                    throw new IOException("the tinyasr model list has no silero-vad entry");
                }
                download(app, vad.url, vadFile(app), code, cb, 0, 20);
                JawnTinyAsrPacks.Resolved para = resolved.get("tinypar");
                if (para != null && !para.url.isEmpty()) {
                    try {
                        download(app, para.url, new File(models, "tinypar.tpar"), code, cb, 20, 25);
                    } catch (Throwable ignored) {
                        // paragraphing is optional; the pack still works
                    }
                }
                download(app, pack.url, new File(models, pack.packId + ".tzf"),
                    code, cb, 25, 100);
                writePacksState(app, resolved, libVersion);
                state = "ready";
                percent = 100;
                error = "";
            } catch (Throwable failure) {
                error = failure.getMessage() == null ? String.valueOf(failure) : failure.getMessage();
                JawnLog.append("tinyasr install " + code + ": " + error);
            }
            report(cb, code, state, percent, error);
        }, "jawn-tinyasr-install");
        thread.setDaemon(true);
        thread.start();
    }

    /**
     * Delete the pack a language resolves to, freeing its storage. A pack can
     * name several languages (en-ru-uk serves en, ru and uk), so removing one
     * of them removes the pack file; the dashboard names the languages a pack
     * covers before it asks.
     */
    public static boolean remove(Context context, String language) {
        String code = JawnTinyAsrPacks.languageCode(language);
        File pack = installedPackFor(context, code);
        if (pack == null) return false;
        boolean ok = pack.delete();
        if (!ok) return false;
        File part = new File(pack.getParentFile(), pack.getName() + ".part");
        if (part.exists()) part.delete();
        JSONObject state = readJson(new File(root(context), "packs.json"));
        if (state != null) {
            try {
                JSONObject packs = state.optJSONObject("packs");
                JSONObject languages = state.optJSONObject("languages");
                if (packs != null && languages != null) {
                    String packId = languages.optString(code, "");
                    if (packId.isEmpty()) {
                        packId = languages.optString(JawnTinyAsrPacks.baseLanguage(code), "");
                    }
                    JSONObject info = packs.optJSONObject(packId);
                    if (info != null) info.put("installed", false);
                    writeTextAtomic(new File(root(context), "packs.json"), state.toString(2));
                }
            } catch (Throwable ignored) { }
        }
        return true;
    }

    /** The languages the person can download or has installed, as a JSON array. */
    public static String languagesJson(Context context) {
        JSONArray out = new JSONArray();
        try {
            int libVersion = libraryVersion();
            List<JawnTinyAsrPacks.Entry> entries = null;
            try {
                entries = loadEntries(context, false);
            } catch (Throwable ignored) { }
            Map<String, JawnTinyAsrPacks.Resolved> resolved = entries != null
                ? JawnTinyAsrPacks.resolve(entries, libVersion) : null;
            List<String> preferred = new ArrayList<>();
            preferred.add(Locale.getDefault().getLanguage());
            preferred.addAll(Arrays.asList(JawnTinyAsrPacks.HOUSE_LANGUAGES));
            if (resolved != null && !resolved.isEmpty()) {
                List<String> rows = JawnTinyAsrPacks.languageRowCodes(resolved,
                    preferred.toArray(new String[0]));
                for (String code : rows) {
                    JawnTinyAsrPacks.Resolved r = resolved.get(code);
                    String packId = r != null ? r.packId : "";
                    File pack = new File(modelsDir(context), packId + ".tzf");
                    JSONObject o = new JSONObject();
                    o.put("code", code);
                    o.put("name", JawnTinyAsrPacks.displayName(code, Locale.getDefault()));
                    o.put("pack", packId);
                    o.put("installed", pack.isFile() && pack.length() > MIN_FILE_BYTES);
                    out.put(o);
                }
            }
            else {
                // no cached manifest: name what packs.json says is installed
                JSONObject state = readJson(new File(root(context), "packs.json"));
                JSONObject languages = state != null ? state.optJSONObject("languages") : null;
                if (languages != null) {
                    for (String code : installedCodes(context)) {
                        JSONObject o = new JSONObject();
                        o.put("code", code);
                        o.put("name", JawnTinyAsrPacks.displayName(code, Locale.getDefault()));
                        o.put("pack", languages.optString(code, ""));
                        o.put("installed", true);
                        out.put(o);
                    }
                }
            }
        } catch (Throwable ignored) { }
        return out.toString();
    }

    /** A small status snapshot for the dashboard card and the page. */
    public static String statusJson(Context context) {
        JSONObject o = new JSONObject();
        try {
            o.put("loaded", LOADED);
            o.put("error", LOAD_ERROR);
            o.put("version", libraryVersion());
            JSONArray installed = new JSONArray();
            for (String code : installedCodes(context)) installed.put(code);
            o.put("installed", installed);
            o.put("languages", new JSONArray(languagesJson(context)));
            long bytes = 0;
            File[] files = modelsDir(context).listFiles();
            if (files != null) {
                for (File f : files) {
                    if (f.isFile() && f.getName().endsWith(".tzf")) bytes += f.length();
                }
            }
            o.put("packBytes", bytes);
            o.put("vad", vadFile(context).isFile());
        } catch (Throwable t) {
            try { o.put("loaded", false); o.put("error", String.valueOf(t)); }
            catch (Throwable ignored) { }
        }
        return o.toString();
    }
}
