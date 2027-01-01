# ML Kit builds its components by reflection from manifest metadata (MlKitInitProvider); without
# their no-argument constructors every ML Kit call fails with a NullPointerException.
-keep class * implements com.google.firebase.components.ComponentRegistrar { public <init>(); }
# ML Kit translate logs its Firebase Installations tokens with Log.d (tag MLKitFbInstsRestClient),
# which anything reading logcat, such as a Shizuku shell, could see. Drop debug and verbose logs.
-assumenosideeffects class android.util.Log {
    public static int d(...);
    public static int v(...);
}
