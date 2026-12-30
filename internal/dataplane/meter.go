package dataplane

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var statPattern = regexp.MustCompile(`^user>>>(.+)>>>traffic>>>(uplink|downlink)$`)

// usageLocation buckets monthly counters by UTC+8 calendar months so the
// ledger does not depend on the server's timezone database or local time.
var usageLocation = time.FixedZone("UTC+8", 8*3600)

const (
	maxStateBytes = 8 * 1024 * 1024
	maxStatsBytes = 32 * 1024 * 1024
)

type MeterOptions struct {
	StatePath string
	UsagePath string
	XrayBin   string
	Interval  time.Duration
	Once      bool
}

type stateFile struct {
	Users     []stateUser    `json:"users"`
	DataPlane stateDataPlane `json:"data_plane"`
	Xray      struct {
		RelayInbounds   []entryName `json:"relay_inbounds"`
		Routes          []entryName `json:"routes"`
		RealityInbounds []entryName `json:"reality_inbounds"`
	} `json:"xray"`
}

type entryName struct {
	Name string `json:"name"`
}

func (s *stateFile) relayEmails() map[string]bool {
	emails := make(map[string]bool, len(s.Xray.RelayInbounds))
	for _, entry := range s.Xray.RelayInbounds {
		emails["relay@"+entry.Name] = true
	}
	// Xray counters carry no inbound tag. Only policy levels can distinguish
	// a shared email from a regular user named "relay" on the same entry.
	delete(emails, "relay@hy2")
	for _, entry := range s.Xray.Routes {
		delete(emails, "relay@"+entry.Name)
	}
	for _, entry := range s.Xray.RealityInbounds {
		delete(emails, "relay@"+entry.Name)
	}
	return emails
}

type stateUser struct {
	Name       string `json:"name"`
	UUID       string `json:"uuid"`
	UsageEpoch string `json:"usage_epoch"`
}

type stateDataPlane struct {
	XrayAPIPort int `json:"xray_api_port"`
}

type usageLedger struct {
	Schema        int                         `json:"schema"`
	UpdatedAt     int64                       `json:"updated_at"`
	XrayStartedBy int64                       `json:"xray_started_by"`
	Raw           map[string]map[string]int64 `json:"raw"`
	Users         map[string]usageLedgerUser  `json:"users"`
}

type usageLedgerUser struct {
	UUID       string                     `json:"uuid"`
	UsageEpoch string                     `json:"usage_epoch"`
	Uplink     int64                      `json:"uplink"`
	Downlink   int64                      `json:"downlink"`
	Monthly    map[string]usageMonthEntry `json:"monthly,omitempty"`
}

type usageMonthEntry struct {
	Uplink   int64 `json:"uplink"`
	Downlink int64 `json:"downlink"`
}

type xrayStatsPayload struct {
	Stats []xrayStat `json:"stat"`
}

type xrayStat struct {
	Name  string      `json:"name"`
	Value json.Number `json:"value"`
}

type statsSnapshot struct {
	counters                map[string]int64
	startedAfter, startedBy int64
}

type statsQuery func(context.Context, string, int) (statsSnapshot, error)

type cappedBuffer struct {
	buffer bytes.Buffer
	limit  int
}

func (writer *cappedBuffer) Write(value []byte) (int, error) {
	remaining := writer.limit - writer.buffer.Len()
	if remaining <= 0 {
		return 0, errors.New("Xray stats output is too large")
	}
	if len(value) > remaining {
		_, _ = writer.buffer.Write(value[:remaining])
		return remaining, errors.New("Xray stats output is too large")
	}
	return writer.buffer.Write(value)
}

// RunMeter commits usage deltas and their cumulative Xray baseline together.
func RunMeter(ctx context.Context, options MeterOptions) error {
	if options.StatePath == "" || options.UsagePath == "" || options.XrayBin == "" {
		return errors.New("meter paths must not be empty")
	}
	if options.Interval <= 0 {
		return errors.New("meter interval must be positive")
	}
	for {
		err := scrapeUsage(ctx, options, queryStats)
		if options.Once {
			return err
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "etxr-meter: %v\n", err)
		}
		timer := time.NewTimer(options.Interval)
		select {
		case <-timer.C:
		case <-ctx.Done():
			if !timer.Stop() {
				<-timer.C
			}
			return nil
		}
	}
}

