import Foundation
import SwiftUI
import Citadel
import NIOSSH

struct Server: Codable, Equatable {
    var host = ""
    var port = "22"
    var username = ""
    var key = ""
    var folder = "."
}

struct Message: Identifiable, Codable {
    let id = UUID()
    let sender: String
    let text: String
    enum CodingKeys: String, CodingKey { case sender, text }
}

struct Session: Identifiable, Codable {
    var id = UUID()
    let number: Int
    let title: String
    var thread: String?
    var unfinished: UUID?
    var messages: [Message] = []
    var draft = ""
    var pinned = false
    var label: String { "Codex #" + String(format: "%02d", number) }
}

enum RemoteError: LocalizedError {
    case unavailable, incomplete, oversized
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Check the project folder, Python 3 and Codex installation on the server."
        case .incomplete: return "The connection ended before Codex finished."
        case .oversized: return "The response exceeded the size limit."
        }
    }
}

func quoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// Each turn has its own private cancellation directory on the SSH host.
let runner = """
import os, signal, subprocess, sys, tempfile, time
directory = os.path.join(tempfile.gettempdir(), "agent-remote-" + sys.argv[1])
os.mkdir(directory, 0o700)
stop = os.path.join(directory, "stop")
try:
    process = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, start_new_session=True)
    while process.poll() is None:
        if os.path.exists(stop):
            os.killpg(process.pid, signal.SIGINT)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            sys.exit(130)
        time.sleep(0.2)
    sys.exit(process.returncode)
finally:
    if os.path.exists(stop):
        os.unlink(stop)
    os.rmdir(directory)
"""

func command(folder: String, thread: String?, prompt: String, turn: UUID) -> String {
    let prefix = "export PATH=\"$HOME/.local/bin:$PATH\"; cd -- " + quoted(folder) + " && "
    let flags = "codex exec --json --skip-git-repo-check -c 'sandbox_mode=\"read-only\"' "
    let resume = thread.map { "resume " + quoted($0) + " " } ?? ""
    return prefix + "python3 -c " + quoted(runner) + " " + turn.uuidString + " " + flags + resume + "-- " + quoted(prompt)
}

@MainActor
final class Remote: ObservableObject {
    @Published var server = Server()
    @Published var sessions: [Session] = []
    @Published var connected = false
    @Published var connecting = false
    @Published var error = ""
    @Published var running: Set<UUID> = []
    @Published var activity: [UUID: String] = [:]
    private var client: SSHClient?
    var pausedScroll: Set<UUID> = []
    @Published var positions: [UUID: UUID] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var storage: URL {
        URL.applicationSupportDirectory.appendingPathComponent("sessions.json")
    }

    struct History: Codable {
        let server: Server
        let sessions: [Session]
    }

