package main

//go:generate ./scripts/gen-bpf.sh

import (
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"time"

	"github.com/cilium/ebpf"
	_ "github.com/cilium/ebpf"
	"github.com/cilium/ebpf/link"
	"github.com/cilium/ebpf/rlimit"
)

func main() {
	flag.Parse()
	args := flag.Args()

	if len(args) < 1 {
		log.Fatalf("Usage: %s [interface]\n", os.Args[0])
	}

	ifname := args[0]

	if err := rlimit.RemoveMemlock(); err != nil {
		log.Fatal("Removing memlock:", err)
	}

	var objs xdp_soft_rssObjects
	if err := loadXdp_soft_rssObjects(&objs, nil); err != nil {
		log.Fatal("Loading eBPF objects:", err)
	}
	defer objs.Close()

	var val xdp_soft_rssBpfCpumapVal
	val.Qsize = 4096
	val.BpfProg.Fd = int32(objs.XdpOnCpu.FD())

	cpuMapInfo, err := objs.CpuMap.Info()
	if err != nil {
		log.Fatal("CpuMap.Info error:", err)
	}

	cpuCount := int(cpuMapInfo.MaxEntries)
	if cpuCount <= 0 {
		log.Fatalf("CpuMap has invalid MaxEntries: %d", cpuMapInfo.MaxEntries)
	}

	for cpu := range cpuCount {
		key := int32(cpu)
		if err := objs.CpuMap.Update(key, &val, ebpf.UpdateAny); err != nil {
			log.Fatal("CpuMap.Update error:", err)
		}
	}

	iface, err := net.InterfaceByName(ifname)
	if err != nil {
		log.Fatalf("Getting interface %s: %s", ifname, err)
	}

	link, err := link.AttachXDP(link.XDPOptions{
		Program:   objs.XdpProg,
		Interface: iface.Index,
	})
	if err != nil {
		log.Fatal("Attaching XDP:", err)
	}
	defer link.Close()

	tick := time.Tick(time.Second)
	stop := make(chan os.Signal, 5)
	signal.Notify(stop, os.Interrupt)

	var prevRemote []uint64
	var prevLines int
	lastRender := time.Now()

	for {
		select {
		case <-tick:
			now := time.Now()
			remoteKey := uint32(0)
			remoteValues := make([]uint64, cpuCount)
			err := objs.RemoteCpu.Lookup(&remoteKey, &remoteValues)
			if err != nil {
				log.Fatal("RemoteCpu Lookup failed:", err)
			}

			n := min(cpuCount, len(remoteValues))
			remoteValues = remoteValues[:n]

			prevLines = printRemoteDeltas(prevRemote, remoteValues, prevLines, now.Sub(lastRender), now)
			prevRemote = remoteValues
			lastRender = now
		case <-stop:
			log.Println("Received signal, exitting..")
			return
		}
	}
}

func renderBar(delta, max uint64, width int) string {
	if max == 0 || width == 0 {
		return ""
	}
	length := int(delta * uint64(width) / max)
	if delta > 0 && length == 0 {
		length = 1
	}
	return strings.Repeat("#", length)
}

func diff(prev, current uint64) uint64 {
	if current >= prev {
		return current - prev
	}
	return current
}

func printRemoteDeltas(prev, current []uint64, prevLines int, interval time.Duration, now time.Time) int {
	// Ensure prev slice is comparable in length to current.
	firstRender := len(prev) == 0
	if firstRender {
		prev = current
	} else if len(prev) != len(current) {
		prev = make([]uint64, len(current))
	}

	// Move cursor up to redraw the previous output in place.
	if prevLines > 0 {
		fmt.Printf("\033[%dA\r", prevLines)
	}

	maxDelta := uint64(0)
	totalDelta := uint64(0)
	total := uint64(0)
	for i := range current {
		d := diff(prev[i], current[i])
		totalDelta += d
		total += current[i]
		if d > maxDelta {
			maxDelta = d
		}
	}
	if maxDelta == 0 {
		maxDelta = 1 // avoid division by zero in renderBar
	}

	barWidth := pickBarWidth()
	lines := 0

	fmt.Printf("\033[2K[%s] interval %.1fs\n", now.Format("15:04:05"), interval.Seconds())
	fmt.Printf("\033[2Kunits: pkts (delta/total) | total delta %s | total %s\n", humanize(totalDelta), humanize(total))
	lines += 2

	for i := range current {
		delta := diff(prev[i], current[i])
		bar := renderBar(delta, maxDelta, barWidth)
		fmt.Printf("\033[2KCPU %02d: %8s %8s | %-*s\n",
			i, humanize(delta), humanize(current[i]), barWidth, bar)
		lines++
	}

	fmt.Println("\033[2K")
	lines++

	return lines
}

func humanize(v uint64) string {
	switch {
	case v >= 1_000_000_000:
		return fmt.Sprintf("%.1fG", float64(v)/1e9)
	case v >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(v)/1e6)
	case v >= 1_000:
		return fmt.Sprintf("%.1fk", float64(v)/1e3)
	default:
		return fmt.Sprintf("%d", v)
	}
}

func pickBarWidth() int {
	cols := 0
	if c := os.Getenv("COLUMNS"); c != "" {
		if v, err := strconv.Atoi(c); err == nil && v > 0 {
			cols = v
		}
	}
	if cols == 0 {
		cols = 100
	}

	// Base label width approximates the non-bar portion of a CPU line.
	baseLabel := len(fmt.Sprintf("CPU %02d: %8s %8s | ", 0, "9999.9M", "9999.9M"))
	barWidth := max(cols-baseLabel, 10)
	return barWidth
}
