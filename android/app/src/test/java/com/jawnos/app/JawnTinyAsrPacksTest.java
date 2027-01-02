package com.jawnos.app;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.Locale;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

/**
 * The pure half of the app's offline tinyasr dictation: the Android locale
 * tag to tinyasr code map, the pack version rule from tinyasr's
 * INTEGRATION.md and the one-row-per-language list.
 *
 * Run: perl scripts/t/sensors.t   (or ./gradlew :app:testDebugUnitTest)
 */
public class JawnTinyAsrPacksTest {

    @Test public void anAndroidLocaleBecomesThePacksLanguageCode() {
        assertEquals("en", JawnTinyAsrPacks.languageCode("en-US"));
        assertEquals("en", JawnTinyAsrPacks.languageCode("en_GB"));
        assertEquals("fr", JawnTinyAsrPacks.languageCode("fr-FR"));
        assertEquals("de", JawnTinyAsrPacks.languageCode("de"));
        assertEquals("pt", JawnTinyAsrPacks.languageCode("pt-BR"));
        assertEquals("ar", JawnTinyAsrPacks.languageCode("ar-EG"));
    }

    @Test public void theHouseVariantsUseTheProjectCodes() {
        assertEquals("zh-Hans", JawnTinyAsrPacks.languageCode("zh-CN"));
        assertEquals("zh-Hant", JawnTinyAsrPacks.languageCode("zh-TW"));
        assertEquals("zh-Hant", JawnTinyAsrPacks.languageCode("zh-HK"));
        assertEquals("hi-Deva", JawnTinyAsrPacks.languageCode("hi-IN"));
        assertEquals("zh-Hans", JawnTinyAsrPacks.languageCode("zh"));
        assertEquals("hi-Deva", JawnTinyAsrPacks.languageCode("hi"));
    }

    @Test public void anAbsentOrAutoLanguageIsEnglish() {
        assertEquals("en", JawnTinyAsrPacks.languageCode(null));
        assertEquals("en", JawnTinyAsrPacks.languageCode(""));
        assertEquals("en", JawnTinyAsrPacks.languageCode("auto"));
        assertEquals("en", JawnTinyAsrPacks.languageCode("  "));
    }

    @Test public void aSourceCheckoutCodePassesThrough() {
        assertEquals("uk", JawnTinyAsrPacks.languageCode("uk"));
        assertEquals("uz-Cyrl", JawnTinyAsrPacks.languageCode("uz-Cyrl"));
        assertEquals("sr-Latn", JawnTinyAsrPacks.languageCode("sr-Latn"));
    }

    @Test public void theBaseLanguageIsThePartBeforeTheDash() {
        assertEquals("en", JawnTinyAsrPacks.baseLanguage("en"));
        assertEquals("zh", JawnTinyAsrPacks.baseLanguage("zh-Hans"));
        assertEquals("uz", JawnTinyAsrPacks.baseLanguage("uz_Cyrl"));
        assertEquals("", JawnTinyAsrPacks.baseLanguage(null));
    }

    @Test public void thePackIdIsTheFileNameWithoutSuffix() {
        assertEquals("en-ru-uk", JawnTinyAsrPacks.packIdFromUrl(
            "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz"));
        assertEquals("silero_vad", JawnTinyAsrPacks.packIdFromUrl(
            "https://example.test/models/silero_vad.onnx.gz"));
        assertEquals("tinylid", JawnTinyAsrPacks.packIdFromUrl("models/tinylid.bin.gz"));
    }

    @Test public void theHelperFilesAreNamed() {
        assertEquals("silero_vad.onnx", JawnTinyAsrPacks.helperFile("silero-vad"));
        assertEquals("tinylid.bin", JawnTinyAsrPacks.helperFile("tinylid"));
        assertEquals("tinypar.tpar", JawnTinyAsrPacks.helperFile("tinypar"));
        assertEquals("", JawnTinyAsrPacks.helperFile("en"));
        assertTrue(JawnTinyAsrPacks.isHelper("silero-vad"));
        assertFalse(JawnTinyAsrPacks.isHelper("en"));
    }

    private static JawnTinyAsrPacks.Entry entry(String url, int version, String... codes) {
        return new JawnTinyAsrPacks.Entry(url, version, codes);
    }

    @Test public void theHighestVersionNotAboveTheLibraryWins() {
        List<JawnTinyAsrPacks.Entry> entries = Arrays.asList(
            entry("https://x/en-ru-uk-v10.tzf.gz", 10, "en", "ru", "uk"),
            entry("https://x/uk-v11.tzf.gz", 11, "uk")
        );
        Map<String, JawnTinyAsrPacks.Resolved> at10 = JawnTinyAsrPacks.resolve(entries, 10);
        assertEquals("en-ru-uk-v10", at10.get("en").packId);
        assertEquals("en-ru-uk-v10", at10.get("uk").packId);
        Map<String, JawnTinyAsrPacks.Resolved> at11 = JawnTinyAsrPacks.resolve(entries, 11);
        assertEquals("en-ru-uk-v10", at11.get("en").packId);
        assertEquals("uk-v11", at11.get("uk").packId);
    }

