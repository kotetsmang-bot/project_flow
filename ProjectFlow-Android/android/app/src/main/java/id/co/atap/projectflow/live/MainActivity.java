package id.co.atap.projectflow.live;

import android.Manifest;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.media.RingtoneManager;
import android.os.Build;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.print.PageRange;
import android.print.PrintAttributes;
import android.print.PrintDocumentAdapter;
import android.print.PrintManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import androidx.core.app.ActivityCompat;
import androidx.core.app.NotificationCompat;
import androidx.core.content.ContextCompat;

import com.getcapacitor.BridgeActivity;
import com.google.firebase.messaging.FirebaseMessaging;

import org.json.JSONObject;

import java.lang.ref.WeakReference;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public class MainActivity extends BridgeActivity {
    private static final String CHANNEL_ID = ProjectFlowMessagingService.CHANNEL_ID;
    private static final int REQ_POST_NOTIFICATIONS = 1001;
    private static WeakReference<MainActivity> activeInstance;

    private WebView activePrintWebView;
    private String pendingRoute;
    private String pendingTargetId;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        activeInstance = new WeakReference<>(this);
        ProjectFlowMessagingService.ensureNotificationChannel(this);
        requestNotificationPermissionIfNeeded();
        if (this.bridge != null && this.bridge.getWebView() != null) {
            this.bridge.getWebView().addJavascriptInterface(new ProjectFlowNativeBridge(), "ProjectFlowNative");
        }
        handleNotificationIntent(getIntent());
        fetchAndSyncFcmToken();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleNotificationIntent(intent);
    }

    @Override
    public void onDestroy() {
        if (activePrintWebView != null) {
            try {
                activePrintWebView.destroy();
            } catch (Exception ignored) {
            }
            activePrintWebView = null;
        }
        if (activeInstance != null && activeInstance.get() == this) {
            activeInstance.clear();
        }
        super.onDestroy();
    }

    private void handleNotificationIntent(Intent intent) {
        if (intent == null) return;
        String route = intent.getStringExtra("pf_route");
        if (route == null || route.trim().isEmpty()) {
            route = intent.getStringExtra("route");
        }
        String targetId = intent.getStringExtra("pf_target_id");
        if (targetId == null || targetId.trim().isEmpty()) {
            targetId = intent.getStringExtra("targetId");
        }
        if (route != null && !route.trim().isEmpty()) {
            pendingRoute = route.trim();
            pendingTargetId = targetId != null ? targetId.trim() : "";
            dispatchPendingRouteToWebView();
        }
    }

    private void dispatchPendingRouteToWebView() {
        final String r = pendingRoute;
        final String t = pendingTargetId != null ? pendingTargetId : "";
        if (r == null || r.isEmpty()) return;
        new Handler(Looper.getMainLooper()).postDelayed(() -> {
            if (bridge != null && bridge.getWebView() != null) {
                String js = "window.onAndroidOpenRoute && window.onAndroidOpenRoute(" +
                    JSONObject.quote(r) + ", " + JSONObject.quote(t) + ");";
                bridge.getWebView().evaluateJavascript(js, null);
            }
        }, 600);
    }

    private void fetchAndSyncFcmToken() {
        try {
            FirebaseMessaging.getInstance().getToken().addOnSuccessListener(token -> {
                if (token == null || token.trim().isEmpty()) return;
                getSharedPreferences(ProjectFlowMessagingService.PREFS_NAME, MODE_PRIVATE)
                    .edit()
                    .putString(ProjectFlowMessagingService.KEY_FCM_TOKEN, token.trim())
                    .apply();
                notifyWebViewToken(token.trim());
                new Handler(Looper.getMainLooper()).postDelayed(() -> notifyWebViewToken(token.trim()), 2500);
            });
        } catch (Exception ignored) {
        }
    }

    public static void notifyWebViewToken(final String token) {
        if (token == null || token.trim().isEmpty()) return;
        final MainActivity activity = activeInstance != null ? activeInstance.get() : null;
        if (activity == null) return;
        activity.runOnUiThread(() -> {
            if (activity.bridge != null && activity.bridge.getWebView() != null) {
                String js = "window.onAndroidFcmToken && window.onAndroidFcmToken(" + JSONObject.quote(token.trim()) + ");";
                activity.bridge.getWebView().evaluateJavascript(js, null);
            }
        });
    }

    private void requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                    != PackageManager.PERMISSION_GRANTED) {
                ActivityCompat.requestPermissions(
                    this,
                    new String[]{Manifest.permission.POST_NOTIFICATIONS},
                    REQ_POST_NOTIFICATIONS
                );
            }
        }
    }

    private static final Pattern PAGE_MM_SIZE_PATTERN = Pattern.compile(
        "@page\\s*\\{[^}]*size\\s*:\\s*(\\d+(?:\\.\\d+)?)mm\\s+(\\d+(?:\\.\\d+)?)mm",
        Pattern.CASE_INSENSITIVE
    );
    private static final Pattern PAGE_LANDSCAPE_PATTERN = Pattern.compile(
        "@page\\s*\\{[^}]*size\\s*:[^;{}]*landscape",
        Pattern.CASE_INSENSITIVE
    );

    private PrintAttributes buildPrintAttributes(String html, String jobTitle) {
        PrintAttributes.Builder builder = new PrintAttributes.Builder()
            .setMinMargins(PrintAttributes.Margins.NO_MARGINS);
        String sourceHtml = html != null ? html : "";
        String title = jobTitle != null ? jobTitle : "";

        Matcher mmMatcher = PAGE_MM_SIZE_PATTERN.matcher(sourceHtml);
        if (mmMatcher.find()) {
            try {
                double widthMm = Double.parseDouble(mmMatcher.group(1));
                double heightMm = Double.parseDouble(mmMatcher.group(2));
                int widthMils = Math.max(100, (int) Math.round((widthMm * 1000.0) / 25.4));
                int heightMils = Math.max(100, (int) Math.round((heightMm * 1000.0) / 25.4));
                String wLabel = (widthMm == Math.rint(widthMm))
                    ? String.format(Locale.US, "%.0f", widthMm)
                    : String.format(Locale.US, "%.1f", widthMm);
                String hLabel = (heightMm == Math.rint(heightMm))
                    ? String.format(Locale.US, "%.0f", heightMm)
                    : String.format(Locale.US, "%.1f", heightMm);
                PrintAttributes.MediaSize customSize = new PrintAttributes.MediaSize(
                    "ATAP_LABEL_" + wLabel + "x" + hLabel,
                    "Label " + wLabel + "x" + hLabel + " mm",
                    widthMils,
                    heightMils
                );
                builder.setMediaSize(customSize);
                return builder.build();
            } catch (Exception ignored) {
            }
        }

        if (PAGE_LANDSCAPE_PATTERN.matcher(sourceHtml).find()) {
            builder.setMediaSize(PrintAttributes.MediaSize.ISO_A4.asLandscape());
            return builder.build();
        }

        if (title.toLowerCase(Locale.ROOT).contains("label pengiriman")
                || title.toLowerCase(Locale.ROOT).contains("label_pengiriman")) {
            return builder.build();
        }

        builder.setMediaSize(PrintAttributes.MediaSize.ISO_A4);
        return builder.build();
    }

    public class ProjectFlowNativeBridge {
        @JavascriptInterface
        public boolean isAndroidNative() {
            return true;
        }

        @JavascriptInterface
        public String getFcmToken() {
            try {
                return getSharedPreferences(ProjectFlowMessagingService.PREFS_NAME, MODE_PRIVATE)
                    .getString(ProjectFlowMessagingService.KEY_FCM_TOKEN, "");
            } catch (Exception ignored) {
                return "";
            }
        }

        @JavascriptInterface
        public String consumePendingRoute() {
            if (pendingRoute == null || pendingRoute.isEmpty()) return "";
            try {
                JSONObject obj = new JSONObject();
                obj.put("route", pendingRoute);
                obj.put("targetId", pendingTargetId != null ? pendingTargetId : "");
                pendingRoute = null;
                pendingTargetId = null;
                return obj.toString();
            } catch (Exception ignored) {
                return "";
            }
        }

        @JavascriptInterface
        public void printHtml(final String html, final String jobTitle) {
            runOnUiThread(() -> {
                try {
                    String safeTitle = (jobTitle != null && !jobTitle.trim().isEmpty())
                        ? jobTitle.trim().replaceAll("[^a-zA-Z0-9._\\- ]", "_")
                        : "ProjectFlow-Dokumen";

                    if (activePrintWebView != null) {
                        try {
                            activePrintWebView.destroy();
                        } catch (Exception ignored) {
                        }
                        activePrintWebView = null;
                    }

                    final WebView printView = new WebView(MainActivity.this);
                    printView.getSettings().setJavaScriptEnabled(false);
                    printView.getSettings().setAllowFileAccess(false);
                    printView.getSettings().setLoadWithOverviewMode(true);
                    printView.getSettings().setUseWideViewPort(true);

                    final String htmlPayload = html != null ? html : "";
                    final PrintAttributes printAttributes = buildPrintAttributes(htmlPayload, safeTitle);

                    printView.setWebViewClient(new WebViewClient() {
                        @Override
                        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                            return false;
                        }

                        @Override
                        public void onPageFinished(WebView view, String url) {
                            PrintManager printManager = (PrintManager) getSystemService(Context.PRINT_SERVICE);
                            if (printManager != null) {
                                final PrintDocumentAdapter delegate = view.createPrintDocumentAdapter(safeTitle);
                                PrintDocumentAdapter safeAdapter = new PrintDocumentAdapter() {
                                    @Override
                                    public void onStart() {
                                        delegate.onStart();
                                    }

                                    @Override
                                    public void onLayout(
                                        PrintAttributes oldAttributes,
                                        PrintAttributes newAttributes,
                                        CancellationSignal cancellationSignal,
                                        LayoutResultCallback callback,
                                        Bundle extras
                                    ) {
                                        delegate.onLayout(oldAttributes, newAttributes, cancellationSignal, callback, extras);
                                    }

                                    @Override
                                    public void onWrite(
                                        PageRange[] pages,
                                        ParcelFileDescriptor destination,
                                        CancellationSignal cancellationSignal,
                                        WriteResultCallback callback
                                    ) {
                                        delegate.onWrite(pages, destination, cancellationSignal, callback);
                                    }

                                    @Override
                                    public void onFinish() {
                                        try {
                                            delegate.onFinish();
                                        } finally {
                                            runOnUiThread(() -> {
                                                if (activePrintWebView == printView) {
                                                    try {
                                                        printView.destroy();
                                                    } catch (Exception ignored) {
                                                    }
                                                    activePrintWebView = null;
                                                }
                                            });
                                        }
                                    }
                                };
                                printManager.print(safeTitle, safeAdapter, printAttributes);
                            } else if (activePrintWebView == printView) {
                                try {
                                    printView.destroy();
                                } catch (Exception ignored) {
                                }
                                activePrintWebView = null;
                            }
                        }
                    });

                    activePrintWebView = printView;
                    printView.loadDataWithBaseURL(
                        "https://projectflow.aptek.workers.dev/",
                        htmlPayload,
                        "text/html",
                        "UTF-8",
                        null
                    );
                } catch (Exception ignored) {
                }
            });
        }

        @JavascriptInterface
        public void showNotification(final int notifId, final String title, final String body) {
            runOnUiThread(() -> {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                            && ContextCompat.checkSelfPermission(MainActivity.this, Manifest.permission.POST_NOTIFICATIONS)
                            != PackageManager.PERMISSION_GRANTED) {
                        return;
                    }

                    Intent intent = new Intent(MainActivity.this, MainActivity.class);
                    intent.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
                    PendingIntent pendingIntent = PendingIntent.getActivity(
                        MainActivity.this,
                        notifId,
                        intent,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
                    );

                    NotificationCompat.Builder builder = new NotificationCompat.Builder(MainActivity.this, CHANNEL_ID)
                        .setSmallIcon(R.mipmap.ic_launcher)
                        .setContentTitle(title != null && !title.trim().isEmpty() ? title.trim() : "ProjectFlow")
                        .setContentText(body != null ? body.trim() : "")
                        .setStyle(new NotificationCompat.BigTextStyle().bigText(body != null ? body.trim() : ""))
                        .setPriority(NotificationCompat.PRIORITY_HIGH)
                        .setDefaults(NotificationCompat.DEFAULT_ALL)
                        .setSound(RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION))
                        .setAutoCancel(true)
                        .setContentIntent(pendingIntent);

                    NotificationManager manager = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
                    if (manager != null) {
                        manager.notify(notifId, builder.build());
                    }
                } catch (Exception ignored) {
                }
            });
        }
    }
}
