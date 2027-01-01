// Reproduced from RikkaApps/Shizuku-API at aaba9928f50f9df62c5e429318de14a0ed473480 (MIT, see
// LICENSE-Shizuku-API.txt, Copyright (c) 2021 RikkaW).
// Source: aidl/src/main/aidl/moe/shizuku/server/IShizukuApplication.aidl, unchanged except comments.
package moe.shizuku.server;

interface IShizukuApplication {

    oneway void bindApplication(in Bundle data) = 1;

    oneway void dispatchRequestPermissionResult(int requestCode, in Bundle data) = 2;

    // Sui only; this app does not support Sui and ignores it.
    void showPermissionConfirmation(int requestUid, int requestPid, in String requestPackageName, int requestCode) = 10000;
}
