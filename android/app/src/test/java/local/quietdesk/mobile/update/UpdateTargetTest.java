package local.quietdesk.mobile.update;

import java.nio.charset.StandardCharsets;

/** JVM-only assertions for the binding between a rollout target and the signed Android manifest. */
public final class UpdateTargetTest {
    private static void check(boolean result) {
        if (!result) throw new AssertionError("Unexpected update target match");
    }

    public static void main(String[] args) throws Exception {
        String releases = "https://github.com/nXiaoK/QuietDesk/releases/";
        UpdateTarget target = new UpdateTarget("0.8.6", 274,
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        check(target.manifestURL().equals(releases + "download/v0.8.6/QuietDesk-android-update.json"));
        check(target.matchesEnvelope("abc".getBytes(StandardCharsets.UTF_8)));
        check(!target.matchesEnvelope("abc\n".getBytes(StandardCharsets.UTF_8)));
        String notes = releases + "tag/v0.8.6";
        for (String abi : new String[]{"arm64-v8a", "universal"}) {
            String apk = releases + "download/v0.8.6/QuietDesk-0.8.6-Android-" + abi + ".apk";
            check(target.matchesPackage("0.8.6", 274, abi, apk, notes));
            check(!target.matchesPackage("0.8.5", 274, abi, apk, notes));
            check(!target.matchesPackage("0.8.6", 275, abi, apk, notes));
            check(!target.matchesPackage("0.8.6", 274, abi, apk, releases + "latest"));
            for (String wrong : new String[]{apk + "?other=true", apk.replace("/v0.8.6/", "/v0.8.7/"),
                    apk.replace("github.com", "github.com.example.invalid"), apk.replace(abi, "other")}) {
                check(!target.matchesPackage("0.8.6", 274, abi, wrong, notes));
            }
        }
        check(!target.equals(new UpdateTarget("0.8.6", 274, "0".repeat(64))));
        System.out.println("PASS Android exact version, build, manifest digest, package and release URLs");
    }
}
