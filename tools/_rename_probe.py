import ctypes, os, sys
from ctypes import wintypes
ntdll = ctypes.WinDLL('ntdll')
k32 = ctypes.WinDLL('kernel32', use_last_error=True)

DELETE = 0x10000
FILE_SHARE_ALL = 1 | 2 | 4
OPEN_EXISTING = 3
BSEM = 0x02000000
FileRenameInformation = 10
FileRenameInformationEx = 65

class IO_STATUS_BLOCK(ctypes.Structure):
    class _U(ctypes.Union):
        _fields_ = [('Status', ctypes.c_long), ('Pointer', ctypes.c_void_p)]
    _anonymous_ = ('u',)
    _fields_ = [('u', _U), ('Information', ctypes.c_size_t)]

# Raw buffer approach: ULONG ReplaceIfExists; ULONG Flags; HANDLE RootDirectory;
# ULONG FileNameLength; WCHAR FileName[1];
# Use a plain byte buffer to eliminate struct-layout risk.
ntdll.NtSetInformationFile.restype = ctypes.c_long
ntdll.NtSetInformationFile.argtypes = [wintypes.HANDLE, ctypes.POINTER(IO_STATUS_BLOCK),
                                       ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong]

DIRP = r'C:\Users\Administrator\AppData\Local\ycode'
NAME = 'probe1.txt'
FULL = DIRP + '\\' + NAME

with open(FULL, 'wb') as f:
    f.write(b'x')

d = k32.CreateFileW(DIRP, 0x80000000, FILE_SHARE_ALL, None, OPEN_EXISTING, BSEM, None)
h = k32.CreateFileW(FULL, DELETE, FILE_SHARE_ALL, None, OPEN_EXISTING, 0, None)
print('dir h=%#x file h=%#x' % (d, h))

def rename(root, name, cls, posix, replace):
    # build raw buffer: 4 + 4 + 8 + 4 + name_bytes (align to 8 for handle on 64-bit:
    # offsets: ReplaceIfExists@0 Flags@4 RootDirectory@8 FileNameLength@16 FileName@20)
    nb = len(name) * 2
    buf = ctypes.create_string_buffer(4 + 4 + 8 + 4 + nb + 2)
    ctypes.memmove(buf, ctypes.byref(ctypes.c_int(1 if replace else 0)), 4)      # ReplaceIfExists
    ctypes.memmove(ctypes.byref(buf, 4), ctypes.byref(ctypes.c_int(posix)), 4)   # Flags
    ctypes.memmove(ctypes.byref(buf, 8), ctypes.byref(ctypes.c_void_p(root or 0)), 8)  # RootDirectory
    ctypes.memmove(ctypes.byref(buf, 16), ctypes.byref(ctypes.c_int(nb)), 4)     # FileNameLength
    w = ctypes.create_unicode_buffer(name)
    ctypes.memmove(ctypes.byref(buf, 20), w, nb + 2)
    iosb = IO_STATUS_BLOCK()
    rc = ntdll.NtSetInformationFile(h, ctypes.byref(iosb), buf, 20 + nb, cls) & 0xFFFFFFFF
    return rc

NAME2 = 'probe2.txt'
FULL2 = DIRP + '\\' + NAME2

cases = [
    ('rel legacy repl=1', d, NAME2, 10, 0, True),
    ('rel ex     repl=1', d, NAME2, 65, 0x2, True),
    ('rel legacy repl=0', d, NAME2, 10, 0, False),
]
for label, root, name, cls, flags, repl in cases:
    if os.path.exists(FULL2):
        os.remove(FULL2)
    rc = rename(root, name, cls, flags, repl)
    moved = os.path.exists(FULL2) and not os.path.exists(FULL)
    print('%s NTSTATUS=0x%08X moved=%s' % (label, rc, moved))
    if moved:
        # rename back via MoveFileEx (works on non-locked target NAME)
        if not k32.MoveFileExW(DIRP + '\\' + NAME2, FULL, 1):  # MOVEFILE_REPLACE_EXISTING
            print('  restore failed err=%d' % k32.GetLastError())
        if not os.path.exists(FULL):
            with open(FULL, 'wb') as f:
                f.write(b'x')
            # re-open after restore
            k32.CloseHandle(h)
            h = k32.CreateFileW(FULL, DELETE, FILE_SHARE_ALL, None, OPEN_EXISTING, 0, None)

k32.CloseHandle(h)
k32.CloseHandle(d)
if os.path.exists(FULL): os.remove(FULL)
if os.path.exists(FULL2): os.remove(FULL2)
print('done')
