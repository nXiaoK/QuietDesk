package local.quietdesk.mobile.host;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.Toast;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.AccountManager;
import org.json.JSONObject;

/** Only one incoming request is shown, in account, pairing, then mapping order. */
final class HostApprovals {
    private final HostSharingViews views;
    private final Activity activity;
    private final MobileUi ui;
    private final AccountManager account;
    private String approvalId;
    private AlertDialog accountApprovalDialog;
    private AlertDialog pairingApprovalDialog;
    private String pairingApprovalId;
    private AlertDialog mappingApprovalDialog;
    private String mappingApprovalId;
    private HostIDListsDialog idListsDialog;

    HostApprovals(HostSharingViews views, AccountManager account) {
        this.views = views;
        activity = views.activity;
        ui = views.ui;
        this.account = account;
    }

    static boolean pending(HostCaptureService.HostSnapshot snap) {
        return !snap.accountApprovals.isEmpty() || snap.pairingApproval != null
                || (snap.sharing && !snap.mappingApprovals.isEmpty());
    }

    void render(HostCaptureService.HostSnapshot snap) {
        showMappingApproval(snap);
        showPairingApproval(snap);
        showPendingApproval(snap);
    }

    void accountChanged() {
        if (idListsDialog != null && !idListsDialog.currentMember()) dismissApprovalDialog();
    }

    void close() {
        dismissApprovalDialog();
        dismissPairingApproval();
        dismissMappingApproval();
    }

    private void showPairingApproval(HostCaptureService.HostSnapshot snap) {
        HostCaptureService.PairingApproval next = snap.pairingApproval;
        if (next == null || !snap.accountApprovals.isEmpty()) {
            dismissPairingApproval();
            return;
        }
        if (next.id().equals(pairingApprovalId)) return;
        dismissPairingApproval();
        pairingApprovalId = next.id();
        pairingApprovalDialog = ui.alert().setTitle(activity.getString(R.string.confirm_pairing))
                .setMessage(activity.getString(R.string.pairing_request, next.name(), next.code()))
                .setPositiveButton(activity.getString(R.string.approve_trust), (dialog, which) -> decidePairing(dialog, next.id(), true))
                .setNegativeButton(activity.getString(R.string.deny), (dialog, which) -> decidePairing(dialog, next.id(), false))
                .setOnCancelListener(dialog -> decidePairing(dialog, next.id(), false))
                .show();
    }

    private void decidePairing(DialogInterface source, String id, boolean allow) {
        if (source != pairingApprovalDialog || !id.equals(pairingApprovalId)) return;
        if (allow && !pairingApprovalDialog.isShowing()) return;
        pairingApprovalDialog = null;
        if (!HostCaptureService.decidePairing(id, allow)) {
            Toast.makeText(activity, activity.getString(R.string.request_ended), Toast.LENGTH_SHORT).show();
        }
    }

    private void dismissPairingApproval() {
        if (pairingApprovalDialog != null) pairingApprovalDialog.dismiss();
        pairingApprovalDialog = null;
        pairingApprovalId = null;
    }

