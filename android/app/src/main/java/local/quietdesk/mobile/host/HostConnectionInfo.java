package local.quietdesk.mobile.host;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Typeface;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.AdapterView;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.AccountHostTrustStore;
import local.quietdesk.mobile.storage.DeviceRecordStore;

/** Manual pairing, connection details, trusted devices and offline invitations. */
final class HostConnectionInfo {
    private final HostSharingViews views;
    private final Activity activity;
    private final MobileUi ui;
    private final AccountManager account;
    private final DeviceRecordStore store;
    private final Runnable changed;
    private HostSharingViews.Details details;
    private AlertDialog revokeDialog;
    private String pairingCode = "";
    private boolean codeRevealed = false;
    private TextView addressSummaryText;
    private TextView relaySummaryText;
    private TextView deviceUuidText;
    private TextView pairingCodeText;
    private Button revealCodeButton;
    private Button copyInviteButton;
    private Button qrButton;
    private Button rotateCodeButton;

    HostConnectionInfo(HostSharingViews views, AccountManager account, Runnable changed) {
        this.views = views;
        activity = views.activity;
        ui = views.ui;
        this.account = account;
        this.changed = changed;
        store = new DeviceRecordStore(activity);
        pairingCode = HostCaptureService.readPersistedPairingCode(store);
        updateManualCode();
    }

    String pairingCode() {
        return pairingCode;
    }

    void mount(LinearLayout content) {
        views.addSectionTitle(content, activity.getString(R.string.connection_details));
        LinearLayout connection = views.card(17, 0);
        LinearLayout connectionRow = views.actionRow();
        ImageView qrIcon = new ImageView(activity);
        qrIcon.setImageResource(R.drawable.qd_share_qr);
        qrIcon.setColorFilter(ui.brand);
        qrIcon.setBackground(ui.background(ui.tint, 10, 0));
        qrIcon.setPadding(ui.dp(8), ui.dp(8), ui.dp(8), ui.dp(8));
        connectionRow.addView(qrIcon, new LinearLayout.LayoutParams(ui.dp(36), ui.dp(36)));
        TextView connectionLabel = ui.text(activity.getString(R.string.address_qr), 15, ui.text, true);
        LinearLayout.LayoutParams connectionLabelParams = new LinearLayout.LayoutParams(0, -2, 1f);
        connectionLabelParams.setMarginStart(ui.dp(10));
        connectionRow.addView(connectionLabel, connectionLabelParams);
        views.addChevron(connectionRow);
        connectionRow.setOnClickListener(v -> showConnectionInfo());
        connection.addView(connectionRow);
        content.addView(connection, views.spaced(8));
    }

    void close() {
        if (revokeDialog != null) revokeDialog.dismiss();
        revokeDialog = null;
        if (details != null) details.dialog.dismiss();
        details = null;
        codeRevealed = false;
        if (pairingCodeText != null) pairingCodeText.setText("");
        addressSummaryText = null;
        relaySummaryText = null;
        deviceUuidText = null;
        pairingCodeText = null;
        revealCodeButton = copyInviteButton = qrButton = rotateCodeButton = null;
    }

    void render(HostCaptureService.HostSnapshot snap) {
        if (snap.sharing) {
            if (!java.util.Objects.equals(pairingCode, snap.pairingCode)) {
                codeRevealed = false;
                if (details != null) details.back();
            }
            pairingCode = snap.pairingCode;
        } else {
            updateManualCode();
        }
        if (details == null) return;
        updatePairingCodeDisplay();
        relaySummaryText.setText(activity.getString(R.string.host_self_relay, snap.relaySummary.text(activity)));
        String uuid = (snap.deviceId != null && !snap.deviceId.isEmpty())
                ? snap.deviceId
                : store.viewerDeviceId();
        deviceUuidText.setText(activity.getString(R.string.host_local_id, uuid));
        List<String> candidates = collectShareableAddresses();
        int port = snap.sharing ? snap.localPort : 5908;
        if (candidates.isEmpty()) {
            addressSummaryText.setText(activity.getString(R.string.host_lan_empty));
        } else {
            StringBuilder addresses = new StringBuilder(activity.getString(R.string.host_direct_addresses));
            for (String address : candidates) {
                addresses.append("\n").append(address).append(":").append(port);
            }
            addressSummaryText.setText(addresses.toString());
        }
    }

