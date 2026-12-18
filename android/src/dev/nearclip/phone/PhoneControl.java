package dev.nearclip.phone;

import android.accessibilityservice.*;
import android.app.*;
import android.content.*;
import android.graphics.*;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.os.*;
import android.text.InputType;
import android.util.Log;
import android.view.*;
import android.view.accessibility.AccessibilityEvent;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.SurroundingText;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.*;

public final class PhoneControl extends AccessibilityService {
    private static final String PREFS = "nearclip_pairing";

    static PhoneControl instance;
    static Runnable onStateChange;

    String status = "";
    private final Handler main = new Handler(Looper.getMainLooper());
    private Socket socket;
    private WindowManager wm;
    private View pointer;
    private boolean connected, connecting, active, held, autoReconnect = true;
    private boolean scrolling, scrollEnding, strokeInFlight;
    private float scrollX, scrollY, pendingScrollDx, pendingScrollDy;
    private GestureDescription.StrokeDescription activeStroke;
    private Runnable scrollIdleEnd;
    private boolean liveDragging, dragEnding, dragInFlight;
    private float dragCurX, dragCurY, dragTargetX, dragTargetY;
    private GestureDescription.StrokeDescription dragStroke;
    private ConnectivityManager cm;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private int reconnectAttempt;
    private Runnable reconnectTask;
    private String connectedHost, composedText = "", switchShortcut = "⌃⌥3";
    private float x, y, sx, sy;
    private long downAt, scrollAt, hscrollAt;

    private boolean isScreenReadyForSession() {
        KeyguardManager km = getSystemService(KeyguardManager.class);
        PowerManager pm = getSystemService(PowerManager.class);
        return (km == null || !km.isKeyguardLocked()) && (pm == null || pm.isInteractive());
    }

