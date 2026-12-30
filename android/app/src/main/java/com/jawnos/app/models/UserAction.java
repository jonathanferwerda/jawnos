package com.jawnos.app.models;

/**
 * Identifies which screen produced a report so the report screen and its
 * cached files can name it back to the person.
 */
public enum UserAction {

    ABOUT("about"),
    CRASH_REPORT("crash report");

    private final String key;

    UserAction(String key) {
        this.key = key;
    }

    /** The stable key stored in a report and used in its saved file name. */
    public String getName() {
        return key;
    }
}
