import SwiftUI

@main
struct FreedomHubApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var profile = Profile.balanced
    @State private var results: [String] = []
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 44, weight: .medium))
                            .foregroundStyle(.mint)
                        Text("RillIP").font(.largeTitle.bold())
                        Text("Protocol development build")
                            .foregroundStyle(.secondary)
                        Label("VPN disconnected", systemImage: "circle")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))

                    VStack(alignment: .leading, spacing: 14) {
                        Text("Wire 3 profile").font(.headline)
                        Picker("Profile", selection: $profile) {
                            ForEach(Profile.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                        Button {
                            do {
                                results = try WireChecks.run(profile: profile)
                                failed = false
                            } catch {
                                results = ["Protocol check failed"]
                                failed = true
                            }
                        } label: {
                            Label("Run protocol checks", systemImage: "checkmark.shield")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .tint(.green)
                        ForEach(results, id: \.self) { result in
                            Label(result, systemImage: failed ? "xmark.circle" : "checkmark.circle")
                                .foregroundStyle(failed ? Color.red : Color.primary)
                        }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))

                    Text("The network tunnel and device enrollment are pending. This build runs local framing checks.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(20)
            }
            .navigationTitle("FreedomHub VPN")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
