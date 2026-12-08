//go:build windows

package main

import (
	"syscall"
	"unsafe"
)

// syscall パッケージに無い Windows API。外部のモジュールは使わない（ビルドに外部からの取得を要らなくするため）。
var (
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	ntdll    = syscall.NewLazyDLL("ntdll.dll")
	advapi32 = syscall.NewLazyDLL("advapi32.dll")
	user32   = syscall.NewLazyDLL("user32.dll")

	procGetSystemTimes             = kernel32.NewProc("GetSystemTimes")
	procGlobalMemoryStatusEx       = kernel32.NewProc("GlobalMemoryStatusEx")
	procGetDiskFreeSpaceExW        = kernel32.NewProc("GetDiskFreeSpaceExW")
	procK32GetProcessMemoryInfo    = kernel32.NewProc("K32GetProcessMemoryInfo")
	procQueryFullProcessImageNameW = kernel32.NewProc("QueryFullProcessImageNameW")
	procNtQueryInformationProcess  = ntdll.NewProc("NtQueryInformationProcess")
	procRegCreateKeyExW            = advapi32.NewProc("RegCreateKeyExW")
	procRegSetValueExW             = advapi32.NewProc("RegSetValueExW")
	procRegDeleteValueW            = advapi32.NewProc("RegDeleteValueW")
	procRegCloseKey                = advapi32.NewProc("RegCloseKey")
	procMessageBoxW                = user32.NewProc("MessageBoxW")
)

const (
	processQueryLimitedInformation = 0x1000
	processTerminate               = 0x0001
	th32csSnapProcess              = 0x00000002
	processCommandLineInformation  = 60
)

func ft64(f syscall.Filetime) uint64 { return uint64(f.HighDateTime)<<32 | uint64(f.LowDateTime) }

// systemTimes は 100ns 単位の idle・kernel（idle を含む）・user の合計
func systemTimes() (idle, kernel, user uint64, ok bool) {
	var i, k, u syscall.Filetime
	r, _, _ := procGetSystemTimes.Call(uintptr(unsafe.Pointer(&i)), uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&u)))
	return ft64(i), ft64(k), ft64(u), r != 0
}

type memoryStatusEx struct {
	Length               uint32
	MemoryLoad           uint32
	TotalPhys            uint64
	AvailPhys            uint64
	TotalPageFile        uint64 // コミットの上限（物理メモリ＋ページファイル）
	AvailPageFile        uint64
	TotalVirtual         uint64
	AvailVirtual         uint64
	AvailExtendedVirtual uint64
}

func memoryStatus() (m memoryStatusEx, ok bool) {
	m.Length = uint32(unsafe.Sizeof(m))
	r, _, _ := procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&m)))
	return m, r != 0
}

func diskFree(path string) (free, total uint64, ok bool) {
	p, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return 0, 0, false
	}
	var avail, tot, totFree uint64
	r, _, _ := procGetDiskFreeSpaceExW.Call(uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&avail)),
		uintptr(unsafe.Pointer(&tot)), uintptr(unsafe.Pointer(&totFree)))
	return avail, tot, r != 0
}

type processMemoryCounters struct {
	Cb                         uint32
	PageFaultCount             uint32
	PeakWorkingSetSize         uintptr
	WorkingSetSize             uintptr
	QuotaPeakPagedPoolUsage    uintptr
	QuotaPagedPoolUsage        uintptr
	QuotaPeakNonPagedPoolUsage uintptr
	QuotaNonPagedPoolUsage     uintptr
	PagefileUsage              uintptr
	PeakPagefileUsage          uintptr
}

// workingSet はタスクマネージャーの「ワーキングセット（メモリ）」と同じ値
func workingSet(h syscall.Handle) uint64 {
	var c processMemoryCounters
	c.Cb = uint32(unsafe.Sizeof(c))
	r, _, _ := procK32GetProcessMemoryInfo.Call(uintptr(h), uintptr(unsafe.Pointer(&c)), uintptr(c.Cb))
	if r == 0 {
		return 0
	}
	return uint64(c.WorkingSetSize)
}

