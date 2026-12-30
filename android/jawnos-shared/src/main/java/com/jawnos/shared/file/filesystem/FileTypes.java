package com.jawnos.shared.file.filesystem;

import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructStat;

import com.jawnos.shared.logger.Logger;

/** Detects the kind of filesystem entry at a path using the platform stat calls. */
public final class FileTypes {

    public static final int FILE_TYPE_NORMAL_FLAGS =
        FileType.REGULAR.getValue() | FileType.DIRECTORY.getValue() | FileType.SYMLINK.getValue();

    public static final int FILE_TYPE_ANY_FLAGS = Integer.MAX_VALUE;

    private FileTypes() { }

    public static String convertFileTypeFlagsToNamesString(int fileTypeFlags) {
        StringBuilder names = new StringBuilder();
        for (FileType type : FileType.values()) {
            if (type == FileType.NO_EXIST || (fileTypeFlags & type.getValue()) == 0) continue;
            if (names.length() > 0) names.append(',');
            names.append(type.getName());
        }
        return names.toString();
    }

    /**
     * Returns the file type at {@code filePath}, following symlinks only when
     * {@code followLinks} is true. A missing or unreadable path is NO_EXIST.
     */
    public static FileType getFileType(final String filePath, final boolean followLinks) {
        if (filePath == null || filePath.isEmpty()) return FileType.NO_EXIST;
        try {
            StructStat stat = followLinks ? Os.stat(filePath) : Os.lstat(filePath);
            return fromMode(stat.st_mode);
        } catch (ErrnoException e) {
            if (e.errno != OsConstants.ENOENT) {
                Logger.logError("Failed to get file type for file at path \"" + filePath + "\": " + e.getMessage());
            }
            return FileType.NO_EXIST;
        } catch (Exception e) {
            if (e.getMessage() == null || !e.getMessage().contains("ENOENT")) {
                Logger.logError("Failed to get file type for file at path \"" + filePath + "\": " + e.getMessage());
            }
            return FileType.NO_EXIST;
        }
    }

    private static FileType fromMode(int mode) {
        int kind = mode & OsConstants.S_IFMT;
        if (kind == OsConstants.S_IFREG) return FileType.REGULAR;
        if (kind == OsConstants.S_IFDIR) return FileType.DIRECTORY;
        if (kind == OsConstants.S_IFLNK) return FileType.SYMLINK;
        if (kind == OsConstants.S_IFCHR) return FileType.CHARACTER;
        if (kind == OsConstants.S_IFIFO) return FileType.FIFO;
        if (kind == OsConstants.S_IFBLK) return FileType.BLOCK;
        return FileType.UNKNOWN;
    }
}