    private final BroadcastReceiver sessionReceiver = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            String action = i.getAction();
            if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                disconnectSession(false);
            } else if (Intent.ACTION_SCREEN_ON.equals(action) || Intent.ACTION_USER_PRESENT.equals(action)) {
                if (autoReconnect && hasSavedPairing() && !connected && !connecting && isScreenReadyForSession()) {
                    reconnectAttempt = 0;
                    scheduleReconnect(300);
                }
            }
        }
    };

    boolean hasSavedPairing() {
        SharedPreferences p = getSharedPreferences(PREFS, MODE_PRIVATE);
        String h = p.getString("host", "");
        int port = p.getInt("port", 0);
        String sec = p.getString("secret", "");
        return !h.isEmpty() && port >= 1024 && port <= 65535 && !sec.isEmpty();
    }

    String savedHost() {
        return getSharedPreferences(PREFS, MODE_PRIVATE).getString("host", "");
    }

    boolean isAutoReconnectEnabled() { return autoReconnect; }

    private String savedInvite() {
        SharedPreferences p = getSharedPreferences(PREFS, MODE_PRIVATE);
        String h = p.getString("host", "");
        int port = p.getInt("port", 0);
        String sec = p.getString("secret", "");
        if (h.isEmpty() || port < 1024 || port > 65535 || sec.isEmpty()) return null;
        return "NC1|" + h + "|" + port + "|" + sec;
    }

    private void savePairing(String invite) {
        try {
            String[] p = invite.split("[|]", -1);
            if (p.length != 4) return;
            getSharedPreferences(PREFS, MODE_PRIVATE).edit()
                .putString("host", p[1])
                .putInt("port", Integer.parseInt(p[2]))
                .putString("secret", p[3])
                .apply();
        } catch (RuntimeException ignored) {}
    }

    private void clearSavedPairing() {
        getSharedPreferences(PREFS, MODE_PRIVATE).edit().clear().apply();
    }

    private void cancelReconnect() {
        if (reconnectTask != null) {
            main.removeCallbacks(reconnectTask);
            reconnectTask = null;
        }
    }

    private void scheduleReconnect(long delayMs) {
        cancelReconnect();
        if (!autoReconnect || !hasSavedPairing() || !isScreenReadyForSession()) return;
        reconnectTask = () -> {
            reconnectTask = null;
            if (!autoReconnect || connected || connecting || !isScreenReadyForSession()) return;
            String invite = savedInvite();
            if (invite != null) startConnection(invite);
        };
        main.postDelayed(reconnectTask, delayMs);
    }

    private long nextBackoffMs() {
        int[] steps = {500, 1000, 2000, 3000, 5000};
        int idx = Math.min(reconnectAttempt++, steps.length - 1);
        return steps[idx];
    }

    static boolean ko() {
        return "ko".equalsIgnoreCase(Locale.getDefault().getLanguage());
    }

    private static String msg(String koText, String enText) {
        return ko() ? koText : enText;
    }

    boolean isConnected() { return connected; }
    boolean isConnecting() { return connecting; }
    String host() { return connectedHost; }
    String switchShortcut() { return switchShortcut; }

    private void notifyUI() {
        Runnable cb = onStateChange;
        if (cb != null) cb.run();
    }

    @Override protected void onServiceConnected() {
        instance = this;
        wm = getSystemService(WindowManager.class);
        status = hasSavedPairing()
            ? msg("Mac(" + savedHost() + ") 재연결 준비됨", "Ready to reconnect to Mac (" + savedHost() + ")")
            : msg("QR 스캔 준비됨", "Ready to scan");
        IntentFilter filter = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_USER_PRESENT);
        registerReceiver(sessionReceiver, filter, RECEIVER_NOT_EXPORTED);
        cm = getSystemService(ConnectivityManager.class);
        if (cm != null) {
            wifiCallback = new ConnectivityManager.NetworkCallback() {
                @Override public void onAvailable(Network network) {
                    main.post(() -> {
                        if (autoReconnect && hasSavedPairing() && !connected && !connecting && isScreenReadyForSession()) {
                            reconnectAttempt = 0;
                            scheduleReconnect(300);
                        }
                    });
                }
            };
            try {
                cm.registerNetworkCallback(
                    new NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(),
                    wifiCallback
                );
            } catch (RuntimeException ignored) {
                wifiCallback = null;
            }
        }
        notifyUI();
        if (hasSavedPairing() && isScreenReadyForSession()) {
            scheduleReconnect(300);
        }
    }

    @Override public void onAccessibilityEvent(AccessibilityEvent event) {}
    @Override public void onInterrupt() { stop(); }

    @Override public void onDestroy() {
        stop();
        if (instance == this) {
            try { unregisterReceiver(sessionReceiver); } catch (RuntimeException ignored) {}
            if (cm != null && wifiCallback != null) {
                try { cm.unregisterNetworkCallback(wifiCallback); } catch (RuntimeException ignored) {}
                wifiCallback = null;
            }
            instance = null;
        }
        notifyUI();
        super.onDestroy();
    }

    private void say(String text) {
        status = text;
        notifyUI();
    }

    void stop() {
        autoReconnect = false;
        disconnectSession(false);
    }

    void reconnectSaved() {
        String invite = savedInvite();
        if (invite == null) return;
        autoReconnect = true;
        reconnectAttempt = 0;
        cancelReconnect();
        startConnection(invite);
    }

    void forget() {
        autoReconnect = false;
        clearSavedPairing();
        disconnectSession(false);
        say(msg("QR 스캔 준비됨", "Ready to scan"));
    }

    private void disconnectSession(boolean updateStatus) {
        cancelReconnect();
        Socket old = socket;
        socket = null;
        if (old != null) try { old.close(); } catch (IOException ignored) {}
        connected = false;
        connecting = false;
        connectedHost = null;
        active = false;
        held = false;
        composedText = "";
        switchShortcut = "⌃⌥3";
        resetScrollState();
        resetDragState();
        if (pointer != null) {
            try { wm.removeView(pointer); } catch (RuntimeException ignored) {}
            pointer = null;
        }
        if (updateStatus) {
            status = hasSavedPairing()
                ? msg("Mac(" + savedHost() + ")과 연결 끊김", "Disconnected from Mac (" + savedHost() + ")")
                : msg("QR 스캔 준비됨", "Ready to scan");
            notifyUI();
        } else {
            notifyUI();
        }
    }

    void connect(String invite) {
        autoReconnect = true;
        reconnectAttempt = 0;
        cancelReconnect();
        startConnection(invite);
    }

    private void startConnection(String invite) {
        disconnectSession(false);
        String host = "";
        try { host = invite.split("[|]", -1)[1]; } catch (RuntimeException ignored) {}
        final String targetHost = host;
        Socket client = new Socket();
        socket = client;
        connecting = true;
        status = msg("Mac(" + targetHost + ")에 연결 중…", "Connecting to Mac (" + targetHost + ")…");
        notifyUI();
        new Thread(() -> {
            final boolean[] endedByPeer = {false};
            try (client) {
                client.connect(Channel.address(invite), 4000);
                client.setSoTimeout(10000);
                client.setTcpNoDelay(true);
                client.setKeepAlive(true);
                DataInputStream input = new DataInputStream(client.getInputStream());
                Channel link = new Channel(Base64.getDecoder().decode(invite.split("[|]")[3]), input, client.getOutputStream());
                if (!"ready".equals(link.read(input))) throw new IOException();
                main.post(() -> {
                    if (client == socket) {
                        savePairing(invite);
                        reconnectAttempt = 0;
                        onConnected(targetHost);
                    }
                });
                while (!client.isClosed()) {
                    String event = link.read(input);
                    if ("bye".equals(event)) {
                        endedByPeer[0] = true;
                        break;
                    }
                    if (!"ping".equals(event)) {
                        main.post(() -> { if (client == socket) handle(event); });
                    }
                }
            } catch (Exception ignored) {
            } finally {
                main.post(() -> {
                    if (client == socket) {
                        disconnectSession(false);
                        if (endedByPeer[0]) {
                            autoReconnect = false;
                            say(msg("Mac에서 연결을 해제했습니다.", "Disconnected by Mac."));
                        } else if (autoReconnect && hasSavedPairing()) {
                            say(msg("Mac(" + savedHost() + ") 재연결 대기 중…", "Waiting to reconnect to Mac (" + savedHost() + ")…"));
                            scheduleReconnect(nextBackoffMs());
                        } else {
                            say(msg("연결이 끊어졌습니다.", "Disconnected."));
                        }
                    }
                });
            }
        }, "NearClip phone").start();
    }

    private void onConnected(String host) {
        if (getSystemService(KeyguardManager.class).isKeyguardLocked()) { stop(); return; }
        connecting = false;
        connected = true;
        connectedHost = host;
        status = msg("Mac과 연결됨 · " + host, "Connected to Mac · " + host);
        notifyUI();
    }

    private WindowManager.LayoutParams pointerParams() {
        int flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
            | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
            | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
            | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            | WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON;
        WindowManager.LayoutParams p = new WindowManager.LayoutParams(
            dp(22), dp(22),
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            flags, PixelFormat.TRANSLUCENT
        );
        p.gravity = Gravity.TOP | Gravity.LEFT;
        p.setFitInsetsTypes(0);
        p.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        return p;
    }

    private int dp(int n) {
        return Math.round(n * getResources().getDisplayMetrics().density);
    }

    private void drag(float x1, float y1, float x2, float y2, int duration) {
        Path path = new Path();
        path.moveTo(x1, y1);
        if (x1 != x2 || y1 != y2) path.lineTo(x2, y2);
        dispatchGesture(
            new GestureDescription.Builder()
                .addStroke(new GestureDescription.StrokeDescription(path, 0, Math.max(20, duration)))
                .build(),
            null, null
        );
    }

    private void sendKey(InputMethod.AccessibilityInputConnection connection, int keyCode, int metaState) {
        long t = SystemClock.uptimeMillis();
        connection.sendKeyEvent(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, keyCode, 0, metaState));
        connection.sendKeyEvent(new KeyEvent(t, t + 10, KeyEvent.ACTION_UP, keyCode, 0, metaState));
    }

    private void deleteBeforeCursor(InputMethod.AccessibilityInputConnection connection, boolean wholeLine, int ctrl, int shift) {
        SurroundingText st = connection.getSurroundingText(wholeLine ? 1024 : 256, 0, 0);
        if (st != null && st.getText() != null) {
            CharSequence txt = st.getText();
            int len = txt.length();
            int s = Math.max(0, Math.min(len, st.getSelectionStart()));
            int e = Math.max(0, Math.min(len, st.getSelectionEnd()));
            int pos = Math.min(s, e);
            int end = Math.max(s, e);
            if (end > pos) {
                sendKey(connection, KeyEvent.KEYCODE_DEL, 0);
                return;
            }
            if (pos == 0) return;
            if (wholeLine) {
                int cut = pos;
                while (cut > 0 && txt.charAt(cut - 1) != '\n') cut--;
                int del = pos - cut;
                if (del == 0) del = 1;
                connection.deleteSurroundingText(del, 0);
                return;
            }
            int cut = pos;
            while (cut > 0 && Character.isWhitespace(txt.charAt(cut - 1)) && txt.charAt(cut - 1) != '\n') cut--;
            if (cut == pos && cut > 0 && txt.charAt(cut - 1) == '\n') {
                cut--;
            } else {
                while (cut > 0 && !Character.isWhitespace(txt.charAt(cut - 1))) cut--;
            }
            int del = pos - cut;
            if (del > 0) connection.deleteSurroundingText(del, 0);
            return;
        }
        if (wholeLine) {
            sendKey(connection, KeyEvent.KEYCODE_MOVE_HOME, shift);
            main.postDelayed(() -> sendKey(connection, KeyEvent.KEYCODE_DEL, 0), 25);
        } else {
            sendKey(connection, KeyEvent.KEYCODE_DEL, ctrl);
        }
    }

    private void resetDragState() {
        liveDragging = false;
        dragEnding = false;
        dragInFlight = false;
        dragStroke = null;
    }

    private void pumpDrag() {
        if (dragInFlight || (!liveDragging && !dragEnding)) return;
        if (dragEnding) {
            if (dragStroke != null) {
                Path path = new Path();
                path.moveTo(dragCurX, dragCurY);
                if (Math.hypot(dragTargetX - dragCurX, dragTargetY - dragCurY) >= 1f) {
                    path.lineTo(dragTargetX, dragTargetY);
                }
                GestureDescription.StrokeDescription fin = dragStroke.continueStroke(path, 0, 20, false);
                dragStroke = null;
                liveDragging = false;
                dragEnding = false;
                dragInFlight = true;
                dispatchGesture(new GestureDescription.Builder().addStroke(fin).build(), new GestureResultCallback() {
                    @Override public void onCompleted(GestureDescription g) {
                        dragInFlight = false;
                    }
                    @Override public void onCancelled(GestureDescription g) {
                        resetDragState();
                    }
                }, null);
            } else {
                resetDragState();
            }
            return;
        }
        if (dragStroke != null && Math.hypot(dragTargetX - dragCurX, dragTargetY - dragCurY) < 1f) return;
        Path path = new Path();
        path.moveTo(dragCurX, dragCurY);
        path.lineTo(dragTargetX, dragTargetY);
        dragCurX = dragTargetX;
        dragCurY = dragTargetY;
        GestureDescription.StrokeDescription next = dragStroke == null
            ? new GestureDescription.StrokeDescription(path, 0, 20, true)
            : dragStroke.continueStroke(path, 0, 20, true);
        dragStroke = next;
        dragInFlight = true;
        dispatchGesture(new GestureDescription.Builder().addStroke(next).build(), new GestureResultCallback() {
            @Override public void onCompleted(GestureDescription g) {
                dragInFlight = false;
                pumpDrag();
            }
            @Override public void onCancelled(GestureDescription g) {
                resetDragState();
            }
        }, null);
    }

    private void resetScrollState() {
        if (scrollIdleEnd != null) {
            main.removeCallbacks(scrollIdleEnd);
            scrollIdleEnd = null;
        }
        scrolling = false;
        scrollEnding = false;
        strokeInFlight = false;
        pendingScrollDx = 0;
        pendingScrollDy = 0;
        activeStroke = null;
    }

    private float clamp(float v, float lo, float hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    private void pumpScroll(int w, int h) {
        if (strokeInFlight || (!scrolling && !scrollEnding)) return;
        if (scrollEnding) {
            if (activeStroke != null) {
                float pad = dp(16);
                float nx = clamp(scrollX + pendingScrollDx, pad, w - pad);
                float ny = clamp(scrollY + pendingScrollDy, pad, h - pad);
                pendingScrollDx = 0;
                pendingScrollDy = 0;
                Path path = new Path();
                path.moveTo(scrollX, scrollY);
                if (Math.abs(nx - scrollX) >= 0.5f || Math.abs(ny - scrollY) >= 0.5f) {
                    path.lineTo(nx, ny);
                }
                GestureDescription.StrokeDescription fin = activeStroke.continueStroke(path, 0, 20, false);
                activeStroke = null;
                scrolling = false;
                scrollEnding = false;
                strokeInFlight = true;
                dispatchGesture(new GestureDescription.Builder().addStroke(fin).build(), new GestureResultCallback() {
                    @Override public void onCompleted(GestureDescription g) {
                        strokeInFlight = false;
                        if (scrolling || scrollEnding) pumpScroll(w, h);
                    }
                    @Override public void onCancelled(GestureDescription g) {
                        strokeInFlight = false;
                        activeStroke = null;
                    }
                }, null);
            } else {
                resetScrollState();
            }
            return;
        }
        if (Math.abs(pendingScrollDx) < 1f && Math.abs(pendingScrollDy) < 1f) return;

        float pad = dp(16);
        float nx = clamp(scrollX + pendingScrollDx, pad, w - pad);
        float ny = clamp(scrollY + pendingScrollDy, pad, h - pad);
        if (Math.abs(nx - scrollX) < 1f && Math.abs(ny - scrollY) < 1f && activeStroke != null) {
            // Re-anchor smoothly when the synthetic finger hits a screen edge so long scrolls continue.
            Path endPath = new Path();
            endPath.moveTo(scrollX, scrollY);
            GestureDescription.StrokeDescription fin = activeStroke.continueStroke(endPath, 0, 16, false);
            activeStroke = null;
            strokeInFlight = true;
            dispatchGesture(new GestureDescription.Builder().addStroke(fin).build(), new GestureResultCallback() {
                @Override public void onCompleted(GestureDescription g) {
                    strokeInFlight = false;
                    scrollX = clamp(x, w * 0.2f, w * 0.8f);
                    scrollY = clamp(y, h * 0.25f, h * 0.75f);
                    if (scrolling || scrollEnding) pumpScroll(w, h);
                }
                @Override public void onCancelled(GestureDescription g) {
                    strokeInFlight = false;
                    activeStroke = null;
                }
            }, null);
            return;
        }

        pendingScrollDx = 0;
        pendingScrollDy = 0;
        Path path = new Path();
        path.moveTo(scrollX, scrollY);
        path.lineTo(nx, ny);
        scrollX = nx;
        scrollY = ny;
        GestureDescription.StrokeDescription next = activeStroke == null
            ? new GestureDescription.StrokeDescription(path, 0, 26, true)
            : activeStroke.continueStroke(path, 0, 26, true);
        activeStroke = next;
        strokeInFlight = true;
        dispatchGesture(new GestureDescription.Builder().addStroke(next).build(), new GestureResultCallback() {
            @Override public void onCompleted(GestureDescription g) {
                strokeInFlight = false;
                pumpScroll(w, h);
            }
            @Override public void onCancelled(GestureDescription g) {
                strokeInFlight = false;
                activeStroke = null;
            }
        }, null);
    }

    private void clearComposed(InputMethod.AccessibilityInputConnection connection) {
        if (composedText.isEmpty()) return;
        int len = composedText.length();
        SurroundingText st = connection.getSurroundingText(len, 0, 0);
        if (st != null && st.getText() != null) {
            CharSequence t = st.getText();
            int pos = Math.min(Math.max(0, st.getSelectionStart()), t.length());
            if (pos >= len && t.subSequence(pos - len, pos).toString().equals(composedText)) {
                connection.deleteSurroundingText(len, 0);
            }
        } else {
            connection.deleteSurroundingText(len, 0);
        }
        composedText = "";
    }

    private void handle(String event) {
        if (!connected || getSystemService(KeyguardManager.class).isKeyguardLocked()) { stop(); return; }
        Rect r = wm.getCurrentWindowMetrics().getBounds();
        int w = r.width(), h = r.height();

        if ("exit".equals(event)) {
            Log.d("NearClip", "cmd=exit");
            composedText = "";
            resetScrollState();
            resetDragState();
            if (pointer != null) {
                try { wm.removeView(pointer); } catch (RuntimeException ignored) {}
                pointer = null;
            }
            active = held = false;
            return;
        }
        if ("enter".equals(event)) {
            if (active) return;
            Log.d("NearClip", "cmd=enter");
            x = w / 2f; y = h / 2f;
            View dot = new View(this) {
                @Override protected void onDraw(Canvas c) {
                    float cx = getWidth() / 2f, cy = getHeight() / 2f;
                    Paint pen = new Paint(Paint.ANTI_ALIAS_FLAG);
                    pen.setColor(0x44000000);
                    c.drawCircle(cx, cy + dp(1), dp(9), pen);
                    pen.setColor(Color.WHITE);
                    c.drawCircle(cx, cy, dp(9), pen);
                    pen.setColor(0xff0d9488);
                    c.drawCircle(cx, cy, dp(7), pen);
                }
            };
            WindowManager.LayoutParams p = pointerParams();
            p.x = (int) x - dp(11); p.y = (int) y - dp(11);
            wm.addView(dot, p);
            pointer = dot;
            active = true;
            return;
        }
        if ("shortcut".equals(event) || event.startsWith("shortcut ")) {
            switchShortcut = event.length() > 9 ? event.substring(9).trim() : "";
            notifyUI();
            return;
        }
        if (!active) return;

        String[] words = event.split(" ", 2);
        String cmd = words[0];
        String arg = words.length > 1 ? words[1] : "";

        switch (cmd) {
        case "move": {
            if (pointer == null) return;
            String[] coords = arg.split(" ");
            if (coords.length < 2) return;
            try {
                float scale = getResources().getDisplayMetrics().density;
                x = Math.max(0, Math.min(w - 1, x + Integer.parseInt(coords[0]) * scale));
                y = Math.max(0, Math.min(h - 1, y + Integer.parseInt(coords[1]) * scale));
                WindowManager.LayoutParams p = (WindowManager.LayoutParams) pointer.getLayoutParams();
                p.x = (int) x - dp(11); p.y = (int) y - dp(11);
                wm.updateViewLayout(pointer, p);
                if (held) {
                    if (!liveDragging && Math.hypot(x - sx, y - sy) >= dp(8)) {
                        liveDragging = true;
                        dragCurX = sx;
                        dragCurY = sy;
                        dragTargetX = x;
                        dragTargetY = y;
                        pumpDrag();
                    } else if (liveDragging) {
                        dragTargetX = x;
                        dragTargetY = y;
                        pumpDrag();
                    }
                }
            } catch (NumberFormatException ignored) {}
            break;
        }
        case "down":
            composedText = "";
            resetDragState();
            held = true; sx = x; sy = y; downAt = SystemClock.uptimeMillis();
            break;
        case "up":
            if (held) {
                held = false;
                if (liveDragging) {
                    dragEnding = true;
                    dragTargetX = x;
                    dragTargetY = y;
                    pumpDrag();
                } else {
                    long heldMs = SystemClock.uptimeMillis() - downAt;
                    int dur = heldMs >= 420 ? (int) Math.min(Math.max(heldMs, 550), 900) : 40;
                    drag(x, y, x, y, dur);
                }
            }
            break;
        case "back":
            Log.d("NearClip", "cmd=back");
            composedText = "";
            performGlobalAction(GLOBAL_ACTION_BACK);
            break;
        case "nav":
            Log.d("NearClip", "cmd=nav arg=" + arg);
            composedText = "";
            switch (arg) {
            case "home": performGlobalAction(GLOBAL_ACTION_HOME); break;
            case "recents": performGlobalAction(GLOBAL_ACTION_RECENTS); break;
            case "notifications": performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS); break;
            case "quicksettings": performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS); break;
            }
            break;
        case "scroll_start":
            if (scrollIdleEnd != null) { main.removeCallbacks(scrollIdleEnd); scrollIdleEnd = null; }
            scrolling = true;
            scrollEnding = false;
            pendingScrollDx = 0;
            pendingScrollDy = 0;
            activeStroke = null;
            scrollX = clamp(x, w * 0.2f, w * 0.8f);
            scrollY = clamp(y, h * 0.25f, h * 0.75f);
            break;
        case "scroll_move": {
            String[] coords = arg.split(" ");
            if (coords.length < 2) return;
            try {
                float scale = getResources().getDisplayMetrics().density * 1.15f;
                pendingScrollDx += Integer.parseInt(coords[0]) * scale;
                pendingScrollDy += Integer.parseInt(coords[1]) * scale;
                if (!scrolling) {
                    scrolling = true;
                    scrollEnding = false;
                    scrollX = clamp(x, w * 0.2f, w * 0.8f);
                    scrollY = clamp(y, h * 0.25f, h * 0.75f);
                }
                if (scrollIdleEnd != null) main.removeCallbacks(scrollIdleEnd);
                scrollIdleEnd = () -> {
                    scrollIdleEnd = null;
                    if (scrolling) {
                        scrollEnding = true;
                        Rect b = wm.getCurrentWindowMetrics().getBounds();
                        pumpScroll(b.width(), b.height());
                    }
                };
                main.postDelayed(scrollIdleEnd, 220);
                pumpScroll(w, h);
            } catch (NumberFormatException ignored) {}
            break;
        }
        case "scroll_end":
            if (scrollIdleEnd != null) { main.removeCallbacks(scrollIdleEnd); scrollIdleEnd = null; }
            scrollEnding = true;
            pumpScroll(w, h);
            break;
        case "scroll": {
            long now = SystemClock.uptimeMillis();
            if (now - scrollAt <= 85) return;
            try {
                int dy = Integer.parseInt(arg.trim());
                int sign = Integer.signum(dy);
                if (sign == 0) return;
                scrollAt = now;
                float dist = Math.max(h * 0.08f, Math.min(h * 0.42f, Math.abs(dy) * 3.2f * getResources().getDisplayMetrics().density));
                float start = Math.max(h * 0.2f, Math.min(y, h * 0.8f));
                float end = Math.max(dp(16), Math.min(h - dp(16), start + sign * dist));
                Log.d("NearClip", "cmd=scroll dy=" + dy + " dist=" + (int) dist);
                drag(x, start, x, end, 95);
            } catch (NumberFormatException ignored) {}
            break;
        }
        case "hscroll": {
            long now = SystemClock.uptimeMillis();
            if (now - hscrollAt <= 100) return;
            try {
                int dx = Integer.parseInt(arg.trim());
                int sign = Integer.signum(dx);
                if (sign == 0) return;
                hscrollAt = now;
                float dist = Math.max(w * 0.14f, Math.min(w * 0.48f, Math.abs(dx) * 3.5f * getResources().getDisplayMetrics().density));
                float start = Math.max(w * 0.15f, Math.min(x, w * 0.85f));
                float end = Math.max(dp(16), Math.min(w - dp(16), start + sign * dist));
                Log.d("NearClip", "cmd=hscroll dx=" + dx + " dist=" + (int) dist);
                drag(start, y, end, y, 105);
            } catch (NumberFormatException ignored) {}
            break;
        }
        case "delete": case "return": case "newline": case "text": case "compose": case "edit": case "key": {
            if ("edit".equals(cmd) || "key".equals(cmd)) {
                Log.d("NearClip", "cmd=" + cmd + " arg=" + arg);
            }
            InputMethod im = getInputMethod();
            EditorInfo field = im != null ? im.getCurrentInputEditorInfo() : null;
            InputMethod.AccessibilityInputConnection connection = im != null ? im.getCurrentInputConnection() : null;
            if (field == null || connection == null) {
                if ("delete".equals(cmd) || ("key".equals(cmd) && "lhome".equals(arg))) {
                    performGlobalAction(GLOBAL_ACTION_BACK);
                } else if ("return".equals(cmd) || "newline".equals(cmd)) {
                    drag(x, y, x, y, 45);
                } else if ("text".equals(cmd)) {
                    try {
                        String decoded = new String(Base64.getDecoder().decode(arg), StandardCharsets.UTF_8);
                        if (" ".equals(decoded)) {
                            float start = Math.max(h * 0.25f, Math.min(y, h * 0.75f));
                            float end = Math.max(dp(16), start - h * 0.32f);
                            drag(x, start, x, end, 130);
                        }
                    } catch (IllegalArgumentException ignored) {}
                } else if ("key".equals(cmd)) {
                    float sx0 = Math.max(w * 0.2f, Math.min(x, w * 0.8f));
                    float sy0 = Math.max(h * 0.2f, Math.min(y, h * 0.8f));
                    switch (arg) {
                    case "down": drag(sx0, sy0, sx0, Math.max(dp(16), sy0 - h * 0.22f), 115); break;
                    case "up": drag(sx0, sy0, sx0, Math.min(h - dp(16), sy0 + h * 0.22f), 115); break;
                    case "left": drag(sx0, sy0, Math.min(w - dp(16), sx0 + w * 0.28f), sy0, 115); break;
                    case "right": drag(sx0, sy0, Math.max(dp(16), sx0 - w * 0.28f), sy0, 115); break;
                    }
                }
                return;
            }

            int ctrl = KeyEvent.META_CTRL_ON | KeyEvent.META_CTRL_LEFT_ON;
            int shift = KeyEvent.META_SHIFT_ON | KeyEvent.META_SHIFT_LEFT_ON;

            if ("delete".equals(cmd)) {
                composedText = "";
                sendKey(connection, KeyEvent.KEYCODE_DEL, 0);
            } else if ("newline".equals(cmd)) {
                composedText = "";
                connection.commitText("\n", 1, null);
            } else if ("return".equals(cmd)) {
                composedText = "";
                int action = field.imeOptions & EditorInfo.IME_MASK_ACTION;
                boolean multiLine = (field.inputType & InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0;
                if (!multiLine && action != EditorInfo.IME_ACTION_NONE && action != EditorInfo.IME_ACTION_UNSPECIFIED) {
                    connection.performEditorAction(action);
                } else {
                    sendKey(connection, KeyEvent.KEYCODE_ENTER, 0);
                }
            } else if ("text".equals(cmd)) {
                try {
                    String decoded = new String(Base64.getDecoder().decode(arg), StandardCharsets.UTF_8);
                    if (!composedText.isEmpty() && decoded.equals(composedText)) {
                        composedText = "";
                    } else {
                        clearComposed(connection);
                        connection.commitText(decoded, 1, null);
                    }
                } catch (IllegalArgumentException ignored) {}
            } else if ("compose".equals(cmd)) {
                if (arg.isEmpty()) {
                    clearComposed(connection);
                } else {
                    try {
                        String decoded = new String(Base64.getDecoder().decode(arg), StandardCharsets.UTF_8);
                        if (!decoded.equals(composedText)) {
                            clearComposed(connection);
                            if (!decoded.isEmpty()) {
                                connection.commitText(decoded, 1, null);
                                composedText = decoded;
                            }
                        }
                    } catch (IllegalArgumentException ignored) {}
                }
            } else if ("edit".equals(cmd)) {
                composedText = "";
                switch (arg) {
                case "selectAll": connection.performContextMenuAction(android.R.id.selectAll); break;
                case "copy": connection.performContextMenuAction(android.R.id.copy); break;
                case "cut": connection.performContextMenuAction(android.R.id.cut); break;
                case "paste": connection.performContextMenuAction(android.R.id.paste); break;
                case "undo": sendKey(connection, KeyEvent.KEYCODE_Z, ctrl); break;
                case "redo": sendKey(connection, KeyEvent.KEYCODE_Z, ctrl | shift); break;
                }
            } else if ("key".equals(cmd)) {
                composedText = "";
                switch (arg) {
                case "left": sendKey(connection, KeyEvent.KEYCODE_DPAD_LEFT, 0); break;
                case "right": sendKey(connection, KeyEvent.KEYCODE_DPAD_RIGHT, 0); break;
                case "up": sendKey(connection, KeyEvent.KEYCODE_DPAD_UP, 0); break;
                case "down": sendKey(connection, KeyEvent.KEYCODE_DPAD_DOWN, 0); break;
                case "sleft": sendKey(connection, KeyEvent.KEYCODE_DPAD_LEFT, shift); break;
                case "sright": sendKey(connection, KeyEvent.KEYCODE_DPAD_RIGHT, shift); break;
                case "sup": sendKey(connection, KeyEvent.KEYCODE_DPAD_UP, shift); break;
                case "sdown": sendKey(connection, KeyEvent.KEYCODE_DPAD_DOWN, shift); break;
                case "wleft": sendKey(connection, KeyEvent.KEYCODE_DPAD_LEFT, ctrl); break;
                case "wright": sendKey(connection, KeyEvent.KEYCODE_DPAD_RIGHT, ctrl); break;
                case "swleft": sendKey(connection, KeyEvent.KEYCODE_DPAD_LEFT, ctrl | shift); break;
                case "swright": sendKey(connection, KeyEvent.KEYCODE_DPAD_RIGHT, ctrl | shift); break;
                case "home": case "lhome": sendKey(connection, KeyEvent.KEYCODE_MOVE_HOME, 0); break;
                case "end": case "lend": sendKey(connection, KeyEvent.KEYCODE_MOVE_END, 0); break;
                case "shome": sendKey(connection, KeyEvent.KEYCODE_MOVE_HOME, shift); break;
                case "send": sendKey(connection, KeyEvent.KEYCODE_MOVE_END, shift); break;
                case "docstart": sendKey(connection, KeyEvent.KEYCODE_MOVE_HOME, ctrl); break;
                case "docend": sendKey(connection, KeyEvent.KEYCODE_MOVE_END, ctrl); break;
                case "sdocstart": sendKey(connection, KeyEvent.KEYCODE_MOVE_HOME, ctrl | shift); break;
                case "sdocend": sendKey(connection, KeyEvent.KEYCODE_MOVE_END, ctrl | shift); break;
                case "tab": sendKey(connection, KeyEvent.KEYCODE_TAB, 0); break;
                case "stab": sendKey(connection, KeyEvent.KEYCODE_TAB, shift); break;
                case "fdel": sendKey(connection, KeyEvent.KEYCODE_FORWARD_DEL, 0); break;
                case "wdel": deleteBeforeCursor(connection, false, ctrl, shift); break;
                case "ldel": deleteBeforeCursor(connection, true, ctrl, shift); break;
                }
            }
            break;
        }
        }
    }
}
