import Foundation

/// What each merged PR changed, from `Changelog.json`, which the App target's Bundle Changelog build phase writes from
/// the repository's `changelog/` entries (`scripts/changelog.ts`). Entries arrive newest first.
struct Changelog: Decodable, Sendable {
    /// The build this app is, or "dev" for a local or CI build.
    let build: String
    let entries: [Entry]

    struct Entry: Decodable, Identifiable, Sendable {
        let id: String
        /// The day the PR was written, `YYYY-MM-DD`.
        let date: String
        let title: String
        let description: String?
        let tasks: [TaskLink]
        /// The first TestFlight build that held the change.
        let build: String
        /// When `build` was archived, in local time, with the date when that local day isn't `date`. Formatted while
        /// decoding, off the main thread, so a row only reads it.
        let buildTimeLabel: String?

        private enum CodingKeys: String, CodingKey { case id, date, title, description, tasks, build }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            date = try container.decode(String.self, forKey: .date)
            title = try container.decode(String.self, forKey: .title)
            description = try container.decodeIfPresent(String.self, forKey: .description)
            tasks = try container.decode([TaskLink].self, forKey: .tasks)
            build = try container.decode(String.self, forKey: .build)
            let date = date
            buildTimeLabel = Changelog.buildTime(build).map { made in
                made.formatted(Changelog.dayString(made, in: .current) == date
                    ? .dateTime.hour().minute()
                    : .dateTime.month(.abbreviated).day().hour().minute())
            }
        }
    }

    /// A ProcrastiMate task the entry addressed. `title` is captured when the entry is written, since the app can't
    /// look it up; entries written with a bare id have none.
    struct TaskLink: Decodable, Identifiable, Sendable {
        let id: String
        let title: String?

        var label: String { title ?? "ProcrastiMate task" }
        var url: URL { URL(string: "https://procrastimate.stf.lol/inbox?task=\(id)")! }
    }

    struct Day: Identifiable, Sendable {
        let id: String
        let title: String
        var entries: [Entry]
    }

    func days(today: Date = .now, calendar: Calendar = .current) -> [Day] {
        var days: [Day] = []
        for entry in entries {
            if days.last?.id == entry.date {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(Day(id: entry.date, title: Self.title(entry.date, today: today, calendar: calendar), entries: [entry]))
            }
        }
        return days
    }

    private static func title(_ day: String, today: Date, calendar: Calendar) -> String {
        guard let match = day.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/),
              let date = calendar.date(from: DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3)))
        else { return day }
        switch calendar.dateComponents([.day], from: date, to: calendar.startOfDay(for: today)).day {
        case 0: return "Today"
        case 1: return "Yesterday"
        default:
            return calendar.component(.year, from: date) == calendar.component(.year, from: today)
                ? date.formatted(.dateTime.weekday(.wide).month(.wide).day())
                : date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        }
    }

    private static func dayString(_ date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    /// When a TestFlight build was archived: its number is the UTC time as `year.MMdd.HHmmss` with leading zeros
    /// dropped (`app-ios/scripts/archive`). Anything else, such as "dev", has no time.
    static func buildTime(_ build: String) -> Date? {
        guard let match = build.wholeMatch(of: /(\d{4})\.(\d{1,4})\.(\d{1,6})/),
              let year = Int(match.1), let monthDay = Int(match.2), let time = Int(match.3)
        else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        return utc.date(from: DateComponents(
            year: year, month: monthDay / 100, day: monthDay % 100,
            hour: time / 10000, minute: time / 100 % 100, second: time % 100
        ))
    }

    @concurrent static func bundled() async -> (build: String, days: [Day]) {
        guard let url = Bundle.main.url(forResource: "Changelog", withExtension: "json") else {
            fatalError("Changelog.json is missing from the app. The App target's Bundle Changelog build phase writes it.")
        }
        do {
            let changelog = try JSONDecoder().decode(Changelog.self, from: Data(contentsOf: url))
            return (changelog.build, changelog.days())
        } catch {
            fatalError("Changelog.json does not decode: \(error)")
        }
    }
}
