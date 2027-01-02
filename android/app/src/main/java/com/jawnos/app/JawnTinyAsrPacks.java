package com.jawnos.app;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Pure helpers for the app's offline tinyasr dictation (job 00001325, parent
 * 00001311): the phone's language tag to a tinyasr language code, the pack
 * version rule from tinyasr's INTEGRATION.md and the language list.
 *
 * <p>No Android platform method is called here, so JawnTinyAsrPacksTest runs on
 * a plain JVM (android/scripts/t/sensors.t). JawnTinyAsr.java holds the JNI
 * calls, the model cache under files/tinyasr/ and the microphone.
 */
public final class JawnTinyAsrPacks {

    private JawnTinyAsrPacks() { }

    /** House languages in the manager's order (perl/language.pl). */
    public static final String[] HOUSE_LANGUAGES = {
        "en", "zh", "fr", "es", "de", "pt", "hi", "ar",
        "bn", "ru", "ja", "pa", "id", "ko", "it", "tr"
    };

    /** The three helper files models.json names beside the speech packs. */
    public static final String[] HELPER_CODES = { "silero-vad", "tinylid", "tinypar" };

    /** The unpacked file name of a helper entry, or "" for an unknown code. */
    public static String helperFile(String helper) {
        if ("silero-vad".equals(helper)) return "silero_vad.onnx";
        if ("tinylid".equals(helper)) return "tinylid.bin";
        if ("tinypar".equals(helper)) return "tinypar.tpar";
        return "";
    }

    public static boolean isHelper(String code) {
        if (code == null) return false;
        for (String helper : HELPER_CODES) {
            if (helper.equals(code)) return true;
        }
        return false;
    }

    /**
     * The tinyasr language code for a house language code or an Android locale
     * tag. The manager maps its sixteen languages in lib/JawnOS/Domain/Ai.pm
     * (zh -> zh-Hans, hi -> hi-Deva); the same map lives here so the phone
     * resolves the pack the manager would, and a recogniser language such as
     * "en-US" or "zh-CN" becomes the code the packs use.
     */
    public static String languageCode(String raw) {
        if (raw == null) return "en";
        String value = raw.trim().toLowerCase(Locale.ROOT).replace('_', '-');
        if (value.isEmpty() || "auto".equals(value) || "system".equals(value)) return "en";
        String[] parts = value.split("-");
        String base = parts[0];
        if (base.isEmpty()) return "en";
        String sub = parts.length > 1 ? parts[1] : "";
        if ("zh".equals(base)) {
            if (sub.equals("hant") || sub.equals("tw") || sub.equals("hk") || sub.equals("mo")) return "zh-Hant";
            return "zh-Hans";
        }
        if ("hi".equals(base)) return "hi-Deva";
        // the house languages are base codes in tinyasr's packs: "en-US" is
        // "en", "ar-EG" is "ar" (packs.json lists the regional Arabic codes
        // too, but the base code always resolves to the same pack)
        for (String house : HOUSE_LANGUAGES) {
            if (house.equals(base)) return base;
        }
        if ("no".equals(base) || "nb".equals(base)) return "no-Bokmål";
        if ("nn".equals(base)) return "no-Nynorsk";
        if (sub.isEmpty()) return base;
        if (sub.length() == 4) {
            return base + "-" + Character.toUpperCase(sub.charAt(0)) + sub.substring(1);
        }
        return base + "-" + Character.toUpperCase(sub.charAt(0)) + sub.substring(1);
    }

    /** The base language of a tinyasr code: the part before the first '-' or '_'. */
    public static String baseLanguage(String code) {
        if (code == null) return "";
        String value = code.trim().toLowerCase(Locale.ROOT).replace('_', '-');
        int dash = value.indexOf('-');
        return dash > 0 ? value.substring(0, dash) : value;
    }

    /** The pack id a model URL names (mirrors scripts/tinyasr_build.pl). */
    public static String packIdFromUrl(String url) {
        if (url == null) return "";
        int slash = url.lastIndexOf('/');
        String name = slash >= 0 ? url.substring(slash + 1) : url;
        if (name.endsWith(".gz")) name = name.substring(0, name.length() - 3);
        if (name.endsWith(".tzf")) name = name.substring(0, name.length() - 4);
        if (name.endsWith(".bin")) name = name.substring(0, name.length() - 4);
        if (name.endsWith(".onnx")) name = name.substring(0, name.length() - 5);
        if (name.endsWith(".tpar")) name = name.substring(0, name.length() - 5);
        return name;
    }

