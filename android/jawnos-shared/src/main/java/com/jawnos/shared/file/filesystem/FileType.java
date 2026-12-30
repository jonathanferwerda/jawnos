package com.jawnos.shared.file.filesystem;

/** The filesystem entry kinds the shared storage helpers distinguish. */
public enum FileType {

    NO_EXIST("no exist", 0),
    REGULAR("regular", 1),
    DIRECTORY("directory", 2),
    SYMLINK("symlink", 4),
    CHARACTER("character", 8),
    FIFO("fifo", 16),
    BLOCK("block", 32),
    UNKNOWN("unknown", 64);

    private final String label;
    private final int bit;

    FileType(String label, int bit) {
        this.label = label;
        this.bit = bit;
    }

    public String getName() {
        return label;
    }

    public int getValue() {
        return bit;
    }
}
