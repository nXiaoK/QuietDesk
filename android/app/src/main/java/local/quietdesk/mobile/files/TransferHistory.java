package local.quietdesk.mobile.files;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** Main-thread ledger for one open file sheet. A received file requires a completed local save. */
public final class TransferHistory {
    public enum Group { ACTIVE, RECEIVED, SENT, INCOMPLETE }

    public record Item(long id, String name, boolean sending, Group group, long bytes, long total, String detail) {}
    private final ArrayList<Item> items = new ArrayList<>();
    private long next;
    public List<Item> items() { return Collections.unmodifiableList(items); }
    public Item active() {
        return items.isEmpty() || items.get(0).group() != Group.ACTIVE ? null : items.get(0);
    }

    public long begin(String name, boolean sending, long total) {
        if (active() != null) throw new IllegalStateException("transfer pending");
        items.add(0, new Item(++next, name, sending, Group.ACTIVE, 0, total, ""));
        if (items.size() > 100) items.remove(items.size() - 1);
        return next;
    }

    public void progress(long id, String name, long bytes, long total, String detail) {
        Item row = active();
        if (row == null || row.id() != id) return;
        long done = Math.max(row.bytes(), bytes);
        items.set(0, new Item(id, name == null ? row.name() : name, row.sending(), Group.ACTIVE,
                total < 0 ? done : Math.min(total, done), total, detail));
    }

    public void sent(long id, long bytes) { finish(id, true, bytes); }
    public void saved(long id, long bytes) { finish(id, false, bytes); }

    private void finish(long id, boolean sending, long bytes) {
        Item row = active();
        if (row == null || row.id() != id || row.sending() != sending || bytes < 0) return;
        items.set(0, new Item(id, row.name(), sending, sending ? Group.SENT : Group.RECEIVED,
                bytes, bytes, ""));
    }

    public void stop(long id, String reason) {
        Item row = active();
        if (row == null || row.id() != id) return;
        items.set(0, new Item(id, row.name(), row.sending(), Group.INCOMPLETE, row.bytes(), row.total(), reason));
    }
}
