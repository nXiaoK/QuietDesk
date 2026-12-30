package local.quietdesk.mobile.storage;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.UUID;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import local.quietdesk.mobile.MobileStrings;
import local.quietdesk.mobile.R;
import local.quietdesk.mobile.account.OfficialAccount;
import local.quietdesk.mobile.core.NativeBridge;
import org.json.JSONObject;

/**
 * Hardware-backed AndroidKeyStore AES-GCM 256-bit credential store for TLS-PSK pairing codes.
 * Never persists plaintext pairing keys on disk or includes them in error messages.
 */
public final class SecureCredentialStore implements RelayNodeStore.Secrets {
    public static final class ApprovedConnection {
        public final String id;
        public final String code;

        public ApprovedConnection(String id, String code) {
            this.id = id;
            this.code = code;
        }
    }

    private static final String KEYSTORE_PROVIDER = "AndroidKeyStore";
    private static final String KEY_ALIAS = "quietdesk_pairing_aes_v1";
    private static final String HOST_TRUST_ALIAS = "quietdesk_host_trust_aes_v1";
    private static final String HOST_TRUST_PREFIX = "host_trust_";
    private static final String PROXY_ALIAS = "quietdesk_proxy_aes_v1";
    private static final String ACCOUNT_ALIAS = "quietdesk_account_aes_v1";
    // The previous encrypted records only identify a user UUID and a peer.
    // Neither proves which server issued them. Preserve those slots without
    // attempting to restore them when the user signs in to QuietDesk.
    private static final String OFFICIAL_APPROVAL = "id_official_approved_";
    private static final String ACCOUNT_KEY = "account_storage_key_v1";
    private static final String PREFS_NAME = "quietdesk_encrypted_secrets";
    private static final int GCM_IV_BYTES = 12;
    private static final int GCM_TAG_BITS = 128;

    private final SharedPreferences prefs;

    public SecureCredentialStore(Context context) {
        this.prefs = context.getApplicationContext().getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
    }

    public boolean hasOutboundProxy(String scope) {
        return prefs.contains("proxy_" + scope);
    }

    String loadOutboundProxy(String scope) {
        return decrypt(prefs.getString("proxy_" + scope, null), PROXY_ALIAS);
    }

    void saveOutboundProxy(String scope, String profile) throws Exception {
        String entry = "proxy_" + scope;
        SharedPreferences.Editor editor = prefs.edit();
        if (profile == null) editor.remove(entry);
        else editor.putString(entry, encrypt(profile, PROXY_ALIAS));
        if (!editor.commit()) throw new IllegalStateException(MobileStrings.get(R.string.proxy_error));
    }