func imagePath(h syscall.Handle) string {
	buf := make([]uint16, 1024)
	n := uint32(len(buf))
	r, _, _ := procQueryFullProcessImageNameW.Call(uintptr(h), 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)))
	if r == 0 {
		return ""
	}
	return syscall.UTF16ToString(buf[:n])
}

type unicodeString struct {
	Length        uint16
	MaximumLength uint16
	Buffer        *uint16
}

// commandLine は Windows 8.1 以降、PROCESS_QUERY_LIMITED_INFORMATION だけで読める
func commandLine(h syscall.Handle) string {
	buf := make([]byte, 8192)
	var ret uint32
	st, _, _ := procNtQueryInformationProcess.Call(uintptr(h), processCommandLineInformation,
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), uintptr(unsafe.Pointer(&ret)))
	if st == 0xC0000004 && ret > 0 && ret < 1<<20 { // STATUS_INFO_LENGTH_MISMATCH
		buf = make([]byte, ret)
		st, _, _ = procNtQueryInformationProcess.Call(uintptr(h), processCommandLineInformation,
			uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), uintptr(unsafe.Pointer(&ret)))
	}
	if st != 0 {
		return ""
	}
	us := (*unicodeString)(unsafe.Pointer(&buf[0]))
	if us.Buffer == nil || us.Length == 0 {
		return ""
	}
	return syscall.UTF16ToString(unsafe.Slice(us.Buffer, int(us.Length/2)))
}

// MARK: - レジストリ（ログイン時の起動）

const (
	hkeyCurrentUser = 0x80000001
	keySetValue     = 0x0002
	regSz           = 1
)

const runKey = `Software\Microsoft\Windows\CurrentVersion\Run`

func setRunValue(name, value string) error {
	k, _ := syscall.UTF16PtrFromString(runKey)
	var h syscall.Handle
	r, _, _ := procRegCreateKeyExW.Call(hkeyCurrentUser, uintptr(unsafe.Pointer(k)), 0, 0, 0, keySetValue, 0,
		uintptr(unsafe.Pointer(&h)), 0)
	if r != 0 {
		return syscall.Errno(r)
	}
	defer procRegCloseKey.Call(uintptr(h))
	n, _ := syscall.UTF16PtrFromString(name)
	v, _ := syscall.UTF16FromString(value)
	r, _, _ = procRegSetValueExW.Call(uintptr(h), uintptr(unsafe.Pointer(n)), 0, regSz,
		uintptr(unsafe.Pointer(&v[0])), uintptr(len(v)*2))
	if r != 0 {
		return syscall.Errno(r)
	}
	return nil
}

func deleteRunValue(name string) {
	k, _ := syscall.UTF16PtrFromString(runKey)
	var h syscall.Handle
	r, _, _ := procRegCreateKeyExW.Call(hkeyCurrentUser, uintptr(unsafe.Pointer(k)), 0, 0, 0, keySetValue, 0,
		uintptr(unsafe.Pointer(&h)), 0)
	if r != 0 {
		return
	}
	defer procRegCloseKey.Call(uintptr(h))
	n, _ := syscall.UTF16PtrFromString(name)
	procRegDeleteValueW.Call(uintptr(h), uintptr(unsafe.Pointer(n)))
}

const (
	mbOK          = 0x0
	mbYesNo       = 0x4
	mbIconInfo    = 0x40
	mbIconWarning = 0x30
	idYes         = 6
)

func messageBox(text string, flags uintptr) int {
	t, _ := syscall.UTF16PtrFromString(text)
	c, _ := syscall.UTF16PtrFromString("Desk Vitals")
	r, _, _ := procMessageBoxW.Call(0, uintptr(unsafe.Pointer(t)), uintptr(unsafe.Pointer(c)), flags)
	return int(r)
}
