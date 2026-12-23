package main

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"syscall"
)

func cpu() int64 {
	var u syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &u)
	return u.Utime.Nano() + u.Stime.Nano()
}
func main() {
	for _, pair := range [][2]int{{450, 100}, {200, 6000}, {200, 400}, {250, 200}} {
		packet := []byte(`{"seq":42,"lat":52.5,"lon":13.4,"data":"` + strings.Repeat("x", pair[0]-42) + `"}`)
		n := 1
		if pair[1] == 6000 {
			n = 50
		}
		cards := make([]map[string]any, n)
		for i := range cards {
			cards[i] = map[string]any{"id": i + 10, "lat": 52.5, "lon": 13.4, "data": strings.Repeat("x", pair[1]/n-42)}
		}
		out, _ := json.Marshal(cards)
		var times []int
		for run := 0; run < 5; run++ {
			start := cpu()
			for i := 0; i < 10000; i++ {
				var p map[string]any
				if json.Unmarshal(packet, &p) != nil {
					panic("json")
				}
				json.Marshal(cards)
			}
			times = append(times, int((cpu()-start)/10000))
		}
		sort.Ints(times)
		fmt.Printf("%d B in, %d B out: median %.1f us CPU\n", len(packet), len(out), float64(times[2])/1000)
	}
}