    public void savePairingCode(String recordId, String rawCode) throws Exception {
        String normalized = NativeBridge.normalizePairingCode(rawCode == null ? "" : rawCode);
        if (normalized.isEmpty()) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.credentials_pairing_length));
        }
        prefs.edit().putString("code_" + recordId, encrypt(normalized)).apply();
    }

    private String encrypt(String plaintext) throws Exception {
        return encrypt(plaintext, KEY_ALIAS);
    }

    private String encrypt(String plaintext, String alias) throws Exception {
        SecretKey key = getOrCreateSecretKey(alias);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        byte[] iv = cipher.getIV();
        if (iv == null || iv.length != GCM_IV_BYTES) {
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_iv_invalid));
        }
        byte[] encrypted = cipher.doFinal(plaintext.getBytes(StandardCharsets.UTF_8));
        byte[] combined = new byte[GCM_IV_BYTES + encrypted.length];
        System.arraycopy(iv, 0, combined, 0, GCM_IV_BYTES);
        System.arraycopy(encrypted, 0, combined, GCM_IV_BYTES, encrypted.length);

        return Base64.encodeToString(combined, Base64.NO_WRAP);
    }

    public String loadPairingCode(String recordId) {
        String candidate = decrypt(prefs.getString("code_" + recordId, null));
        if (candidate == null) return null;
        String normalized = NativeBridge.normalizePairingCode(candidate);
        return normalized.isEmpty() ? null : normalized;
    }

    private String decrypt(String encoded) {
        return decrypt(encoded, KEY_ALIAS);
    }

    private String decrypt(String encoded, String alias) {
        if (encoded == null || encoded.isEmpty()) {
            return null;
        }
        try {
            byte[] combined = Base64.decode(encoded, Base64.NO_WRAP);
            if (combined.length <= GCM_IV_BYTES + 16) {
                return null;
            }
            byte[] iv = new byte[GCM_IV_BYTES];
            byte[] ciphertext = new byte[combined.length - GCM_IV_BYTES];
            System.arraycopy(combined, 0, iv, 0, GCM_IV_BYTES);
            System.arraycopy(combined, GCM_IV_BYTES, ciphertext, 0, ciphertext.length);

            SecretKey key = getOrCreateSecretKey(alias);
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(GCM_TAG_BITS, iv));
            byte[] plain = cipher.doFinal(ciphertext);
            return new String(plain, StandardCharsets.UTF_8);
        } catch (Exception ignored) {
            return null;
        }
    }

    /** Keeps one controlled computer's lock screen password for automatic unlocking; {@code direct} skips the question. */
    public void saveUnlockPassword(String device, String password, boolean direct) throws Exception {
        if (!prefs.edit().putString("unlock_" + device, encrypt(password)).putBoolean("unlock_direct_" + device, direct).commit()) {
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_lock_save));
        }
    }

    public String loadUnlockPassword(String device) {
        return decrypt(prefs.getString("unlock_" + device, null));
    }

    public boolean unlocksWithoutAsking(String device) {
        return prefs.getBoolean("unlock_direct_" + device, false);
    }

    public void setUnlocksWithoutAsking(String device, boolean direct) {
        prefs.edit().putBoolean("unlock_direct_" + device, direct).apply();
    }

    public void deleteUnlockPassword(String device) {
        prefs.edit().remove("unlock_" + device).remove("unlock_direct_" + device).apply();
    }

    public void deletePairingCode(String recordId) {
        prefs.edit().remove("code_" + recordId).apply();
    }

    public void saveApprovedConnection(String recordId, ApprovedConnection credential) throws Exception {
        JSONObject data = new JSONObject();
        UUID id = UUID.fromString(credential.id);
        String code = NativeBridge.normalizePairingCode(credential.code);
        if (!credential.id.equalsIgnoreCase(id.toString()) || code.isEmpty()) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.credentials_invalid));
        }
        data.put("id", id.toString());
        data.put("code", code);
        if (!prefs.edit().putString("approved_" + recordId, encrypt(data.toString())).commit()) {
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_approved_save));
        }
    }

    public ApprovedConnection loadApprovedConnection(String recordId) {
        String plaintext = decrypt(prefs.getString("approved_" + recordId, null));
        if (plaintext == null) return null;
        try {
            JSONObject data = new JSONObject(plaintext);
            String id = data.getString("id");
            String code = NativeBridge.normalizePairingCode(data.getString("code"));
            if (id.equalsIgnoreCase(UUID.fromString(id).toString()) && !code.isEmpty()) {
                return new ApprovedConnection(id, code);
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    public void deleteApprovedConnection(String recordId) {
        prefs.edit().remove("approved_" + recordId).remove("id_approved_" + recordId)
                .remove(OFFICIAL_APPROVAL + recordId).apply();
    }

    public void saveIDApproval(String recordId, int nid, JSONObject grant) throws Exception {
        String code = NativeBridge.normalizePairingCode(grant.getString("code"));
        if (code.isEmpty()) throw new IllegalArgumentException(MobileStrings.get(R.string.credentials_invalid));
        JSONObject data = new JSONObject()
                .put("origin", OfficialAccount.ORIGIN)
                .put("nid", nid)
                .put("id", UUID.fromString(grant.getString("id")).toString())
                .put("code", code)
                .put("accountId", UUID.fromString(grant.getString("accountId")).toString())
                .put("peer", UUID.fromString(grant.getString("peer")).toString());
        if (!prefs.edit().putString(OFFICIAL_APPROVAL + recordId, encrypt(data.toString())).commit()) {
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_approved_save));
        }
    }

    public JSONObject loadIDApproval(String recordId, int nid, String accountId) {
        String plaintext = decrypt(prefs.getString(OFFICIAL_APPROVAL + recordId, null));
        if (plaintext == null) return null;
        try {
            JSONObject data = new JSONObject(plaintext);
            return OfficialAccount.ORIGIN.equals(data.optString("origin")) && data.optInt("nid") == nid
                    && accountId.equals(data.optString("accountId")) ? data : null;
        } catch (Exception ignored) {
            return null;
        }
    }

    public void saveRelayAccessKey(String endpointKey, String rawHex) throws Exception {
        String normalized = NativeBridge.normalizePairingCode(rawHex == null ? "" : rawHex);
        if (normalized.isEmpty()) {
            throw new IllegalArgumentException(MobileStrings.get(R.string.credentials_relay_length));
        }
        SecretKey key = getOrCreateSecretKey();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        byte[] iv = cipher.getIV();
        if (iv == null || iv.length != GCM_IV_BYTES) {
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_iv_invalid));
        }
        byte[] encrypted = cipher.doFinal(normalized.getBytes(StandardCharsets.UTF_8));
        byte[] combined = new byte[GCM_IV_BYTES + encrypted.length];
        System.arraycopy(iv, 0, combined, 0, GCM_IV_BYTES);
        System.arraycopy(encrypted, 0, combined, GCM_IV_BYTES, encrypted.length);

        String encoded = Base64.encodeToString(combined, Base64.NO_WRAP);
        if (!prefs.edit().putString("relay_" + endpointKey, encoded).commit())
            throw new java.io.IOException("Could not persist relay access key");
    }

    public String loadRelayAccessKey(String endpointKey) {
        String encoded = prefs.getString("relay_" + endpointKey, null);
        if (encoded == null || encoded.isEmpty()) {
            return null;
        }
        try {
            byte[] combined = Base64.decode(encoded, Base64.NO_WRAP);
            if (combined.length <= GCM_IV_BYTES + 16) {
                return null;
            }
            byte[] iv = new byte[GCM_IV_BYTES];
            byte[] ciphertext = new byte[combined.length - GCM_IV_BYTES];
            System.arraycopy(combined, 0, iv, 0, GCM_IV_BYTES);
            System.arraycopy(combined, GCM_IV_BYTES, ciphertext, 0, ciphertext.length);

            SecretKey key = getOrCreateSecretKey();
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(GCM_TAG_BITS, iv));
            byte[] plain = cipher.doFinal(ciphertext);
            String candidate = new String(plain, StandardCharsets.UTF_8);
            String normalized = NativeBridge.normalizePairingCode(candidate);
            return normalized.isEmpty() ? null : normalized;
        } catch (Exception ignored) {
            return null;
        }
    }

    public void deleteRelayAccessKey(String endpointKey) {
        prefs.edit().remove("relay_" + endpointKey).apply();
    }

    public void saveHostOwnerKeyBase64(String rawBase64) {
        if (rawBase64 == null || rawBase64.trim().isEmpty()) {
            return;
        }
        try {
            byte[] raw = Base64.decode(rawBase64.trim(), Base64.DEFAULT);
            if (raw.length != 32) {
                return;
            }
            SecretKey key = getOrCreateSecretKey();
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key);
            byte[] iv = cipher.getIV();
            if (iv == null || iv.length != GCM_IV_BYTES) {
                return;
            }
            byte[] encrypted = cipher.doFinal(rawBase64.trim().getBytes(StandardCharsets.UTF_8));
            byte[] combined = new byte[GCM_IV_BYTES + encrypted.length];
            System.arraycopy(iv, 0, combined, 0, GCM_IV_BYTES);
            System.arraycopy(encrypted, 0, combined, GCM_IV_BYTES, encrypted.length);
            prefs.edit().putString("host_owner_key_v1", Base64.encodeToString(combined, Base64.NO_WRAP)).apply();
        } catch (Exception ignored) {
        }
    }

    public String loadHostOwnerKeyBase64() {
        String encoded = prefs.getString("host_owner_key_v1", null);
        if (encoded == null || encoded.isEmpty()) {
            return null;
        }
        try {
            byte[] combined = Base64.decode(encoded, Base64.NO_WRAP);
            if (combined.length <= GCM_IV_BYTES + 16) {
                return null;
            }
            byte[] iv = new byte[GCM_IV_BYTES];
            byte[] ciphertext = new byte[combined.length - GCM_IV_BYTES];
            System.arraycopy(combined, 0, iv, 0, GCM_IV_BYTES);
            System.arraycopy(combined, GCM_IV_BYTES, ciphertext, 0, ciphertext.length);

            SecretKey key = getOrCreateSecretKey();
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(GCM_TAG_BITS, iv));
            String candidate = new String(cipher.doFinal(ciphertext), StandardCharsets.UTF_8).trim();
            byte[] decoded = Base64.decode(candidate, Base64.DEFAULT);
            return decoded.length == 32 ? candidate : null;
        } catch (Exception ignored) {
            return null;
        }
    }

    void saveHostTrust(String id, String json) throws Exception {
        String entry = HOST_TRUST_PREFIX + id;
        if (!prefs.edit().putString(entry, encrypt(json, HOST_TRUST_ALIAS)).commit()) {
            prefs.edit().remove(entry).apply();
            throw new IllegalStateException(MobileStrings.get(R.string.credentials_trusted_save));
        }
    }

    String loadHostTrust(String id) {
        return decrypt(prefs.getString(HOST_TRUST_PREFIX + id, null), HOST_TRUST_ALIAS);
    }

    boolean removeHostTrust(String id) {
        return prefs.edit().remove(HOST_TRUST_PREFIX + id).commit();
    }

    List<String> hostTrustIDs() {
        List<String> ids = new ArrayList<>();
        for (String key : prefs.getAll().keySet()) {
            if (key.startsWith(HOST_TRUST_PREFIX)) ids.add(key.substring(HOST_TRUST_PREFIX.length()));
        }
        return ids;
    }

    public synchronized String accountStorageKey() throws Exception {
        String saved = decrypt(prefs.getString(ACCOUNT_KEY, null), ACCOUNT_ALIAS);
        if (saved != null) {
            byte[] decoded = null;
            try {
                decoded = Base64.decode(saved, Base64.NO_WRAP);
                if (decoded.length == 32 && Base64.encodeToString(decoded, Base64.NO_WRAP).equals(saved)) return saved;
            } catch (IllegalArgumentException ignored) {
                // A new account key lets the kernel preserve and quarantine unreadable state.
            } finally {
                if (decoded != null) Arrays.fill(decoded, (byte) 0);
            }
        }
        byte[] raw = new byte[32];
        new SecureRandom().nextBytes(raw);
        try {
            String key = Base64.encodeToString(raw, Base64.NO_WRAP);
            String encrypted;
            try {
                encrypted = encrypt(key, ACCOUNT_ALIAS);
            } catch (android.security.keystore.KeyPermanentlyInvalidatedException error) {
                KeyStore keystore = KeyStore.getInstance(KEYSTORE_PROVIDER);
                keystore.load(null);
                keystore.deleteEntry(ACCOUNT_ALIAS);
                encrypted = encrypt(key, ACCOUNT_ALIAS);
            }
            if (!prefs.edit().putString(ACCOUNT_KEY, encrypted).commit()) {
                throw new IllegalStateException(MobileStrings.get(R.string.credentials_account_save));
            }
            return key;
        } finally {
            Arrays.fill(raw, (byte) 0);
        }
    }

    private static SecretKey getOrCreateSecretKey() throws Exception {
        return getOrCreateSecretKey(KEY_ALIAS);
    }

    private static synchronized SecretKey getOrCreateSecretKey(String alias) throws Exception {
        KeyStore ks = KeyStore.getInstance(KEYSTORE_PROVIDER);
        ks.load(null);
        KeyStore.Entry existing = ks.getEntry(alias, null);
        if (existing instanceof KeyStore.SecretKeyEntry) {
            return ((KeyStore.SecretKeyEntry) existing).getSecretKey();
        }
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER);
        KeyGenParameterSpec spec = new KeyGenParameterSpec.Builder(
                        alias,
                        KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build();
        generator.init(spec);
        return generator.generateKey();
    }
}
