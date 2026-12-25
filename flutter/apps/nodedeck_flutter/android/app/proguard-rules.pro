# Keep all JNI bridge classes and native/callback methods invoked from C/Rust libraries
-keep class com.nodedeck.android.stream.MoonlightCryptoBridge { *; }
-keep class com.nodedeck.android.stream.MoonlightNative { *; }
-keep class com.nodedeck.android.stream.MoonlightCallbackListener { *; }
-keep class com.easytier.jni.** { *; }
-keep class com.nodedeck.nodedeck_flutter.EmbeddedEngineBridge { *; }
