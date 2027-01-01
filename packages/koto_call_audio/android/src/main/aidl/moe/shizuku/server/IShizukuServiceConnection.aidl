// Reproduced from RikkaApps/Shizuku-API at aaba9928f50f9df62c5e429318de14a0ed473480 (MIT, see
// LICENSE-Shizuku-API.txt, Copyright (c) 2021 RikkaW).
// Source: aidl/src/main/aidl/moe/shizuku/server/IShizukuServiceConnection.aidl, unchanged.
package moe.shizuku.server;

interface IShizukuServiceConnection {

    oneway void connected(IBinder service);

    oneway void died();
}
