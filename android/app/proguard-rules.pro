# AirCue Android ProGuard / R8 Rules
-keep public class com.aircue.android.AirCueApplication
-keep public class com.aircue.android.MainActivity
-keep public class com.aircue.android.service.AirCueAccessibilityService
-keep public class com.aircue.android.service.VoiceForegroundService
-keep public class com.aircue.android.service.ProjectionForegroundService

-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn org.conscrypt.**
-dontwarn org.openjsse.**
-dontwarn org.bouncycastle.**
