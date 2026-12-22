import Foundation
import SyncCore
import SyncTesting

/// Realistic fixtures for demo mode, written through the same push path a real client uses
/// (so the ACL, merge and sequence rules apply to the seed data too).
enum DemoSeeder {
    static let you = Member(id: "you", name: "You")
    static let priya = Member(id: "priya", name: "Priya Shah")
    static let marcus = Member(id: "marcus", name: "Marcus Lee")

    private struct Seed {
        let title: String
        let status: TaskStatus
        let assignee: Member?
        let priority: TaskPriority
        let dueInDays: Int?
        let notes: String
    }

    static func seed(_ server: InMemoryServer) async {
        var clock = HLClock(node: "seed")
        var tick: Int64 = Int64(Date().timeIntervalSince1970 * 1000) - 7_200_000

        func stamped(_ pairs: [(String, FieldValue)]) -> [String: Stamped] {
            var out: [String: Stamped] = [:]
            for (name, value) in pairs {
                tick += 1
                out[name] = Stamped(value: value, stamp: clock.tick(physicalMillis: tick))
            }
            return out
        }

        let projects: [(id: String, name: String, color: String, tasks: [Seed])] = [
            ("demo-web", "Website Relaunch", "#4F6BED", [
                Seed(title: "Audit existing pages", status: .done, assignee: priya, priority: .normal, dueInDays: -3, notes: "Spreadsheet of every URL with traffic and owner."),
                Seed(title: "Design new homepage", status: .doing, assignee: you, priority: .high, dueInDays: 2, notes: "Hero, social proof, pricing teaser."),
                Seed(title: "Write launch announcement", status: .todo, assignee: marcus, priority: .normal, dueInDays: 5, notes: ""),
                Seed(title: "Set up 301 redirects", status: .todo, assignee: nil, priority: .high, dueInDays: 4, notes: "Map old URLs before DNS cutover."),
                Seed(title: "Accessibility review", status: .todo, assignee: priya, priority: .low, dueInDays: nil, notes: ""),
            ]),
            ("demo-mobile", "Mobile App v2", "#14B8A6", [
                Seed(title: "Offline mode spike", status: .doing, assignee: you, priority: .high, dueInDays: 1, notes: "Outbox + field-level merge."),
                Seed(title: "Push notification copy", status: .todo, assignee: marcus, priority: .normal, dueInDays: nil, notes: ""),
                Seed(title: "Crash-free sessions dashboard", status: .done, assignee: priya, priority: .normal, dueInDays: -7, notes: ""),
            ]),
        ]

        for project in projects {
            var mutations = [Mutation(
                id: "seed-\(project.id)", recordID: project.id, kind: .project, projectID: project.id,
                fields: stamped([(Field.name, .string(project.name)), (Field.colorHex, .string(project.color)), (Field.archived, .bool(false))])
            )]

            for status in TaskStatus.allCases {
                let seeds = project.tasks.filter { $0.status == status }
                let keys = (try? FractionalIndex.initialKeys(count: seeds.count)) ?? []
                for (index, seed) in seeds.enumerated() {
                    let id = "\(project.id)-\(status.rawValue)-\(index)"
                    var pairs: [(String, FieldValue)] = [
                        (Field.title, .string(seed.title)),
                        (Field.notes, .string(seed.notes)),
                        (Field.status, .string(seed.status.rawValue)),
                        (Field.priority, .int(seed.priority.rawValue)),
                        (Field.position, .string(keys[index])),
                    ]
                    if let assignee = seed.assignee { pairs.append((Field.assignee, .string(assignee.id))) }
                    if let days = seed.dueInDays {
                        pairs.append((Field.dueDate, .double(Date().addingTimeInterval(Double(days) * 86_400).timeIntervalSince1970)))
                    }
                    mutations.append(Mutation(id: "seed-\(id)", recordID: id, kind: .task, projectID: project.id, fields: stamped(pairs)))
                }
            }

            await server.seed(as: you.id, mutations: mutations)
            for teammate in [priya, marcus] {
                try? await server.addMember(actor: you.id, projectID: project.id, userID: teammate.id)
            }
        }
    }
}
