package dev.kototalk.callaudio;

import android.content.ComponentName;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.RemoteException;

import java.util.concurrent.CopyOnWriteArrayList;

import moe.shizuku.server.IShizukuApplication;
import moe.shizuku.server.IShizukuService;
import moe.shizuku.server.IShizukuServiceConnection;

/**
 * Minimal Shizuku client. Protocol from Shizuku-API aaba992 (MIT): attachApplication with the v13
 * args (api/src/main/java/rikka/shizuku/Shizuku.java:81-103), the attach reply and permission reply
 * keys (shared/src/main/java/rikka/shizuku/ShizukuApiConstants.java:34-47), and the UserService
 * args of UserServiceArgs.forAdd/forRemove (Shizuku.java:666-689).
 *
 * Only a shell (uid 2000) backend of version 13 or newer is used. The uid and version come from
 * the attach reply before permission (getUid/getVersion need permission, server-shared
 * Service.java:171-180) and are confirmed with getUid/getVersion after permission is granted.
 * All state lives here and is changed on the main thread; the UI reads it.
 */
public final class ShizukuClient {
    public static final String SHIZUKU_PACKAGE = "moe.shizuku.privileged.api";
    private static final int SHELL_UID = 2000;
    private static final int MIN_VERSION = 13;
    private static final int REQUEST_CODE = 1;

    // ShizukuApiConstants at aaba992, shared/src/main/java/rikka/shizuku/ShizukuApiConstants.java
    private static final int API_VERSION = 13;                                                   // :9
    static final String ARG_TAG = "shizuku:user-service-arg-tag";                                // :20
    static final String ARG_COMPONENT = "shizuku:user-service-arg-component";                    // :21
    static final String ARG_DEBUGGABLE = "shizuku:user-service-arg-debuggable";                  // :22
    static final String ARG_VERSION_CODE = "shizuku:user-service-arg-version-code";              // :23
    static final String ARG_PROCESS_NAME = "shizuku:user-service-arg-process-name";              // :24
    static final String ARG_DAEMON = "shizuku:user-service-arg-daemon";                          // :26
    static final String ARG_USE_32_BIT = "shizuku:user-service-arg-use-32-bit-app-process";      // :27
    static final String ARG_REMOVE = "shizuku:user-service-remove";                              // :28
    static final String REPLY_VERSION = "shizuku:attach-reply-version";                          // :34
    static final String REPLY_PATCH_VERSION = "shizuku:attach-reply-patch-version";              // :35
    static final String REPLY_UID = "shizuku:attach-reply-uid";                                  // :36
    static final String REPLY_PERMISSION_GRANTED = "shizuku:attach-reply-permission-granted";    // :38
    static final String REPLY_PERMISSION_ALLOWED = "shizuku:request-permission-reply-allowed";   // :42
    static final String ATTACH_PACKAGE_NAME = "shizuku:attach-package-name";                     // :46
    static final String ATTACH_API_VERSION = "shizuku:attach-api-version";                       // :47

    /** Shizuku runs it in "<app>:inject"; the tag names the app too, so two apps never share one. */
    private static final String PROCESS_SUFFIX = "inject";
    /** The app this runs in: the UserService's component and the Shizuku client. */
    private String self;

    public interface Listener { void onChanged(); }

    private static final ShizukuClient INSTANCE = new ShizukuClient();
    public static ShizukuClient get() { return INSTANCE; }

    private final Handler main = new Handler(Looper.getMainLooper());
    /** This APK's versionCode: Shizuku restarts the UserService when it changes. */
    private int versionCode;

    public void init(android.content.Context context) {
        self = context.getPackageName();
        try {
            versionCode = (int) context.getPackageManager()
                    .getPackageInfo(context.getPackageName(), 0).getLongVersionCode();
        } catch (Exception e) {
            versionCode = 1;
        }
    }
    private final CopyOnWriteArrayList<Listener> listeners = new CopyOnWriteArrayList<>();

    // State (main thread only).
    private IBinder binder;
    private IShizukuService service;
    private boolean attached;
    private int serverUid = -1;
    private int serverVersion = -1;
    private int serverPatch = -1;
    private boolean granted;
    private boolean verified;
    private String refused;
    private IVoiceService voice;
    private boolean binding;
    private String lastError;

    public boolean hasBinder() { return binder != null; }
    public boolean attached() { return attached; }
    public int serverUid() { return serverUid; }
    public int serverVersion() { return serverVersion; }
    public String serverVersionText() { return serverVersion < 0 ? null : serverVersion + "." + Math.max(serverPatch, 0); }
    public boolean granted() { return granted; }
    /** uid 2000, version >= 13, permission granted, confirmed with getUid/getVersion. */
    public boolean ready() { return verified && refused == null; }
    public String refused() { return refused; }
    public IVoiceService voice() { return voice; }
    public boolean binding() { return binding; }
    public String lastError() { return lastError; }

    public void addListener(Listener l) { listeners.add(l); }
    public void removeListener(Listener l) { listeners.remove(l); }

    private void changed() {
        for (Listener l : listeners) l.onChanged();
    }

    private final IBinder.DeathRecipient serverDeath = () -> main.post(this::reset);

    private void reset() {
        binder = null;
        service = null;
        attached = false;
        serverUid = -1;
        serverVersion = -1;
        serverPatch = -1;
        granted = false;
        verified = false;
        refused = null;
        voice = null;
        binding = false;
        changed();
    }

