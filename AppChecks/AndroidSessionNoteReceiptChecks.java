package local.quietdesk.mobile.host;

import local.quietdesk.mobile.account.SessionNotesScope;
import local.quietdesk.mobile.host.HostCaptureService.NoteReceipt;
import local.quietdesk.mobile.host.HostCaptureService.SessionNoteConsent;

import static local.quietdesk.mobile.host.HostCaptureService.SessionNoteDecision.APPROVED;
import static local.quietdesk.mobile.host.HostCaptureService.SessionNoteDecision.REVOKED;

public final class AndroidSessionNoteReceiptChecks {
    public static void main(String[] args) {
        var scope = new SessionNotesScope("fixture", "host", "phone", 4);
        var first = new SessionNoteConsent("first", "host", 4);
        var approved = NoteReceipt.confirmed(null, first, scope, "first", APPROVED);
        var closed = NoteReceipt.confirmed(approved, first, scope, "first", REVOKED);
        if (approved.decision() != APPROVED || closed.decision() != REVOKED
                || NoteReceipt.confirmed(closed, first, scope, "first", APPROVED) != closed) {
            throw new AssertionError("a late approval must not reopen a revoked note");
        }
        var next = new SessionNoteConsent("second", "host", 4);
        var newLogin = new SessionNotesScope("fixture", "host", "phone", 5);
        if (NoteReceipt.confirmed(closed, next, scope, "first", APPROVED) != closed
                || NoteReceipt.confirmed(closed, next, newLogin, "second", REVOKED) != closed) {
            throw new AssertionError("a different session or login cannot change the live receipt");
        }
        var nextApproval = NoteReceipt.confirmed(closed, next, scope, "second", APPROVED);
        if (!nextApproval.consent().equals(next) || nextApproval.decision() != APPROVED) {
            throw new AssertionError("a new verified session can receive its own approval");
        }
        System.out.println("PASS note withdrawal survives late approval; session and login changes remain isolated");
    }
}
