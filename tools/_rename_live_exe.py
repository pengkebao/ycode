# Reproduce `ycode --update` move-aside rename against a RUNNING ycode.exe.
#
# Background: Zig's Dir.rename (dirRenameWindowsInner) opens the SOURCE with
# GENERIC_WRITE | DELETE | SYNCHRONIZE.  A running exe image cannot be opened
# with GENERIC_WRITE (the section object maps the file as an image), so the
# move-aside rename fails with ACCESS_DENIED before NtSetInformationFile even
# runs.  Windows' own rule: a running image may still be opened for DELETE
# only (FILE_SHARE_READ|WRITE|DELETE) and renamed via
# FileRenameInformation{,Ex} — the lock is on WRITE access, not on the rename.
#
# This script proves the primitive on the live file, step by step:
#   1. Open dest (ycode.exe, 2 running processes hold it) with DELETE only.
#   2. NtSetInformationFile(FileRenameInformationEx, POSIX_SEMANTICS |
#      REPLACE_IF_EXISTS) -> rename ycode.exe -> ycode.exe.zomb while running.
#   3. Verify the rename landed on disk; running processes keep executing.
#   4. Rename it back (also DELETE-only) so the system is untouched.
import ctypes, sys
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
ntdll = ctypes.WinDLL("ntdll")

GENERIC_READ      = 0x80000000
DELETE            = 0x00010000
FILE_SHARE_READ   = 1
FILE_SHARE_WRITE  = 2
FILE_SHARE_DELETE = 4
OPEN_EXISTING     = 3
FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
INVALID_HANDLE_VALUE = wintypes.HANDLE(-1).value or -1

FileRenameInformation    = 10
FileRenameInformationEx  = 65
FILE_RENAME_POSIX_SEMANTICS          = 0x00000002
FILE_RENAME_REPLACE_IF_EXISTS        = 0x00000001
FILE_RENAME_IGNORE_READONLY_ATTRIBUTE = 0x00000004

class IO_STATUS_BLOCK(ctypes.Structure):
    class _U(ctypes.Union):
        _fields_ = [("Status", ctypes.c_long), ("Pointer", ctypes.c_void_p)]
    _anonymous_ = ("u",)
    _fields_ = [("u", _U), ("Information", ctypes.c_size_t)]

# FILE_RENAME_INFORMATION: ReplaceIfExists(4) | Flags(4) | RootDirectory(8) | FileNameLength(4) | FileName[]
class RENAME_INFO_EX(ctypes.Structure):
    _fields_ = [("ReplaceIfExists", wintypes.BOOL),
                ("Flags", wintypes.DWORD),
                ("RootDirectory", wintypes.HANDLE),
                ("FileNameLength", wintypes.DWORD),
                ("FileName", ctypes.c_wchar * 1024)]

ntdll.NtSetInformationFile.restype = ctypes.c_long  # NTSTATUS
ntdll.NtSetInformationFile.argtypes = [wintypes.HANDLE, ctypes.POINTER(IO_STATUS_BLOCK),
                                       ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong]

def ntstatus_name(rc):
    # ones we care about
    names = {0: "SUCCESS", 0xC0000022: "ACCESS_DENIED", 0xC0000033: "OBJECT_NAME_INVALID",
             0xC0000034: "OBJECT_NAME_NOT_FOUND", 0xC0000043: "SHARING_VIOLATION",
             0xC0000056: "DELETE_PENDING", 0xC000010A: "OBJECT_NAME_COLLISION"}
    return names.get(rc & 0xFFFFFFFF, "0x%08X" % (rc & 0xFFFFFFFF))

def open_delete_only(path):
    h = k32.CreateFileW(path, DELETE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                        None, OPEN_EXISTING, 0, None)
    if h == INVALID_HANDLE_VALUE:
        print("  CreateFileW(DELETE-only) FAILED err=%d" % k32.GetLastError())
        return None
    return h

def rename_via_nt(h, new_path, use_ex=True, flags=None):
    info = RENAME_INFO_EX()
    w = ctypes.create_unicode_buffer(new_path)
    info.ReplaceIfExists = True
    if flags is None:
        flags = (FILE_RENAME_POSIX_SEMANTICS | FILE_RENAME_REPLACE_IF_EXISTS) if use_ex else 0
    info.Flags = flags
    info.RootDirectory = None
    info.FileNameLength = (len(new_path)) * 2
    ctypes.memmove(info.FileName, w, (len(new_path)) * 2)
    iosb = IO_STATUS_BLOCK()
    cls = FileRenameInformationEx if use_ex else FileRenameInformation
    rc = ntdll.NtSetInformationFile(h, ctypes.byref(iosb), ctypes.byref(info),
                                    ctypes.sizeof(RENAME_INFO_EX) - 1024 + info.FileNameLength, cls)
    return rc

DEST = r"C:\Users\Administrator\AppData\Local\ycode\ycode.exe"
ZOMB = r"C:\Users\Administrator\AppData\Local\ycode\ycode.exe.zomb"

import os
print("procs still holding dest:", end=" ")
try:
    n = 0
    # quick check via tasklist-free: just note file size/mtime
    st = os.stat(DEST)
    print("size=%d mtime=%s" % (st.st_size, st.st_mtime))
except OSError as e:
    print("stat failed", e)

print("[1] open dest DELETE-only ...")
h = open_delete_only(DEST)
if h is None:
    sys.exit(1)
print("    opened handle=%#x" % (h or 0))

print("[2] rename dest -> .zomb (FileRenameInformationEx, POSIX|REPLACE) ...")
rc = rename_via_nt(h, ZOMB, use_ex=True)
print("    NTSTATUS=%s" % ntstatus_name(rc))
if (rc & 0xFFFFFFFF) != 0:
    print("[2b] retry with legacy FileRenameInformation (ReplaceIfExists=TRUE) ...")
    rc = rename_via_nt(h, ZOMB, use_ex=False)
    print("    NTSTATUS=%s" % ntstatus_name(rc))
ok = (rc & 0xFFFFFFFF) == 0

print("[3] on-disk state:", "zomb exists =", os.path.exists(ZOMB), "| dest exists =", os.path.exists(DEST))
if ok:
    print("[4] rename back ...")
    h2 = open_delete_only(ZOMB)
    rc2 = rename_via_nt(h2, DEST, use_ex=True)
    print("    NTSTATUS=%s | dest restored = %s" % (ntstatus_name(rc2), os.path.exists(DEST)))
    if h2: k32.CloseHandle(h2)
if h: k32.CloseHandle(h)
print("final: dest exists =", os.path.exists(DEST), "| zomb exists =", os.path.exists(ZOMB))
