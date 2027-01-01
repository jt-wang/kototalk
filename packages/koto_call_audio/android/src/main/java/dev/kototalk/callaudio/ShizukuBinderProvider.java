package dev.kototalk.callaudio;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;

import moe.shizuku.api.BinderContainer;

/**
 * Receives the Shizuku binder. The Shizuku server calls method "sendBinder" on authority
 * "<package>.shizuku" with a BinderContainer under EXTRA_BINDER (protocol of
 * provider/src/main/java/rikka/shizuku/ShizukuProvider.java at Shizuku-API aaba992, MIT).
 * Only sendBinder is handled: no getBinder, no Sui, no multi-process broadcast.
 * The manifest guards the provider with INTERACT_ACROSS_USERS_FULL; call() checks it again.
 */
public class ShizukuBinderProvider extends ContentProvider {
    /** ShizukuProvider.METHOD_SEND_BINDER (ShizukuProvider.java:68). */
    static final String METHOD_SEND_BINDER = "sendBinder";
    /** ShizukuProvider.EXTRA_BINDER (ShizukuProvider.java:75). */
    static final String EXTRA_BINDER = "moe.shizuku.privileged.api.intent.extra.BINDER";

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        if (!METHOD_SEND_BINDER.equals(method) || extras == null) return null;
        if (getContext().checkCallingPermission("android.permission.INTERACT_ACROSS_USERS_FULL")
                != PackageManager.PERMISSION_GRANTED) {
            return null;
        }
        extras.setClassLoader(BinderContainer.class.getClassLoader());
        Object parcel = extras.getParcelable(EXTRA_BINDER);
        BinderContainer container = parcel instanceof BinderContainer ? (BinderContainer) parcel : null;
        if (container != null && container.binder != null && container.binder.pingBinder()) {
            ShizukuClient.get().onBinderReceived(container.binder);
        }
        return new Bundle();
    }

    @Override
    public Cursor query(Uri uri, String[] p, String s, String[] a, String o) { return null; }

    @Override
    public String getType(Uri uri) { return null; }

    @Override
    public Uri insert(Uri uri, ContentValues v) { return null; }

    @Override
    public int delete(Uri uri, String s, String[] a) { return 0; }

    @Override
    public int update(Uri uri, ContentValues v, String s, String[] a) { return 0; }
}
