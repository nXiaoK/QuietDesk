package local.quietdesk.mobile.update;

import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/** The exact manifest and package links authorized by a verified policy. */
record UpdateTarget(String version, long build, String manifestSHA256) {
    private static final String RELEASES = "https://github.com/nXiaoK/QuietDesk/releases/";

    private String directory() {
        return RELEASES + "download/v" + version + "/";
    }

    String manifestURL() {
        return directory() + "QuietDesk-android-update.json";
    }

    boolean matchesEnvelope(byte[] raw) throws NoSuchAlgorithmException {
        byte[] digest = MessageDigest.getInstance("SHA-256").digest(raw);
        StringBuilder hex = new StringBuilder(64);
        for (byte b : digest) {
            hex.append(Character.forDigit((b & 0xff) >>> 4, 16));
            hex.append(Character.forDigit(b & 0xf, 16));
        }
        return manifestSHA256.contentEquals(hex);
    }

    boolean matchesPackage(String actualVersion, long actualBuild, String abi, String url, String notesURL) {
        return version.equals(actualVersion) && build == actualBuild
                && (abi.equals("arm64-v8a") || abi.equals("universal"))
                && (directory() + "QuietDesk-" + version + "-Android-" + abi + ".apk").equals(url)
                && (RELEASES + "tag/v" + version).equals(notesURL);
    }
}
