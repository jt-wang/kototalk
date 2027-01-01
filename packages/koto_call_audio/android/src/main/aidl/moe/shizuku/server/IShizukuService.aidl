// Reproduced from RikkaApps/Shizuku-API at aaba9928f50f9df62c5e429318de14a0ed473480 (MIT, see
// LICENSE-Shizuku-API.txt, Copyright (c) 2021 RikkaW).
// Source: aidl/src/main/aidl/moe/shizuku/server/IShizukuService.aidl. Trimmed to the methods this app
// calls; the explicit transaction ids are unchanged, so the trimmed interface stays wire-compatible.
package moe.shizuku.server;

import moe.shizuku.server.IShizukuApplication;
import moe.shizuku.server.IShizukuServiceConnection;

interface IShizukuService {

    int getVersion() = 2;

    int getUid() = 3;

    int addUserService(in IShizukuServiceConnection conn, in Bundle args) = 11;

    int removeUserService(in IShizukuServiceConnection conn, in Bundle args) = 12;

    void requestPermission(int requestCode) = 14;

    boolean checkSelfPermission() = 15;

    void attachApplication(in IShizukuApplication application,in Bundle args) = 17;
}