    /** One entry of models.json: the languages it covers, its URL and version. */
    public static final class Entry {
        public final String url;
        public final int version;
        public final String[] languages;

        public Entry(String url, int version, String[] languages) {
            this.url = url == null ? "" : url;
            this.version = version;
            this.languages = languages == null ? new String[0] : languages;
        }
    }

    /** The pack one language code resolves to. */
    public static final class Resolved {
        public final String packId;
        public final String url;
        public final int version;
        public final String[] languages;

        public Resolved(String packId, String url, int version, String[] languages) {
            this.packId = packId;
            this.url = url;
            this.version = version;
            this.languages = languages;
        }
    }

    /**
     * tinyasr's version rule: for each language code take the entry with the
     * highest version <= the library version; on a tie the first entry wins,
     * and newer entries are ignored completely. The map keeps the file order of
     * the codes. Helper entries (silero-vad, tinylid, tinypar) are included;
     * callers skip them with isHelper.
     */
    public static Map<String, Resolved> resolve(List<Entry> entries, int libraryVersion) {
        Map<String, Resolved> best = new LinkedHashMap<>();
        if (entries == null) return best;
        for (Entry entry : entries) {
            if (entry == null || entry.url.isEmpty()) continue;
            if (entry.version > libraryVersion) continue;
            for (String code : entry.languages) {
                if (code == null || code.isEmpty()) continue;
                Resolved current = best.get(code);
                if (current == null || entry.version > current.version) {
                    best.put(code, new Resolved(packIdFromUrl(entry.url), entry.url, entry.version, entry.languages));
                }
            }
        }
        return best;
    }

    /**
     * One row per base language, never from the raw file: a base that has
     * several codes (uz-Latn, uz-Cyrl) is one row. The preferred languages come
     * first, keeping their variant when it exists; the rest follow in file
     * order. Helps skip the helper entries.
     */
    public static List<String> languageRowCodes(Map<String, Resolved> resolved, String[] preferred) {
        List<String> rows = new ArrayList<>();
        if (resolved == null) return rows;
        Map<String, List<String>> byBase = new LinkedHashMap<>();
        for (String code : resolved.keySet()) {
            if (isHelper(code)) continue;
            String base = baseLanguage(code);
            List<String> codes = byBase.get(base);
            if (codes == null) {
                codes = new ArrayList<>();
                byBase.put(base, codes);
            }
            codes.add(code);
        }
        LinkedHashSet<String> used = new LinkedHashSet<>();
        if (preferred != null) {
            for (String want : preferred) {
                String code = languageCode(want);
                String base = baseLanguage(code);
                if (used.contains(base)) continue;
                List<String> codes = byBase.get(base);
                if (codes == null) continue;
                rows.add(codes.contains(code) ? code : codes.get(0));
                used.add(base);
            }
        }
        for (Map.Entry<String, List<String>> row : byBase.entrySet()) {
            if (used.contains(row.getKey())) continue;
            rows.add(row.getValue().get(0));
            used.add(row.getKey());
        }
        return rows;
    }

    /** The code shipped for each base language in file order, helpers skipped. */
    public static List<String> codesInFileOrder(Map<String, Resolved> resolved) {
        List<String> codes = new ArrayList<>();
        if (resolved == null) return codes;
        for (String code : resolved.keySet()) {
            if (isHelper(code)) continue;
            codes.add(code);
        }
        return codes;
    }

    /** The language's own name in the phone's language (Android's Locale data). */
    public static String displayName(String code, Locale locale) {
        if (code == null || code.isEmpty()) return "";
        String base = baseLanguage(code);
        Locale tag = Locale.forLanguageTag(base);
        String name = tag.getDisplayLanguage(locale == null ? Locale.getDefault() : locale);
        if (name == null || name.isEmpty() || name.equalsIgnoreCase(base)) {
            return code;
        }
        // a variant keeps its own suffix, e.g. "Uzbek (Latin)"
        int dash = code.indexOf('-');
        if (dash > 0 && dash + 1 < code.length()) {
            String variant = Locale.forLanguageTag(code).getDisplayLanguage(locale == null ? Locale.getDefault() : locale);
            if (variant != null && !variant.isEmpty() && !variant.equalsIgnoreCase(name)) {
                return name + " (" + code.substring(dash + 1) + ")";
            }
        }
        return name.substring(0, 1).toUpperCase(locale == null ? Locale.getDefault() : locale) + name.substring(1);
    }
}