func queryStats(parent context.Context, xrayBin string, port int) (statsSnapshot, error) {
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	server := fmt.Sprintf("--server=127.0.0.1:%d", port)
	call := func(method string, response any, args ...string) error {
		command := exec.CommandContext(ctx, xrayBin, append([]string{"api", method, server}, args...)...)
		output := &cappedBuffer{limit: maxStatsBytes}
		command.Stdout = output
		if err := command.Run(); err != nil {
			return fmt.Errorf("Xray %s: %w", method, err)
		}
		if err := json.Unmarshal(output.buffer.Bytes(), response); err != nil {
			return fmt.Errorf("decode Xray %s: %w", method, err)
		}
		return nil
	}

	// Xray reports whole seconds and omits zero values. Reject snapshots
	// when the two uptime samples imply disjoint start times.
	var before, after struct {
		NumGoroutine uint32
		Uptime       uint32
	}
	if err := call("statssys", &before); err != nil {
		return statsSnapshot{}, err
	}
	startedBy := time.Now().Unix() - int64(before.Uptime)
	var payload *xrayStatsPayload
	if err := call("statsquery", &payload, "-pattern", "user>>>", "-reset=false"); err != nil {
		return statsSnapshot{}, err
	}
	now := time.Now().Unix()
	if err := call("statssys", &after); err != nil {
		return statsSnapshot{}, err
	}
	if before.NumGoroutine == 0 || after.NumGoroutine == 0 || payload == nil {
		return statsSnapshot{}, errors.New("invalid Xray stats response")
	}
	startedAfter := now - int64(after.Uptime) - 1
	if startedAfter > startedBy {
		return statsSnapshot{}, errors.New("Xray restarted during stats query")
	}
	values := make(map[string]int64, len(payload.Stats))
	for _, item := range payload.Stats {
		if _, duplicate := values[item.Name]; item.Name == "" || duplicate {
			return statsSnapshot{}, errors.New("invalid Xray counter name")
		}
		var value int64
		if item.Value != "" {
			var err error
			value, err = item.Value.Int64()
			if err != nil || value < 0 {
				return statsSnapshot{}, errors.New("invalid Xray counter value")
			}
		}
		values[item.Name] = value
	}
	return statsSnapshot{counters: values, startedAfter: startedAfter, startedBy: startedBy}, nil
}

