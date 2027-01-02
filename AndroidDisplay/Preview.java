package com.mallenkb.phonerelay;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.ImageDecoder;
import android.graphics.drawable.Drawable;
import android.os.Looper;
import java.io.File;

/** Produce only the requested small preview on the existing local ADB transport. */
public final class Preview {
    private static Bitmap image(String path) throws Exception {
        File file = new File(path);
        if (!file.isFile() || file.length() > 30L * 1024 * 1024) return null;
        return ImageDecoder.decodeBitmap(ImageDecoder.createSource(file), (decoder, info, source) -> {
            int w = info.getSize().getWidth();
            int h = info.getSize().getHeight();
            double scale = Math.min(1.0, 256.0 / Math.max(w, h));
            decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
            decoder.setTargetSize(Math.max(1, (int)(w * scale)), Math.max(1, (int)(h * scale)));
        });
    }

    private static Bitmap icon(String name) throws Exception {
        if (!name.matches("[a-zA-Z0-9_.]+")) return null;
        Looper.prepareMainLooper();
        Class<?> thread = Class.forName("android.app.ActivityThread");
        Object runtime = thread.getMethod("systemMain").invoke(null);
        Context context = (Context)thread.getMethod("getSystemContext").invoke(runtime);
        Drawable drawable = context.getPackageManager().getApplicationIcon(name);
        Bitmap output = Bitmap.createBitmap(128, 128, Bitmap.Config.ARGB_8888);
        drawable.setBounds(0, 0, 128, 128);
        drawable.draw(new Canvas(output));
        return output;
    }

    public static void main(String[] args) {
        try {
            if (args.length != 2) return;
            Bitmap bitmap;
            if ("image".equals(args[0])) bitmap = image(args[1]);
            else if ("icon".equals(args[0])) bitmap = icon(args[1]);
            else return;
            if (bitmap == null) return;
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, System.out);
            System.out.flush();
        } catch (Exception | LinkageError ignored) {
            // Older devices fall back to local downsampling or a generic icon.
        } finally {
            System.exit(0);
        }
    }
}
