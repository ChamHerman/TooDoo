-keep class com.chamherman.toodoo.MainActivity { *; }
-keep class io.flutter.plugins.GeneratedPluginRegistrant { *; }
-keep class * extends android.content.BroadcastReceiver {
    public <init>();
}
-keep class * extends android.app.Service {
    public <init>();
}
-keep class com.chamherman.toodoo.KeystoreSecureStorage { *; }
-keep class com.chamherman.toodoo.TooDooPlatformChannelHandler { *; }
-keep class com.chamherman.toodoo.TooDooSecureStorageChannelHandler { *; }
-keep class com.chamherman.toodoo.TooDooNetworkSecurity { *; }
-keepclassmembers class com.chamherman.toodoo.** {
    public *;
}
