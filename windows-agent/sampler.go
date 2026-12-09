//go:build windows

package main

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const unsafeSizeofEntry = unsafe.Sizeof(syscall.ProcessEntry32{})

// Snapshot は Mac の Desk Vitals（WidgetSnapshot.swift）と同じ形の JSON
type Snapshot struct {
	At            float64   `json:"at"` // 1970年からの秒
	CPU           float64   `json:"cpu"`
	Load          []float64 `json:"load"` // Windows にロードアベレージは無いので空
	MemUsed       uint64    `json:"memUsed"`
	MemTotal      uint64    `json:"memTotal"`
	MemCompressed uint64    `json:"memCompressed"`
	Pressure      int       `json:"pressure"` // 1 正常 / 2 警告 / 4 危険（コミットの割合から決める）
	SwapUsed      uint64    `json:"swapUsed"` // Windows はコミット済みメモリ（タスクマネージャーの「コミット済み」）
	SwapTotal     uint64    `json:"swapTotal"`
	DiskFree      uint64    `json:"diskFree"`
	DiskTotal     uint64    `json:"diskTotal"`
	Alerts        []string  `json:"alerts"`
	Sessions      []Session `json:"sessions"`
	Groups        []Item    `json:"groups"`
	Host          string    `json:"host"`
	OS            string    `json:"os"`
	Processes     int       `json:"processes"`
	SwapLabel     string    `json:"swapLabel"`
	NetIn         *float64  `json:"netIn,omitempty"`  // 受信（バイト/秒）
	NetOut        *float64  `json:"netOut,omitempty"` // 送信（バイト/秒）
}

type Session struct {
	Claude bool    `json:"claude"`
	Label  string  `json:"label"`
	Count  int     `json:"count"`
	Memory uint64  `json:"memory"`
	CPU    float64 `json:"cpu"`
}

type Item struct {
	Label  string  `json:"label"`
	Count  int     `json:"count"`
	Memory uint64  `json:"memory"`
	CPU    float64 `json:"cpu"`
}

type proc struct {
	pid, ppid uint32
	name      string // 拡張子なし
	created   uint64
	cpuTime   uint64 // 100ns
	memory    uint64
	cpu       float64 // 1コアを 100% とする
}

type sampler struct {
	mu        sync.Mutex
	lastSys   [3]uint64 // idle, kernel, user
	lastProcs map[uint32]proc
	lastAt    time.Time
	// コマンドラインは重いので、プロセスごとに一度だけ読む（pid と起動時刻で見分ける）
	info      map[uint32]procInfo
	busySince map[uint32]time.Time
	titles    sessionTitles
	net       netMeter
}

type procInfo struct {
	created uint64
	path    string
	cmdline string
}

func newSampler() *sampler {
	return &sampler{lastProcs: map[uint32]proc{}, info: map[uint32]procInfo{}, busySince: map[uint32]time.Time{}}
}