    private void showConnectionInfo() {
        LinearLayout content = views.dialogContent();
        addressSummaryText = ui.text("", 14, ui.text, false);
        content.addView(addressSummaryText);
        relaySummaryText = ui.text("", 13, ui.muted, false);
        content.addView(relaySummaryText, views.spaced(8));
        deviceUuidText = ui.text("", 13, ui.muted, false);
        content.addView(deviceUuidText, views.spaced(8));
        pairingCodeText = ui.text("", 13, ui.text, false);
        pairingCodeText.setTypeface(Typeface.MONOSPACE);
        pairingCodeText.setPadding(ui.dp(10), ui.dp(9), ui.dp(10), ui.dp(9));
        pairingCodeText.setBackground(ui.background(ui.page, 10, ui.line));
        content.addView(pairingCodeText, views.spaced(12));

        Button reveal = revealCodeButton = views.button(activity.getString(R.string.show_pairing_code), false);
        reveal.setOnClickListener(v -> {
            codeRevealed = !codeRevealed;
            updatePairingCodeDisplay();
        });
        Button rotate = rotateCodeButton = views.button(activity.getString(R.string.host_change_pairing), false);
        rotate.setOnClickListener(v -> {
            String previous = pairingCode;
            String next = rotateCodeAndPersist();
            if (next.isEmpty() || next.equals(previous)) {
                Toast.makeText(activity, activity.getString(R.string.host_set_pairing_failed), Toast.LENGTH_SHORT).show();
                return;
            }
            pairingCode = next;
            codeRevealed = false;
            updatePairingCodeDisplay();
            changed.run();
            Toast.makeText(activity, previous.isEmpty() ? activity.getString(R.string.host_pairing_set)
                    : activity.getString(R.string.host_pairing_changed), Toast.LENGTH_SHORT).show();
        });
        LinearLayout codeActions = new LinearLayout(activity);
        codeActions.addView(reveal, new LinearLayout.LayoutParams(0, -2, 1f));
        LinearLayout.LayoutParams rotateParams = new LinearLayout.LayoutParams(0, -2, 1f);
        rotateParams.setMarginStart(ui.dp(8));
        codeActions.addView(rotate, rotateParams);
        content.addView(codeActions, views.spaced(8));

        Button manualTrust = views.button(activity.getString(R.string.host_manage_manual), false);
        manualTrust.setOnClickListener(v -> showManualTrust());
        content.addView(manualTrust, views.spaced(8));

        Button copyInvite = copyInviteButton = views.button(activity.getString(R.string.copy_invitation), false);
        copyInvite.setOnClickListener(v -> copyFirstInvitationToClipboard());
        content.addView(copyInvite, views.spaced(8));
        Button showQr = qrButton = views.button(activity.getString(R.string.show_offline_qr), true);
        showQr.setOnClickListener(v -> showOfflineQr());
        content.addView(showQr, views.spaced(8));
        codeRevealed = false;

        HostSharingViews.Details page = views.details(R.string.connection_details, content);
        details = page;
        page.dialog.setOnDismissListener(dialog -> {
            if (details == page) close();
        });
        render(HostCaptureService.currentSnapshot());
    }

    private void updateManualCode() {
        if (HostCaptureService.isSharingActive() || !pairingCode.isEmpty() || account.signedIn()) return;
        if (!account.willRestore() || "loggedOut".equals(account.state().optString("phase"))) {
            pairingCode = HostCaptureService.loadOrGeneratePersistedPairingCode(store);
        }
    }

    private void showManualTrust() {
        codeRevealed = false;
        updatePairingCodeDisplay();
        AccountHostTrustStore credentials = new AccountHostTrustStore(activity);
        LinearLayout content = views.dialogContent();
        List<AccountHostTrustStore.ManualViewer> viewers = credentials.manualViewers();
        if (viewers.isEmpty()) content.addView(ui.text(activity.getString(R.string.host_manual_empty), 14, ui.muted, false));
        for (AccountHostTrustStore.ManualViewer viewer : viewers) {
            String label = viewer.name() + " · " + viewer.id().split("-", 2)[0];
            Button revoke = views.button(activity.getString(R.string.host_trust_revoke_device, label), false);
            revoke.setOnClickListener(view -> {
                revokeDialog = ui.alert().setTitle(activity.getString(R.string.host_manual_revoke_title))
                        .setMessage(activity.getString(R.string.host_manual_revoke_detail, label))
                        .setPositiveButton(activity.getString(R.string.host_manual_revoke), (dialog, which) -> {
                            if (dialog != revokeDialog || !revokeDialog.isShowing()
                                    || details == null || !details.dialog.isShowing()) return;
                            if (!HostCaptureService.revokePairing(credentials, viewer.id())) {
                                Toast.makeText(activity, activity.getString(R.string.host_manual_revoke_failed), Toast.LENGTH_SHORT).show();
                            }
                            showManualTrust();
                        })
                        .setNegativeButton(activity.getString(R.string.cancel), null).show();
            });
            content.addView(revoke, views.spaced(8));
        }
        details.page(R.string.host_manual_title, content);
    }

    private String rotateCodeAndPersist() {
        if (HostCaptureService.isSharingActive()) {
            return HostCaptureService.rotatePairingCodeLive(activity);
        }
        byte[] rnd = new byte[32];
        new java.security.SecureRandom().nextBytes(rnd);
        StringBuilder hex = new StringBuilder(64);
        for (byte b : rnd) {
            hex.append(String.format("%02x", b));
        }
        String normalized = NativeBridge.normalizePairingCode(hex.toString());
        try {
            store.secrets.savePairingCode("__android_local_host__", normalized);
        } catch (Exception ignored) {
        }
        return normalized;
    }

