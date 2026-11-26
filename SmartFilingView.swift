import SwiftUI

private final class SmartPolicyForm: ObservableObject {
    @Published var timing = SmartTiming()
    @Published var time = Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) ?? Date()
    @Published var model = false
    @Published var notify = false
    @Published var useFilingHistory = true
    @Published var destinations: [StoreCategory] = []
    @Published var backlog: SmartBacklog?
    @Published var proposalName = ""
    @Published var error: String?
    @Published var busy = false
    @Published var removing = false
    @Published var digestDay: Date?
    @Published var folderPaths: [String: String] = [:]
    @Published var editing = false
}

struct SmartFilingView: View {
    let folder: FolderRecord
    let canEnable: Bool
    var exampleReceipt: FinderReceipt? = nil
    let openHistory: () -> Void
    let close: () -> Void

    @ObservedObject private var controller = SmartOrganizeController.shared
    @StateObject private var form = SmartPolicyForm()

    private var state: SmartFolderState? { controller.state(folderID: folder.id) }
    private var checking: Bool { controller.working.contains(folder.id) || form.busy }
    private var chosenTime: SmartTiming {
        var result = form.timing
        result.hour = Calendar.current.component(.hour, from: form.time)
        result.minute = Calendar.current.component(.minute, from: form.time)
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Smart Organize").font(.title.bold())
                    Text(folder.path).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("History and Undo  Y", action: openHistory)
                    .buttonStyle(.link).keyboardShortcut("y", modifiers: []).disabled(form.busy)
                if state == nil && canEnable {
                    Button("Not now  Esc", action: close).keyboardShortcut(.cancelAction).disabled(form.busy)
                } else if form.editing || form.backlog != nil || state?.paused == true {
                    Button("Close  Esc", action: close).keyboardShortcut(.cancelAction).disabled(form.busy)
                } else {
                    Button("Done  Esc", action: close).buttonStyle(SortiePrimaryButtonStyle())
                        .keyboardShortcut(.cancelAction).disabled(form.busy)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if let message = form.error ?? controller.unavailable {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if let p = state {
                        if let backlog = form.backlog { backlogReview(backlog) } else if form.editing { setup } else { currentPolicy(p) }
                    } else { setup }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24).frame(minWidth: 560, idealWidth: 650, minHeight: 430, idealHeight: 620)
        .onAppear {
            do {
                let store = try Store()
                form.destinations = try store.categories(folderID: folder.id).matchingCategories
                form.folderPaths = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.path) })
            }
            catch { form.error = error.localizedDescription }
        }
        .onReceive(controller.$requestedDigestDay) { day in
            if let day { form.digestDay = day }
        }
        .onDisappear { controller.requestedDigestDay = nil }
        .alert("Stop Smart Organize for this folder?", isPresented: $form.removing) {
            Button("Keep policy", role: .cancel) {}
            Button("Stop", role: .destructive) { act { try controller.remove(folder.id) } }
        } message: { Text("Future checks stop. Filing history stays available.") }
    }

    @ViewBuilder private var setup: some View {
        if canEnable || form.editing {
            Text(form.editing ? "Edit schedule" : "File new arrivals automatically?").font(.headline)
            Text("While Sortie is open, clear matches move to approved folders without asking again. Automatic filing never sends files to Trash.")
            let destinations = state?.allowed ?? form.destinations
            LabeledContent("Destinations", value: destinations.map(\.name).joined(separator: ", "))
            if destinations.contains(where: { $0.filingInstruction != nil }) {
                ForEach(destinations) { item in
                    if let note = item.filingInstruction { LabeledContent(item.name, value: note) }
                }
                Text("Scheduled checks match phrases in file names. Editing these instructions requires a new schedule approval.").font(.callout).foregroundStyle(.secondary)
            }
            Text("Existing files and project folders stay in place. New destinations need your approval.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(form.timing.weekly ? "Weekly  W" : "Daily  W") { form.timing.weekly.toggle() }.keyboardShortcut("w", modifiers: [])
                if form.timing.weekly {
                    Picker("Weekday", selection: $form.timing.weekday) {
                        ForEach(1...7, id: \.self) { day in Text(Calendar.current.weekdaySymbols[day - 1]).tag(day) }
                    }.frame(maxWidth: 185)
                    Button("Next day  D") { form.timing.weekday = form.timing.weekday % 7 + 1 }.keyboardShortcut("d", modifiers: [])
                }
                DatePicker("At  ⇥ ↑↓", selection: $form.time, displayedComponents: .hourAndMinute)
                    .help("Use Tab to focus the time, then type or use the arrow keys.")
            }
            Text("Next check · " + chosenTime.next(after: Date()).formatted(date: .abbreviated, time: .shortened))
            if let destination = destinations.first {
                scheduleExample(destinations: destinations, fallback: destination)
            }
            #if !RULES_ONLY_RELEASE
            Toggle("Use on-device suggestions  M", isOn: $form.model).keyboardShortcut("m", modifiers: [])
            Text("Use a filename and, when needed, a short local text or PDF excerpt. If the model is unavailable, approved name and type matches still run.").font(.callout).foregroundStyle(.secondary)
            #else
            Text("Matches use the file name and type.").font(.callout).foregroundStyle(.secondary)
            #endif
            Toggle("Use this folder’s filing history  H", isOn: $form.useFilingHistory).keyboardShortcut("h", modifiers: [])
            Toggle("Show a local daily digest  N", isOn: $form.notify).keyboardShortcut("n", modifiers: [])
            Text("Checks run while Sortie is open, including from the menu bar. Quitting stops checks.").font(.callout).foregroundStyle(.secondary)
            Button(form.editing ? "Save schedule  ⌘↩" : "Enable  ⌘↩") { task {
                if form.editing {
                    try await controller.edit(folderID: folder.id, timing: chosenTime, model: form.model, notify: form.notify, useFilingHistory: form.useFilingHistory)
                    form.editing = false
                } else {
                    try await controller.enable(folder: folder, timing: chosenTime, model: form.model, notify: form.notify, expectedCategories: form.destinations, useFilingHistory: form.useFilingHistory)
                }
            } }.buttonStyle(SortiePrimaryButtonStyle()).keyboardShortcut(.return, modifiers: .command)
                .disabled(checking || form.destinations.isEmpty || controller.unavailable != nil)
        } else {
            Text("Smart Organize is off").font(.headline)
            Text("Review and move at least one original file in this folder. The receipt offers the option to organize future arrivals.")
        }
    }

    private func scheduleExample(destinations: [StoreCategory], fallback: StoreCategory) -> some View {
        let names = Set(destinations.map(\.name))
        let example = exampleReceipt.flatMap { receipt in
            receipt.folderID == folder.id ? receipt.rows.first { row in
                guard row.status == .moved, case .move(let category) = row.action else { return false }
                return names.contains(category)
            } : nil
        }
        let destination: String
        if let example, case .move(let category) = example.action { destination = category }
        else { destination = fallback.name }
        let dates = SmartFilingExample(timing: chosenTime, now: Date())
        let sample = example.map { "A new file like " + $0.filename } ?? "A new matching file"
        let path = URL(fileURLWithPath: folder.path).lastPathComponent + "/" + destination + "/"
        return VStack(alignment: .leading, spacing: 4) {
            Text("Example").font(.headline)
            Text("\(sample), first seen \(dates.firstSeen.formatted(date: .abbreviated, time: .shortened)), stays here until \(dates.eligible.formatted(date: .abbreviated, time: .shortened)).")
            Text("If it matches, the \(dates.firstCheck.formatted(date: .abbreviated, time: .shortened)) check can move it to \(path).")
        }
        .font(.callout).textSelection(.enabled)
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private func currentPolicy(_ p: SmartFolderState) -> some View {
        Text(controller.status(folderID: folder.id)).font(.headline)
        if let last = p.lastCheck { Text("Last check · " + last.formatted(date: .abbreviated, time: .shortened)) }
        if let day = form.digestDay {
            ForEach(controller.policies.keys.sorted(), id: \.self) { id in
                if let policy = controller.state(folderID: id), policy.notify, let digest = policy.digests.first(where: { $0.day == day }) {
                    Text(form.folderPaths[id] ?? id).font(.callout).foregroundStyle(.secondary)
                    digestView(digest)
                }
            }
        }
        if p.paused && p.accessProblem == nil {
            Text("While paused, the open app records arrival times. Filing waits until you approve the backlog.").font(.callout).foregroundStyle(.secondary)
        }
        let frequency = p.timing.weekly ? Calendar.current.weekdaySymbols[p.timing.weekday - 1] : "Daily"
        Text("\(frequency) · \(String(format: "%02d:%02d", p.timing.hour, p.timing.minute)) local time · three-day wait · while the app is open")
        Text("Approved folders · " + p.allowed.map(\.name).joined(separator: ", ")).foregroundStyle(.secondary)
        if p.useFilingHistory == true { Text("Uses this folder’s filing history").foregroundStyle(.secondary) }
        Text((p.model ? "On-device suggestions enabled" : "Name and type matches only") + (p.notify ? " · daily digest on" : " · notifications off")).foregroundStyle(.secondary)
        HStack {
            if p.paused {
                Button("Review backlog to resume  R") { task { form.backlog = try await controller.prepareBacklog(folderID: folder.id) } }
                    .buttonStyle(SortiePrimaryButtonStyle()).keyboardShortcut("r", modifiers: []).disabled(checking)
            } else {
                Button("Pause  P") { act { try controller.pause(folder.id) } }.keyboardShortcut("p", modifiers: [])
            }
            Button("Edit schedule  E") {
                form.timing = p.timing
                form.time = Calendar.current.date(bySettingHour: p.timing.hour, minute: p.timing.minute, second: 0, of: Date()) ?? Date()
                form.model = p.model
                form.notify = p.notify
                form.useFilingHistory = p.useFilingHistory == true
                form.editing = true
            }.keyboardShortcut("e", modifiers: []).disabled(checking)
            Button("Stop policy…  ⌘⌫") { form.removing = true }.keyboardShortcut(.delete, modifiers: .command)
        }
        let waiting = p.seen.filter { !$0.value.held && p.protected[$0.key] == nil }.map(\.value)
            .compactMap { observation -> String? in
                guard let end = Calendar.current.date(byAdding: .day, value: 3, to: observation.firstSeen), end > Date() else { return nil }
                return observation.name + " · eligible " + end.formatted(date: .abbreviated, time: .shortened)
            }.sorted()
        if !waiting.isEmpty {
            Text("Waiting · \(waiting.count)").font(.headline)
            Text(waiting.joined(separator: "\n")).textSelection(.enabled)
        }
        if !p.proposals.isEmpty {
            Divider()
            Text("Proposed destinations").font(.headline)
            let options = p.proposals.map(\.name)
            let selected = options.contains(form.proposalName) ? form.proposalName : options[0]
            Picker("Destination", selection: Binding(get: { selected }, set: { form.proposalName = $0 })) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            HStack {
                Button("Next proposal  J") { form.proposalName = options[((options.firstIndex(of: selected) ?? 0) + 1) % options.count] }.keyboardShortcut("j", modifiers: [])
                Button("Approve destination  ⌘D") { act { try controller.approveProposal(folderID: folder.id, name: selected) } }
                    .keyboardShortcut("d", modifiers: .command).disabled(checking)
            }
            if let proposal = p.proposals.first(where: { $0.name == selected }) {
                let destination = URL(fileURLWithPath: folder.path).appendingPathComponent(proposal.name)
                Text(destination.path).font(.callout.monospaced()).textSelection(.enabled)
                Text(proposal.files.map(\.name).joined(separator: " · "))
                Text("These files stay in place until the destination is approved and a check runs.").font(.callout).foregroundStyle(.secondary)
            }
        }
        if !p.issues.isEmpty {
            Text("Needs decision · \(p.issues.count)").font(.headline)
            Text(p.issues.values.sorted().joined(separator: "\n")).textSelection(.enabled)
        }
        if !p.protected.isEmpty {
            Text("Protected · \(p.protected.count)").font(.headline)
            Text(p.protected.values.sorted().joined(separator: "\n")).textSelection(.enabled)
        }
        ForEach(p.digests.filter { $0.day != form.digestDay }.prefix(3)) { digest in digestView(digest) }
    }

    private func digestView(_ digest: SmartDigest) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Receipt · " + digest.day.formatted(date: .abbreviated, time: .omitted)).font(.headline)
            Text("\(digest.filed) filed · \(digest.skipped) skipped")
            if !digest.rows.isEmpty { Text(digest.rows.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled) }
        }
    }

    private func backlogReview(_ batch: SmartBacklog) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Resume filing").font(.headline)
            Text("\(batch.moves.count) planned moves · \(batch.eligible.count - batch.moves.count) other eligible files stay here")
            ForEach(batch.moves) { item in
                let source = URL(fileURLWithPath: folder.path).appendingPathComponent(item.file.filename)
                let dest = URL(fileURLWithPath: folder.path).appendingPathComponent(item.category).appendingPathComponent(item.file.filename)
                Text("− \(source.path)\n+ \(dest.path)").font(.callout.monospaced()).textSelection(.enabled)
            }
            HStack {
                Button(batch.moves.isEmpty ? "Resume checks  ⌘↩" : "Approve moves and resume  ⌘↩") { act {
                    try controller.resume(batch, apply: true); form.backlog = nil
                } }.buttonStyle(SortiePrimaryButtonStyle()).keyboardShortcut(.return, modifiers: .command)
                Button("Keep backlog here and resume  K") { act {
                    try controller.resume(batch, apply: false); form.backlog = nil
                } }.keyboardShortcut("k", modifiers: [])
            }
            Button("Stay paused  P") { form.backlog = nil }.keyboardShortcut("p", modifiers: [])
        }
    }

    private func act(_ operation: () throws -> Void) {
        do { form.error = nil; try operation() } catch { form.error = error.localizedDescription }
    }

    private func task(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !form.busy else { return }
        form.busy = true
        Task { @MainActor in
            defer { form.busy = false }
            do { form.error = nil; try await operation() } catch { form.error = error.localizedDescription }
        }
    }
}

struct SmartFilingExample {
    let firstSeen: Date
    let eligible: Date
    let firstCheck: Date

    init(timing: SmartTiming, now: Date, calendar: Calendar = .autoupdatingCurrent) {
        firstSeen = calendar.nextDate(after: now, matching: DateComponents(hour: 10, minute: 0, second: 0),
                                      matchingPolicy: .nextTime) ?? now
        eligible = calendar.date(byAdding: .day, value: 3, to: firstSeen) ?? firstSeen
        // A check exactly at the end of the wait can file this example.
        firstCheck = timing.next(after: eligible.addingTimeInterval(-1), calendar: calendar)
    }
}

typealias SmartOrganizeView = SmartFilingView