    init() {
        if let data = try? Data(contentsOf: storage),
           let history = try? JSONDecoder().decode(History.self, from: data) {
            server = history.server
            sessions = history.sessions
        }
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(History(server: server, sessions: sessions))
            try data.write(to: storage, options: [.atomic, .completeFileProtection])
        } catch {
            self.error = "Unable to save session history."
        }
    }

    func connect(_ settings: Server, password: String) async {
        guard !connecting, !connected, running.isEmpty, let port = Int(settings.port), (1...65535).contains(port) else { return }
        connecting = true
        error = ""
        defer { connecting = false }
        do {
            let key = try NIOSSHPublicKey(openSSHPublicKey: settings.key)
            let configuration = SSHClientSettings(
                host: settings.host, port: port,
                authenticationMethod: { .passwordBased(username: settings.username, password: password) },
                hostKeyValidator: .trustedKeys([key])
            )
            let connection = try await SSHClient.connect(to: configuration)
            do {
                let check = "export PATH=\"$HOME/.local/bin:$PATH\"; cd -- " + quoted(settings.folder) + " && python3 --version && codex --version"
                let output = try await connection.executeCommand(check, maxResponseSize: 4096)
                guard String(decoding: output.readableBytesView, as: UTF8.self).contains("codex") else {
                    throw RemoteError.unavailable
                }
            } catch {
                try? await connection.close()
                throw RemoteError.unavailable
            }
            if settings != server {
                sessions = []
                positions = [:]
                pausedScroll = []
            }
            for index in sessions.indices {
                guard let turn = sessions[index].unfinished else { continue }
                let check = "import os,sys,tempfile; print(os.path.isdir(os.path.join(tempfile.gettempdir(), 'agent-remote-'+sys.argv[1])))"
                let result = try? await connection.executeCommand("python3 -c " + quoted(check) + " " + turn.uuidString, maxResponseSize: 64)
                if let result, String(decoding: result.readableBytesView, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "False" {
                    sessions[index].unfinished = nil
                }
            }
            server = settings
            client = connection
            connected = true
            save()
        } catch let failure as RemoteError {
            error = failure.localizedDescription
        } catch {
            self.error = "SSH connection failed. Check the address, account and server public key."
        }
    }

    func disconnect() {
        let old = client
        client = nil
        connected = false
        for task in tasks.values { task.cancel() }
        Task { try? await old?.close() }
        save()
    }

    func add() -> UUID {
        let number = (sessions.map(\.number).max() ?? 0) + 1
        let session = Session(number: number, title: "New session")
        sessions.insert(session, at: 0)
        save()
        return session.id
    }

    func send(_ id: UUID) {
        guard let client, !running.contains(id), let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let prompt = sessions[index].draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sessions[index].unfinished == nil, !prompt.isEmpty, prompt.utf8.count <= 24000 else { return }
        let turn = UUID()
        sessions[index].unfinished = turn
        let request = command(folder: server.folder, thread: sessions[index].thread, prompt: prompt, turn: turn)
        sessions[index].messages.append(Message(sender: "You", text: prompt))
        sessions[index].draft = ""
        running.insert(id)
        activity[id] = "Working"
        save()
        tasks[id] = Task {
            var exceededLimit = false
            defer {
                if let index = sessions.firstIndex(where: { $0.id == id }), client.isConnected && !Task.isCancelled && !exceededLimit {
                    sessions[index].unfinished = nil
                }
                running.remove(id)
                tasks[id] = nil
                activity[id] = nil
                save()
            }
            var diagnostics = Data()
            do {
                var buffer = Data()
                var finished = false
                var received = 0
                let stream = try await client.executeCommandStream(request)
                for try await chunk in stream {
                    try Task.checkCancellation()
                    if case .stderr(let bytes) = chunk {
                        diagnostics.append(contentsOf: bytes.readableBytesView.prefix(1024 - diagnostics.count))
                        continue
                    }
                    guard case .stdout(let bytes) = chunk else { continue }
                    received += bytes.readableBytes
                    if received > 4_000_000 {
                        if !exceededLimit { stop(id) }
                        exceededLimit = true
                        continue
                    }
                    buffer.append(contentsOf: bytes.readableBytesView)

                    while let newline = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        if event(line, id: id) { finished = true }
                    }
                }
                if exceededLimit {
                    exceededLimit = false
                    throw RemoteError.oversized
                }
                if !buffer.isEmpty, event(buffer, id: id) { finished = true }
                if !finished { throw RemoteError.incomplete }
            } catch {
                if let index = sessions.firstIndex(where: { $0.id == id }) {
                    let text = error is RemoteError ? error.localizedDescription : Task.isCancelled ? "Disconnected. The remote task may still be running." :
                        (activity[id] == "Stopping…" ? "Stop requested. Check the server if the task continues." : "Codex stopped. Check the server connection and Codex login.")
                    let detail = diagnostics.isEmpty || Task.isCancelled ? "" : "\n" + String(decoding: diagnostics, as: UTF8.self)
                    sessions[index].messages.append(Message(sender: "Status", text: text + detail))
                }
                if self.client === client && !client.isConnected { disconnect() }
            }
        }
    }

    func stop(_ id: UUID) {
        guard let client, let turn = sessions.first(where: { $0.id == id })?.unfinished else { return }
        activity[id] = "Stopping…"
        Task {
            let code = """
            import os, sys, tempfile, time
            directory = os.path.join(tempfile.gettempdir(), "agent-remote-" + sys.argv[1])
            for attempt in range(20):
                if os.path.isdir(directory):
                    open(os.path.join(directory, "stop"), "x").close()
                    break
                time.sleep(0.1)
            else:
                sys.exit(1)
            """
            do {
                _ = try await client.executeCommand("python3 -c " + quoted(code) + " " + turn.uuidString)
                if !running.contains(id) && sessions.first(where: { $0.id == id })?.unfinished == turn {
                    activity[id] = "Reconnect to check task status."
                }
            } catch {
                if sessions.first(where: { $0.id == id })?.unfinished == turn {
                    activity[id] = "Stop failed. Try again."
                }
            }
        }
    }

    private func event(_ data: Data, id: UUID) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String,
              let index = sessions.firstIndex(where: { $0.id == id }) else { return false }
        switch type {
        case "thread.started":
            if let value = object["thread_id"] as? String, UUID(uuidString: value) != nil {
                sessions[index].thread = value
                save()
            }
        case "item.started":
            if activity[id] != "Stopping…" { activity[id] = "Working" }
        case "item.completed":
            if let item = object["item"] as? [String: Any], item["type"] as? String == "agent_message",
               let text = item["text"] as? String {
                sessions[index].messages.append(Message(sender: "Codex", text: text))
            }
        case "turn.failed", "error":
            let detail = object["error"] as? [String: Any]
            let text = detail?["message"] as? String ?? object["message"] as? String ?? "Codex could not finish."
            sessions[index].messages.append(Message(sender: "Status", text: text))
            return type == "turn.failed"
        case "turn.completed": return true
        default: break
        }
        return false
    }
}