    private void updatePairingCodeDisplay() {
        if (pairingCodeText == null) {
            return;
        }
        if (pairingCode == null || pairingCode.isEmpty()) {
            pairingCodeText.setText(activity.getString(R.string.host_pairing_pending));
        } else {
            pairingCodeText.setText(activity.getString(R.string.host_pairing_value, codeRevealed ? pairingCode : "••••••••"));
        }
        boolean configured = pairingCode != null && !pairingCode.isEmpty();
        revealCodeButton.setText(codeRevealed ? R.string.hide_pairing_code : R.string.show_pairing_code);
        revealCodeButton.setEnabled(configured);
        copyInviteButton.setEnabled(configured);
        qrButton.setEnabled(configured);
        rotateCodeButton.setText(configured ? activity.getString(R.string.host_change_pairing) : activity.getString(R.string.host_set_pairing));
    }

    private List<String> collectShareableAddresses() {
        List<String> list = new ArrayList<>();
        HostCaptureService.HostSnapshot snap = HostCaptureService.currentSnapshot();
        for (String ip : snap.lanAddresses) {
            if (!list.contains(ip)) {
                list.add(ip);
            }
        }
        if (list.isEmpty()) {
            for (String ip : queryLocalLanIpv4s()) {
                if (!list.contains(ip)) {
                    list.add(ip);
                }
            }
        }
        return list;
    }

    private static List<String> queryLocalLanIpv4s() {
        List<String> out = new ArrayList<>();
        try {
            for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!nif.isUp() || nif.isLoopback()) {
                    continue;
                }
                for (InetAddress addr : Collections.list(nif.getInetAddresses())) {
                    if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                        String host = addr.getHostAddress();
                        if (host != null && !host.startsWith("169.254.") && !out.contains(host)) {
                            out.add(host);
                        }
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return out;
    }

    private void copyFirstInvitationToClipboard() {
        List<String> addrs = collectShareableAddresses();
        int port = HostCaptureService.currentSnapshot().sharing
                ? HostCaptureService.currentSnapshot().localPort
                : 5908;
        ClipboardManager cm = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null) {
            return;
        }
        if (!addrs.isEmpty()) {
            String inv = NativeBridge.formatInvitation(addrs.get(0), port, pairingCode);
            if (inv != null && !inv.isEmpty()) {
                cm.setPrimaryClip(ClipData.newPlainText("QuietDesk Invitation", inv));
                Toast.makeText(activity, activity.getString(R.string.host_invite_copied), Toast.LENGTH_SHORT).show();
                return;
            }
        }
        cm.setPrimaryClip(ClipData.newPlainText("QuietDesk Pairing Code", pairingCode));
        Toast.makeText(activity, activity.getString(R.string.host_pairing_copied), Toast.LENGTH_SHORT).show();
    }

    private void showOfflineQr() {
        List<String> addrs = collectShareableAddresses();
        if (addrs.isEmpty()) {
            Toast.makeText(activity, activity.getString(R.string.host_qr_unavailable), Toast.LENGTH_LONG)
                    .show();
            return;
        }
        int port = HostCaptureService.currentSnapshot().sharing
                ? HostCaptureService.currentSnapshot().localPort
                : 5908;

        LinearLayout box = new LinearLayout(activity);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER_HORIZONTAL);
        int pad = ui.dp(18);
        box.setPadding(pad, pad, pad, pad);

        Spinner addrSpinner = ui.spinner(addrs);
        box.addView(addrSpinner);

        ImageView qrImage = new ImageView(activity);
        int qrPx = ui.dp(240);
        LinearLayout.LayoutParams imgLp = new LinearLayout.LayoutParams(qrPx, qrPx);
        imgLp.topMargin = ui.dp(12);
        imgLp.bottomMargin = ui.dp(10);
        box.addView(qrImage, imgLp);

        TextView caption = new TextView(activity);
        caption.setText(activity.getString(R.string.host_qr_caption));
        caption.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        caption.setTextColor(ui.muted);
        caption.setGravity(Gravity.CENTER);
        box.addView(caption);

        Runnable renderSelected = () -> {
            int idx = addrSpinner.getSelectedItemPosition();
            if (idx < 0 || idx >= addrs.size()) {
                idx = 0;
            }
            String invitation = NativeBridge.formatInvitation(addrs.get(idx), port, pairingCode);
            Bitmap bmp = local.quietdesk.mobile.qr.OfflineQr.render(invitation, qrPx);
            if (bmp != null) {
                qrImage.setImageBitmap(bmp);
            }
        };

        addrSpinner.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            @Override
            public void onItemSelected(AdapterView<?> parent, View view, int position, long id) {
                renderSelected.run();
            }

            @Override
            public void onNothingSelected(AdapterView<?> parent) {}
        });
        renderSelected.run();

        codeRevealed = false;
        updatePairingCodeDisplay();
        details.page(R.string.host_qr_title, box);
    }
}
