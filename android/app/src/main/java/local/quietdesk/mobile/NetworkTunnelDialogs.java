package local.quietdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.text.InputType;
import android.view.ContextThemeWrapper;
import android.view.View;
import android.view.ViewGroup;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import local.quietdesk.mobile.account.AccountManager;
import local.quietdesk.mobile.core.NativeBridge;
import local.quietdesk.mobile.storage.DeviceRecord;
import local.quietdesk.mobile.storage.DeviceRecordStore;
import local.quietdesk.mobile.storage.RelayNodeStore;
import local.quietdesk.mobile.storage.PortMappingPreferences;
import local.quietdesk.mobile.storage.PortMappingInput;
import org.json.JSONArray;
import org.json.JSONObject;

public final class NetworkTunnelDialogs {
    private static final String KEY_PORT_RULES = PortMappingPreferences.RULES;

    private NetworkTunnelDialogs() {}

    // MARK: - TCP Port Mapping Dialog

    public static void showPortMappingDialog(Activity activity, DeviceRecordStore deviceStore) {
        SharedPreferences prefs = PortMappingPreferences.open(activity);
        RelayNodeStore relayStore = deviceStore.relays;

        MobileUi ui = new MobileUi(activity);
        ScrollView scroll = new ScrollView(activity);
        LinearLayout root = ui.vertical();
        int pad = ui.dp(16);
        root.setPadding(pad, ui.dp(8), pad, pad);

        root.addView(ui.text(activity.getString(R.string.mapping_description), 13, ui.muted, false));
        LinearLayout listContainer = ui.vertical();
        addSpaced(ui, root, listContainer, 12);

        scroll.addView(root);
        AlertDialog dialog = ui.alert()
                .setTitle(activity.getString(R.string.mapping_title))
                .setView(scroll)
                .setNeutralButton(activity.getString(R.string.mapping_add), null)
                .setNegativeButton(activity.getString(R.string.mapping_refresh), null)
                .setPositiveButton(activity.getString(R.string.mapping_close), null)
                .create();

        Runnable renderRules = new Runnable() {
            @Override
            public void run() {
                listContainer.removeAllViews();
                JSONArray rules = loadRules(prefs);
                if (rules == null) {
                    listContainer.addView(ui.text(activity.getString(R.string.mapping_invalid_records), 14, ui.danger, false));
                    return;
                }
                JSONObject liveMap = fetchLiveMappings();
                List<DeviceRecord> records = mappingDevices(activity, deviceStore);

                if (rules.length() == 0) {
                    LinearLayout empty = surfaceCard(ui);
                    empty.addView(ui.text(activity.getString(R.string.mapping_empty), 15, ui.text, true));
                    addSpaced(ui, empty, ui.text(activity.getString(R.string.mapping_hint), 13, ui.muted, false), 5);
                    listContainer.addView(empty);
                    return;
                }

                for (int i = 0; i < rules.length(); i++) {
                    JSONObject r = rules.optJSONObject(i);
                    if (r == null) continue;
                    final String ruleId = r.optString("id");
                    final String recordId = r.optString("recordId");
                    final String tHost = r.optString("targetHost", "127.0.0.1");
                    final int tPort = r.optInt("targetPort", 3000);
                    final int lPort = r.optInt("localPort", 0);

                    DeviceRecord matchedRec = null;
                    for (DeviceRecord rec : records) {
                        if (rec.id.equals(recordId)) {
                            matchedRec = rec;
                            break;
                        }
                    }
                    final DeviceRecord targetRecord = matchedRec;
                    String devName = targetRecord != null ? targetRecord.displayTitle() : activity.getString(R.string.mapping_unknown);

                    JSONObject live = liveMap.optJSONObject(ruleId);
                    String state = live != null ? live.optString("state", "stopped") : "stopped";
                    int boundPort = live != null ? live.optInt("boundPort", 0) : 0;
                    int conns = live != null ? live.optInt("connections", 0) : 0;
                    String reason = live != null ? live.optString("reason", "") : "";

                    LinearLayout card = surfaceCard(ui);
                    card.addView(ui.text(devName + " → " + tHost + ":" + tPort, 15, ui.text, true));

                    TextView statusView = ui.text("", 13, ui.muted, false);
                    if ("listening".equals(state)) {
                        statusView.setText(activity.getString(R.string.mapping_listening, boundPort, conns));
                        statusView.setTextColor(ui.success);
                    } else if ("authorizing".equals(state)) {
                        statusView.setText(activity.getString(R.string.mapping_waiting));
                        statusView.setTextColor(ui.dark ? 0xFFF9C977 : 0xFF835414);
                    } else if ("failed".equals(state) || "targetFailed".equals(state)) {
                        statusView.setText(activity.getString(R.string.mapping_failed, reason));
                        statusView.setTextColor(ui.danger);
                    } else {
                        statusView.setText(lPort == 0 ? activity.getString(R.string.mapping_off_auto) : activity.getString(R.string.mapping_off_set, lPort));
                        statusView.setTextColor(ui.muted);
                    }
                    addSpaced(ui, card, statusView, 5);

                    LinearLayout rowBtns = ui.horizontal();
                    boolean active = "listening".equals(state) || "authorizing".equals(state) || "targetFailed".equals(state);
                    Button toggleBtn = ui.button(active ? activity.getString(R.string.mapping_stop) : activity.getString(R.string.mapping_start), !active);
                    final Runnable selfRun = this;
                    toggleBtn.setOnClickListener(v -> {
                        if (active) {
                            try {
                                JSONObject stopCmd = new JSONObject();
                                stopCmd.put("op", "stop");
                                stopCmd.put("id", ruleId);
                                NativeBridge.portMappingCommand(stopCmd.toString());
                            } catch (Exception ignored) {
                            }
                            selfRun.run();
                        } else {
                            startPortMappingRule(activity, deviceStore, relayStore, ruleId, targetRecord, tHost, tPort, lPort, selfRun);
                        }
                    });
                    addWeightedButton(ui, rowBtns, toggleBtn);

                    if (boundPort > 0) {
                        final int copyPort = boundPort;
                        Button copyBtn = ui.button(activity.getString(R.string.mapping_copy), false);
                        copyBtn.setOnClickListener(v -> {
                            ClipboardManager cm = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
                            if (cm != null) {
                                cm.setPrimaryClip(ClipData.newPlainText("port-mapping", "127.0.0.1:" + copyPort));
                                Toast.makeText(activity, activity.getString(R.string.mapping_copied, copyPort), Toast.LENGTH_SHORT).show();
                            }
                        });
                        addWeightedButton(ui, rowBtns, copyBtn);
                    }

                    Button delBtn = ui.button(activity.getString(R.string.mapping_delete), false);
                    delBtn.setTextColor(ui.danger);
                    delBtn.setOnClickListener(v -> {
                        try {
                            JSONObject stopCmd = new JSONObject();
                            stopCmd.put("op", "stop");
                            stopCmd.put("id", ruleId);
                            NativeBridge.portMappingCommand(stopCmd.toString());
                        } catch (Exception ignored) {
                        }
                        deleteRule(prefs, ruleId);
                        selfRun.run();
                    });
                    addWeightedButton(ui, rowBtns, delBtn);

                    addSpaced(ui, card, rowBtns, 12);
                    addSpaced(ui, listContainer, card, listContainer.getChildCount() == 0 ? 0 : 8);
                }
            }
        };

        dialog.setOnShowListener(d -> {
            Button addBtn = dialog.getButton(AlertDialog.BUTTON_NEUTRAL);
            if (addBtn != null) {
                addBtn.setOnClickListener(v -> showAddMappingEditor(activity, prefs, deviceStore, relayStore, renderRules));
            }
            Button refBtn = dialog.getButton(AlertDialog.BUTTON_NEGATIVE);
            if (refBtn != null) {
                refBtn.setOnClickListener(v -> renderRules.run());
            }
            renderRules.run();
        });
        dialog.show();
    }

