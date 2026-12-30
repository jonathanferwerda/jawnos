package com.jawnos.app.utils;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.os.Environment;

import androidx.annotation.Nullable;

import com.jawnos.R;
import com.jawnos.app.models.UserAction;
import com.jawnos.shared.activities.ReportActivity;
import com.jawnos.shared.data.DataUtils;
import com.jawnos.shared.file.FileUtils;
import com.jawnos.shared.jawnos.AndroidUtils;
import com.jawnos.shared.jawnos.JawnConstants;
import com.jawnos.shared.jawnos.JawnUtils;
import com.jawnos.shared.logger.Logger;
import com.jawnos.shared.models.ReportInfo;
import com.jawnos.shared.models.errors.Error;
import com.jawnos.shared.notification.JawnNotificationUtils;
import com.jawnos.shared.notification.NotificationUtils;
import com.jawnos.shared.settings.preferences.JawnSharedPreferences;

import java.nio.charset.Charset;

/** Reports the app writes on a crash and the notification that opens them. */
public final class CrashUtils {

    private static final String LOG_TAG = "CrashUtils";
    private static final int ICON_COLOR = 0xFF607D8B;
    private static final String REPORT_TITLE_SUFFIX = " Crash Report";

    private CrashUtils() { }

    /**
     * Reads the crash note a previous process left behind, archives it and
     * posts its notification, unless the person has turned crash notifications
     * off.
     */
    public static void notifyAppCrashOnLastRun(final Context context, final String logTagParam) {
        if (context == null) return;
        JawnSharedPreferences preferences = JawnSharedPreferences.build(context);
        if (preferences == null || !preferences.areCrashReportNotificationsEnabled()) return;

        final String tag = DataUtils.getDefaultIfNull(logTagParam, LOG_TAG);
        Thread reader = new Thread(() -> {
            if (!FileUtils.regularFileExists(JawnConstants.TERMUX_CRASH_LOG_FILE_PATH, false)) return;

            StringBuilder builder = new StringBuilder();
            Error readError = FileUtils.readStringFromFile(
                "crash log", JawnConstants.TERMUX_CRASH_LOG_FILE_PATH,
                Charset.defaultCharset(), builder, false);
            if (readError != null) {
                Logger.logErrorExtended(tag, readError.toString());
                return;
            }

            Error moveError = FileUtils.moveRegularFile(
                "crash log", JawnConstants.TERMUX_CRASH_LOG_FILE_PATH,
                JawnConstants.TERMUX_CRASH_LOG_BACKUP_FILE_PATH, true);
            if (moveError != null) Logger.logErrorExtended(tag, moveError.toString());

            String report = builder.toString();
            if (report.isEmpty()) return;

            Logger.logDebug(tag, "Found a crash report at \"" + JawnConstants.TERMUX_CRASH_LOG_FILE_PATH + "\".");
            sendCrashReportNotification(context, tag, report, false, false);
        }, "jawn-crash-report-reader");
        reader.setDaemon(true);
        reader.start();
    }

    /**
     * Posts a crash-report notification that opens the report screen when
     * tapped. A forced notification ignores the preference; otherwise the
     * caller's preference decides.
     */
    public static void sendCrashReportNotification(final Context context, String logTag, String message,
                                                   boolean forceNotification, boolean addAppAndDeviceInfo) {
        if (context == null) return;
        JawnSharedPreferences preferences = JawnSharedPreferences.build(context);
        if (preferences == null) return;
        if (!forceNotification && !preferences.areCrashReportNotificationsEnabled()) return;

        final String tag = DataUtils.getDefaultIfNull(logTag, LOG_TAG);
        final String title = JawnConstants.TERMUX_APP_NAME + REPORT_TITLE_SUFFIX;
        Logger.logDebug(tag, "Posting \"" + title + "\" notification.");

        StringBuilder text = new StringBuilder(message == null ? "" : message);
        if (addAppAndDeviceInfo) {
            text.append("\n\n").append(JawnUtils.getAppInfoMarkdownString(context, true));
            text.append("\n\n").append(AndroidUtils.getDeviceInfoMarkdownString(context));
        }

        String action = UserAction.CRASH_REPORT.getName();
        String logFile = Environment.getExternalStorageDirectory() + "/"
            + FileUtils.sanitizeFileName(JawnConstants.TERMUX_APP_NAME + "-" + action + ".log", true, true);
        ReportActivity.NewInstanceResult result = ReportActivity.newInstance(context, new ReportInfo(
            action, tag, title, null, text.toString(),
            "\n\n" + JawnUtils.getReportIssueMarkdownString(context), true, action, logFile));
        if (result.contentIntent == null) return;

        int id = JawnNotificationUtils.getNextNotificationId(context);
        PendingIntent openIntent = PendingIntent.getActivity(
            context, id, result.contentIntent, PendingIntent.FLAG_UPDATE_CURRENT);
        PendingIntent dismissIntent = result.deleteIntent == null ? null
            : PendingIntent.getBroadcast(context, id, result.deleteIntent, PendingIntent.FLAG_UPDATE_CURRENT);

        setupCrashReportsNotificationChannel(context);
        Notification.Builder builder = getCrashReportsNotificationBuilder(
            context, title, null, null, openIntent, dismissIntent, NotificationUtils.NOTIFICATION_MODE_VIBRATE);
        if (builder == null) return;

        NotificationManager manager = NotificationUtils.getNotificationManager(context);
        if (manager != null) manager.notify(id, builder.build());
    }

    /** Builds the crash notification on the house crash-report channel. */
    @Nullable
    public static Notification.Builder getCrashReportsNotificationBuilder(
            final Context context, final CharSequence title, final CharSequence notificationText,
            final CharSequence notificationBigText, final PendingIntent contentIntent,
            final PendingIntent deleteIntent, final int notificationMode) {
        Notification.Builder builder = NotificationUtils.geNotificationBuilder(context,
            JawnConstants.TERMUX_CRASH_REPORTS_NOTIFICATION_CHANNEL_ID, Notification.PRIORITY_HIGH,
            title, notificationText, notificationBigText, contentIntent, deleteIntent, notificationMode);
        if (builder == null) return null;
        return builder.setShowWhen(true)
            .setSmallIcon(R.drawable.ic_error_notification)
            .setColor(ICON_COLOR)
            .setAutoCancel(true);
    }

    /** Creates the crash-report channel; the system keeps an existing one. */
    public static void setupCrashReportsNotificationChannel(final Context context) {
        NotificationUtils.setupNotificationChannel(context,
            JawnConstants.TERMUX_CRASH_REPORTS_NOTIFICATION_CHANNEL_ID,
            JawnConstants.TERMUX_CRASH_REPORTS_NOTIFICATION_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_HIGH);
    }
}
