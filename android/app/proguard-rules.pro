# Tap Send R8 / ProGuard Hardening Rules
# Raises reverse-engineering difficulty significantly while preserving Flutter & plugins.

-repackageclasses ''
-allowaccessmodification
-optimizationpasses 5
-dontpreverify

# Keep Flutter embedding & native entry points referenced by AndroidManifest / JNI
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class com.tapsend.app.MainActivity { *; }
-keep class com.tapsend.app.TapSendService { *; }
-keep class com.tapsend.app.BleWakeReceiver { *; }
-keep class com.tapsend.app.BootReceiver { *; }

# Keep flutter_local_notifications / Gson reflection targets
-keep class com.dexterous.flutterlocalnotifications.** { *; }
-keep class com.google.gson.** { *; }
-keepattributes Signature,*Annotation*,EnclosingMethod,InnerClasses

# Keep AndroidX / Core components used via reflection
-dontwarn java.lang.invoke.**
-dontwarn javax.annotation.**
-dontwarn org.slf4j.**
-dontwarn com.google.errorprone.annotations.**

# Unused Flutter Play Store deferred-components references
-dontwarn com.google.android.play.core.splitcompat.SplitCompatApplication
-dontwarn com.google.android.play.core.splitinstall.SplitInstallException
-dontwarn com.google.android.play.core.splitinstall.SplitInstallManager
-dontwarn com.google.android.play.core.splitinstall.SplitInstallManagerFactory
-dontwarn com.google.android.play.core.splitinstall.SplitInstallRequest$Builder
-dontwarn com.google.android.play.core.splitinstall.SplitInstallRequest
-dontwarn com.google.android.play.core.splitinstall.SplitInstallSessionState
-dontwarn com.google.android.play.core.splitinstall.SplitInstallStateUpdatedListener
-dontwarn com.google.android.play.core.tasks.OnFailureListener
-dontwarn com.google.android.play.core.tasks.OnSuccessListener
-dontwarn com.google.android.play.core.tasks.Task

# Strip verbose / debug / info logs from release APK
-assumenosideeffects class android.util.Log {
    public static int v(...);
    public static int d(...);
    public static int i(...);
}