func (s *sampler) snapshot() *Snapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	snap := &Snapshot{At: float64(now.UnixNano()) / 1e9, Load: []float64{}, OS: "Windows", SwapLabel: "コミット",
		Alerts: []string{}, Sessions: []Session{}, Groups: []Item{}}
	snap.Host, _ = os.Hostname()

	// CPU 全体
	if idle, kernel, user, ok := systemTimes(); ok {
		di, dk, du := idle-s.lastSys[0], kernel-s.lastSys[1], user-s.lastSys[2]
		if s.lastSys[1] != 0 && dk+du > 0 {
			snap.CPU = float64(dk+du-di) / float64(dk+du) * 100
		}
		s.lastSys = [3]uint64{idle, kernel, user}
	}
	// メモリとコミット
	if m, ok := memoryStatus(); ok {
		snap.MemTotal = m.TotalPhys
		snap.MemUsed = m.TotalPhys - m.AvailPhys
		snap.SwapTotal = m.TotalPageFile
		snap.SwapUsed = m.TotalPageFile - m.AvailPageFile
	}
	commitR := ratio(snap.SwapUsed, snap.SwapTotal)
	snap.Pressure = 1
	if commitR >= 0.97 {
		snap.Pressure = 4
	} else if commitR >= 0.9 {
		snap.Pressure = 2
	}
	// システムドライブの空き
	drive := os.Getenv("SystemDrive")
	if drive == "" {
		drive = "C:"
	}
	snap.DiskFree, snap.DiskTotal, _ = diskFree(drive + `\`)

	if in, out, ok := s.net.rate(now); ok {
		snap.NetIn, snap.NetOut = &in, &out
	}

	procs := s.scan(now)
	snap.Processes = len(procs)
	snap.Groups = groups(procs)
	snap.Sessions = s.sessions(procs)
	snap.Alerts = s.alerts(snap, procs, now)
	return snap
}

func ratio(a, b uint64) float64 {
	if b == 0 {
		return 0
	}
	return float64(a) / float64(b)
}

// scan は全プロセスの名前・親・メモリ・CPU を集める。管理者の権限が要るプロセス（一部のサービス）は 0 になる
func (s *sampler) scan(now time.Time) []proc {
	snapH, err := syscall.CreateToolhelp32Snapshot(th32csSnapProcess, 0)
	if err != nil {
		return nil
	}
	defer syscall.CloseHandle(snapH)
	wall := now.Sub(s.lastAt).Seconds()
	var e syscall.ProcessEntry32
	e.Size = uint32(unsafeSizeofEntry)
	var out []proc
	next := map[uint32]proc{}
	seen := map[uint32]bool{}
	for err = syscall.Process32First(snapH, &e); err == nil; err = syscall.Process32Next(snapH, &e) {
		if e.ProcessID == 0 {
			continue
		}
		p := proc{pid: e.ProcessID, ppid: e.ParentProcessID,
			name: strings.TrimSuffix(strings.TrimSuffix(syscall.UTF16ToString(e.ExeFile[:]), ".exe"), ".EXE")}
		if h, err := syscall.OpenProcess(processQueryLimitedInformation, false, p.pid); err == nil {
			var c, x, k, u syscall.Filetime
			if syscall.GetProcessTimes(h, &c, &x, &k, &u) == nil {
				p.created = ft64(c)
				p.cpuTime = ft64(k) + ft64(u)
			}
			p.memory = workingSet(h)
			if inf, ok := s.info[p.pid]; !ok || inf.created != p.created {
				inf = procInfo{created: p.created}
				if wantsCmdline(p.name) {
					inf.path = imagePath(h)
					inf.cmdline = commandLine(h)
				}
				s.info[p.pid] = inf
			}
			syscall.CloseHandle(h)
		}
		if last, ok := s.lastProcs[p.pid]; ok && last.created == p.created && wall > 0.5 && p.cpuTime >= last.cpuTime {
			p.cpu = float64(p.cpuTime-last.cpuTime) / 1e7 / wall * 100
		}
		next[p.pid] = p
		seen[p.pid] = true
		out = append(out, p)
	}
	for pid := range s.info {
		if !seen[pid] {
			delete(s.info, pid)
		}
	}
	s.lastProcs = next
	s.lastAt = now
	return out
}

func wantsCmdline(name string) bool {
	n := strings.ToLower(name)
	return n == "claude" || n == "codex" || n == "node"
}

// groups はプロセス名ごとの合計（メモリの多い順に14件）
func groups(procs []proc) []Item {
	m := map[string]*Item{}
	for _, p := range procs {
		key := strings.ToLower(p.name)
		it := m[key]
		if it == nil {
			it = &Item{Label: p.name}
			m[key] = it
		}
		it.Count++
		it.Memory += p.memory
		it.CPU += p.cpu
	}
	out := make([]Item, 0, len(m))
	for _, it := range m {
		out = append(out, *it)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Memory > out[j].Memory })
	if len(out) > 14 {
		out = out[:14]
	}
	return out
}

// MARK: - セッション

// isClaudeCode は Claude Code の本体か（Claude デスクトップアプリとその Electron のプロセスは除く）
func (s *sampler) isClaudeCode(p proc) bool {
	inf := s.info[p.pid]
	n := strings.ToLower(p.name)
	path := strings.ToLower(inf.path)
	cmd := strings.ToLower(inf.cmdline)
	switch n {
	case "claude":
		if strings.Contains(path, `\anthropicclaude\`) || strings.Contains(path, `\windowsapps\`) ||
			strings.Contains(cmd, "--type=") {
			return false
		}
		return true
	case "node": // npm で入れた Claude Code
		return strings.Contains(cmd, `claude-code`) && strings.Contains(cmd, "cli")
	}
	return false
}

func (s *sampler) isCodex(p proc) bool {
	return strings.ToLower(p.name) == "codex"
}

var resumeRe = regexp.MustCompile(`--resume[= ]"?([0-9a-fA-F-]{36})`)

// sessions は、Claude Code の本体1つを1セッションとして、子孫のプロセスを足し合わせる。
// Codex は codex.exe ごと（app-server は「Codex 本体」）。
func (s *sampler) sessions(procs []proc) []Session {
	byPID := map[uint32]proc{}
	children := map[uint32][]uint32{}
	for _, p := range procs {
		byPID[p.pid] = p
	}
	for _, p := range procs {
		// 親が先に終わって pid が使い回されていたら、親子とみなさない
		if parent, ok := byPID[p.ppid]; ok && parent.created <= p.created && p.ppid != p.pid {
			children[p.ppid] = append(children[p.ppid], p.pid)
		}
	}
	isRoot := func(p proc) bool { return s.isClaudeCode(p) || s.isCodex(p) }
	// 外側のセッションの子孫に入っているもの（サブエージェントなど）は、外側に数える
	insideRoot := func(p proc) bool {
		cur := p
		for i := 0; i < 64; i++ {
			parent, ok := byPID[cur.ppid]
			if !ok || parent.created > cur.created || parent.pid == cur.pid {
				return false
			}
			if isRoot(parent) {
				return true
			}
			cur = parent
		}
		return false
	}
	var out []Session
	for _, p := range procs {
		if !isRoot(p) || insideRoot(p) {
			continue
		}
		ses := Session{Claude: s.isClaudeCode(p)}
		var walk func(pid uint32, depth int)
		walk = func(pid uint32, depth int) {
			q := byPID[pid]
			ses.Count++
			ses.Memory += q.memory
			ses.CPU += q.cpu
			if depth < 32 {
				for _, c := range children[pid] {
					walk(c, depth+1)
				}
			}
		}
		walk(p.pid, 0)
		cmd := s.info[p.pid].cmdline
		if ses.Claude {
			ses.Label = "Claude Code（pid " + itoa(p.pid) + "）"
			if m := resumeRe.FindStringSubmatch(cmd); m != nil {
				if t := s.titles.lookup(m[1]); t != "" {
					ses.Label = t
				}
			}
		} else if strings.Contains(cmd, "app-server") {
			ses.Label = "Codex 本体"
		} else {
			ses.Label = "Codex CLI（pid " + itoa(p.pid) + "）"
		}
		out = append(out, ses)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Memory > out[j].Memory })
	if out == nil {
		out = []Session{}
	}
	return out
}

