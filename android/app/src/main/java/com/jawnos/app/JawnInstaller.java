package com.jawnos.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.ProgressDialog;
import android.content.Context;
import android.os.Environment;
import android.system.Os;
import android.view.WindowManager;

import com.jawnos.R;
import com.jawnos.app.utils.CrashUtils;
import com.jawnos.shared.file.FileUtils;
import com.jawnos.shared.file.JawnFileUtils;
import com.jawnos.shared.interact.MessageDialogUtils;
import com.jawnos.shared.jawnos.JawnConstants;
import com.jawnos.shared.jawnos.JawnUtils;
import com.jawnos.shared.logger.Logger;
import com.jawnos.shared.markdown.MarkdownUtils;
import com.jawnos.shared.models.errors.Error;
import com.jawnos.shared.packages.PackageUtils;

import java.io.File;

/** First-run runtime setup and the home storage links. */
final class JawnInstaller {

    private static final String LOG_TAG = "JawnInstaller";
    private static final String STORAGE_TAG = "JawnStorage";

    private JawnInstaller() { }

    static void setupBootstrapIfNeeded(final Activity activity, final Runnable whenDone) {
        Thread waiter = new Thread(() -> {
            JawnRuntime.awaitForStart(activity);
            activity.runOnUiThread(() -> startSetup(activity, whenDone));
        }, "jawn-installer-wait");
        waiter.setDaemon(true);
        waiter.start();
    }

    private static void startSetup(final Activity activity, final Runnable whenDone) {
        Error filesError = JawnFileUtils.isTermuxFilesDirectoryAccessible(activity, true, true);

        if (!PackageUtils.isCurrentUserThePrimaryUser(activity)) {
            String message = activity.getString(R.string.bootstrap_error_not_primary_user_message,
                MarkdownUtils.getMarkdownCodeForString(JawnConstants.TERMUX_PREFIX_DIR_PATH, false));
            Logger.logError(LOG_TAG, "Files directory accessible: " + (filesError == null));
            Logger.logError(LOG_TAG, message);
            sendBootstrapErrorReport(activity, message);
            MessageDialogUtils.exitAppWithErrorMessage(activity,
                activity.getString(R.string.bootstrap_error_title), message);
            return;
        }

        if (filesError != null) {
            String message = Error.getMinimalErrorString(filesError)
                + "\nTERMUX_FILES_DIR: "
                + MarkdownUtils.getMarkdownCodeForString(JawnConstants.TERMUX_FILES_DIR_PATH, false);
            Logger.logError(LOG_TAG, message);
            sendBootstrapErrorReport(activity, message);
            MessageDialogUtils.showMessage(activity,
                activity.getString(R.string.bootstrap_error_title), message, null);
            return;
        }

        if (prefixReady()) {
            whenDone.run();
            return;
        }

        ProgressDialog progress = ProgressDialog.show(activity, null,
            activity.getString(R.string.bootstrap_installer_body), true, false);
        Thread worker = new Thread(() -> unpackRuntime(activity, whenDone, progress), "jawn-installer");
        worker.setDaemon(true);
        worker.start();
    }

    private static boolean prefixReady() {
        if (!FileUtils.directoryFileExists(JawnConstants.TERMUX_PREFIX_DIR_PATH, true)) {
            if (FileUtils.fileExists(JawnConstants.TERMUX_PREFIX_DIR_PATH, false)) {
                Logger.logInfo(LOG_TAG, "The runtime path \"" + JawnConstants.TERMUX_PREFIX_DIR_PATH
                    + "\" is occupied by a non-directory.");
            }
            return false;
        }
        File[] entries = JawnConstants.TERMUX_PREFIX_DIR.listFiles();
        boolean empty = entries == null || entries.length == 0
            || (entries.length == 1
                && JawnConstants.TERMUX_TMP_PREFIX_DIR_PATH.equals(entries[0].getAbsolutePath()));
        if (empty) {
            Logger.logInfo(LOG_TAG, "The runtime path \"" + JawnConstants.TERMUX_PREFIX_DIR_PATH
                + "\" exists but has no installed runtime yet.");
            return false;
        }
        return true;
    }

    private static void unpackRuntime(final Activity activity, final Runnable whenDone,
                                      final ProgressDialog progress) {
        try {
            Logger.logInfo(LOG_TAG, "Installing " + JawnConstants.TERMUX_APP_NAME + " runtime.");

            Error stagingError = JawnFileUtils.isTermuxPrefixStagingDirectoryAccessible(true, true);
            if (stagingError != null) {
                showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(stagingError));
                return;
            }
            Error prefixError = JawnFileUtils.isTermuxPrefixDirectoryAccessible(true, true);
            if (prefixError != null) {
                showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(prefixError));
                return;
            }

