package dev.nearclip.phone;

import android.Manifest;
import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.content.res.*;
import android.graphics.*;
import android.graphics.drawable.*;
import android.hardware.Camera;
import android.net.Uri;
import android.os.*;
import android.provider.Settings;
import android.view.*;
import android.widget.*;
import com.google.zxing.*;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.time.*;
import java.time.format.DateTimeFormatter;
import java.util.Locale;
import org.json.*;

@SuppressWarnings("deprecation")
public class Main extends Activity {
    private static final int REQ_CAMERA = 1;
    private static final String RELEASE_API = "https://api.github.com/repos/iyk2h/nearclip-releases/releases/tags/android-preview";
    private static final String APK_DOWNLOAD_URL = "https://github.com/iyk2h/nearclip-releases/releases/download/android-preview/NearClip-Android.apk";

    Camera camera;
    private boolean resumed;
    private String pendingInvite;
    private long inviteDeadline;
    FrameLayout previewBox;
    TextureView preview;
    TextView statusPill, updateBtn, accessTitle, accessBody, connectTitle, connectHint, connectedIpView, switchKeyView, returnKeyView;
    Button accessBtn, reconnectBtn, scanBtn, forgetBtn, disconnectBtn;
    LinearLayout accessCard, connectCard, disconnectedPanel, connectedPanel;
    boolean dark, ko;
    int cBg, cSurface, cSurfaceAlt, cBorder, cText, cMuted, cAccent, cAccentText, cAccentSoft, cGood, cGoodSoft, cDanger, cDangerSoft;

    private static String tr(String koText, String enText) {
        return "ko".equalsIgnoreCase(Locale.getDefault().getLanguage()) ? koText : enText;
    }

    private int dp(int n) {
        return Math.round(n * getResources().getDisplayMetrics().density);
    }

    private void initPalette() {
        ko = "ko".equalsIgnoreCase(Locale.getDefault().getLanguage());
        dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        if (dark) {
            cBg = 0xFF0B1117;
            cSurface = 0xFF131C25;
            cSurfaceAlt = 0xFF1A2530;
            cBorder = 0xFF233240;
            cText = 0xFFF1F5F9;
            cMuted = 0xFF94A3B8;
            cAccent = 0xFF14B8A6;
            cAccentText = 0xFF042F2E;
            cAccentSoft = 0xFF112A2E;
            cGood = 0xFF34D399;
            cGoodSoft = 0xFF0F2D27;
            cDanger = 0xFFF87171;
            cDangerSoft = 0xFF2F191C;
        } else {
            cBg = 0xFFF3F6F9;
            cSurface = 0xFFFFFFFF;
            cSurfaceAlt = 0xFFF8FAFC;
            cBorder = 0xFFE2E8F0;
            cText = 0xFF0F172A;
            cMuted = 0xFF64748B;
            cAccent = 0xFF0D9488;
            cAccentText = 0xFFFFFFFF;
            cAccentSoft = 0xFFE6FFFA;
            cGood = 0xFF059669;
            cGoodSoft = 0xFFECFDF5;
            cDanger = 0xFFDC2626;
            cDangerSoft = 0xFFFEF2F2;
        }
    }

