package local.quietdesk.mobile.session;

import android.content.ContentResolver;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.util.List;
import java.util.function.BooleanSupplier;
import org.json.JSONArray;

/** Stage all selected files locally first. The size of this private snapshot
 * is the estimate for consent, independent of provider metadata. */
record SessionUploads(File directory, JSONArray paths, long bytes) {
    static SessionUploads read(ContentResolver resolver, File cache, List<Uri> selection, BooleanSupplier valid)
            throws IOException {
        if (selection.isEmpty() || selection.size() > 4096) throw new IOException();
        File directory = Files.createTempDirectory(cache.toPath(), "outgoing_files_").toFile();
        try {
            JSONArray paths = new JSONArray();
            long bytes = 0;
            byte[] buf = new byte[65536];
            for (Uri uri : selection) {
                if (!valid.getAsBoolean() || !"content".equals(uri.getScheme())) throw new IOException();
                String raw = displayName(resolver, uri, "file-" + (paths.length() + 1));
                File file = new File(directory, raw);
                for (int i = 2; !file.createNewFile(); i++) file = new File(directory, i + "-" + raw);
                try (InputStream in = resolver.openInputStream(uri); var out = new FileOutputStream(file)) {
                    if (in == null) throw new IOException();
                    int n;
                    while ((n = in.read(buf)) != -1) {
                        if (!valid.getAsBoolean() || n == 0) throw new IOException();
                        out.write(buf, 0, n);
                        bytes = Math.addExact(bytes, n);
                    }
                }
                paths.put(file.getAbsolutePath());
            }
            return new SessionUploads(directory, paths, bytes);
        } catch (IOException | RuntimeException failure) {
            cleanup(directory);
            throw failure;
        }
    }

    private static String displayName(ContentResolver resolver, Uri uri, String fallback) {
        try (Cursor c = resolver.query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst() && !c.isNull(0)) {
                String name = c.getString(0).replaceAll("[/\\\\\\p{Cc}\\u2028-\\u202e\\u2066-\\u2069]", "_").trim();
                if (!name.isEmpty() && !name.equals(".") && !name.equals("..")) return name;
            }
        } catch (RuntimeException ignored) { }
        return fallback;
    }

    void discard() {
        new Thread(() -> cleanup(directory), "quietdesk-file-cleanup").start();
    }

    private static void cleanup(File directory) {
        File[] staged = directory.listFiles();
        if (staged != null) for (File file : staged) file.delete();
        directory.delete();
    }
}
