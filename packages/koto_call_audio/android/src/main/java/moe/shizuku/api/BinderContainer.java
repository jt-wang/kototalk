// Reproduced from RikkaApps/Shizuku-API at aaba9928f50f9df62c5e429318de14a0ed473480 (MIT, see
// LICENSE-Shizuku-API.txt, Copyright (c) 2021 RikkaW).
// Source: provider/src/main/java/moe/shizuku/api/BinderContainer.java. The class name must stay
// moe.shizuku.api.BinderContainer: the Shizuku server parcels it under this name.
package moe.shizuku.api;

import android.os.IBinder;
import android.os.Parcel;
import android.os.Parcelable;

public class BinderContainer implements Parcelable {

    public IBinder binder;

    public BinderContainer(IBinder binder) {
        this.binder = binder;
    }

    @Override
    public int describeContents() {
        return 0;
    }

    @Override
    public void writeToParcel(Parcel dest, int flags) {
        dest.writeStrongBinder(this.binder);
    }

    protected BinderContainer(Parcel in) {
        this.binder = in.readStrongBinder();
    }

    public static final Creator<BinderContainer> CREATOR = new Creator<BinderContainer>() {
        @Override
        public BinderContainer createFromParcel(Parcel source) {
            return new BinderContainer(source);
        }

        @Override
        public BinderContainer[] newArray(int size) {
            return new BinderContainer[size];
        }
    };
}
