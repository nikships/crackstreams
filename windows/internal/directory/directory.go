package directory

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	_ "time/tzdata"

	"github.com/nikships/crackstreams/windows/internal/netclient"
)

const (
	DefaultHomeURL     = "https://nbafire.net/"
	LiveWindow         = 4 * time.Hour
	LinkLeadTime       = 1 * time.Hour
	EventCacheLifetime = 2 * time.Minute
)

type League struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	URL  string `json:"url"`
	Logo string `json:"logo,omitempty"`
}

type EventStatus string

const (
	StatusLive         EventStatus = "live"
	StatusStartingSoon EventStatus = "startingSoon"
	StatusUpcoming     EventStatus = "upcoming"
	StatusEarlier      EventStatus = "earlier"
	StatusChannel      EventStatus = "channel"
	StatusUnscheduled  EventStatus = "unscheduled"
)

type Event struct {
	ID        string      `json:"id"`
	Title     string      `json:"title"`
	URL       string      `json:"url"`
	Day       string      `json:"day,omitempty"`
	StartText string      `json:"startText,omitempty"`
	StartUnix *int64      `json:"startUnix,omitempty"`
	Status    EventStatus `json:"status"`
}

func (e Event) StatusAt(now time.Time) EventStatus {
	lowered := strings.ToLower(e.Title)
	if strings.Contains(lowered, "24/7") || strings.HasSuffix(lowered, " network") {
		return StatusChannel
	}
	if e.StartUnix == nil {
		return StatusUnscheduled
	}
	start := time.Unix(*e.StartUnix, 0)
	if !now.Before(start) {
		if now.Before(start.Add(LiveWindow)) {
			return StatusLive
		}
		return StatusEarlier
	}
	if start.Sub(now) <= LinkLeadTime {
		return StatusStartingSoon
	}
	return StatusUpcoming
}

var (
	reComment       = regexp.MustCompile(`(?s)<!--.*?-->`)
	reTags          = regexp.MustCompile(`(?s)<[^>]+>`)
	reSpaces        = regexp.MustCompile(`\s+`)
	reAnchor        = regexp.MustCompile(`(?is)<a\b([^>]*)>(.*?)</a>`)
	reHref          = regexp.MustCompile(`(?is)\bhref\s*=\s*["']([^"']+)["']`)
	reHeading3      = regexp.MustCompile(`(?is)<h3\b[^>]*>(.*?)</h3>`)
	reParagraph     = regexp.MustCompile(`(?is)<p\b[^>]*>(.*?)</p>`)
	reEventTime     = regexp.MustCompile(`^([A-Za-z]+ \d{1,2}, \d{4}),?\s*(\d{1,2}:\d{2})\s*([AaPp][Mm])\s*(?:\(?([A-Za-z]{2,4})\)?)?`)
	reNumericEntity = regexp.MustCompile(`(?i)&#(x?[0-9a-f]+);`)
)

var namedZones = map[string]string{
	"ET":  "America/New_York",
	"EST": "America/New_York",
	"EDT": "America/New_York",
	"CT":  "America/Chicago",
	"CST": "America/Chicago",
	"CDT": "America/Chicago",
	"MT":  "America/Denver",
	"MST": "America/Denver",
	"MDT": "America/Denver",
	"PT":  "America/Los_Angeles",
	"PST": "America/Los_Angeles",
	"PDT": "America/Los_Angeles",
	"UTC": "UTC",
	"GMT": "GMT",
}

// NBALeague is the only league: the site lists a single sport.
func NBALeague(home *url.URL) League {
	return League{ID: home.String(), Name: "NBA", URL: home.String()}
}

// ParseEvents reads game cards such as
// <a href="/event/a-vs-b"><h3>A vs B</h3><p>December 14, 2026, 8:00 PM (ET)</p></a>.
func ParseEvents(html string, base *url.URL, now time.Time) []Event {
	if base == nil {
		return nil
	}
	cleaned := reComment.ReplaceAllString(html, "")
	seen := make(map[string]bool)
	var events []Event

	for _, m := range reAnchor.FindAllStringSubmatch(cleaned, -1) {
		hrefMatch := reHref.FindStringSubmatch(m[1])
		if len(hrefMatch) < 2 {
			continue
		}
		u := siteURL(hrefMatch[1], base, "/event/")
		if u == nil || seen[u.String()] {
			continue
		}
		var title string
		if tm := reHeading3.FindStringSubmatch(m[2]); len(tm) >= 2 {
			title = plainText(tm[1])
		}
		if title == "" {
			continue
		}
		seen[u.String()] = true

		ev := Event{ID: u.String(), Title: title, URL: u.String()}
		if pm := reParagraph.FindStringSubmatch(m[2]); len(pm) >= 2 {
			if day, clock, ok := eventTime(plainText(pm[1])); ok {
				ev.Day = day
				ev.StartText = clock
				if t := StartDate(day, clock); t != nil {
					unix := t.Unix()
					ev.StartUnix = &unix
				}
			}
		}
		ev.Status = ev.StatusAt(now)
		events = append(events, ev)
	}
	return events
}

// eventTime splits "December 14, 2026, 8:00 PM (ET)" into a weekday heading and "8:00 PM ET".
func eventTime(detail string) (day string, clock string, ok bool) {
	m := reEventTime.FindStringSubmatch(detail)
	if len(m) < 5 {
		return "", "", false
	}
	date, err := time.Parse("January 2, 2006", m[1])
	if err != nil {
		return "", "", false
	}
	zone := "ET"
	if m[4] != "" {
		zone = strings.ToUpper(m[4])
	}
	return date.Format("Monday, January 2, 2006"), m[2] + " " + strings.ToUpper(m[3]) + " " + zone, true
}

