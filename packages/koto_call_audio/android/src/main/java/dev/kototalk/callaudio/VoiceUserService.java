package dev.kototalk.callaudio;

import android.content.Context;
import android.os.Binder;
import android.os.Bundle;
import android.os.Parcel;
import android.os.RemoteException;

/**
 * Shizuku UserService. Shizuku starts it with app_process as shell (uid 2000) and constructs it
 * through the public (Context) constructor, a context of the app that asked for it
 * (Shizuku-API UserService.create: createPackageContextAsUser(--package)). Only that app's uid may
 * call it.
 */
public class VoiceUserService extends IVoiceService.Stub {
    /** ShizukuApiConstants.USER_SERVICE_TRANSACTION_destroy at Shizuku-API aaba992 (MIT). */
    static final int TRANSACTION_DESTROY = 16777115;

    private final VoiceEngine engine;
    private final int appUid;

    public VoiceUserService(Context context) {
        try {
            appUid = context.getPackageManager().getPackageUid(context.getPackageName(), 0);
        } catch (Exception e) {
            throw new IllegalStateException("cannot resolve own uid", e);
        }
        engine = new VoiceEngine(context);
    }

    @Override
    public boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
        if (code == TRANSACTION_DESTROY) {
            engine.stop("注入服务被关闭");
            System.exit(0);
            return true;
        }
        return super.onTransact(code, data, reply, flags);
    }

    private void checkCaller() {
        int uid = Binder.getCallingUid();
        if (uid != appUid) throw new SecurityException("caller uid " + uid + " is not " + appUid);
    }

    @Override
    public Bundle start(int micMode, IVoiceListener listener) {
        checkCaller();
        return engine.start(micMode, listener);
    }

    @Override
    public void stop() {
        checkCaller();
        engine.stop("用户停止");
    }

    @Override
    public void setMonitor(float volume) {
        checkCaller();
        engine.setMonitor(volume);
    }

    @Override
    public void setListen(float volume) {
        checkCaller();
        engine.setListen(volume);
    }

    @Override
    public Bundle startFor(int micMode, int[] uids, IVoiceListener listener) {
        checkCaller();
        return engine.start(micMode, uids, listener);
    }

    @Override
    public void setInject(boolean on) {
        checkCaller();
        engine.setInject(on);
    }

    @Override
    public String setApps(int[] uids) {
        checkCaller();
        return engine.setApps(uids);
    }

    @Override
    public String probePstn() {
        checkCaller();
        return engine.probePstn();
    }

    @Override
    public void clearSpeech() {
        checkCaller();
        engine.clearSpeech();
    }
}
