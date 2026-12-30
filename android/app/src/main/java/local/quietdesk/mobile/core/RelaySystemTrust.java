package local.quietdesk.mobile.core;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.X509Certificate;
import javax.net.ssl.TrustManager;
import javax.net.ssl.TrustManagerFactory;
import javax.net.ssl.X509TrustManager;

final class RelaySystemTrust {
    private static final int MAX_FRAME_BYTES = 2 * 1024 * 1024;
    private static final int MAX_CERT_BYTES = 64 * 1024;
    private static final int MAX_CERTIFICATES = 1024;

    private RelaySystemTrust() {}

    static byte[] anchors() {
        try {
            TrustManagerFactory factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
            factory.init((KeyStore) null);
            for (TrustManager manager : factory.getTrustManagers()) {
                if (manager instanceof X509TrustManager) {
                    return encode(((X509TrustManager) manager).getAcceptedIssuers());
                }
            }
        } catch (GeneralSecurityException | IOException | RuntimeException unavailable) {
            // The native system-trust path requires valid anchors before it can send a ticket.
        }
        return new byte[0];
    }

    private static byte[] encode(X509Certificate[] certificates) throws GeneralSecurityException, IOException {
        if (certificates.length > MAX_CERTIFICATES) {
            return new byte[0];
        }
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        DataOutputStream frame = new DataOutputStream(bytes);
        for (X509Certificate certificate : certificates) {
            byte[] der = certificate.getEncoded();
            if (der.length == 0 || der.length > MAX_CERT_BYTES ||
                    bytes.size() + Integer.BYTES + der.length > MAX_FRAME_BYTES) {
                return new byte[0];
            }
            frame.writeInt(der.length);
            frame.write(der);
        }
        return bytes.toByteArray();
    }
}