func StartDate(day string, timeStr string) *time.Time {
	day = strings.TrimSpace(day)
	parts := strings.Fields(timeStr)
	if day == "" || len(parts) == 0 {
		return nil
	}
	loc, err := time.LoadLocation("America/New_York")
	if err != nil {
		loc = time.FixedZone("EST", -5*3600)
	}
	last := strings.ToUpper(parts[len(parts)-1])
	if zoneID, ok := namedZones[last]; ok {
		if namedLoc, err := time.LoadLocation(zoneID); err == nil {
			loc = namedLoc
			parts = parts[:len(parts)-1]
		}
	}
	if len(parts) == 0 {
		return nil
	}
	combined := day + " " + strings.Join(parts, " ")
	parsed, err := time.ParseInLocation("Monday, January 2, 2006 3:04 PM", combined, loc)
	if err != nil {
		return nil
	}
	utc := parsed.UTC()
	return &utc
}

func siteURL(href string, base *url.URL, prefix string) *url.URL {
	u := webURL(href, base)
	if u == nil {
		return nil
	}
	if siteHost(u) != siteHost(base) {
		return nil
	}
	if !strings.HasPrefix(strings.ToLower(u.Path), prefix) {
		return nil
	}
	return u
}

func webURL(raw string, base *url.URL) *url.URL {
	cleaned := strings.TrimSpace(decodeEntities(raw))
	if cleaned == "" {
		return nil
	}
	parsed, err := url.Parse(cleaned)
	if err != nil {
		return nil
	}
	resolved := base.ResolveReference(parsed)
	scheme := strings.ToLower(resolved.Scheme)
	if (scheme != "http" && scheme != "https") || resolved.Hostname() == "" || resolved.User != nil {
		return nil
	}
	return resolved
}

func siteHost(u *url.URL) string {
	h := strings.ToLower(u.Hostname())
	return strings.TrimPrefix(h, "www.")
}

func plainText(html string) string {
	stripped := reTags.ReplaceAllString(html, " ")
	decoded := decodeEntities(stripped)
	return strings.TrimSpace(reSpaces.ReplaceAllString(decoded, " "))
}

func decodeEntities(text string) string {
	if !strings.Contains(text, "&") {
		return text
	}
	replacer := strings.NewReplacer(
		"&quot;", `"`,
		"&apos;", `'`,
		"&lt;", "<",
		"&gt;", ">",
		"&nbsp;", " ",
	)
	res := replacer.Replace(text)
	res = reNumericEntity.ReplaceAllStringFunc(res, func(entity string) string {
		sub := reNumericEntity.FindStringSubmatch(entity)
		if len(sub) < 2 {
			return entity
		}
		code := sub[1]
		var val uint64
		var err error
		if strings.HasPrefix(strings.ToLower(code), "x") {
			val, err = strconv.ParseUint(code[1:], 16, 32)
		} else {
			val, err = strconv.ParseUint(code, 10, 32)
		}
		if err != nil || val == 0 || val > 0x10FFFF {
			return entity
		}
		return string(rune(val))
	})
	return strings.ReplaceAll(res, "&amp;", "&")
}

// Service fetches and caches directory listings.
type Service struct {
	client *netclient.Client
	home   *url.URL

	mu          sync.Mutex
	eventsByURL map[string]cachedEvents
}

type cachedEvents struct {
	loadedAt time.Time
	events   []Event
}

func NewService(client *netclient.Client, homeURL string) *Service {
	if client == nil {
		client = netclient.Default
	}
	u, err := url.Parse(homeURL)
	if err != nil || u.Scheme == "" {
		u, _ = url.Parse(DefaultHomeURL)
	}
	return &Service{
		client:      client,
		home:        u,
		eventsByURL: make(map[string]cachedEvents),
	}
}

func (s *Service) HomeHost() string {
	return s.home.Hostname()
}

func (s *Service) Leagues(ctx context.Context, force bool) ([]League, error) {
	return []League{NBALeague(s.home)}, nil
}

func (s *Service) Events(ctx context.Context, leagueURL string, force bool) ([]Event, string, error) {
	u, ok := netclient.ValidStreamURL(leagueURL)
	if !ok || siteHost(u) != siteHost(s.home) {
		return nil, "", errors.New("Invalid league URL.")
	}
	key := u.String()
	now := time.Now()

	s.mu.Lock()
	entry, hasCache := s.eventsByURL[key]
	s.mu.Unlock()

	if !force && hasCache && now.Sub(entry.loadedAt) < EventCacheLifetime {
		return refreshStatuses(entry.events, now), "", nil
	}

	body, err := s.fetchPage(ctx, u)
	if err != nil {
		if hasCache && len(entry.events) > 0 {
			return refreshStatuses(entry.events, now), fmt.Sprintf("Showing earlier listings. %s", err.Error()), nil
		}
		return nil, "", err
	}

	events := ParseEvents(body, u, now)
	s.mu.Lock()
	s.eventsByURL[key] = cachedEvents{loadedAt: now, events: events}
	s.mu.Unlock()
	return events, "", nil
}

func refreshStatuses(events []Event, now time.Time) []Event {
	out := make([]Event, len(events))
	for i, ev := range events {
		ev.Status = ev.StatusAt(now)
		out[i] = ev
	}
	return out
}

func (s *Service) fetchPage(ctx context.Context, u *url.URL) (string, error) {
	body, code, err := s.client.FetchText(ctx, u, "")
	if err != nil {
		if errors.Is(err, netclient.ErrResponseTooLarge) {
			return "", errors.New("The server returned an unexpectedly large response.")
		}
		return "", fmt.Errorf("Could not load the page (%v).", err)
	}
	if code < 200 || code >= 300 {
		return "", fmt.Errorf("Could not load the page (HTTP %d).", code)
	}
	return body, nil
}
