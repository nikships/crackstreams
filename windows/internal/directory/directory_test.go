package directory_test

import (
	"context"
	"net/url"
	"testing"
	"time"

	"github.com/nikships/crackstreams/windows/internal/directory"
)

func mustURL(t *testing.T, raw string) *url.URL {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatalf("parse %q: %v", raw, err)
	}
	return u
}

func TestServiceListsOnlyTheNBALeague(t *testing.T) {
	svc := directory.NewService(nil, "https://watch.example/")
	leagues, err := svc.Leagues(context.Background(), false)
	if err != nil {
		t.Fatal(err)
	}
	if len(leagues) != 1 || leagues[0].Name != "NBA" || leagues[0].URL != "https://watch.example/" {
		t.Fatalf("unexpected leagues: %+v", leagues)
	}
}

func TestParsesEventCardsAndSkipsExternalAndDuplicateLinks(t *testing.T) {
	html := `
	<h1 class="text-3xl font-bold">Watch Free Live NBA Streams Online</h1>
	<!-- <a href="/event/commented-out"><h3>Gone</h3></a> -->
	<a href="/event/miami-heat-vs-chicago-bulls" class="bg-gray-800">
	  <img src="https://a.espncdn.com/nba.png" alt="Miami Heat vs Chicago Bulls">
	  <div class="flex flex-col items-start">
	    <h3 class="text-xl font-semibold text-white">
	        Miami Heat vs Chicago Bulls        </h3>
	<p class="text-gray-400">
	    December 14, 2026, 8:00 PM (ET)
	</p>
	  </div>
	</a>
	<a href="/event/o&#039;neil-vs-smith"><h3>O&#039;Neil vs Smith</h3></a>
	<a href="/event/miami-heat-vs-chicago-bulls"><h3>Duplicate</h3></a>
	<a href="https://ads.example/event/game"><h3>Ad</h3></a>
	<a href="/articles"><h3>Articles</h3></a>
	<a href="/nba-streams">NBA Streams</a>`

	events := directory.ParseEvents(html, mustURL(t, "https://watch.example/"), time.Unix(1_700_000_000, 0))
	wantTitles := []string{"Miami Heat vs Chicago Bulls", "O'Neil vs Smith"}
	if len(events) != len(wantTitles) {
		t.Fatalf("expected %d events, got %d: %+v", len(wantTitles), len(events), events)
	}
	for i, want := range wantTitles {
		if events[i].Title != want {
			t.Fatalf("event[%d].Title = %q, want %q", i, events[i].Title, want)
		}
	}
	if events[0].URL != "https://watch.example/event/miami-heat-vs-chicago-bulls" {
		t.Fatalf("unexpected URL: %s", events[0].URL)
	}
	if events[0].Day != "Monday, December 14, 2026" || events[0].StartText != "8:00 PM ET" {
		t.Fatalf("unexpected day/startText: %q / %q", events[0].Day, events[0].StartText)
	}
	// 8:00 PM EST on Dec 14, 2026 is 2026-12-15 01:00:00 UTC.
	wantUTC := time.Date(2026, 12, 15, 1, 0, 0, 0, time.UTC).Unix()
	if events[0].StartUnix == nil || *events[0].StartUnix != wantUTC {
		t.Fatalf("unexpected StartUnix: %v (want %d)", events[0].StartUnix, wantUTC)
	}
	if events[1].StartUnix != nil || events[1].Day != "" {
		t.Fatalf("expected unscheduled event, got %+v", events[1])
	}
}

func TestParsesTimeZonesAndStatusWindows(t *testing.T) {
	pacific := directory.StartDate("Saturday, July 4, 2026", "5:30 PM PT")
	utc := directory.StartDate("Saturday, July 4, 2026", "12:30 AM UTC")
	if pacific == nil || pacific.Unix() != 1_783_211_400 {
		t.Fatalf("unexpected pacific unix: %v", pacific)
	}
	if utc == nil || utc.Unix() != 1_783_125_000 {
		t.Fatalf("unexpected utc unix: %v", utc)
	}
	if directory.StartDate("What can I watch here?", "7:00 PM ET") != nil {
		t.Fatal("expected nil for invalid day")
	}
	if directory.StartDate("Saturday, July 4, 2026", "TBA") != nil {
		t.Fatal("expected nil for TBA")
	}

	start := int64(1_000_000)
	startTime := time.Unix(start, 0)
	ev := directory.Event{Title: "A vs B", StartUnix: &start}
	if got := ev.StatusAt(startTime.Add(-2 * time.Hour)); got != directory.StatusUpcoming {
		t.Fatalf("expected upcoming, got %s", got)
	}
	if got := ev.StatusAt(startTime.Add(-30 * time.Minute)); got != directory.StatusStartingSoon {
		t.Fatalf("expected startingSoon, got %s", got)
	}
	if got := ev.StatusAt(startTime); got != directory.StatusLive {
		t.Fatalf("expected live, got %s", got)
	}
	if got := ev.StatusAt(startTime.Add(3 * time.Hour)); got != directory.StatusLive {
		t.Fatalf("expected live at +3h, got %s", got)
	}
	if got := ev.StatusAt(startTime.Add(5 * time.Hour)); got != directory.StatusEarlier {
		t.Fatalf("expected earlier at +5h, got %s", got)
	}

	ch := directory.Event{Title: "NFL Network", StartUnix: &start}
	if got := ch.StatusAt(startTime.Add(90 * 24 * time.Hour)); got != directory.StatusChannel {
		t.Fatalf("expected channel, got %s", got)
	}
}
