# Shizuku starts VoiceUserService by class name in its own process and calls its (Context)
# constructor; the provider receives moe.shizuku.api.BinderContainer by class name.
-keep class dev.kototalk.callaudio.** { *; }
-keep class moe.shizuku.** { *; }
# Hidden framework classes resolved at runtime (compile-only stubs).
-dontwarn android.media.audiopolicy.**