@main
struct AgentRemote: App {
    @StateObject private var remote = Remote()
    var body: some Scene {
        WindowGroup {
            Dashboard().environmentObject(remote)
        }
    }
}

struct Dashboard: View {
    @EnvironmentObject var remote: Remote
    @State private var path: [UUID] = []
    @State private var query = ""
    @State private var setup = false
    @Environment(\.scenePhase) private var phase

    var filtered: [Session] {
        remote.sessions.filter { session in
            query.isEmpty || session.label.localizedCaseInsensitiveContains(query) ||
            session.messages.first?.text.localizedCaseInsensitiveContains(query) == true
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Button { setup = true } label: {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        VStack(alignment: .leading) {
                            Text(remote.server.host.isEmpty ? "Connect to server" : remote.server.host)
                            Text(remote.connected ? "Connected" : "Disconnected")
                                .font(.subheadline).foregroundStyle(remote.connected ? Color.green : Color.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.frame(minHeight: 44)
                }.foregroundStyle(.primary)
                if remote.sessions.isEmpty {
                    ContentUnavailableView("No sessions", systemImage: "terminal",
                        description: Text(remote.connected ? "Tap + to start a Codex session." : "Connect to your SSH server to get started."))
                }
                ForEach([true, false], id: \.self) { pinned in
                    let rows = filtered.filter { $0.pinned == pinned }
                    if !rows.isEmpty {
                        Section(pinned ? "Pinned" : "Recent") {
                            ForEach(rows) { session in
                                NavigationLink(value: session.id) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(session.messages.first?.text ?? session.title).font(.headline).lineLimit(2)
                                        Text(session.label + " · " + remote.server.folder).font(.subheadline).foregroundStyle(.secondary)
                                        Text(remote.activity[session.id] ?? (remote.connected ? "Ready" : "Offline"))
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }.frame(minHeight: 60)
                                }.swipeActions(edge: .leading) {
                                    Button(session.pinned ? "Unpin" : "Pin", systemImage: "pin") {
                                        if let i = remote.sessions.firstIndex(where: { $0.id == session.id }) {
                                            remote.sessions[i].pinned.toggle()
                                            remote.save()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Sessions")
            .searchable(text: $query, prompt: "Search sessions")
            .toolbar {
                Button { path = [remote.add()] } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New session").disabled(!remote.connected)
            }
            .navigationDestination(for: UUID.self) { id in
                Conversation(id: id, path: $path).id(id)
            }
            .sheet(isPresented: $setup) { ConnectionForm(settings: remote.server) }
            .onChange(of: phase) { _, value in
                if value != .active { remote.save() }
            }
        }
    }
}

struct ConnectionForm: View {
    @EnvironmentObject var remote: Remote
    @Environment(\.dismiss) private var dismiss
    @State var settings: Server
    @State private var password = ""
    @State private var replace = false

    var body: some View {
        NavigationStack {
            Form {
                Section("SSH server") {
                    TextField("Host or IP address", text: $settings.host)
                    TextField("Port", text: $settings.port).keyboardType(.numberPad)
                    TextField("Username", text: $settings.username)
                    SecureField("Password", text: $password)
                    TextField("Project folder", text: $settings.folder)
                }.autocorrectionDisabled().textInputAutocapitalization(.never).disabled(remote.connected)
                Section {
                    TextField("Server public key", text: $settings.key, axis: .vertical)
                        .autocorrectionDisabled().textInputAutocapitalization(.never).disabled(remote.connected)
                } footer: {
                    Text("Paste the full SSH host public key from your server administrator. The password stays in memory. Codex runs in read-only mode on a Linux server with Python 3.")
                }
                if !remote.error.isEmpty { Text(remote.error).foregroundStyle(.red) }
                if remote.connected {
                    Button("Disconnect", role: .destructive) { remote.disconnect() }
                } else {
                    Button(remote.connecting ? "Connecting…" : "Connect") {
                        if settings != remote.server && !remote.sessions.isEmpty { replace = true }
                        else { connect() }
                    }.disabled(remote.connecting || !remote.running.isEmpty || settings.host.isEmpty || settings.username.isEmpty ||
                        password.isEmpty || settings.key.isEmpty || settings.folder.isEmpty ||
                        !(1...65535).contains(Int(settings.port) ?? 0))
                }
            }
            .disabled(remote.connecting)
            .interactiveDismissDisabled(remote.connecting)
            .navigationTitle("Connection")
            .toolbar { Button("Done") { dismiss() }.disabled(remote.connecting) }
            .confirmationDialog("Changing servers clears local session history.", isPresented: $replace, titleVisibility: .visible) {
                Button("Connect and clear history", role: .destructive) { connect() }
            }
        }
    }

    func connect() {
        Task {
            await remote.connect(settings, password: password)
            if remote.connected { dismiss() }
        }
    }
}

struct Conversation: View {
    @EnvironmentObject var remote: Remote
    let id: UUID
    @Binding var path: [UUID]
    @State private var following = true
    @State private var position: UUID?

    var body: some View {
        if let index = remote.sessions.firstIndex(where: { $0.id == id }) {
            let session = remote.sessions[index]
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        Text(remote.server.folder + " · Read only").font(.subheadline).foregroundStyle(.secondary)
                        ForEach(session.messages) { message in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(message.sender).font(.headline)
                                Text(message.text).textSelection(.enabled)
                            }.id(message.id)
                        }
                        if let activity = remote.activity[id] {
                            ProgressView(activity)
                        } else if session.unfinished != nil {
                            Text("Previous task interrupted. Reconnect to check its status.")
                                .foregroundStyle(.secondary)
                        }
                    }.scrollTargetLayout().padding()
                }
                .scrollPosition(id: $position)
                .onAppear {
                    following = !remote.pausedScroll.contains(id)
                    position = following ? session.messages.last?.id : remote.positions[id]
                }
                .onChange(of: position) { _, value in
                    remote.positions[id] = value
                }
                .simultaneousGesture(DragGesture().onChanged { _ in
                    following = false
                    remote.pausedScroll.insert(id)
                })
                .onChange(of: session.messages.count) { _, _ in
                    if following, let last = session.messages.last { reader.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(remote.sessions) { other in
                            Button(other.label + " · " + (other.messages.first?.text.prefix(36).description ?? other.title)) {
                                path = [other.id]
                            }
                        }
                    } label: {
                        Label(session.label, systemImage: "chevron.down").font(.headline)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    if !following {
                        Button { remote.pausedScroll.remove(id); following = true; position = session.messages.last?.id } label: {
                            Image(systemName: "arrow.down").frame(width: 44, height: 44)
                        }.accessibilityLabel("Jump to latest")
                    }
                    TextField("Send a prompt…", text: $remote.sessions[index].draft, axis: .vertical)
                        .lineLimit(1...5).textFieldStyle(.roundedBorder)
                    if session.unfinished != nil {
                        Button { remote.stop(id) } label: {
                            Image(systemName: "stop.fill").frame(width: 44, height: 44)
                        }.accessibilityLabel("Stop task").disabled(!remote.connected || remote.activity[id] == "Stopping…")
                    } else {
                        Button { remote.pausedScroll.remove(id); following = true; remote.send(id) } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.title).frame(width: 44, height: 44)
                        }.accessibilityLabel("Send prompt")
                            .disabled(!remote.connected || remote.running.contains(id) ||
                                session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                session.draft.utf8.count > 24000)
                    }
                }.padding().background(.bar)
            }
        }
    }
}
