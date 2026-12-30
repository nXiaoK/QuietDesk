package local.quietdesk.mobile.account;

public final class AccountAddress {
    private AccountAddress() {}

    public static boolean hasPrefix(String address) {
        return address != null && address.trim().regionMatches(true, 0, "qd:", 0, 3);
    }

    public static int deviceId(String address) {
        if (!hasPrefix(address)) return 0;
        String digits = address.trim().substring(3).replace(" ", "").replace("-", "");
        return digits.matches("[1-9][0-9]{8}") ? Integer.parseInt(digits) : 0;
    }
}