            Logger.logInfo(LOG_TAG, "Unpacking the runtime into \""
                + JawnConstants.TERMUX_PREFIX_DIR_PATH + "\".");
            JawnRuntime.install(activity, what -> activity.runOnUiThread(() -> {
                try {
                    progress.setMessage(what);
                } catch (RuntimeException ignored) { }
            }));
            Logger.logInfo(LOG_TAG, "JawnOS runtime installed successfully.");
            activity.runOnUiThread(whenDone);
        } catch (Exception e) {
            showBootstrapErrorDialog(activity, whenDone,
                Logger.getStackTracesMarkdownString(null, Logger.getStackTracesStringArray(e)));
        } finally {
            activity.runOnUiThread(() -> {
                try {
                    progress.dismiss();
                } catch (RuntimeException ignored) { }
            });
        }
    }

    public static void showBootstrapErrorDialog(final Activity activity, final Runnable whenDone,
                                                final String message) {
        Logger.logErrorExtended(LOG_TAG, "Runtime setup error:\n" + message);
        sendBootstrapErrorReport(activity, message);
        activity.runOnUiThread(() -> {
            try {
                new AlertDialog.Builder(activity)
                    .setTitle(R.string.bootstrap_error_title)
                    .setMessage(R.string.bootstrap_error_body)
                    .setNegativeButton(R.string.bootstrap_error_abort, (dialog, which) -> {
                        dialog.dismiss();
                        activity.finish();
                    })
                    .setPositiveButton(R.string.bootstrap_error_try_again, (dialog, which) -> {
                        dialog.dismiss();
                        setupBootstrapIfNeeded(activity, whenDone);
                    })
                    .show();
            } catch (WindowManager.BadTokenException ignored) { }
        });
    }

    private static void sendBootstrapErrorReport(final Activity activity, final String message) {
        CrashUtils.sendCrashReportNotification(activity, LOG_TAG,
            "## Runtime Setup Error\n\n" + message + "\n\n"
                + JawnUtils.getTermuxDebugMarkdownString(activity),
            true, true);
    }

    static void setupStorageSymlinks(final Context context) {
        Thread worker = new Thread(() -> {
            Logger.logInfo(STORAGE_TAG, "Linking storage directories.");
            try {
                File storageDir = JawnConstants.TERMUX_STORAGE_HOME_DIR;
                Error clearError = FileUtils.clearDirectory("~/storage", storageDir.getAbsolutePath());
                if (clearError != null) {
                    Logger.logErrorAndShowToast(context, STORAGE_TAG, clearError.getMessage());
                    Logger.logErrorExtended(STORAGE_TAG, "Storage link setup failed\n" + clearError);
                    CrashUtils.sendCrashReportNotification(context, STORAGE_TAG,
                        "## Storage Link Error\n\n" + Error.getErrorMarkdownString(clearError), true, true);
                    return;
                }

                link(storageDir, "shared", Environment.getExternalStorageDirectory());
                link(storageDir, "downloads",
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS));
                link(storageDir, "dcim",
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DCIM));
                link(storageDir, "pictures",
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES));
                link(storageDir, "music",
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC));
                link(storageDir, "movies",
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES));

                File[] externalDirs = context.getExternalFilesDirs(null);
                if (externalDirs != null) {
                    for (int i = 1; i < externalDirs.length; i++) {
                        if (externalDirs[i] != null) {
                            link(storageDir, "external-" + i, externalDirs[i]);
                        }
                    }
                }
                Logger.logInfo(STORAGE_TAG, "Storage links created.");
            } catch (Exception e) {
                Logger.logErrorAndShowToast(context, STORAGE_TAG, e.getMessage());
                Logger.logStackTraceWithMessage(STORAGE_TAG, "Storage link setup failed", e);
                CrashUtils.sendCrashReportNotification(context, STORAGE_TAG,
                    "## Storage Link Error\n\n"
                        + Logger.getStackTracesMarkdownString(null, Logger.getStackTracesStringArray(e)),
                    true, true);
            }
        }, "jawn-storage-links");
        worker.setDaemon(true);
        worker.start();
    }

    private static void link(File storageDir, String name, File target) throws Exception {
        Logger.logInfo(STORAGE_TAG, "Linking ~/storage/" + name
            + " to \"" + target.getAbsolutePath() + "\".");
        Os.symlink(target.getAbsolutePath(), new File(storageDir, name).getAbsolutePath());
    }
}
