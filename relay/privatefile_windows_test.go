package relay

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/windows"
)

func TestWindowsEnrollmentDirectory(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "node", "data")
	if err := ensureEnrollmentDir(dir); err != nil {
		t.Fatal(err)
	}
	if err := ensureEnrollmentDir(dir); err != nil {
		t.Fatal("cannot reopen private directory", err)
	}
	stage, err := os.MkdirTemp(dir, ".registration-")
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(stage, "example")
	if err := os.WriteFile(path, []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadEnrollmentFile(path, 4); err != nil {
		t.Fatal("credential did not inherit private ACL", err)
	}
	if err := os.Link(path, filepath.Join(stage, "copy")); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadEnrollmentFile(path, 4); err == nil {
		t.Fatal("accepted hardlinked file")
	}
}

func TestWindowsEnrollmentRefusesBroadACL(t *testing.T) {
	dir := t.TempDir()
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		t.Fatal(err)
	}
	// Give Everyone read access to an isolated empty test directory only.
	sd, err := windows.SecurityDescriptorFromString("D:P(A;OICI;FA;;;" + user.User.Sid.String() + ")(A;OICI;FR;;;WD)")
	if err != nil {
		t.Fatal(err)
	}
	acl, _, err := sd.DACL()
	if err != nil {
		t.Fatal(err)
	}
	if err := windows.SetNamedSecurityInfo(dir, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, nil, nil, acl, nil); err != nil {
		t.Fatal(err)
	}
	if err := ensureEnrollmentDir(dir); err == nil {
		t.Fatal("accepted broad Windows permissions")
	}
	// A legacy CLI key path can inherit additional entries from a workspace.
	// The same policy must be rejected for credentials managed by enrollment.
	path := filepath.Join(dir, "sample")
	if err := os.WriteFile(path, []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadPrivateFile(path, 4); err != nil {
		t.Fatal("legacy Windows file policy changed", err)
	}
	if _, err := ReadEnrollmentFile(path, 4); err == nil {
		t.Fatal("accepted an enrolled file readable by Everyone")
	}
}