    /** Called by the provider on a binder thread. */
    void onBinderReceived(IBinder newBinder) {
        main.post(() -> {
            if (newBinder == binder) return;
            if (binder != null) binder.unlinkToDeath(serverDeath, 0);
            reset();
            binder = newBinder;
            try {
                binder.linkToDeath(serverDeath, 0);
                service = IShizukuService.Stub.asInterface(binder);
                Bundle args = new Bundle();
                args.putInt(ATTACH_API_VERSION, API_VERSION);
                args.putString(ATTACH_PACKAGE_NAME, self);
                service.attachApplication(application, args);
            } catch (RemoteException | RuntimeException e) {
                lastError = "attachApplication 失败: " + e;
            }
            changed();
        });
    }

    private final IShizukuApplication.Stub application = new IShizukuApplication.Stub() {
        @Override
        public void bindApplication(Bundle data) {
            int uid = data.getInt(REPLY_UID, -1);
            int version = data.getInt(REPLY_VERSION, -1);
            int patch = data.getInt(REPLY_PATCH_VERSION, -1);
            boolean permission = data.getBoolean(REPLY_PERMISSION_GRANTED, false);
            main.post(() -> {
                attached = true;
                serverUid = uid;
                serverVersion = version;
                serverPatch = patch;
                granted = permission;
                checkBackend(uid, version);
                if (refused == null && granted) verify();
                changed();
            });
        }

        @Override
        public void dispatchRequestPermissionResult(int requestCode, Bundle data) {
            boolean allowed = data.getBoolean(REPLY_PERMISSION_ALLOWED, false);
            main.post(() -> {
                granted = allowed;
                if (refused == null && granted) verify();
                changed();
            });
        }

        @Override
        public void showPermissionConfirmation(int requestUid, int requestPid, String requestPackageName, int requestCode) {
            // Sui only. Not supported.
        }
    };

    private void checkBackend(int uid, int version) {
        if (uid != SHELL_UID) {
            refused = uid == 0
                    ? "后端是 root（uid 0）或 Sui，KotoTalk只使用 shell（uid 2000）。请在 Shizuku 里停止服务，改用无线调试启动。"
                    : "后端 uid 是 " + uid + "，不是 shell（2000），拒绝使用。";
        } else if (version < MIN_VERSION) {
            refused = "Shizuku 版本 " + version + " 过旧，需要 13 或更高。请更新 Shizuku。";
        }
    }

    private void verify() {
        try {
            int uid = service.getUid();
            int version = service.getVersion();
            serverUid = uid;
            serverVersion = version;
            checkBackend(uid, version);
            verified = refused == null;
        } catch (RemoteException | RuntimeException e) {
            verified = false;
            lastError = "确认后端失败: " + e;
        }
    }

    /** Shows Shizuku's own permission dialog. The result arrives in dispatchRequestPermissionResult. */
    public void requestPermission() {
        if (service == null || refused != null) return;
        try {
            if (service.checkSelfPermission()) {
                granted = true;
                verify();
            } else {
                service.requestPermission(REQUEST_CODE);
            }
        } catch (RemoteException | RuntimeException e) {
            lastError = "请求授权失败: " + e;
        }
        changed();
    }

    private final IShizukuServiceConnection.Stub connection = new IShizukuServiceConnection.Stub() {
        @Override
        public void connected(IBinder service) {
            main.post(() -> {
                binding = false;
                if (service == null || !service.pingBinder()) {
                    lastError = "注入服务未能启动";
                } else {
                    try {
                        service.linkToDeath(() -> main.post(() -> { voice = null; changed(); }), 0);
                        voice = IVoiceService.Stub.asInterface(service);
                    } catch (RemoteException e) {
                        lastError = "注入服务已退出";
                    }
                }
                changed();
            });
        }

        @Override
        public void died() {
            main.post(() -> {
                voice = null;
                binding = false;
                changed();
            });
        }
    };

    /** Starts the injection UserService (shell, uid 2000) through Shizuku. Result arrives in connected(). */
    public void bindVoiceService() {
        if (!ready() || voice != null || binding) return;
        Bundle args = new Bundle();
        args.putParcelable(ARG_COMPONENT, new ComponentName(self, VoiceUserService.class.getName()));
        args.putBoolean(ARG_DEBUGGABLE, false);
        args.putInt(ARG_VERSION_CODE, versionCode);
        args.putBoolean(ARG_DAEMON, false);
        args.putBoolean(ARG_USE_32_BIT, false);
        args.putString(ARG_PROCESS_NAME, PROCESS_SUFFIX);
        args.putString(ARG_TAG, self + ":voice");
        try {
            binding = true;
            service.addUserService(connection, args);
        } catch (RemoteException | RuntimeException e) {
            binding = false;
            lastError = "addUserService 失败: " + e;
        }
        changed();
    }

    /** Stops the UserService process (removeUserService with remove=true). */
    public void removeVoiceService() {
        if (service == null) return;
        Bundle args = new Bundle();
        args.putParcelable(ARG_COMPONENT, new ComponentName(self, VoiceUserService.class.getName()));
        args.putString(ARG_TAG, self + ":voice");
        args.putBoolean(ARG_REMOVE, true);
        try {
            service.removeUserService(null, args);
        } catch (RemoteException | RuntimeException e) {
            lastError = "removeUserService 失败: " + e;
        }
        voice = null;
        binding = false;
        changed();
    }

    public void clearError() { lastError = null; }
}
