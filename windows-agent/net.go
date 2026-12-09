package main

import (
	"encoding/binary"
	"syscall"
	"time"
	"unsafe"
)

var (
	iphlpapi       = syscall.NewLazyDLL("iphlpapi.dll")
	procGetIfTable = iphlpapi.NewProc("GetIfTable")
)

// MIB_IFROW（860 バイト）の中で使う位置
const (
	ifRowSize      = 860
	ifRowIndex     = 512
	ifRowType      = 516
	ifRowPhysLen   = 528
	ifRowPhysAddr  = 532
	ifRowInOctets  = 552
	ifRowOutOctets = 576
	ifTypeEthernet = 6
	ifTypeWifi     = 71
)

// netMeter は有線と Wi-Fi の送受信速度を前回の呼び出しとの差から出す。
// GetIfTable の数値は 32 ビットなので、行ごとに差を取って桁あふれを吸収する。
// 同じアダプターが WFP のフィルターなどで何行も出るので、MAC アドレスごとに一番大きい差だけを数える。
type netMeter struct {
	last   map[uint32][2]uint32
	lastAt time.Time
}

func (n *netMeter) rate(now time.Time) (in, out float64, ok bool) {
	var size uint32
	procGetIfTable.Call(0, uintptr(unsafe.Pointer(&size)), 0)
	if size < 4 {
		return 0, 0, false
	}
	buf := make([]byte, size)
	if r, _, _ := procGetIfTable.Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&size)), 0); r != 0 {
		return 0, 0, false
	}
	count := int(binary.LittleEndian.Uint32(buf))
	cur := map[uint32][2]uint32{}
	type delta struct{ in, out uint32 }
	byMAC := map[string]delta{}
	for i := 0; i < count; i++ {
		off := 4 + i*ifRowSize
		if off+ifRowSize > len(buf) {
			break
		}
		row := buf[off : off+ifRowSize]
		typ := binary.LittleEndian.Uint32(row[ifRowType:])
		if typ != ifTypeEthernet && typ != ifTypeWifi {
			continue
		}
		idx := binary.LittleEndian.Uint32(row[ifRowIndex:])
		c := [2]uint32{binary.LittleEndian.Uint32(row[ifRowInOctets:]), binary.LittleEndian.Uint32(row[ifRowOutOctets:])}
		cur[idx] = c
		p, seen := n.last[idx]
		if !seen {
			continue
		}
		plen := binary.LittleEndian.Uint32(row[ifRowPhysLen:])
		if plen > 8 {
			plen = 8
		}
		mac := string(row[ifRowPhysAddr : ifRowPhysAddr+plen])
		d := delta{c[0] - p[0], c[1] - p[1]} // uint32 の引き算なので一周しても正しい
		m := byMAC[mac]
		if d.in > m.in {
			m.in = d.in
		}
		if d.out > m.out {
			m.out = d.out
		}
		byMAC[mac] = m
	}
	dt := now.Sub(n.lastAt).Seconds()
	had := n.last != nil
	n.last, n.lastAt = cur, now
	if !had || dt < 0.5 {
		return 0, 0, true
	}
	for _, m := range byMAC {
		in += float64(m.in)
		out += float64(m.out)
	}
	return in / dt, out / dt, true
}
