package local.quietdesk.mobile.session;

import android.content.ContentResolver;
import android.net.Uri;
import android.provider.DocumentsContract;
import android.webkit.MimeTypeMap;

import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

final class ReceivedFileExport {
    private ReceivedFileExport() {}

    static ArrayList<String> save(ContentResolver resolver, Uri tree, List<String> paths) {
        Uri directory = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree));
        ArrayList<String> remaining = new ArrayList<>();
        for (String path : paths) {
            try {
                write(resolver, directory, new File(path));
            } catch (IOException | SecurityException | IllegalArgumentException ignored) {
                remaining.add(path);
            }
        }
        return remaining;
    }

    private static void write(ContentResolver resolver, Uri parent, File source) throws IOException {
        boolean directory = source.isDirectory();
        if (!directory && !source.isFile()) throw new IOException("Missing received file");
        String mimeType = directory ? DocumentsContract.Document.MIME_TYPE_DIR : mimeType(source.getName());
        Uri destination = DocumentsContract.createDocument(resolver, parent, mimeType, source.getName());
        if (destination == null) throw new IOException("Document provider rejected creation");
        try {
            if (directory) {
                File[] children = source.listFiles();
                if (children == null) throw new IOException("Cannot read received directory");
                for (File child : children) write(resolver, destination, child);
            } else {
                try (OutputStream out = resolver.openOutputStream(destination, "w")) {
                    if (out == null) throw new IOException("Document provider rejected write");
                    Files.copy(source.toPath(), out);
                }
            }
        } catch (IOException | SecurityException | IllegalArgumentException error) {
            try {
                DocumentsContract.deleteDocument(resolver, destination);
            } catch (IOException | SecurityException | IllegalArgumentException cleanup) {
                error.addSuppressed(cleanup);
            }
            throw error;
        }
    }

    private static String mimeType(String name) {
        int dot = name.lastIndexOf('.');
        if (dot >= 0) {
            String ext = name.substring(dot + 1).toLowerCase(Locale.ROOT);
            String mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
            if (mime != null) return mime;
        }
        return "application/octet-stream";
    }
}