    private static List<DeviceRecord> mappingDevices(Activity activity, DeviceRecordStore store) {
        List<DeviceRecord> result = new ArrayList<>();
        for (DeviceRecord record : store.list()) {
            if (!record.address.startsWith("qd:")) result.add(record);
        }
        JSONObject state = AccountManager.get(activity).state();
        JSONObject account = state.optJSONObject("account");
        JSONArray devices = state.optJSONArray("devices");
        if (!"loggedIn".equals(state.optString("phase")) || account == null || devices == null) return result;
        String owner = account.optString("id");
        if (owner.isEmpty()) return result;
        for (int i = 0; i < devices.length(); i++) {
            JSONObject device = devices.optJSONObject(i);
            if (device == null || device.optBoolean("self") || "viewerOnly".equals(device.optString("status"))) continue;
            String uuid = device.optString("uuid");
            int nid = device.optInt("nid");
            if (uuid.isEmpty() || nid < 100000000 || nid > 999999999) continue;
            result.add(new DeviceRecord("account:" + owner + ":" + uuid, device.optString("name"),
                    "qd:" + nid, 5908, uuid, false, 1920, 60, 12, "", "direct", "", "", 0));
        }
        return result;
    }

    private static void showAddMappingEditor(
            Activity activity,
            SharedPreferences prefs,
            DeviceRecordStore deviceStore,
            RelayNodeStore relayStore,
            Runnable onSaved) {
        List<DeviceRecord> records = mappingDevices(activity, deviceStore);
        if (records.isEmpty()) {
            Toast.makeText(activity, activity.getString(R.string.mapping_no_devices), Toast.LENGTH_SHORT).show();
            return;
        }
        MobileUi ui = new MobileUi(activity);
        LinearLayout form = ui.vertical();
        int pad = ui.dp(16);
        form.setPadding(pad, ui.dp(8), pad, pad);

        List<String> labels = new ArrayList<>();
        for (DeviceRecord r : records) {
            labels.add(r.displayTitle());
        }
        int theme = ui.dark ? android.R.style.Theme_DeviceDefault : android.R.style.Theme_DeviceDefault_Light;
        Spinner spinner = new Spinner(new ContextThemeWrapper(activity, theme));
        spinner.setAdapter(new ArrayAdapter<>(spinner.getContext(), android.R.layout.simple_spinner_dropdown_item, labels));
        spinner.setMinimumHeight(ui.dp(48));
        form.addView(ui.text(activity.getString(R.string.mapping_device), 13, ui.muted, true));
        addSpaced(ui, form, spinner, 5);

        EditText targetHostInput = ui.input("127.0.0.1", "127.0.0.1",
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        TextView invalidHost = addLabeledInput(ui, form, activity.getString(R.string.mapping_host), targetHostInput);
        EditText targetPortInput = ui.input("1–65535", "3000", InputType.TYPE_CLASS_NUMBER);
        TextView invalidTarget = addLabeledInput(ui, form, activity.getString(R.string.mapping_target_port), targetPortInput);
        EditText localPortInput = ui.input(activity.getString(R.string.mapping_auto), "0", InputType.TYPE_CLASS_NUMBER);
        TextView invalidLocal = addLabeledInput(ui, form, activity.getString(R.string.mapping_local_port), localPortInput);

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(form);
        AlertDialog editor = ui.alert()
                .setTitle(activity.getString(R.string.mapping_new))
                .setView(scroll)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(activity.getString(R.string.mapping_create), null)
                .create();
        editor.setOnShowListener(dialog -> editor.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            int idx = spinner.getSelectedItemPosition();
            if (idx < 0 || idx >= records.size()) return;
            DeviceRecord rec = records.get(idx);
            String tHost = targetHostInput.getText().toString().trim();
            int tPort = PortMappingInput.port(targetPortInput.getText().toString(), false);
            int lPort = PortMappingInput.port(localPortInput.getText().toString(), true);
            invalidHost.setVisibility(View.GONE);
            invalidTarget.setVisibility(View.GONE);
            invalidLocal.setVisibility(View.GONE);
            if (!PortMappingInput.validTarget(tHost)) {
                invalidHost.setText(activity.getString(R.string.mapping_bad_ip));
                invalidHost.setVisibility(View.VISIBLE);
                targetHostInput.requestFocus();
                return;
            }
            if (tPort < 0) {
                invalidTarget.setText(activity.getString(R.string.mapping_bad_target));
                invalidTarget.setVisibility(View.VISIBLE);
                targetPortInput.requestFocus();
                return;
            }
            if (lPort < 0) {
                invalidLocal.setText(activity.getString(R.string.mapping_bad_local));
                invalidLocal.setVisibility(View.VISIBLE);
                localPortInput.requestFocus();
                return;
            }
            DeviceRecord current = mappingDevices(activity, deviceStore).stream().filter(r -> r.id.equals(rec.id)
                    && r.address.equals(rec.address) && r.port == rec.port && java.util.Objects.equals(r.remoteDeviceId, rec.remoteDeviceId))
                    .findFirst().orElse(null);
            if (current == null) {
                Toast.makeText(activity, R.string.mapping_changed, Toast.LENGTH_LONG).show();
                return;
            }
            String ruleId = UUID.randomUUID().toString();
            try {
                JSONArray arr = loadRules(prefs);
                if (arr == null) throw new IllegalStateException();
                arr.put(new JSONObject().put("id", ruleId).put("recordId", current.id)
                        .put("targetHost", tHost).put("targetPort", tPort).put("localPort", lPort));
                prefs.edit().putString(KEY_PORT_RULES, arr.toString()).apply();
            } catch (Exception failed) {
                Toast.makeText(activity, R.string.mapping_invalid_records, Toast.LENGTH_LONG).show();
                return;
            }
            editor.dismiss();
            onSaved.run();
            startPortMappingRule(activity, deviceStore, relayStore, ruleId, current, tHost, tPort, lPort, onSaved);
        }));
        editor.show();
    }

    private static void startPortMappingRule(
            Activity activity,
            DeviceRecordStore deviceStore,
            RelayNodeStore relayStore,
            String ruleId,
            DeviceRecord rec,
            String targetHost,
            int targetPort,
            int localPort,
            Runnable refresh) {
        if (!PortMappingInput.validTarget(targetHost) || targetPort < 1 || targetPort > 65535 ||
                localPort < 0 || localPort > 65535) {
            int problem = !PortMappingInput.validTarget(targetHost) ? R.string.mapping_bad_ip :
                    targetPort < 1 || targetPort > 65535 ? R.string.mapping_bad_target : R.string.mapping_bad_local;
            Toast.makeText(activity, problem, Toast.LENGTH_LONG).show();
            return;
        }
        if (rec == null) {
            Toast.makeText(activity, activity.getString(R.string.mapping_missing_device), Toast.LENGTH_SHORT).show();
            return;
        }
        boolean accountDevice = rec.address.startsWith("qd:") && rec.id.startsWith("account:");
        String code = accountDevice ? "" : deviceStore.secrets.loadPairingCode(rec.id);
        if (!accountDevice && (code == null || code.isEmpty())) {
            Toast.makeText(activity, activity.getString(R.string.mapping_missing_key), Toast.LENGTH_SHORT).show();
            return;
        }
        new Thread(() -> {
            try {
                JSONObject cmd = new JSONObject();
                cmd.put("op", "start");
                cmd.put("id", ruleId);
                cmd.put("host", rec.address);
                cmd.put("port", rec.port);
                cmd.put("code", code);
                cmd.put("targetHost", targetHost);
                cmd.put("targetPort", targetPort);
                cmd.put("localPort", localPort);
                JSONObject own = accountDevice ? AccountManager.get(activity).state().optJSONObject("device") : null;
                cmd.put("deviceId", own == null ? deviceStore.viewerDeviceId() : own.optString("uuid"));
                cmd.put("relayStrategy", rec.relayStrategy);
                if (!"direct".equals(rec.relayStrategy) && !rec.relayEndpoint.isEmpty()) {
                    cmd.put("relayEndpoint", rec.relayEndpoint);
                    cmd.put("relayDeviceId", rec.relayDeviceId);
                    RelayNodeStore.Resolved relay = relayStore.resolve(rec.relayEndpoint, rec.accountRelayID);
                    if (relay == null && rec.accountRelayID.isEmpty() && "automatic".equals(rec.relayStrategy)) {
                        cmd.put("relayStrategy", "direct");
                        cmd.remove("relayEndpoint");
                        cmd.remove("relayDeviceId");
                    } else if (relay == null) {
                        throw new IllegalArgumentException(activity.getString(R.string.mapping_missing_relay));
                    }
                    if (relay != null) relay.addViewerCredentials(cmd);
                }
                submitMapping(activity, cmd, refresh);
            } catch (Exception e) {
                activity.runOnUiThread(() -> Toast.makeText(activity, e.getMessage(), Toast.LENGTH_LONG).show());
            }
        }).start();
    }

    private static void submitMapping(Activity activity, JSONObject cmd, Runnable refresh) throws Exception {
        if (activity.isDestroyed() || activity.isFinishing()) return;
        JSONObject result = new JSONObject(NativeBridge.portMappingCommand(cmd.toString()));
        activity.runOnUiThread(() -> {
            if (activity.isDestroyed() || activity.isFinishing()) return;
            JSONObject quote = result.optJSONObject("traffic");
            if (quote != null) {
                TrafficConfirmation.ask(activity, quote, (yes, again) -> {
                    if (!yes || !again || activity.isFinishing() || activity.isDestroyed()) {
                        refresh.run();
                        return;
                    }
                    new Thread(() -> {
                        try {
                            JSONObject grant = quote.getJSONObject("grant");
                            grant.put("confirmed", true).put("largeConfirmed", true);
                            submitMapping(activity, cmd.put("traffic", grant), refresh);
                        } catch (Exception error) {
                            activity.runOnUiThread(() -> Toast.makeText(activity, activity.getString(R.string.mapping_traffic_denied), Toast.LENGTH_LONG).show());
                        }
                    }, "mapping-confirm").start();
                });
                return;
            }
            if (!result.optBoolean("ok")) {
                Toast.makeText(activity, result.optString("error", activity.getString(R.string.mapping_start_error)), Toast.LENGTH_LONG).show();
            }
            refresh.run();
            activity.getWindow().getDecorView().postDelayed(refresh, 500);
        });
    }

    private static JSONArray loadRules(SharedPreferences prefs) {
        try {
            return new JSONArray(prefs.getString(KEY_PORT_RULES, "[]"));
        } catch (Exception e) {
            return null;
        }
    }

    private static void deleteRule(SharedPreferences prefs, String ruleId) {
        JSONArray src = loadRules(prefs);
        if (src == null) return;
        JSONArray next = new JSONArray();
        for (int i = 0; i < src.length(); i++) {
            JSONObject obj = src.optJSONObject(i);
            if (obj != null && !ruleId.equals(obj.optString("id"))) {
                next.put(obj);
            }
        }
        prefs.edit().putString(KEY_PORT_RULES, next.toString()).apply();
    }

    private static JSONObject fetchLiveMappings() {
        JSONObject byId = new JSONObject();
        try {
            JSONObject res = new JSONObject(NativeBridge.portMappingCommand("{\"op\":\"status\"}"));
            JSONArray list = res.optJSONArray("mappings");
            if (list != null) {
                for (int i = 0; i < list.length(); i++) {
                    JSONObject m = list.optJSONObject(i);
                    if (m != null) {
                        byId.put(m.optString("id"), m);
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return byId;
    }

    private static LinearLayout surfaceCard(MobileUi ui) {
        LinearLayout card = ui.vertical();
        card.setBackground(ui.background(ui.page, 16, ui.line));
        int pad = ui.dp(12);
        card.setPadding(pad, pad, pad, pad);
        return card;
    }

    private static TextView addLabeledInput(MobileUi ui, LinearLayout parent, String label, EditText input) {
        TextView caption = ui.text(label, 13, ui.muted, true);
        input.setId(View.generateViewId());
        caption.setLabelFor(input.getId());
        addSpaced(ui, parent, caption, 10);
        addSpaced(ui, parent, input, 5);
        TextView error = ui.text("", 13, ui.danger, false);
        error.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        error.setVisibility(View.GONE);
        addSpaced(ui, parent, error, 4);
        return error;
    }

    private static void addWeightedButton(MobileUi ui, LinearLayout row, Button button) {
        LinearLayout.LayoutParams spacing = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        if (row.getChildCount() > 0) spacing.setMarginStart(ui.dp(6));
        row.addView(button, spacing);
    }

    private static void addSpaced(MobileUi ui, LinearLayout parent, View child, int top) {
        LinearLayout.LayoutParams spacing = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        spacing.topMargin = ui.dp(top);
        parent.addView(child, spacing);
    }
}
