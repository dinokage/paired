// Runs on the phone (via app_process, as the adb shell user): prints each app's launcher icon as a PNG, so the
// Mac can show it on that app's notifications.
//
// Usage: app_process / PairedIcon <size> <package> [<package> ...]
// Output: one line per package: "<package> <base64 PNG>", or "<package> -" if it has no icon.
//
// Uses only reflection, so it compiles without the Android SDK (see build.sh). Gets a system Context the same way
// scrcpy's server does.
import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.Base64;

public final class PairedIcon {
    public static void main(String[] args) throws Exception {
        int size = Integer.parseInt(args[0]);
        Class<?> looper = Class.forName("android.os.Looper");
        if (looper.getMethod("getMainLooper").invoke(null) == null) looper.getMethod("prepareMainLooper").invoke(null);
        Class<?> at = Class.forName("android.app.ActivityThread");
        Constructor<?> ctor = at.getDeclaredConstructor();
        ctor.setAccessible(true);
        Object thread = ctor.newInstance();
        Field current = at.getDeclaredField("sCurrentActivityThread");
        current.setAccessible(true);
        current.set(null, thread);
        // Android 13+: the thread needs a ConfigurationController before it can hand out a Context with resources
        // (same workaround as scrcpy's server).
        try {
            Class<?> cc = Class.forName("android.app.ConfigurationController");
            Class<?> internal = Class.forName("android.app.ActivityThreadInternal");
            Constructor<?> make = cc.getDeclaredConstructor(internal);
            make.setAccessible(true);
            Field f = at.getDeclaredField("mConfigurationController");
            f.setAccessible(true);
            f.set(thread, make.newInstance(thread));
        } catch (ClassNotFoundException older) {
            // Android 12 and earlier: not needed
        }
        Method getSystemContext = at.getDeclaredMethod("getSystemContext");
        getSystemContext.setAccessible(true);
        Object context = getSystemContext.invoke(thread);
        Object pm = context.getClass().getMethod("getPackageManager").invoke(context);

        Class<?> bitmap = Class.forName("android.graphics.Bitmap");
        Class<?> config = Class.forName("android.graphics.Bitmap$Config");
        Class<?> canvasClass = Class.forName("android.graphics.Canvas");
        Class<?> format = Class.forName("android.graphics.Bitmap$CompressFormat");
        Object argb = enumValue(config, "ARGB_8888");
        Object png = enumValue(format, "PNG");
        Method getIcon = pm.getClass().getMethod("getApplicationIcon", String.class);
        Class<?> appInfo = Class.forName("android.content.pm.ApplicationInfo");
        Method getInfo = pm.getClass().getMethod("getApplicationInfo", String.class, int.class);
        Method getLabel = pm.getClass().getMethod("getApplicationLabel", appInfo);

        for (int i = 1; i < args.length; i++) {
            String pkg = args[i];
            try {
                Object drawable = getIcon.invoke(pm, pkg);
                Object bmp = bitmap.getMethod("createBitmap", int.class, int.class, config).invoke(null, size, size, argb);
                Object canvas = canvasClass.getConstructor(bitmap).newInstance(bmp);
                drawable.getClass().getMethod("setBounds", int.class, int.class, int.class, int.class).invoke(drawable, 0, 0, size, size);
                drawable.getClass().getMethod("draw", canvasClass).invoke(drawable, canvas);
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                bitmap.getMethod("compress", format, int.class, OutputStream.class).invoke(bmp, png, 100, out);
                // The app's own name as the phone shows it (base64, it may contain spaces); "-" if it has none.
                String label = "-";
                try {
                    Object name = getLabel.invoke(pm, getInfo.invoke(pm, pkg, 0));
                    if (name != null && name.toString().trim().length() > 0)
                        label = Base64.getEncoder().encodeToString(name.toString().trim().getBytes("UTF-8"));
                } catch (Throwable ignored) { }
                System.out.println(pkg + " " + Base64.getEncoder().encodeToString(out.toByteArray()) + " " + label);
            } catch (Throwable t) {
                System.out.println(pkg + " -");
            }
        }
        System.out.flush();
        System.exit(0);
    }

    @SuppressWarnings({"unchecked", "rawtypes"})
    private static Object enumValue(Class<?> type, String name) {
        return Enum.valueOf((Class) type, name);
    }
}
