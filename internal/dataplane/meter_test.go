package dataplane

import (
	"context"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestScrapeUsageAggregatesAndResets(t *testing.T) {
	t.Parallel()
	directory := t.TempDir()
	statePath := filepath.Join(directory, "state.json")
	usagePath := filepath.Join(directory, "usage.json")
	state := map[string]interface{}{
		"users": []map[string]interface{}{{
			"name": "alice", "uuid": "uuid-1", "usage_epoch": "epoch-1",
		}, {
			"name": "relay", "uuid": "uuid-2", "usage_epoch": "epoch-1",
		}},
		"data_plane": map[string]interface{}{"xray_api_port": 19191},
	}
	writeTestJSON(t, statePath, state)

	const up = "user>>>alice@hk>>>traffic>>>uplink"
	const down = "user>>>alice@hy2>>>traffic>>>downlink"
	const other = "user>>>relay@hy2>>>traffic>>>uplink"
	values := map[string]int64{
		up: 1000, down: 2000, other: 500,
		"user>>>alice@hk>>>traffic>>>invalid": 500,
	}
	start := int64(100)
	query := func(_ context.Context, binary string, port int) (statsSnapshot, error) {
		if binary != "fake-xray" || port != 19191 {
			t.Fatalf("unexpected query %q port %d", binary, port)
		}
		return statsSnapshot{counters: values, startedAfter: start - 1, startedBy: start}, nil
	}
	options := MeterOptions{
		StatePath: statePath,
		UsagePath: usagePath,
		XrayBin:   "fake-xray",
		Interval:  time.Second,
		Once:      true,
	}
	scrape := func() usageLedger {
		t.Helper()
		if err := scrapeUsage(context.Background(), options, query); err != nil {
			t.Fatal(err)
		}
		return readTestLedger(t, usagePath)
	}
	scrape()
	ledger := scrape()
	if ledger.Users["alice"].Uplink != 1000 ||
		ledger.Users["alice"].Downlink != 2000 {
		t.Fatalf("unexpected ledger: %#v", ledger)
	}
	month := usageMonthKey(time.Now())
	monthly, exists := ledger.Users["alice"].Monthly[month]
	if !exists || monthly.Uplink != 1000 || monthly.Downlink != 2000 {
		t.Fatalf("unexpected monthly bucket %q: %#v", month, ledger.Users["alice"].Monthly)
	}
	if ledger.Users["relay"].Uplink != 500 {
		t.Fatal("ordinary user named relay was not counted")
	}
	values[up], values[down] = 1050, 10
	values["user>>>alice@hy2>>>traffic>>>uplink"] = 30
	if got := scrape().Users["alice"]; got.Uplink != 1080 || got.Downlink != 2010 {
		t.Fatalf("incorrect per-counter deltas: %#v", got)
	}
	start += 60
	values[up] = 2000
	if got := scrape().Users["alice"]; got.Uplink != 3110 || got.Downlink != 2020 {
		t.Fatalf("new Xray instance reused old baselines: %#v", got)
	}

	state["users"].([]map[string]interface{})[0]["usage_epoch"] = "epoch-2"
	writeTestJSON(t, statePath, state)
	values[up], values[other] = 2300, 600
	reset := scrape()
	if got := reset.Users["alice"]; got.UsageEpoch != "epoch-2" ||
		got.Uplink != 0 || got.Downlink != 0 || len(got.Monthly) != 0 {
		t.Fatalf("new epoch inherited traffic: %#v", got)
	}
	if got := reset.Users["relay"].Uplink; got != 1100 {
		t.Fatalf("reset affected another user: %d", got)
	}
	values[up], values[down] = 2305, 20
	if got := scrape().Users["alice"]; got.Uplink != 5 || got.Downlink != 10 ||
		got.Monthly[month] != (usageMonthEntry{Uplink: 5, Downlink: 10}) {
		t.Fatalf("wrong new epoch delta: %#v", got)
	}
	state["users"].([]map[string]interface{})[0]["uuid"] = "uuid-3"
	writeTestJSON(t, statePath, state)
	values[up]++
	if got := scrape().Users["alice"]; got.UUID != "uuid-3" || got.Uplink != 0 || got.Downlink != 0 {
		t.Fatalf("replacement user inherited traffic: %#v", got)
	}
}

func TestUsageMonthKeyUsesUTC8(t *testing.T) {
	t.Parallel()
	// 2026-09-30 20:00 UTC is already 2026-10-01 04:00 in UTC+8.
	boundary := time.Date(2026, 9, 30, 20, 0, 0, 0, time.UTC)
	if got := usageMonthKey(boundary); got != "2026-10" {
		t.Fatalf("UTC+8 boundary got %q", got)
	}
	// 2026-09-30 10:00 UTC (18:00 UTC+8) stays in September.
	before := time.Date(2026, 9, 30, 10, 0, 0, 0, time.UTC)
	if got := usageMonthKey(before); got != "2026-09" {
		t.Fatalf("before UTC+8 boundary got %q", got)
	}
}

func TestScrapeUsagePreservesLedgerWhenXrayFails(t *testing.T) {
	t.Parallel()
	directory := t.TempDir()
	statePath := filepath.Join(directory, "state.json")
	usagePath := filepath.Join(directory, "usage.json")
	writeTestJSON(t, statePath, map[string]interface{}{
		"users": []map[string]interface{}{{
			"name": "alice", "uuid": "uuid-1", "usage_epoch": "epoch-1",
		}},
	})
	writeTestJSON(t, usagePath, usageLedger{
		Schema: 1,
		Raw:    map[string]map[string]int64{"xray": {"old": 1}},
		Users: map[string]usageLedgerUser{
			"alice": {UUID: "uuid-1", UsageEpoch: "epoch-1", Uplink: 12, Downlink: 34},
		},
	})
	options := MeterOptions{
		StatePath: statePath, UsagePath: usagePath, XrayBin: filepath.Join(directory, "missing"),
		Interval: time.Second, Once: true,
	}
	if err := RunMeter(context.Background(), options); err == nil {
		t.Fatal("one-shot meter succeeded after failed query")
	}
	ledger := readTestLedger(t, usagePath)
	if ledger.UpdatedAt != 0 || ledger.Raw["xray"]["old"] != 1 ||
		ledger.Users["alice"].Uplink != 12 || ledger.Users["alice"].Downlink != 34 {
		t.Fatalf("counters changed after failed query: %#v", ledger.Users["alice"])
	}
}

func TestScrapeUsageRetriesUncommittedDelta(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	opts := MeterOptions{StatePath: filepath.Join(dir, "state.json"), UsagePath: filepath.Join(dir, "usage.json")}
	writeTestJSON(t, opts.StatePath, stateFile{Users: []stateUser{{Name: "alice", UUID: "id"}}})
	const name = "user>>>alice@hk>>>traffic>>>uplink"
	count := int64(10)
	query := func(context.Context, string, int) (statsSnapshot, error) {
		return statsSnapshot{counters: map[string]int64{name: count}}, nil
	}
	ctx := context.Background()
	if err := scrapeUsage(ctx, opts, query); err != nil {
		t.Fatal(err)
	}
	count = 30
	// Prevent the atomic rename after the ledger has been read.
	backup := filepath.Join(dir, "previous")
	err := scrapeUsage(ctx, opts, func(ctx context.Context, bin string, port int) (statsSnapshot, error) {
		if err := os.Rename(opts.UsagePath, backup); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(opts.UsagePath, 0700); err != nil {
			t.Fatal(err)
		}
		return query(ctx, bin, port)
	})
	if err == nil {
		t.Fatal("commit unexpectedly succeeded")
	}
	if err := os.Remove(opts.UsagePath); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(backup, opts.UsagePath); err != nil {
		t.Fatal(err)
	}
	count = 45
	if err := scrapeUsage(ctx, opts, query); err != nil {
		t.Fatal(err)
	}
	if got := readTestLedger(t, opts.UsagePath); got.Users["alice"].Uplink != 45 || got.Raw["xray"][name] != 45 {
		t.Fatalf("incorrect retry: %#v", got)
	}
}

func TestSaturatingAdd(t *testing.T) {
	t.Parallel()
	if got := saturatingAdd(math.MaxInt64-2, 10); got != math.MaxInt64 {
		t.Fatalf("got %d", got)
	}
	if got := saturatingAdd(10, 20); got != 30 {
		t.Fatalf("got %d", got)
	}
}

func writeTestJSON(t *testing.T, path string, value interface{}) {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
}

func readTestLedger(t *testing.T, path string) usageLedger {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var ledger usageLedger
	if err := json.Unmarshal(data, &ledger); err != nil {
		t.Fatal(err)
	}
	return ledger
}
