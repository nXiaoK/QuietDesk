package local.quietdesk.mobile.account;

import java.nio.charset.StandardCharsets;
import java.util.Base64;

/** Pure JVM checks. No device, Android Keystore or network is required. */
public final class OfficialAccountTest {
    private static final String PREFIX = "quietdesk://enroll?";
    private static final String TOKEN = "A".repeat(43);

    private static String link(String origin) {
        return PREFIX + "s=" + Base64.getUrlEncoder().withoutPadding()
                .encodeToString(origin.getBytes(StandardCharsets.UTF_8)) + "&t=" + TOKEN;
    }

    private static void check(boolean result) {
        if (!result) throw new AssertionError("Unexpected account URL policy");
    }

    public static void main(String[] args) {
        String root = "https://desk.xiaok.eu.org";
        for (String origin : new String[]{root, root + ":443", "HTTPS://DESK.XIAOK.EU.ORG"}) {
            check(OfficialAccount.isOrigin(origin));
            check(OfficialAccount.isPage(origin + "/register"));
            check(OfficialAccount.isPage(origin + "/link/" + TOKEN + "#nodes"));
            check(OfficialAccount.isEnrollmentLink(link(origin)));
        }
        for (String source : new String[]{"http://desk.xiaok.eu.org", root + ":8443", root + ":",
                root + ".example.invalid", root + "@example.invalid", "https://user@desk.xiaok.eu.org",
                "https://127.0.0.1", "https://des\u212a.xiaok.eu.org", root + ".", root + "%2f",
                root + "\\@evil.invalid", root + "\n"}) {
            check(!OfficialAccount.isOrigin(source));
            check(!OfficialAccount.isPage(source + "/link/" + TOKEN));
            check(!OfficialAccount.isEnrollmentLink(link(source)));
        }
        for (String source : new String[]{root + "/", root + "/login", root + "?url=evil", root + "#f"}) {
            check(!OfficialAccount.isOrigin(source));
            check(!OfficialAccount.isEnrollmentLink(link(source)));
        }
        String page = root + "/link/" + TOKEN;
        check(OfficialAccount.isWebLink(root, page, ""));
        check(OfficialAccount.isWebLink(root, page + "#nodes", "nodes"));
        check(!OfficialAccount.isWebLink(root, page + "#nodes", "billing"));
        check(!OfficialAccount.isWebLink(root, page + "?s=1", ""));
        check(!OfficialAccount.isWebLink(root + ".invalid", root + ".invalid/link/" + TOKEN, ""));
        String good = link(root);
        for (String bad : new String[]{good + "&f=" + "a".repeat(64), good + "&s=QQ", good + "&t=" + TOKEN,
                good + "&unknown=true", good + "#", good + "=", good.substring(0, good.length() - 1),
                good.substring(0, good.length() - 1) + "B", good + "A".repeat(512), PREFIX + "t=" + TOKEN}) {
            check(!OfficialAccount.isEnrollmentLink(bad));
        }
        System.out.println("PASS Android account origins, web destinations and enrollment links");
    }
}
