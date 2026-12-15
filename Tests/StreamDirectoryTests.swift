import XCTest
@testable import Crackstreams

final class StreamDirectoryTests: XCTestCase {
    private let home = URL(string: "https://watch.example/")!

    func testListsOnlyTheNBALeague() async throws {
        let leagues = try await StreamDirectory.leagues(from: home)
        XCTAssertEqual(leagues, [DirectoryLeague(name: "NBA", url: home, logo: nil)])
    }

    func testParsesEventCardsAndSkipsExternalAndDuplicateLinks() {
        let html = #"""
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
        <a href="/nba-streams">NBA Streams</a>
        """#
        let events = StreamDirectory.parseEvents(html, base: home)
        XCTAssertEqual(events.map(\.title), ["Miami Heat vs Chicago Bulls", "O'Neil vs Smith"])
        XCTAssertEqual(events[0].url.absoluteString, "https://watch.example/event/miami-heat-vs-chicago-bulls")
        XCTAssertEqual(events[0].day, "Monday, December 14, 2026")
        XCTAssertEqual(events[0].startText, "8:00 PM ET")
        XCTAssertNil(events[1].day)
        XCTAssertNil(events[1].start)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // 8:00 PM EST is 1:00 AM UTC the next day.
        XCTAssertEqual(events[0].start, calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 1)))
    }

    func testParsesOtherTimeZonesAndRejectsUnparseableTimes() {
        let pacific = StreamDirectory.startDate(day: "Saturday, July 4, 2026", time: "5:30 PM PT")
        let utc = StreamDirectory.startDate(day: "Saturday, July 4, 2026", time: "12:30 AM UTC")
        XCTAssertEqual(pacific?.timeIntervalSince1970, 1_783_211_400)
        XCTAssertEqual(utc?.timeIntervalSince1970, 1_783_125_000)
        XCTAssertNil(StreamDirectory.startDate(day: "What can I watch here?", time: "7:00 PM ET"))
        XCTAssertNil(StreamDirectory.startDate(day: "Saturday, July 4, 2026", time: "TBA"))
    }

    func testStatusWindows() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let game = DirectoryEvent(title: "A vs B", url: home, day: nil, startText: nil, start: start)
        XCTAssertEqual(game.status(at: start.addingTimeInterval(-2 * 3600)), .upcoming)
        XCTAssertEqual(game.status(at: start.addingTimeInterval(-30 * 60)), .startingSoon)
        XCTAssertEqual(game.status(at: start), .live)
        XCTAssertEqual(game.status(at: start.addingTimeInterval(3 * 3600)), .live)
        XCTAssertEqual(game.status(at: start.addingTimeInterval(5 * 3600)), .earlier)

        let channel = DirectoryEvent(title: "NFL Network", url: home, day: nil, startText: nil, start: start)
        XCTAssertEqual(channel.status(at: start.addingTimeInterval(90 * 86_400)), .channel)
        let unscheduled = DirectoryEvent(title: "A vs B", url: home, day: nil, startText: "TBA", start: nil)
        XCTAssertEqual(unscheduled.status(), .unscheduled)
    }
}

@MainActor
final class StreamBrowserTests: XCTestCase {
    private let nfl = DirectoryLeague(name: "NFL", url: URL(string: "https://watch.example/league/nfl")!, logo: nil)
    private let nba = DirectoryLeague(name: "NBA", url: URL(string: "https://watch.example/league/nba")!, logo: nil)

    private func game(_ slug: String) -> DirectoryEvent {
        DirectoryEvent(title: slug, url: URL(string: "https://watch.example/stream/\(slug)")!,
                       day: nil, startText: nil, start: nil)
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testSelectsFirstLeagueAndLoadsItsGames() async throws {
        let leagues = [nfl, nba]
        let nflGame = game("nfl-game")
        let browser = StreamBrowser(leagues: { _ in leagues }, events: { _ in [nflGame] })
        browser.open()
        XCTAssertTrue(browser.isLoadingLeagues)
        try await waitUntil(!browser.events.isEmpty)
        XCTAssertEqual(browser.selectedLeagueID, nfl.id)
        XCTAssertEqual(browser.events, [nflGame])
        XCTAssertFalse(browser.isLoadingEvents)
    }

    func testIgnoresResultsFromAPreviouslySelectedLeague() async throws {
        let nflGame = game("nfl-game")
        let nbaGame = game("nba-game")
        let leagues = [nfl, nba]
        let browser = StreamBrowser(leagues: { _ in leagues }, events: { league in
            // The slow response ignores cancellation, so only the selection guard can drop it.
            if league.name == "NFL" {
                try? await Task.sleep(nanoseconds: 200_000_000)
                return [nflGame]
            }
            return [nbaGame]
        })
        browser.open()
        try await waitUntil(browser.isLoadingEvents)
        browser.selectedLeagueID = nba.id
        try await waitUntil(browser.events == [nbaGame])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(browser.selectedLeagueID, nba.id)
        XCTAssertEqual(browser.events, [nbaGame])
        XCTAssertFalse(browser.isLoadingEvents)
    }

    func testFailedRefreshKeepsCachedGamesAndReportsError() async throws {
        final class Attempts: @unchecked Sendable { var count = 0 }
        let attempts = Attempts()
        let leagues = [nfl]
        let nflGame = game("nfl-game")
        let browser = StreamBrowser(leagues: { _ in leagues }, events: { _ in
            attempts.count += 1
            if attempts.count > 1 { throw ResolveError.badPage("HTTP 502") }
            return [nflGame]
        })
        browser.open()
        try await waitUntil(!browser.events.isEmpty)
        browser.refresh()
        XCTAssertTrue(browser.isLoadingEvents)
        XCTAssertEqual(browser.events, [nflGame])
        try await waitUntil(browser.eventsError != nil)
        XCTAssertEqual(browser.events, [nflGame])
        XCTAssertEqual(browser.eventsError, "Could not load the page (HTTP 502).")
        XCTAssertFalse(browser.isLoadingEvents)
    }

    func testReportsLeagueFailureAndRecoversOnRefresh() async throws {
        final class Attempts: @unchecked Sendable { var count = 0 }
        let attempts = Attempts()
        let leagues = [nfl]
        let browser = StreamBrowser(leagues: { _ in
            attempts.count += 1
            if attempts.count == 1 { throw ResolveError.badPage("HTTP 503") }
            return leagues
        }, events: { _ in [] })
        browser.open()
        try await waitUntil(browser.leaguesError != nil)
        XCTAssertEqual(browser.leaguesError, "Could not load the page (HTTP 503).")
        browser.refresh()
        try await waitUntil(!browser.leagues.isEmpty && !browser.isLoadingEvents)
        XCTAssertNil(browser.leaguesError)
        XCTAssertEqual(browser.selectedLeagueID, nfl.id)
    }
}
