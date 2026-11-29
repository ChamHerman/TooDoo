-keep class com.chamherman.toodoo.MainActivity { *; }
-keep class io.flutter.plugins.GeneratedPluginRegistrant { *; }
-keep class * extends android.content.BroadcastReceiver {
    public <init>();
}
-keep class * extends android.app.Service {
    public <init>();
}
-keepclassmembers class com.chamherman.toodoo.** {
    public *;
}
