# Preserve JNI methods and classes used by the native Go engine
-keep class com.sivamaniv.aran.VpnBridge {
    native <methods>;
}

-keep class com.sivamaniv.aran.HomeVpnService {
    static boolean protectSocketFromNative(int);
}

-keep class frpwrapper.Frpwrapper {
    native <methods>;
}

# General rule for all native methods
-keepclasseswithmembernames class * {
    native <methods>;
}
