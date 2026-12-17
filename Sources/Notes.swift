import AppKit
import SwiftUI

struct Note: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case note, dictation }
    var id = UUID()
    var text: String
    var created = Date()
    var kind: Kind

    var title: String {
        let first = text.split(separator: "\n").first.map(String.init) ?? ""
        return first.isEmpty ? "Empty note" : first
    }
}

/// Voice notes + dictation history, saved as JSON in ~/Library/Application Support/HeyUC/notes.json.
final class NotesStore: ObservableObject {
    static let shared = NotesStore()

    @Published private(set) var notes: [Note] = [] { didSet { save() } }
    @Published var selection: UUID?
    @Published var filter: Note.Kind = .note

    private let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HeyUC", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("notes.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([Note].self, from: data) {
            notes = saved
        }
    }

    var visible: [Note] { notes.filter { $0.kind == filter } }
    var recentDictations: [Note] { Array(notes.filter { $0.kind == .dictation }.prefix(15)) }

    @discardableResult
    func add(_ text: String, kind: Note.Kind) -> Note {
        let note = Note(text: text, kind: kind)
        notes.insert(note, at: 0)
        // Keep history bounded; notes are kept forever.
        let dictations = notes.filter { $0.kind == .dictation }
        if dictations.count > 300, let oldest = dictations.last {
            notes.removeAll { $0.id == oldest.id }
        }
        return note
    }

    func newEmptyNote() {
        filter = .note
        selection = add("", kind: .note).id
    }

    func delete(_ id: UUID) {
        notes.removeAll { $0.id == id }
        if selection == id { selection = visible.first?.id }
    }

    func clearHistory() { notes.removeAll { $0.kind == .dictation } }

    func binding(for id: UUID) -> Binding<String> {
        Binding(
            get: { self.notes.first { $0.id == id }?.text ?? "" },
            set: { newValue in
                if let i = self.notes.firstIndex(where: { $0.id == id }) { self.notes[i].text = newValue }
            }
        )
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notes) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Notes window

struct NotesView: View {
    @ObservedObject var store: NotesStore
    var onVoiceNote: () -> Void

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 230, idealWidth: 260, maxWidth: 340)
            detail.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 440)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            Picker("", selection: $store.filter) {
                Text("Notes").tag(Note.Kind.note)
                Text("History").tag(Note.Kind.dictation)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)

            List(selection: $store.selection) {
                ForEach(store.visible) { note in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.title).lineLimit(1)
                        Text(Self.dateFormat.string(from: note.created))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .tag(note.id)
                }
            }

            Divider()
            HStack {
                Button(action: onVoiceNote) { Label("Voice note", systemImage: "mic.fill") }
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button(action: store.newEmptyNote) { Image(systemName: "square.and.pencil") }
                    .help("New empty note")
                if store.filter == .dictation {
                    Button("Clear", action: store.clearHistory)
                }
            }
            .padding(10)
        }
    }

    @ViewBuilder private var detail: some View {
        if let id = store.selection, let note = store.notes.first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(Self.dateFormat.string(from: note.created)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(note.text, forType: .string)
                    } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button(role: .destructive) { store.delete(id) } label: { Label("Delete", systemImage: "trash") }
                }
                .padding(10)
                Divider()
                TextEditor(text: store.binding(for: id))
                    .font(.system(size: 14))
                    .padding(8)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 36)).foregroundStyle(.secondary)
                Text("Click “Voice note” and speak, or hold Fn + Shift anywhere.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
