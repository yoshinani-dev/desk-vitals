//go:build windows

// desk-vitals-agent は、Windows の CPU・メモリ・空き容量と、重いプロセス・Claude Code / Codex のセッションを
// Tailscale の中にいる Mac の Desk Vitals へ JSON で返す常駐プログラム。
//
//   - Tailscale のアドレス（100.64.0.0/10）の 47800 番にだけ待ち受ける。LAN やインターネットからは届かない
//   - 値は聞かれたときにだけ測る（Mac が見ている間は8秒に1回ほど）。聞かれなければ何もしない
//   - ダブルクリックすると %LOCALAPPDATA%\DeskVitals に自分を置き、ログイン時に起動するよう登録して起動する
//   - 外すときは `desk-vitals-agent.exe uninstall`
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	port    = 47800
	runName = "DeskVitalsAgent"
	exeName = "desk-vitals-agent.exe"
)

func installDir() string { return filepath.Join(os.Getenv("LOCALAPPDATA"), "DeskVitals") }

func main() {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "uninstall":
			uninstall()
			return
		case "once": // 1回だけ測って JSON を書く（動作確認用。2秒あけて CPU を測る）
			s := newSampler()
			s.snapshot()
			time.Sleep(2 * time.Second)
			b, _ := json.MarshalIndent(s.snapshot(), "", "  ")
			name := filepath.Join(os.TempDir(), "desk-vitals-once.json")
			if err := os.WriteFile(name, b, 0o644); err != nil {
				messageBox("書けませんでした: "+err.Error(), mbOK|mbIconWarning)
				return
			}
			messageBox("測った値を書きました:\n"+name, mbOK|mbIconInfo)
			return
		case "serve":
			serve()
			return
		}
	}
	self, _ := os.Executable()
	if !strings.EqualFold(filepath.Dir(self), installDir()) {
		install(self)
		return
	}
	serve()
}

// MARK: - 入れる・外す

func install(self string) {
	if messageBox("Desk Vitals のエージェントを入れますか？\n\n"+
		"・"+installDir()+" に置き、ログイン時に起動するよう登録します\n"+
		"・Tailscale の中だけに、この PC の CPU・メモリ・空き容量と、重いプロセス・セッションの値を見せます\n"+
		"・外すときは、コマンドプロンプトで "+exeName+" uninstall", mbYesNo|mbIconInfo) != idYes {
		return
	}
	stopOthers()
	dir := installDir()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		messageBox("フォルダを作れませんでした: "+err.Error(), mbOK|mbIconWarning)
		return
	}
	dst := filepath.Join(dir, exeName)
	if err := copyFile(self, dst); err != nil {
		messageBox("コピーできませんでした: "+err.Error(), mbOK|mbIconWarning)
		return
	}
	if err := setRunValue(runName, `"`+dst+`" serve`); err != nil {
		messageBox("ログイン時の起動を登録できませんでした: "+err.Error(), mbOK|mbIconWarning)
		return
	}
	cmd := exec.Command(dst, "serve")
	if err := cmd.Start(); err != nil {
		messageBox("起動できませんでした: "+err.Error(), mbOK|mbIconWarning)
		return
	}
	ip := tailscaleIPv4()
	msg := "入れました。\n\n"
	if ip == "" {
		msg += "Tailscale のアドレスが見つかりません。Tailscale にログインすると、自動で待ち受けを始めます。"
	} else {
		msg += fmt.Sprintf("%s:%d で待ち受けます。\nWindows のファイアウォールの確認が出たら「許可」を押してください。", ip, port)
	}
	messageBox(msg, mbOK|mbIconInfo)
}

func uninstall() {
	deleteRunValue(runName)
	stopOthers()
	messageBox("ログイン時の起動を外し、動いていたエージェントを止めました。\n"+
		installDir()+" のフォルダは手で消してください。", mbOK|mbIconInfo)
}

// stopOthers は、自分以外の desk-vitals-agent.exe を止める（入れ直し・外すとき）
func stopOthers() {
	snap, err := syscall.CreateToolhelp32Snapshot(th32csSnapProcess, 0)
	if err != nil {
		return
	}
	defer syscall.CloseHandle(snap)
	var e syscall.ProcessEntry32
	e.Size = uint32(unsafeSizeofEntry)
	me := uint32(os.Getpid())
	for err = syscall.Process32First(snap, &e); err == nil; err = syscall.Process32Next(snap, &e) {
		if e.ProcessID == me || !strings.EqualFold(syscall.UTF16ToString(e.ExeFile[:]), exeName) {
			continue
		}
		if h, err := syscall.OpenProcess(processTerminate, false, e.ProcessID); err == nil {
			syscall.TerminateProcess(h, 0)
			syscall.CloseHandle(h)
		}
	}
}

func copyFile(src, dst string) error {
	if strings.EqualFold(src, dst) {
		return nil
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

// MARK: - 待ち受け

func isTailscale(ip net.IP) bool {
	v4 := ip.To4()
	return v4 != nil && v4[0] == 100 && v4[1]&0xC0 == 64
}

func tailscaleIPv4() string {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return ""
	}
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok && isTailscale(n.IP) {
			return n.IP.To4().String()
		}
	}
	return ""
}

func serve() {
	logf, err := os.OpenFile(filepath.Join(installDir(), "agent.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err == nil {
		log.SetOutput(logf)
	}
	s := newSampler()
	mux := http.NewServeMux()
	mux.HandleFunc("/vitals", func(w http.ResponseWriter, r *http.Request) {
		host, _, _ := net.SplitHostPort(r.RemoteAddr)
		if ip := net.ParseIP(host); ip == nil || !isTailscale(ip) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		b, err := json.Marshal(s.cached())
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(b)
	})
	// Tailscale のアドレスはログインし直すと付いたり変わったりするので、30秒ごとに見直して待ち受け直す
	for {
		ip := tailscaleIPv4()
		if ip == "" {
			time.Sleep(30 * time.Second)
			continue
		}
		ln, err := net.Listen("tcp4", fmt.Sprintf("%s:%d", ip, port))
		if err != nil {
			log.Printf("listen %s: %v", ip, err)
			time.Sleep(30 * time.Second)
			continue
		}
		log.Printf("listening on %s:%d", ip, port)
		srv := &http.Server{Handler: mux, ReadTimeout: 5 * time.Second, WriteTimeout: 10 * time.Second}
		done := make(chan struct{})
		go func() { srv.Serve(ln); close(done) }()
	watch:
		for {
			select {
			case <-done:
				break watch
			case <-time.After(30 * time.Second):
				if tailscaleIPv4() != ip {
					srv.Close()
					<-done
					break watch
				}
			}
		}
	}
}

// MARK: - 測る

// cached は、4秒以内に測った値があればそれを返す（Mac が複数台で見ていても測る回数を増やさない）
var cacheMu sync.Mutex
var cacheAt time.Time
var cacheSnap *Snapshot

func (s *sampler) cached() *Snapshot {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	if cacheSnap == nil || time.Since(cacheAt) > 4*time.Second {
		cacheSnap = s.snapshot()
		cacheAt = time.Now()
	}
	return cacheSnap
}