    private void showPendingApproval(HostCaptureService.HostSnapshot snap) {
        HostCaptureService.AccountApproval next = snap.accountApprovals.isEmpty()
                ? null : snap.accountApprovals.get(0);
        if (next == null) {
            dismissApprovalDialog();
            return;
        }
        if (next.id().equals(approvalId)) return;
        dismissApprovalDialog();
        approvalId = next.id();
        String deviceId = HostIdentityPanel.groupedID(next.deviceId());
        boolean code = "code".equals(next.mode());
        AlertDialog.Builder builder = ui.alert()
                .setTitle(code ? activity.getString(R.string.verify_id) : activity.getString(R.string.same_account_request))
                .setMessage(code ? activity.getString(R.string.code_request, next.deviceName(), next.accountName(), deviceId)
                        : activity.getString(R.string.account_request, next.deviceName(), deviceId))
                .setPositiveButton(next.canTrust() ? activity.getString(R.string.allow_once) : (code ? activity.getString(R.string.approve) : activity.getString(R.string.allow)),
                        (dialog, which) -> decideAccountViewer(dialog, next.id(), true, false))
                .setNegativeButton(activity.getString(R.string.deny), (dialog, which) -> decideAccountViewer(dialog, next.id(), false, false))
                .setOnCancelListener(dialog -> decideAccountViewer(dialog, next.id(), false, false));
        Button trust = null;
        if (next.canTrust()) {
            LinearLayout choice = new LinearLayout(activity);
            choice.setOrientation(LinearLayout.VERTICAL);
            int padding = ui.dp(20);
            choice.setPadding(padding, 0, padding, 0);
            trust = views.button(activity.getString(R.string.trust_device), false);
            choice.addView(trust, views.spaced(8));
            choice.addView(ui.text(activity.getString(R.string.trust_help), 13, ui.muted, false),
                    views.spaced(4));
            builder.setView(choice);
        }
        JSONObject idConnect = account.state().optJSONObject("idConnect");
        boolean canHandleVisitor = code && next.visitor() != null && idConnect != null && idConnect.has("listMode");
        if (canHandleVisitor) builder.setNeutralButton(activity.getString(R.string.more_actions), null);
        AlertDialog dialog = builder.create();
        accountApprovalDialog = dialog;
        if (trust != null) trust.setOnClickListener(view -> decideAccountViewer(dialog, next.id(), true, true));
        dialog.setOnShowListener(ignored -> {
            if (!canHandleVisitor) return;
            dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(view -> {
                if (accountApprovalDialog != dialog || !dialog.isShowing() || !next.id().equals(approvalId)) return;
                HostIDListsDialog visit = new HostIDListsDialog(activity, ui, account);
                if (!visit.currentMember() || !HostIDListsDialog.validSession(next.visitor().session())) return;
                idListsDialog = visit;
                dialog.hide();
                visit.openVisit(next.visitor().session(), next.deviceName(), () -> {
                    if (idListsDialog == visit) decideAccountViewer(dialog, next.id(), false, false);
                }, () -> {
                    if (idListsDialog != visit) return;
                    idListsDialog = null;
                    if (accountApprovalDialog == dialog && next.id().equals(approvalId)) dialog.show();
                });
            });
        });
        dialog.show();
    }

    private void decideAccountViewer(DialogInterface source, String id, boolean allow, boolean trust) {
        if (source != accountApprovalDialog || !id.equals(approvalId)) return;
        if (allow && !accountApprovalDialog.isShowing()) return;
        dismissApprovalDialog();
        if (!HostCaptureService.decideAccountViewer(id, allow, trust)) {
            Toast.makeText(activity, activity.getString(R.string.request_ended), Toast.LENGTH_SHORT).show();
        }
    }

    private void dismissApprovalDialog() {
        if (idListsDialog != null) {
            idListsDialog.close();
            idListsDialog = null;
        }
        if (accountApprovalDialog != null) accountApprovalDialog.dismiss();
        accountApprovalDialog = null;
        approvalId = null;
    }

    private void showMappingApproval(HostCaptureService.HostSnapshot snap) {
        HostCaptureService.MappingApproval next = snap.mappingApprovals.isEmpty() ? null : snap.mappingApprovals.get(0);
        if (!snap.sharing || next == null || (!snap.accountApprovals.isEmpty() || snap.pairingApproval != null)) {
            dismissMappingApproval();
            return;
        }
        if (next.id().equals(mappingApprovalId)) return;
        dismissMappingApproval();
        mappingApprovalId = next.id();
        mappingApprovalDialog = ui.alert().setTitle(activity.getString(R.string.allow_mapping))
                .setMessage(activity.getString(R.string.mapping_request, next.address()))
                .setPositiveButton(activity.getString(R.string.allow), (dialog, which) -> decideMapping(dialog, next.id(), true))
                .setNegativeButton(activity.getString(R.string.deny), (dialog, which) -> decideMapping(dialog, next.id(), false))
                .setOnCancelListener(dialog -> decideMapping(dialog, next.id(), false)).show();
    }

    private void decideMapping(DialogInterface source, String id, boolean allow) {
        if (source != mappingApprovalDialog || !id.equals(mappingApprovalId)) return;
        if (allow && !mappingApprovalDialog.isShowing()) return;
        dismissMappingApproval();
        if (!HostCaptureService.decideMapping(id, allow)) {
            Toast.makeText(activity, activity.getString(R.string.request_ended), Toast.LENGTH_SHORT).show();
        }
    }

    private void dismissMappingApproval() {
        if (mappingApprovalDialog != null) mappingApprovalDialog.dismiss();
        mappingApprovalDialog = null;
        mappingApprovalId = null;
    }
}
