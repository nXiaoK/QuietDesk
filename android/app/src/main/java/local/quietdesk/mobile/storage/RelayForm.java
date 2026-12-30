package local.quietdesk.mobile.storage;

import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.TextView;
import local.quietdesk.mobile.MobileUi;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.RelayNodeStore.RelayNode;
import org.json.JSONObject;

/** The scan review and manual editor share the exact same validation and save path. */
final class RelayForm {
    private final RelaySettingsActivity host;
    private final MobileUi ui;
    private final LinearLayout body;
    private final RelayNode original;
    private final RelayCode scanned;
    private final EditText label, address;
    private EditText key;
    private final String initialAddress, initialName, initialMode;
    private String mode;
    private final TextView pin, warning, error;
    private Button probe, trust, unpin, save;
    private String fingerprint = "", der = "", offeredPin = "", offeredDer = "";
    private boolean closed;
    private int attempt;

    RelayForm(RelaySettingsActivity host, RelayNode original, RelayCode code) {
        this.host = host;
        this.ui = host.ui;
        this.original = original;
        this.scanned = code;
        initialAddress = code != null ? code.endpoint : original == null ? "" : original.endpoint;
        initialName = code != null ? code.name : original == null ? "" : original.name;
        mode = initialMode = code != null ? code.assist : original == null ? "automatic" : original.peerAssist;
        body = host.card();
        if (code != null) host.hint(body, R.string.relay_review_hint);
        label = field(R.string.relay_name, "", initialName, InputType.TYPE_CLASS_TEXT);
        address = field(R.string.relay_endpoint, "tls://relay.example.org:443", initialAddress,
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        if (code == null) {
            key = field(R.string.relay_key, t(original == null ? R.string.relay_key_hint : R.string.relay_key_keep), "",
                    InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
            key.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
            key.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING | EditorInfo.IME_ACTION_DONE);
        } else {
            address.setKeyListener(null);
            address.setFocusable(false);
        }
        warning = ui.text("", 14, ui.danger, false);
        host.add(body, warning, 10);
        host.add(body, ui.text(t(R.string.relay_assist), 15, ui.text, true), 16);
        RadioGroup assist = new RadioGroup(host);
        String[] modes = {"automatic", "on", "off"};
        int[] names = {R.string.relay_auto, R.string.relay_on, R.string.relay_off};
        for (int i = 0; i < modes.length; i++) {
            RadioButton item = new RadioButton(host);
            item.setId(View.generateViewId());
            item.setText(t(names[i]));
            item.setTextColor(ui.text);
            item.setMinHeight(ui.dp(44));
            String value = modes[i];
            assist.addView(item);
            if (mode.equals(value)) assist.check(item.getId());
            item.setOnClickListener(v -> mode = value);
        }
        body.addView(assist);
        pin = ui.text("", 14, ui.text, true);
        host.add(body, pin, 12);
        if (code == null) {
            probe = host.action(body, R.string.relay_probe, false, this::probe);
            trust = host.action(body, R.string.relay_trust, false, () -> {
                fingerprint = offeredPin;
                der = offeredDer;
                offeredPin = offeredDer = "";
                showPin();
            });
            unpin = host.action(body, R.string.relay_unpin, false, () -> {
                fingerprint = der = offeredPin = offeredDer = "";
                showPin();
            });
        }
        error = ui.text("", 14, ui.danger, false);
        error.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        error.setVisibility(View.GONE);
        host.add(body, error, 10);
        boolean verify = code != null && !code.fingerprint.isEmpty();
        save = host.action(body, verify ? R.string.relay_verify_save : R.string.relay_save, true,
                verify ? this::probe : this::save);
        host.action(body, android.R.string.cancel, false, host::onBackPressed);
        address.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence text, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence text, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable text) {
                // Never carry a key or pin to a different destination.
                if (key != null) key.setText("");
                resetTrust();
            }
        });
        resetTrust();
    }

    private String t(int id) { return host.getString(id); }

    private EditText field(int id, String hint, String initial, int inputType) {
        EditText editor = ui.input(hint, initial, inputType | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        editor.setId(View.generateViewId());
        editor.setSaveEnabled(false);
        TextView label = ui.text(t(id), 14, ui.text, true);
        label.setLabelFor(editor.getId());
        host.add(body, label, 14);
        host.add(body, editor, 6);
        return editor;
    }

    private String endpoint() {
        String raw = address.getText().toString().trim();
        if (raw.isEmpty() || raw.length() > 272) return null;
        return RelayNodeStore.relayURI(raw);
    }

    private boolean sameAddress() {
        String current = endpoint();
        return original != null && current != null && current.equals(RelayNodeStore.relayURI(original.endpoint));
    }

    private void resetTrust() {
        ++attempt;
        offeredPin = offeredDer = "";
        fingerprint = scanned != null ? scanned.fingerprint : sameAddress() ? original.fingerprint : "";
        der = scanned == null && sameAddress() ? original.pinnedCertBase64 : "";
        warning.setVisibility(original == null || (scanned == null && sameAddress()) ? View.GONE : View.VISIBLE);
        warning.setText(scanned == null ? R.string.relay_new_host : R.string.relay_replacing);
        if (key != null) key.setHint(sameAddress() ? R.string.relay_key_keep : R.string.relay_key_hint);
        error.setVisibility(View.GONE);
        showPin();
    }

    private void showPin() {
        String display = offeredPin.isEmpty() ? fingerprint : offeredPin;
        pin.setText(display.isEmpty() ? t(R.string.relay_system) :
                t(R.string.relay_pin) + "\n" + display + "\n" + t(R.string.relay_trust_hint));
        if (probe != null) {
            probe.setEnabled(true);
            trust.setVisibility(offeredPin.isEmpty() ? View.GONE : View.VISIBLE);
            unpin.setVisibility(der.isEmpty() && offeredPin.isEmpty() ? View.GONE : View.VISIBLE);
        }
        save.setEnabled(offeredPin.isEmpty());
    }

    private void fail(int message) {
        error.setTextColor(ui.danger);
        error.setText(message);
        error.setVisibility(View.VISIBLE);
        error.requestFocus();
    }

    private void probe() {
        String target = endpoint();
        if (target == null) { address.setError(t(R.string.relay_bad_address)); return; }
        final int generation = ++attempt;
        save.setEnabled(false);
        if (probe != null) {
            probe.setEnabled(false);
            trust.setVisibility(View.GONE);
            unpin.setVisibility(View.GONE);
        }
        error.setTextColor(ui.muted);
        error.setText(R.string.relay_verifying);
        error.setVisibility(View.VISIBLE);
        new Thread(() -> {
            JSONObject result;
            try { result = new JSONObject(NativeBridge.relayProbeCertificate(target)); }
            catch (Exception failure) { result = new JSONObject(); }
            JSONObject reply = result;
            host.runOnUiThread(() -> {
                if (closed || generation != attempt || !target.equals(endpoint()) || host.isFinishing() || host.isDestroyed()) return;
                String value = reply.optString("fingerprint"), certificate = reply.optString("derBase64");
                if (!reply.optBoolean("ok") || !RelayCode.normalizedPin(value).matches("[a-f0-9]{64}") ||
                        certificate.isEmpty() || !target.equals(RelayNodeStore.relayURI(reply.optString("endpoint")))) {
                    showPin();
                    fail(R.string.relay_probe_failed);
                    return;
                }
                error.setVisibility(View.GONE);
                if (scanned != null) {
                    if (!scanned.fingerprint.equals(RelayCode.normalizedPin(value))) {
                        showPin();
                        fail(R.string.relay_mismatch);
                        return;
                    }
                    fingerprint = value;
                    der = certificate;
                    save();
                } else {
                    offeredPin = value;
                    offeredDer = certificate;
                    showPin();
                }
            });
        }, "quietdesk-cert-probe").start();
    }

    private void save() {
        if (closed) return;
        showPin();
        String destination = endpoint(), name = label.getText().toString().trim();
        if (destination == null) { address.setError(t(R.string.relay_bad_address)); return; }
        if (!RelayCode.validName(name)) { label.setError(t(R.string.relay_bad_name)); return; }
        RelayNode existing = host.store.find(destination);
        if (existing != null && !existing.accountRelayID.isEmpty()) { fail(R.string.relay_account_hint); return; }
        if (existing != (sameAddress() ? original : null)) { fail(R.string.relay_replaced); return; }
        if (!offeredPin.isEmpty() || fingerprint.isEmpty() != der.isEmpty() ||
                (scanned != null && !scanned.fingerprint.equals(RelayCode.normalizedPin(fingerprint)))) {
            fail(R.string.relay_mismatch);
            return;
        }
        String access = scanned != null ? scanned.key : key.getText().toString();
        if (access.trim().isEmpty() && sameAddress()) access = host.store.loadAccessKey(original.endpoint);
        String normalized = NativeBridge.normalizePairingCode(access == null ? "" : access);
        if (normalized == null || normalized.isEmpty()) {
            if (key != null) { key.requestFocus(); key.setError(t(R.string.relay_bad_key)); }
            else fail(R.string.relay_bad_key);
            return;
        }
        try {
            host.store.upsert(destination, name, normalized, der, fingerprint, mode);
            host.home();
            host.message(R.string.relay_saved);
        } catch (Exception failure) { fail(R.string.relay_storage_error); }
    }

    boolean changed() {
        return scanned == null && (!initialAddress.contentEquals(address.getText()) || !initialName.contentEquals(label.getText())
                || !mode.equals(initialMode) || key.length() > 0 || !offeredPin.isEmpty() ||
                !fingerprint.equals(original == null ? "" : original.fingerprint));
    }

    void close() {
        closed = true;
        ++attempt;
        if (key != null) key.setText("");
    }
}