    @Test public void aTieKeepsTheFirstEntryAndNewerEntriesAreIgnored() {
        List<JawnTinyAsrPacks.Entry> entries = Arrays.asList(
            entry("https://x/first.tzf.gz", 10, "en"),
            entry("https://x/second.tzf.gz", 10, "en"),
            entry("https://x/future.tzf.gz", 12, "en", "fr")
        );
        Map<String, JawnTinyAsrPacks.Resolved> resolved = JawnTinyAsrPacks.resolve(entries, 10);
        assertEquals("first", resolved.get("en").packId);
        assertFalse("a newer entry than the library is ignored", resolved.containsKey("fr"));
    }

    @Test public void aRegroupedPackResolvesPerCode() {
        List<JawnTinyAsrPacks.Entry> entries = Arrays.asList(
            entry("https://x/en-es-it-pt.tzf.gz", 10, "en", "es", "it", "pt"),
            entry("https://x/en-ru-uk.tzf.gz", 10, "en", "ru", "uk"),
            entry("https://x/silero_vad.onnx.gz", 10, "silero-vad")
        );
        Map<String, JawnTinyAsrPacks.Resolved> resolved = JawnTinyAsrPacks.resolve(entries, 10);
        assertEquals("en-es-it-pt", resolved.get("en").packId);
        assertEquals("en-es-it-pt", resolved.get("pt").packId);
        assertEquals("en-ru-uk", resolved.get("ru").packId);
        assertEquals("silero_vad", resolved.get("silero-vad").packId);
    }

    @Test public void oneRowPerBaseLanguagePreferredFirst() {
        List<JawnTinyAsrPacks.Entry> entries = Arrays.asList(
            entry("https://x/silero_vad.onnx.gz", 10, "silero-vad"),
            entry("https://x/en-ru-uk.tzf.gz", 10, "en", "ru", "uk"),
            entry("https://x/uz.tzf.gz", 10, "uz-Latn", "uz-Cyrl"),
            entry("https://x/fr-de.tzf.gz", 10, "fr", "de")
        );
        Map<String, JawnTinyAsrPacks.Resolved> resolved = JawnTinyAsrPacks.resolve(entries, 10);
        List<String> rows = JawnTinyAsrPacks.languageRowCodes(resolved, new String[] { "fr-FR", "en-US", "zh-CN" });
        assertEquals("the preferred first, then the file order, helpers skipped", 6, rows.size());
        assertEquals("fr", rows.get(0));
        assertEquals("en", rows.get(1));
        assertEquals("ru", rows.get(2));
        assertEquals("uk", rows.get(3));
        assertEquals("uz-Latn", rows.get(4));
        assertEquals("de", rows.get(5));
        assertEquals("no uz-Cyrl duplicate row", 1, count(rows, "uz-Latn") + count(rows, "uz-Cyrl"));
        assertFalse(rows.contains("silero-vad"));
        assertFalse(rows.contains("zh-Hans"));
    }

    @Test public void aPreferredVariantIsKeptWhenThePackHasIt() {
        List<JawnTinyAsrPacks.Entry> entries = Arrays.asList(
            entry("https://x/uz.tzf.gz", 10, "uz-Latn", "uz-Cyrl")
        );
        Map<String, JawnTinyAsrPacks.Resolved> resolved = JawnTinyAsrPacks.resolve(entries, 10);
        List<String> rows = JawnTinyAsrPacks.languageCode("uz-Cyrl").isEmpty()
            ? new ArrayList<>() : JawnTinyAsrPacks.languageRowCodes(resolved, new String[] { "uz-Cyrl" });
        assertEquals("uz-Cyrl", rows.get(0));
    }

    @Test public void theRowListIsEmptyForNoManifest() {
        assertTrue(JawnTinyAsrPacks.languageRowCodes(null, null).isEmpty());
        assertTrue(JawnTinyAsrPacks.resolve(null, 10).isEmpty());
    }

    @Test public void aLanguageNamesItself() {
        assertEquals("English", JawnTinyAsrPacks.displayName("en", Locale.ENGLISH));
        assertEquals("French", JawnTinyAsrPacks.displayName("fr", Locale.ENGLISH));
        assertTrue(JawnTinyAsrPacks.displayName("zh-Hans", Locale.ENGLISH).startsWith("Chinese"));
    }

    private static int count(List<String> rows, String value) {
        int n = 0;
        for (String row : rows) {
            if (value.equals(row)) n++;
        }
        return n;
    }
}
