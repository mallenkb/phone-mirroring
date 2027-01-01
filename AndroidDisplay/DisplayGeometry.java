package com.mallenkb.phonerelay;

import android.graphics.Path;
import android.graphics.Point;
import android.os.Build;
import android.os.Looper;
import android.view.Display;
import android.view.DisplayShape;
import android.view.RoundedCorner;

import org.json.JSONArray;
import org.json.JSONObject;

/** One read of the default display's geometry. Runs under app_process without an APK. */
public final class DisplayGeometry {
    // app_process has no application context. Obtain the Display, then use the
    // public APIs in its current logical coordinate system, including rotation.
    private static Display display() throws Exception {
        Class<?> manager = Class.forName("android.hardware.display.DisplayManagerGlobal");
        Object global = manager.getMethod("getInstance").invoke(null);
        return (Display) manager.getMethod("getRealDisplay", int.class)
                .invoke(global, Display.DEFAULT_DISPLAY);
    }

    private static JSONArray outline(Display display) throws Exception {
        DisplayShape shape = display.getShape();
        if (shape == null) return null;
        Path path = shape.getPath();
        // Android supplies a default rectangle even on many rounded phones.
        // In that case the four corner radii are the better description.
        if (path.isEmpty() || path.isRect(null) || !path.isConvex()) return null;
        float[] points = path.approximate(0.5f);
        if (points.length > 3 * 512) return null;
        JSONArray result = new JSONArray();
        for (int i = 0; i < points.length; i += 3) {
            result.put(new JSONArray().put(points[i + 1]).put(points[i + 2]));
        }
        return result;
    }

    private static JSONObject read(Display display) throws Exception {
        int rotation = display.getRotation();
        Point size = new Point();
        display.getRealSize(size);
        JSONArray radii = new JSONArray();
        boolean reported = false;
        for (int position : new int[] { RoundedCorner.POSITION_TOP_LEFT, RoundedCorner.POSITION_TOP_RIGHT,
                RoundedCorner.POSITION_BOTTOM_RIGHT, RoundedCorner.POSITION_BOTTOM_LEFT }) {
            RoundedCorner corner = display.getRoundedCorner(position);
            if (corner != null) reported = true;
            radii.put(corner == null ? 0 : corner.getRadius());
        }
        JSONArray path = null;
        if (Build.VERSION.SDK_INT >= 34) {
            try {
                path = outline(display);
            } catch (Exception | LinkageError ignored) {
                // The radii still work if the vendor's outline is unavailable.
            }
        }
        Point end = new Point();
        display.getRealSize(end);
        if (rotation != display.getRotation() || !size.equals(end)) return null;
        return new JSONObject().put("size", new JSONArray().put(size.x).put(size.y))
                .put("radii", reported ? radii : null).put("outline", path);
    }

    @SuppressWarnings("deprecation")
    public static void main(String[] args) throws Exception {
        if (Build.VERSION.SDK_INT < 31) return;
        Looper.prepareMainLooper();
        JSONObject result;
        try {
            result = read(display());
        } catch (Exception firstAttempt) {
            // Some Samsung frameworks require an initialized ActivityThread to
            // obtain the display configuration from a standalone shell process.
            Class.forName("android.app.ActivityThread").getMethod("systemMain").invoke(null);
            result = read(display());
        }
        if (result != null) System.out.println("PR_DISPLAY " + result);
    }
}
