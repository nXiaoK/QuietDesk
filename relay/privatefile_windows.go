package relay

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Apply a protected DACL at creation, before staging any credentials. Never
// change the permissions of an existing operator-supplied directory.
func ensureEnrollmentDir(dir string) error {
	if err := os.MkdirAll(filepath.Dir(dir), 0700); err != nil {
		return err
	}
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return err
	}
	sd, err := windows.SecurityDescriptorFromString("D:P(A;OICI;FA;;;" + user.User.Sid.String() + ")(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")
	if err != nil {
		return err
	}
	path, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	attr := windows.SecurityAttributes{SecurityDescriptor: sd}
	attr.Length = uint32(unsafe.Sizeof(attr))
	if err := windows.CreateDirectory(path, &attr); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() {
		return errors.New("expected relay data directory")
	}
	file, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer file.Close()
	if current, err := file.Stat(); err != nil || !os.SameFile(info, current) || !privateWindowsFile(file, true) {
		return errors.New("use a private relay directory on a volume supporting Windows ACLs")
	}
	return nil
}

func privateWindowsFile(file *os.File, directory bool) bool {
	handle := windows.Handle(file.Fd())
	var info windows.ByHandleFileInformation
	if windows.GetFileInformationByHandle(handle, &info) != nil || info.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 || !directory && info.NumberOfLinks != 1 {
		return false
	}
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return false
	}
	trusted := func(sid *windows.SID) bool {
		return sid != nil && (sid.Equals(user.User.Sid) || sid.IsWellKnown(windows.WinLocalSystemSid) || sid.IsWellKnown(windows.WinBuiltinAdministratorsSid))
	}
	sd, err := windows.GetSecurityInfo(handle, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil || sd == nil {
		return false
	}
	owner, _, err := sd.Owner()
	if err != nil || !trusted(owner) {
		return false
	}
	acl, _, err := sd.DACL()
	if err != nil || acl == nil || acl.AceCount == 0 {
		return false
	}
	// Require an inheritable grant for the process user, or child credentials
	// could receive the process's default ACL instead of private permissions.
	inherits := false
	for index := uint32(0); index < uint32(acl.AceCount); index++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if windows.GetAce(acl, index, &ace) != nil || ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE {
			return false
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if !trusted(sid) {
			return false
		}
		const both = windows.OBJECT_INHERIT_ACE | windows.CONTAINER_INHERIT_ACE
		if sid.Equals(user.User.Sid) && ace.Header.AceFlags&(both|windows.NO_PROPAGATE_INHERIT_ACE) == both {
			inherits = true
		}
	}
	return !directory || inherits
}

// ReadPrivateFile preserves the ACL policy of existing operator-managed files.
func ReadPrivateFile(path string, limit int64) ([]byte, error) {
	return readWindowsFile(path, limit, false)
}

// ReadEnrollmentFile also verifies the private ACL established at enrollment.
func ReadEnrollmentFile(path string, limit int64) ([]byte, error) {
	return readWindowsFile(path, limit, true)
}

func readWindowsFile(path string, limit int64, enrolled bool) ([]byte, error) {
	before, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !before.Mode().IsRegular() || before.Size() > limit {
		return nil, errors.New("expected a bounded regular file")
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !os.SameFile(before, info) || enrolled && !privateWindowsFile(file, false) {
		return nil, errors.New("expected a private file with unchanged identity")
	}
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || int64(len(data)) > limit {
		return nil, errors.New("private file read failed or exceeded its bound")
	}
	return data, nil
}