func itoa(n uint32) string {
	if n == 0 {
		return "0"
	}
	var b [10]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}

// MARK: - セッションのタイトル

// Claude デスクトップアプリのセッションの記録（Mac の ~/Library/Application Support/Claude と同じ形と想定）から、
// --resume の ID に対応するタイトルを引く。最近3日に更新されたファイルの先頭 64KB だけを読む。
type sessionTitles struct {
	at    time.Time
	byID  map[string]string
	mtime map[string]time.Time
}

var (
	cliIDRe = regexp.MustCompile(`"cliSessionId"\s*:\s*"([0-9a-fA-F-]{36})"`)
	titleRe = regexp.MustCompile(`"title"\s*:\s*"((?:[^"\\]|\\.)*)"`)
)

func (t *sessionTitles) lookup(id string) string {
	if t.byID == nil || time.Since(t.at) > 5*time.Minute {
		t.reload()
	}
	return t.byID[strings.ToLower(id)]
}

func (t *sessionTitles) reload() {
	t.at = time.Now()
	if t.byID == nil {
		t.byID = map[string]string{}
		t.mtime = map[string]time.Time{}
	}
	root := filepath.Join(os.Getenv("APPDATA"), "Claude", "claude-code-sessions")
	cutoff := time.Now().Add(-72 * time.Hour)
	buf := make([]byte, 64<<10)
	filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasPrefix(d.Name(), "local_") || !strings.HasSuffix(d.Name(), ".json") {
			return nil
		}
		fi, err := d.Info()
		if err != nil || fi.ModTime().Before(cutoff) || t.mtime[path].Equal(fi.ModTime()) {
			return nil
		}
		t.mtime[path] = fi.ModTime()
		f, err := os.Open(path)
		if err != nil {
			return nil
		}
		n, _ := f.Read(buf)
		f.Close()
		head := buf[:n]
		id := cliIDRe.FindSubmatch(head)
		title := titleRe.FindSubmatch(head)
		if id != nil && title != nil {
			t.byID[strings.ToLower(string(id[1]))] = unescapeJSON(string(title[1]))
		}
		return nil
	})
}

func unescapeJSON(s string) string {
	r := strings.NewReplacer(`\"`, `"`, `\\`, `\`, `\n`, " ", `\t`, " ", `\/`, "/")
	return r.Replace(s)
}

// MARK: - 異常の目印（Mac 版と同じ基準）

func (s *sampler) alerts(snap *Snapshot, procs []proc, now time.Time) []string {
	a := []string{}
	next := map[uint32]time.Time{}
	type busy struct {
		p   proc
		dur time.Duration
	}
	var bs []busy
	for _, p := range procs {
		if p.cpu < 80 {
			continue
		}
		since, ok := s.busySince[p.pid]
		if !ok {
			since = now
		}
		next[p.pid] = since
		if d := now.Sub(since); d >= 5*time.Minute {
			bs = append(bs, busy{p, d})
		}
	}
	s.busySince = next
	sort.Slice(bs, func(i, j int) bool { return bs[i].dur > bs[j].dur })
	for i, b := range bs {
		if i == 3 {
			break
		}
		a = append(a, b.p.name+" が CPU "+itoa(uint32(b.p.cpu+0.5))+"% を "+itoa(uint32(b.dur.Minutes()))+"分使い続けている")
	}
	if r := ratio(snap.SwapUsed, snap.SwapTotal); r >= 0.9 {
		a = append(a, "コミット済みメモリが上限に近い（"+itoa(uint32(r*100))+"%）")
	}
	if snap.DiskTotal > 0 && (snap.DiskFree < 30<<30 || ratio(snap.DiskFree, snap.DiskTotal) < 0.1) {
		a = append(a, "ストレージの空きが少ない")
	}
	big := 0
	sorted := append([]proc(nil), procs...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].memory > sorted[j].memory })
	for _, p := range sorted {
		if p.memory < 4<<30 || big == 2 {
			break
		}
		a = append(a, p.name+" が1つで "+itoa(uint32(p.memory>>30))+"GB 以上使用中")
		big++
	}
	return a
}
