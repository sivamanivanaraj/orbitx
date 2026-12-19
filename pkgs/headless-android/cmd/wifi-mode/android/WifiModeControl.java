package local.orbitx.wifimode;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.lang.reflect.Method;
import java.util.BitSet;

public final class WifiModeControl {
    private static final int AP_STATE_DISABLED = 11;
    private static final int AP_STATE_ENABLED = 13;
    private static final int KEY_MGMT_NONE = 0;
    private static final int KEY_MGMT_WPA2_PSK = 4;

    public static void main(String[] args) {
        try {
            run(args);
        } catch (Throwable error) {
            System.err.println("ERROR: " + error.toString());
            error.printStackTrace(System.err);
            System.exit(1);
        }
    }

    private static void run(String[] args) throws Exception {
        if (args.length < 1) {
            throw new IllegalArgumentException("operation is required");
        }
        Object wifi = wifiService();
        Class<?> api = Class.forName("android.net.wifi.IWifiManager");
        Class<?> configClass = Class.forName("android.net.wifi.WifiConfiguration");
        Method getState = api.getMethod("getWifiApEnabledState");
        Method getConfig = api.getMethod("getWifiApConfiguration");
        Method setConfig = api.getMethod("setWifiApConfiguration", configClass);
        Method setAp = api.getMethod("setWifiApEnabled", configClass, Boolean.TYPE);

        String operation = args[0];
        if ("stop".equals(operation)) {
            setAp.invoke(wifi, new Object[] { null, Boolean.FALSE });
            waitForState(wifi, getState, AP_STATE_DISABLED);
            System.out.println("HOTSPOT_DISABLED");
            return;
        }
        if (!"hotspot".equals(operation) && !"hotspot-existing".equals(operation)) {
            throw new IllegalArgumentException("unsupported operation: " + operation);
        }

        Object config;
        if ("hotspot".equals(operation)) {
            if (args.length != 2) {
                throw new IllegalArgumentException("hotspot requires a credentials file");
            }
            String[] credentials = readAndDeleteCredentials(args[1]);
            config = makeConfig(configClass, credentials[0], credentials[1]);
            setConfig.invoke(wifi, config);
        } else {
            config = getConfig.invoke(wifi);
            Object savedSSID = config == null ? null : configClass.getField("SSID").get(config);
            if (savedSSID == null || String.valueOf(savedSSID).length() == 0) {
                throw new IllegalStateException("no saved hotspot configuration is available");
            }
        }

        Object currentSSID = configClass.getField("SSID").get(config);
        System.out.println("Applying hotspot configuration for SSID: " + currentSSID);
        int state = ((Integer) getState.invoke(wifi)).intValue();
        if (state != AP_STATE_DISABLED) {
            setAp.invoke(wifi, new Object[] { null, Boolean.FALSE });
            waitForState(wifi, getState, AP_STATE_DISABLED);
        }
        setAp.invoke(wifi, new Object[] { config, Boolean.TRUE });
        waitForState(wifi, getState, AP_STATE_ENABLED);

        Object applied = getConfig.invoke(wifi);
        if (applied == null) {
            throw new IllegalStateException("Wi-Fi service returned no hotspot configuration");
        }
        Object appliedSSID = configClass.getField("SSID").get(applied);
        if (!String.valueOf(currentSSID).equals(String.valueOf(appliedSSID))) {
            throw new IllegalStateException("Wi-Fi service reports an unexpected hotspot SSID");
        }
        System.out.println("ANDROID_AP_STATE_ENABLED");
    }

    private static Object wifiService() throws Exception {
        Class<?> binderClass = Class.forName("android.os.IBinder");
        Class<?> serviceManager = Class.forName("android.os.ServiceManager");
        Object binder = serviceManager.getMethod("getService", String.class).invoke(null, "wifi");
        if (binder == null) {
            throw new IllegalStateException("Android Wi-Fi Binder service is unavailable");
        }
        Class<?> stub = Class.forName("android.net.wifi.IWifiManager$Stub");
        Object wifi = stub.getMethod("asInterface", binderClass).invoke(null, binder);
        if (wifi == null) {
            throw new IllegalStateException("could not bind to android.net.wifi.IWifiManager");
        }
        return wifi;
    }

    private static Object makeConfig(Class<?> configClass, String ssid, String password) throws Exception {
        if (ssid.length() == 0 || ssid.getBytes("UTF-8").length > 32) {
            throw new IllegalArgumentException("SSID must contain 1-32 UTF-8 bytes");
        }
        if (password.length() == 64) {
            for (int i = 0; i < password.length(); i++) {
                if (Character.digit(password.charAt(i), 16) < 0) {
                    throw new IllegalArgumentException("64-character WPA2 PSK must be hexadecimal");
                }
            }
        } else if (password.length() != 0 && (password.length() < 8 || password.length() > 63)) {
            throw new IllegalArgumentException("WPA2 passphrase must be 8-63 characters");
        }
        Object config = configClass.newInstance();
        configClass.getField("SSID").set(config, ssid);
        configClass.getField("preSharedKey").set(config, password.length() == 0 ? null : password);
        BitSet keyManagement = (BitSet) configClass.getField("allowedKeyManagement").get(config);
        keyManagement.clear();
        keyManagement.set(password.length() == 0 ? KEY_MGMT_NONE : KEY_MGMT_WPA2_PSK);
        return config;
    }

    private static String[] readAndDeleteCredentials(String path) throws Exception {
        File credentialsFile = new File(path);
        String ssid;
        String password;
        try {
            BufferedReader reader = new BufferedReader(new FileReader(credentialsFile));
            try {
                ssid = reader.readLine();
                password = reader.readLine();
            } finally {
                reader.close();
            }
        } finally {
            if (credentialsFile.exists() && !credentialsFile.delete()) {
                throw new IllegalStateException("could not remove temporary hotspot credentials");
            }
        }
        if (ssid == null || password == null) {
            throw new IllegalArgumentException("hotspot credentials file is incomplete");
        }
        return new String[] { ssid, password };
    }

    private static void waitForState(Object wifi, Method getState, int expected) throws Exception {
        for (int i = 0; i < 45; i++) {
            int state = ((Integer) getState.invoke(wifi)).intValue();
            if (state == expected) {
                return;
            }
            if (state == 14) {
                throw new IllegalStateException("Android Wi-Fi service reported AP_STATE_FAILED");
            }
            Thread.sleep(1000L);
        }
        int state = ((Integer) getState.invoke(wifi)).intValue();
        throw new IllegalStateException("timed out waiting for AP state " + expected + "; current state is " + state);
    }

    private WifiModeControl() {
    }
}