    private Drawable roundedBg(int fill, int stroke, int strokeDp, int radiusDp) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(fill);
        d.setCornerRadius(dp(radiusDp));
        if (strokeDp > 0) d.setStroke(dp(strokeDp), stroke);
        return d;
    }

    private Drawable pillButtonBg(int fill, int stroke, int radiusDp) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(fill);
        d.setCornerRadius(dp(radiusDp));
        if (stroke != 0) d.setStroke(dp(1), stroke);
        int ripple = dark ? 0x33FFFFFF : 0x22000000;
        return new RippleDrawable(ColorStateList.valueOf(ripple), d, null);
    }

    private LinearLayout.LayoutParams lp(int w, int h, int left, int top, int right, int bottom) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(w, h);
        p.setMargins(dp(left), dp(top), dp(right), dp(bottom));
        return p;
    }

    private TextView makeText(String text, float sizeSp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(sizeSp);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        t.setLineSpacing(dp(2), 1.15f);
        return t;
    }

    private Button makeButton(String text, int bg, int fg, int stroke, View.OnClickListener onClick) {
        Button b = new Button(this);
        b.setText(text);
        b.setAllCaps(false);
        b.setTextSize(15);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setTextColor(fg);
        b.setBackground(pillButtonBg(bg, stroke, 14));
        b.setStateListAnimator(null);
        b.setElevation(0);
        b.setPadding(dp(18), dp(12), dp(18), dp(12));
        b.setOnClickListener(onClick);
        return b;
    }

    private LinearLayout makeCard() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(roundedBg(cSurface, cBorder, 1, 20));
        card.setPadding(dp(20), dp(18), dp(20), dp(20));
        return card;
    }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        initPalette();
        buildLayout();
        refresh();
    }

    @Override public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        closeCamera();
        initPalette();
        buildLayout();
        refresh();
    }

    private void applySystemBars() {
        try {
            Window win = getWindow();
            win.setStatusBarColor(cBg);
            win.setNavigationBarColor(cBg);
            View decor = win.getDecorView();
            WindowInsetsController ctrl = decor != null ? decor.getWindowInsetsController() : null;
            if (ctrl != null) {
                int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                ctrl.setSystemBarsAppearance(dark ? 0 : mask, mask);
            }
        } catch (RuntimeException ignored) {}
    }

    private void buildLayout() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(cBg);
        scroll.setFillViewport(true);
        scroll.setVerticalScrollBarEnabled(false);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(20), dp(24), dp(20), dp(32));
        scroll.addView(root);
        setContentView(scroll);
        applySystemBars();

        scroll.setOnApplyWindowInsetsListener((v, insets) -> {
            Insets bars = insets.getInsets(WindowInsets.Type.systemBars());
            root.setPadding(dp(20) + bars.left, dp(22) + bars.top, dp(20) + bars.right, dp(28) + bars.bottom);
            return insets;
        });

        // Header
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        root.addView(header, lp(-1, -2, 0, 0, 0, 14));

        View badge = new View(this) {
            @Override protected void onDraw(Canvas c) {
                float w = getWidth(), h = getHeight();
                Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
                p.setColor(cAccent);
                c.drawRoundRect(0, 0, w, h, dp(13), dp(13), p);
                p.setColor(Color.WHITE);
                p.setStyle(Paint.Style.STROKE);
                p.setStrokeWidth(dp(2));
                p.setStrokeCap(Paint.Cap.ROUND);
                c.drawRoundRect(w * 0.22f, h * 0.26f, w * 0.60f, h * 0.62f, dp(3), dp(3), p);
                c.drawLine(w * 0.34f, h * 0.72f, w * 0.50f, h * 0.72f, p);
                p.setStyle(Paint.Style.FILL);
                p.setColor(cAccent);
                c.drawRoundRect(w * 0.52f, h * 0.36f, w * 0.80f, h * 0.80f, dp(3), dp(3), p);
                p.setColor(Color.WHITE);
                p.setStyle(Paint.Style.STROKE);
                c.drawRoundRect(w * 0.54f, h * 0.38f, w * 0.78f, h * 0.78f, dp(3), dp(3), p);
            }
        };
        header.addView(badge, lp(dp(44), dp(44), 0, 0, 14, 0));

        LinearLayout titleCol = new LinearLayout(this);
        titleCol.setOrientation(LinearLayout.VERTICAL);
        titleCol.addView(makeText("NearClip", 24, cText, true));
        TextView sub = makeText(tr("Mac으로 Android 무선 제어", "Control Android from your Mac") + " · v" + appVersionName(), 13, cMuted, false);
        titleCol.addView(sub);
        header.addView(titleCol, new LinearLayout.LayoutParams(0, -2, 1f));

        updateBtn = new TextView(this);
        updateBtn.setText(tr("업데이트", "Update"));
        updateBtn.setTextSize(12);
        updateBtn.setTypeface(Typeface.DEFAULT_BOLD);
        updateBtn.setTextColor(cText);
        updateBtn.setPadding(dp(12), dp(8), dp(12), dp(8));
        updateBtn.setBackground(roundedBg(cSurfaceAlt, cBorder, 1, 12));
        updateBtn.setOnClickListener(v -> checkForUpdate());
        header.addView(updateBtn, lp(-2, -2, 10, 0, 0, 0));

        // Status Pill
        statusPill = new TextView(this);
        statusPill.setTextSize(13);
        statusPill.setTypeface(Typeface.DEFAULT_BOLD);
        statusPill.setPadding(dp(14), dp(10), dp(14), dp(10));
        root.addView(statusPill, lp(-1, -2, 0, 0, 0, 16));

        // Card 1: Accessibility
        accessCard = makeCard();
        root.addView(accessCard, lp(-1, -2, 0, 0, 0, 14));

        LinearLayout accessTop = new LinearLayout(this);
        accessTop.setOrientation(LinearLayout.HORIZONTAL);
        accessTop.setGravity(Gravity.CENTER_VERTICAL);
        accessTitle = makeText("", 16, cText, true);
        accessTop.addView(accessTitle, new LinearLayout.LayoutParams(0, -2, 1f));
        accessCard.addView(accessTop);

        accessBody = makeText(
            tr("Mac에서 보낸 터치·스크롤·텍스트 입력과 단축키를 실행하려면 접근성 권한이 필요합니다. 화면 내용은 읽어가지 않습니다.",
               "Accessibility lets your Mac tap, scroll, type, and run navigation shortcuts. Screen contents are never read."),
            13, cMuted, false
        );
        accessCard.addView(accessBody, lp(-1, -2, 0, 8, 0, 14));

        accessBtn = makeButton(
            tr("접근성 설정 열기", "Open Accessibility Settings"),
            cSurfaceAlt, cText, cBorder,
            v -> startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        );
        accessCard.addView(accessBtn, lp(-1, dp(48), 0, 0, 0, 0));

        // Card 2: Connect / Session
        connectCard = makeCard();
        root.addView(connectCard, lp(-1, -2, 0, 0, 0, 14));

        connectTitle = makeText(tr("Mac 연결", "Connect to Mac"), 17, cText, true);
        connectCard.addView(connectTitle, lp(-1, -2, 0, 0, 0, 6));

        // Disconnected state panel
        disconnectedPanel = new LinearLayout(this);
        disconnectedPanel.setOrientation(LinearLayout.VERTICAL);
        connectCard.addView(disconnectedPanel);

        connectHint = makeText(
            tr("Mac 메뉴 막대에서 'Android 연결…'을 눌러 띄운 QR 코드를 스캔하세요. 같은 Wi-Fi 네트워크여야 합니다.",
               "Choose 'Connect Android…' in your Mac menu bar and scan the QR code on the same local network."),
            13, cMuted, false
        );
        disconnectedPanel.addView(connectHint, lp(-1, -2, 0, 0, 0, 14));

        previewBox = new FrameLayout(this);
        previewBox.setVisibility(View.GONE);
        previewBox.setBackgroundColor(Color.BLACK);
        previewBox.setOutlineProvider(new ViewOutlineProvider() {
            @Override public void getOutline(View view, Outline outline) {
                outline.setRoundRect(0, 0, view.getWidth(), view.getHeight(), dp(16));
            }
        });
        previewBox.setClipToOutline(true);

        preview = new TextureView(this);
        previewBox.addView(preview, new FrameLayout.LayoutParams(-1, -1));

        View reticle = new View(this) {
            @Override protected void onDraw(Canvas c) {
                float w = getWidth(), h = getHeight();
                float box = Math.min(w, h) * 0.66f;
                float l = (w - box) / 2f, t = (h - box) / 2f, r = l + box, b = t + box;
                float len = dp(24);
                Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
                p.setColor(0xFF14B8A6);
                p.setStyle(Paint.Style.STROKE);
                p.setStrokeWidth(dp(3));
                p.setStrokeCap(Paint.Cap.ROUND);
                c.drawLine(l, t + len, l, t, p); c.drawLine(l, t, l + len, t, p);
                c.drawLine(r - len, t, r, t, p); c.drawLine(r, t, r, t + len, p);
                c.drawLine(l, b - len, l, b, p); c.drawLine(l, b, l + len, b, p);
                c.drawLine(r - len, b, r, b, p); c.drawLine(r, b, r, b - len, p);
            }
        };
        previewBox.addView(reticle, new FrameLayout.LayoutParams(-1, -1));
        preview.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
            public void onSurfaceTextureAvailable(SurfaceTexture t, int w, int h) { openCamera(t); }
            public void onSurfaceTextureUpdated(SurfaceTexture t) {}
            public void onSurfaceTextureSizeChanged(SurfaceTexture t, int w, int h) {}
            public boolean onSurfaceTextureDestroyed(SurfaceTexture t) { closeCamera(); return true; }
        });
        disconnectedPanel.addView(previewBox, lp(-1, dp(260), 0, 0, 0, 14));

        reconnectBtn = makeButton(
            tr("저장된 Mac에 다시 연결", "Reconnect to Saved Mac"),
            cAccent, cAccentText, 0,
            v -> {
                if (PhoneControl.instance != null) {
                    PhoneControl.instance.reconnectSaved();
                    refresh();
                }
            }
        );
        reconnectBtn.setVisibility(View.GONE);
        disconnectedPanel.addView(reconnectBtn, lp(-1, dp(52), 0, 0, 0, 10));

        scanBtn = makeButton(
            tr("Mac QR 코드 스캔", "Scan Mac QR Code"),
            cAccent, cAccentText, 0,
            v -> {
                if (previewBox.getVisibility() == View.VISIBLE) {
                    closeCamera();
                    return;
                }
                pendingInvite = null;
                if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                    requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
                    return;
                }
                startCamera();
            }
        );
        disconnectedPanel.addView(scanBtn, lp(-1, dp(52), 0, 0, 0, 0));

        forgetBtn = makeButton(
            tr("저장된 Mac 삭제", "Forget Saved Mac"),
            cSurfaceAlt, cDanger, cBorder,
            v -> {
                if (PhoneControl.instance != null) {
                    PhoneControl.instance.forget();
                    refresh();
                }
            }
        );
        forgetBtn.setVisibility(View.GONE);
        disconnectedPanel.addView(forgetBtn, lp(-1, dp(44), 0, 10, 0, 0));

        // Connected state panel
        connectedPanel = new LinearLayout(this);
        connectedPanel.setOrientation(LinearLayout.VERTICAL);
        connectedPanel.setVisibility(View.GONE);
        connectCard.addView(connectedPanel);

        connectedIpView = makeText("", 14, cMuted, false);
        connectedPanel.addView(connectedIpView, lp(-1, -2, 0, 0, 0, 14));

        LinearLayout guideBox = new LinearLayout(this);
        guideBox.setOrientation(LinearLayout.VERTICAL);
        guideBox.setBackground(roundedBg(cSurfaceAlt, cBorder, 1, 14));
        guideBox.setPadding(dp(14), dp(12), dp(14), dp(12));
        connectedPanel.addView(guideBox, lp(-1, -2, 0, 0, 0, 16));

        guideBox.addView(makeText(tr("Mac 단축키 & 조작", "Mac Controls & Shortcuts"), 13, cText, true), lp(-1, -2, 0, 0, 0, 8));
        switchKeyView = addShortcutRow(guideBox, "⌃⌥3", tr("Mac ↔ Android 전환", "Switch Mac ↔ Android"));
        addShortcutRow(guideBox, "⌘1 · ⌘2 · ⌘3", tr("홈 · 최근 앱 · 알림창", "Home · Recents · Notifications"));
        addShortcutRow(guideBox, "Esc · ⌘[ · " + tr("우클릭", "Right-click"), tr("뒤로 가기", "Back"));
        addShortcutRow(guideBox, "⌘V · ⌘A/C/X/Z", tr("Mac 클립보드 붙여넣기 · 편집", "Paste from Mac · Edit"));
        returnKeyView = addShortcutRow(guideBox, "⌃⌥3 · ⌥Esc", tr("Mac으로 복귀", "Return to Mac"));

        disconnectBtn = makeButton(
            tr("연결 해제", "Disconnect"),
            cDangerSoft, cDanger, cDanger,
            v -> {
                closeCamera();
                if (PhoneControl.instance != null) PhoneControl.instance.stop();
                refresh();
            }
        );
        connectedPanel.addView(disconnectBtn, lp(-1, dp(50), 0, 0, 0, 0));

        // Footer tip
        TextView foot = makeText(
            tr("화면이 잠기거나 앱의 '연결 해제'를 누르면 세션이 즉시 종료됩니다.",
               "Locking your phone or tapping Disconnect ends the session immediately."),
            12, cMuted, false
        );
        foot.setGravity(Gravity.CENTER_HORIZONTAL);
        root.addView(foot, lp(-1, -2, 4, 4, 4, 0));
    }

    private TextView addShortcutRow(LinearLayout parent, String keys, String desc) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        TextView k = makeText(keys, 12, cAccent, true);
        TextView d = makeText(desc, 12, cMuted, false);
        d.setGravity(Gravity.END);
        row.addView(k, new LinearLayout.LayoutParams(0, -2, 1f));
        row.addView(d, new LinearLayout.LayoutParams(0, -2, 1.15f));
        parent.addView(row, lp(-1, -2, 0, 3, 0, 3));
        return k;
    }

    private void refresh() {
        PhoneControl svc = PhoneControl.instance;
        boolean svcOn = svc != null;
        boolean isConn = svcOn && svc.isConnected();
        boolean isConnecting = svcOn && svc.isConnecting();

        if (!svcOn) {
            statusPill.setText("●  " + tr("접근성 설정이 꺼져 있습니다", "Accessibility service is off"));
            statusPill.setTextColor(cDanger);
            statusPill.setBackground(roundedBg(cDangerSoft, cDanger, 1, 12));
        } else if (isConn) {
            String host = svc.host();
            String suffix = (host != null && !host.isEmpty()) ? " · " + host : "";
            statusPill.setText("●  " + tr("Mac과 연결됨", "Connected to Mac") + suffix);
            statusPill.setTextColor(cGood);
            statusPill.setBackground(roundedBg(cGoodSoft, cGood, 1, 12));
        } else if (isConnecting) {
            statusPill.setText("●  " + tr("Mac에 연결 중…", "Connecting to Mac…"));
            statusPill.setTextColor(cAccent);
            statusPill.setBackground(roundedBg(cAccentSoft, cAccent, 1, 12));
        } else {
            String msg = svc.status != null && !svc.status.isEmpty() ? svc.status : tr("QR 스캔 준비됨", "Ready to scan");
            statusPill.setText("●  " + msg);
            statusPill.setTextColor(cAccent);
            statusPill.setBackground(roundedBg(cSurface, cBorder, 1, 12));
        }

        if (svcOn) {
            accessTitle.setText("✓  " + tr("접근성 서비스 활성화됨", "Accessibility Active"));
            accessTitle.setTextColor(cGood);
            accessBody.setVisibility(View.GONE);
            accessBtn.setVisibility(View.GONE);
            accessCard.setBackground(roundedBg(cGoodSoft, cGood, 1, 16));
        } else {
            accessTitle.setText(tr("1. 접근성 서비스 켜기", "1. Enable Accessibility"));
            accessTitle.setTextColor(cText);
            accessBody.setVisibility(View.VISIBLE);
            accessBtn.setVisibility(View.VISIBLE);
            accessCard.setBackground(roundedBg(cSurface, cBorder, 1, 20));
        }

        if (isConn) {
            closeCamera();
            connectTitle.setText(tr("무선 제어 연결됨", "Wireless Control Active"));
            String host = svc.host();
            String sk = svc.switchShortcut();
            if (sk == null) sk = "";
            if (switchKeyView != null) {
                switchKeyView.setText(sk.isEmpty() ? tr("버튼 전환", "Mac button") : sk);
            }
            if (returnKeyView != null) {
                returnKeyView.setText(sk.isEmpty() ? "⌥Esc" : sk + " · ⌥Esc");
            }
            String hostLabel = host == null ? "" : host;
            connectedIpView.setText(sk.isEmpty()
                ? tr(
                    "Mac(" + hostLabel + ")이 연결되었습니다. Mac에서 'Android 제어' 버튼으로 제어할 수 있습니다.",
                    "Paired with Mac at " + hostLabel + ". Click Control Android on your Mac to begin."
                )
                : tr(
                    "Mac(" + hostLabel + ")이 연결되었습니다. Mac에서 " + sk + " 단축키나 'Android 제어' 버튼으로 제어할 수 있습니다.",
                    "Paired with Mac at " + hostLabel + ". Press " + sk + " or click Control Android on your Mac to begin."
                ));
            disconnectedPanel.setVisibility(View.GONE);
            connectedPanel.setVisibility(View.VISIBLE);
            connectCard.setBackground(roundedBg(cSurface, cAccent, 1, 20));
        } else {
            boolean saved = svcOn && svc.hasSavedPairing();
            connectTitle.setText(svcOn ? (saved ? tr("2. 저장된 Mac 연결", "2. Reconnect or Scan") : tr("2. Mac QR 코드 스캔", "2. Scan Mac QR Code")) : tr("2. Mac 연결", "2. Connect to Mac"));
            disconnectedPanel.setVisibility(View.VISIBLE);
            connectedPanel.setVisibility(View.GONE);
            connectCard.setBackground(roundedBg(cSurface, cBorder, 1, 20));
            reconnectBtn.setVisibility(saved ? View.VISIBLE : View.GONE);
            forgetBtn.setVisibility(saved ? View.VISIBLE : View.GONE);
            if (saved) {
                String sh = svc.savedHost();
                reconnectBtn.setText(isConnecting
                    ? tr("Mac(" + sh + ")에 연결 중…", "Connecting to " + sh + "…")
                    : tr("저장된 Mac(" + sh + ")에 연결", "Reconnect to Mac (" + sh + ")"));
                reconnectBtn.setEnabled(!isConnecting);
                reconnectBtn.setAlpha(isConnecting ? 0.55f : 1f);
                scanBtn.setBackground(roundedBg(cSurfaceAlt, cBorder, 1, 14));
                scanBtn.setTextColor(cText);
            } else {
                scanBtn.setBackground(roundedBg(cAccent, 0, 0, 14));
                scanBtn.setTextColor(cAccentText);
            }
            boolean open = previewBox.getVisibility() == View.VISIBLE;
            scanBtn.setText(open ? tr("카메라 닫기", "Close Camera") : (saved ? tr("다른 Mac QR 스캔", "Scan Another Mac") : tr("Mac QR 코드 스캔", "Scan Mac QR Code")));
            scanBtn.setEnabled(!isConnecting);
            scanBtn.setAlpha(isConnecting ? 0.55f : 1f);
        }
    }

    private String appVersionName() {
        try {
            String name = getPackageManager().getPackageInfo(getPackageName(), 0).versionName;
            return name != null && !name.isEmpty() ? name : "0.8";
        } catch (Exception ignored) {
            return "0.8";
        }
    }

    private void openDownloadUrl(String url) {
        try {
            startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
        } catch (Exception ignored) {}
    }

    private void checkForUpdate() {
        if (updateBtn == null || !updateBtn.isEnabled()) return;
        updateBtn.setEnabled(false);
        updateBtn.setAlpha(0.6f);
        updateBtn.setText(tr("확인 중…", "Checking…"));

        new Thread(() -> {
            String downloadUrl = APK_DOWNLOAD_URL;
            String buildTimeText = "";
            long remoteMillis = -1L;
            boolean ok = false;
            try {
                HttpURLConnection conn = (HttpURLConnection) new URL(RELEASE_API).openConnection();
                conn.setConnectTimeout(8000);
                conn.setReadTimeout(8000);
                conn.setRequestProperty("Accept", "application/vnd.github+json");
                conn.setRequestProperty("User-Agent", "NearClip-Android");
                if (conn.getResponseCode() == 200) {
                    ByteArrayOutputStream out = new ByteArrayOutputStream();
                    try (InputStream in = conn.getInputStream()) {
                        byte[] buf = new byte[4096];
                        int n;
                        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                    }
                    JSONObject release = new JSONObject(out.toString(StandardCharsets.UTF_8.name()));
                    String updatedAt = release.optString("published_at", "");
                    JSONArray assets = release.optJSONArray("assets");
                    if (assets != null) {
                        for (int i = 0; i < assets.length(); i++) {
                            JSONObject a = assets.optJSONObject(i);
                            if (a != null && "NearClip-Android.apk".equals(a.optString("name"))) {
                                String assetUpdated = a.optString("updated_at", "");
                                if (!assetUpdated.isEmpty()) updatedAt = assetUpdated;
                                String assetUrl = a.optString("browser_download_url", "");
                                if (!assetUrl.isEmpty()) downloadUrl = assetUrl;
                                break;
                            }
                        }
                    }
                    if (!updatedAt.isEmpty()) {
                        Instant inst = Instant.parse(updatedAt);
                        remoteMillis = inst.toEpochMilli();
                        buildTimeText = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm", Locale.getDefault())
                            .withZone(ZoneId.systemDefault()).format(inst);
                    }
                    ok = true;
                }
            } catch (Exception ignored) {}

            long installedMillis = 0L;
            try {
                installedMillis = getPackageManager().getPackageInfo(getPackageName(), 0).lastUpdateTime;
            } catch (Exception ignored) {}

            final boolean fetched = ok;
            final boolean hasNew = ok && remoteMillis > installedMillis + 60_000L;
            final String finalUrl = downloadUrl;
            final String finalTime = buildTimeText;

            runOnUiThread(() -> {
                if (isFinishing() || isDestroyed()) return;
                updateBtn.setEnabled(true);
                updateBtn.setAlpha(1f);
                updateBtn.setText(tr("업데이트", "Update"));

                if (!fetched) {
                    new AlertDialog.Builder(Main.this)
                        .setTitle(tr("업데이트 확인 실패", "Couldn’t check updates"))
                        .setMessage(tr("GitHub 연결에 실패했습니다. 브라우저에서 최신 APK를 직접 받을 수 있습니다.",
                                       "Could not reach GitHub. You can download the latest APK directly in your browser."))
                        .setNegativeButton(tr("닫기", "Close"), null)
                        .setPositiveButton(tr("직접 다운로드", "Download Directly"), (d, i) -> openDownloadUrl(APK_DOWNLOAD_URL))
                        .show();
                } else if (hasNew) {
                    String verInfo = finalTime.isEmpty() ? "" : "\n" + tr("최신 빌드: ", "Latest build: ") + finalTime;
                    new AlertDialog.Builder(Main.this)
                        .setTitle(tr("새 업데이트가 있습니다", "Update available"))
                        .setMessage(tr(
                            "현재 버전 v" + appVersionName() + "보다 최신 APK가 올라와 있습니다." + verInfo + "\n\n서명이 달라 설치가 막히면 기존 앱 삭제 후 설치하세요.",
                            "A newer APK is available than installed v" + appVersionName() + "." + verInfo + "\n\nIf Android blocks replacing the app, uninstall this build first."
                        ))
                        .setNegativeButton(tr("나중에", "Later"), null)
                        .setPositiveButton(tr("APK 다운로드", "Download APK"), (d, i) -> openDownloadUrl(finalUrl))
                        .show();
                } else {
                    String verInfo = finalTime.isEmpty() ? "" : "\n" + tr("최신 배포 시각: ", "Latest release: ") + finalTime;
                    new AlertDialog.Builder(Main.this)
                        .setTitle(tr("최신 버전입니다", "You’re up to date"))
                        .setMessage(tr("현재 설치된 버전(v" + appVersionName() + ")이 최신 빌드입니다." + verInfo,
                                       "Installed build v" + appVersionName() + " is up to date." + verInfo))
                        .setNeutralButton(tr("다시 다운로드", "Download Again"), (d, i) -> openDownloadUrl(finalUrl))
                        .setPositiveButton(tr("확인", "OK"), null)
                        .show();
                }
            });
        }, "NearClip update check").start();
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        PhoneControl.onStateChange = () -> runOnUiThread(this::resumePairing);
        if (pendingInvite != null) {
            resumePairing();
            return;
        }
        PhoneControl svc = PhoneControl.instance;
        if (svc != null && svc.hasSavedPairing() && !svc.isConnected() && !svc.isConnecting() && svc.isAutoReconnectEnabled()) {
            svc.reconnectSaved();
        }
        refresh();
    }

    private void resumePairing() {
        PhoneControl svc = PhoneControl.instance;
        if (pendingInvite != null && SystemClock.elapsedRealtime() >= inviteDeadline) {
            pendingInvite = null;
            Toast.makeText(this, tr("Mac에서 새 QR 코드를 열고 다시 스캔하세요.",
                "Open a new QR code on your Mac and scan again."), Toast.LENGTH_LONG).show();
        }
        if (pendingInvite != null && svc != null && resumed) {
            String invite = pendingInvite;
            pendingInvite = null;
            svc.connect(invite);
        }
        refresh();
    }

    private void connectOrEnableAccessibility(String invite) {
        PhoneControl svc = PhoneControl.instance;
        if (svc != null) {
            svc.connect(invite);
            return;
        }
        new AlertDialog.Builder(this)
            .setTitle(tr("Mac 연결에 접근성 권한이 필요합니다", "Accessibility required for Mac control"))
            .setMessage(tr("접근성 설정에서 NearClip을 켜고 앱으로 돌아오면 연결됩니다. QR 코드가 만료되면 다시 스캔하세요.",
                "Enable NearClip in Accessibility settings and return to connect. Scan again if the QR code expires."))
            .setNegativeButton(tr("취소", "Cancel"), null)
            .setPositiveButton(tr("접근성 설정 열기", "Open Accessibility Settings"), (dialog, which) -> {
                pendingInvite = invite;
                inviteDeadline = SystemClock.elapsedRealtime() + 120_000L;
                startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
            })
            .show();
    }

    @Override protected void onPause() {
        resumed = false;
        PhoneControl.onStateChange = null;
        closeCamera();
        super.onPause();
    }

    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code != REQ_CAMERA || results.length == 0) return;
        if (results[0] == PackageManager.PERMISSION_GRANTED) {
            startCamera();
        } else {
            new AlertDialog.Builder(this)
                .setTitle(tr("카메라 권한이 필요합니다", "Camera permission required"))
                .setMessage(tr("QR 스캔을 위해 앱 권한에서 카메라를 허용하세요.",
                    "Allow camera access in app permissions to scan a QR code."))
                .setNegativeButton(tr("취소", "Cancel"), null)
                .setPositiveButton(tr("앱 설정", "App Settings"), (d, i) ->
                    startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", getPackageName(), null))))
                .show();
        }
    }

    private void startCamera() {
        previewBox.setVisibility(View.VISIBLE);
        scanBtn.setText(tr("카메라 닫기", "Close Camera"));
        previewBox.requestRectangleOnScreen(new Rect(0, 0, 100, dp(260)));
        if (preview.isAvailable()) openCamera(preview.getSurfaceTexture());
    }

    private void closeCamera() {
        if (camera != null) {
            try {
                camera.setPreviewCallback(null);
                camera.stopPreview();
                camera.release();
            } catch (RuntimeException ignored) {}
            camera = null;
        }
        if (previewBox != null) previewBox.setVisibility(View.GONE);
        if (scanBtn != null) scanBtn.setText(tr("Mac QR 코드 스캔", "Scan Mac QR Code"));
    }

    private void openCamera(SurfaceTexture surface) {
        if (camera != null || previewBox.getVisibility() != View.VISIBLE) return;
        try {
            camera = Camera.open();
            Camera.Parameters params = camera.getParameters();
            if (params.getSupportedFocusModes() != null && params.getSupportedFocusModes().contains("continuous-picture")) {
                params.setFocusMode("continuous-picture");
            }
            camera.setParameters(params);
            camera.setDisplayOrientation(90);
            camera.setPreviewTexture(surface);
            camera.setPreviewCallback(new Camera.PreviewCallback() {
                long next;
                @Override public void onPreviewFrame(byte[] data, Camera c) {
                    long now = SystemClock.elapsedRealtime();
                    if (c != camera || now < next) return;
                    next = now + 220;
                    Camera.Size s = c.getParameters().getPreviewSize();
                    String invite;
                    try {
                        LuminanceSource src = new PlanarYUVLuminanceSource(data, s.width, s.height, 0, 0, s.width, s.height, false);
                        invite = new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(src))).getText();
                        Channel.address(invite);
                    } catch (Exception ignored) { return; }
                    closeCamera();
                    String host = invite.split("[|]")[1];
                    new AlertDialog.Builder(Main.this)
                        .setTitle(tr("이 Mac의 제어를 허용할까요?", "Allow this Mac to control your phone?"))
                        .setMessage(tr(
                            "Mac(" + host + ")에서 터치, 스크롤, 키보드 입력과 단축키를 보낼 수 있습니다. 화면을 잠그면 즉시 종료됩니다.",
                            "Mac at " + host + " can tap, scroll, type, and trigger navigation shortcuts until you disconnect or lock your phone."
                        ))
                        .setNegativeButton(tr("취소", "Cancel"), null)
                        .setPositiveButton(tr("연결", "Connect"), (d, i) -> connectOrEnableAccessibility(invite))
                        .show();
                }
            });
            camera.startPreview();
        } catch (Exception e) {
            closeCamera();
            statusPill.setText("●  " + tr("카메라를 사용할 수 없습니다. 권한을 확인하세요.", "Camera unavailable. Check camera permission."));
            statusPill.setTextColor(cDanger);
            statusPill.setBackground(roundedBg(cDangerSoft, cDanger, 1, 12));
        }
    }
}