func scrapeUsage(ctx context.Context, options MeterOptions, query statsQuery) error {
	lock, err := acquireFileLock(options.UsagePath + ".lock")
	if err != nil {
		return fmt.Errorf("lock usage ledger: %w", err)
	}
	defer lock.Close()

	var state stateFile
	if err := readJSONLimited(options.StatePath, maxStateBytes, &state); err != nil {
		return fmt.Errorf("decode state: %w", err)
	}
	ledger, err := readLedger(options.UsagePath)
	if err != nil {
		return err
	}
	users := make(map[string]usageLedgerUser, len(state.Users))
	reset := make(map[string]bool)
	for _, user := range state.Users {
		if user.Name == "" || user.UUID == "" {
			return errors.New("state contains an invalid usage user")
		}
		if _, exists := users[user.Name]; exists {
			return fmt.Errorf("state contains duplicate user %q", user.Name)
		}
		current, exists := ledger.Users[user.Name]
		if !exists || current.UUID != user.UUID || current.UsageEpoch != user.UsageEpoch {
			// A replacement identity starts at its first successful snapshot.
			// A genuinely new user has no earlier counters to discard.
			reset[user.Name] = exists
			current = usageLedgerUser{UUID: user.UUID, UsageEpoch: user.UsageEpoch}
		}
		current.Uplink = max(0, current.Uplink)
		current.Downlink = max(0, current.Downlink)
		users[user.Name] = current
	}

	port := state.DataPlane.XrayAPIPort
	if port == 0 {
		port = 18182
	}
	snapshot, err := query(ctx, options.XrayBin, port)
	if err != nil {
		return err
	}
	now := time.Now()
	month := usageMonthKey(now)
	previous := ledger.Raw["xray"]
	if snapshot.startedAfter > ledger.XrayStartedBy {
		previous = nil
	}
	relayEmails := state.relayEmails()
	for statName, value := range snapshot.counters {
		match := statPattern.FindStringSubmatch(statName)
		if match == nil || relayEmails[match[1]] {
			continue
		}
		username, _, _ := strings.Cut(match[1], "@")
		current, exists := users[username]
		if !exists || reset[username] {
			continue
		}
		if baseline := previous[statName]; value >= baseline {
			value -= baseline
		}
		if value == 0 {
			continue
		}
		if match[2] == "uplink" {
			current.Uplink = saturatingAdd(current.Uplink, value)
			current.addMonthly(month, value, 0)
		} else {
			current.Downlink = saturatingAdd(current.Downlink, value)
			current.addMonthly(month, 0, value)
		}
		users[username] = current
	}
	ledger.Users = users
	ledger.Raw["xray"] = snapshot.counters
	ledger.XrayStartedBy = snapshot.startedBy
	ledger.UpdatedAt = now.Unix()
	if err := atomicJSON(options.UsagePath, ledger); err != nil {
		return fmt.Errorf("write usage ledger: %w", err)
	}
	return nil
}

func readLedger(path string) (usageLedger, error) {
	ledger := usageLedger{
		Schema: 1,
		Raw:    make(map[string]map[string]int64),
		Users:  make(map[string]usageLedgerUser),
	}
	if err := readJSONLimited(path, maxStateBytes, &ledger); errors.Is(err, os.ErrNotExist) {
		return ledger, nil
	} else if err != nil {
		return ledger, fmt.Errorf("decode usage ledger: %w", err)
	}
	if ledger.Schema == 0 {
		ledger.Schema = 1
	}
	if ledger.Raw == nil {
		ledger.Raw = make(map[string]map[string]int64)
	}
	if ledger.Users == nil {
		ledger.Users = make(map[string]usageLedgerUser)
	}
	return ledger, nil
}

func readJSONLimited(path string, limit int64, destination interface{}) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	decoder := json.NewDecoder(io.LimitReader(file, limit+1))
	decoder.UseNumber()
	if err := decoder.Decode(destination); err != nil {
		return err
	}
	var trailing interface{}
	if err := decoder.Decode(&trailing); !errors.Is(err, io.EOF) {
		if err == nil {
			return errors.New("trailing JSON value")
		}
		return err
	}
	return nil
}

func usageMonthKey(moment time.Time) string {
	return moment.In(usageLocation).Format("2006-01")
}

func (user *usageLedgerUser) addMonthly(month string, uplink, downlink int64) {
	if user.Monthly == nil {
		user.Monthly = make(map[string]usageMonthEntry)
	}
	entry := user.Monthly[month]
	entry.Uplink = saturatingAdd(entry.Uplink, uplink)
	entry.Downlink = saturatingAdd(entry.Downlink, downlink)
	user.Monthly[month] = entry
}

func saturatingAdd(left, right int64) int64 {
	if right > 0 && left > int64(^uint64(0)>>1)-right {
		return int64(^uint64(0) >> 1)
	}
	return left + right
}

func atomicJSON(path string, value interface{}) error {
	directory := filepath.Dir(path)
	if err := os.MkdirAll(directory, 0700); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(directory, filepath.Base(path)+".")
	if err != nil {
		return err
	}
	temporaryName := temporary.Name()
	defer os.Remove(temporaryName)
	if err := temporary.Chmod(0600); err != nil {
		temporary.Close()
		return err
	}
	encoder := json.NewEncoder(temporary)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Sync(); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	if err := replaceFile(temporaryName, path); err != nil {
		return err
	}
	return syncDirectory(directory)
}
