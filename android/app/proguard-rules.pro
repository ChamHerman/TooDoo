-keep class com.chamherman.toodoo.MainActivity { *; }
-keep class * extends android.content.BroadcastReceiver
-keep class * extends android.app.Service
-keepclassmembers class com.chamherman.toodoo.** {
    public *;
}
