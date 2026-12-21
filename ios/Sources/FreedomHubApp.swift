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
    @State private var code = ""
    @State private var gatewayResults: [String] = []
    @State private var busy = false
    @State private var gatewayFailed = false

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

                    VStack(alignment: .leading, spacing: 14) {
                        Text("French gateway").font(.headline)
                        SecureField("Gateway test code", text: $code)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button {
                            let selected = profile
                            let secret = code
                            busy = true
                            gatewayResults = []
                            Task {
                                defer { busy = false }
                                do {
                                    gatewayResults = try await GatewayCheck.run(profile: selected, code: secret)
                                    gatewayFailed = false
                                } catch {
                                    gatewayResults = [error.localizedDescription]
                                    gatewayFailed = true
                                }
                            }
                        } label: {
                            if busy { ProgressView().frame(maxWidth: .infinity) }
                            else { Text("Test live gateway").frame(maxWidth: .infinity) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(busy || code.isEmpty)
                        ForEach(gatewayResults, id: \.self) { result in
                            Label(result, systemImage: gatewayFailed ? "xmark.circle" : "checkmark.circle")
                        }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
                    Text("This development build checks local frames and authenticated gateway control messages. System VPN forwarding is pending.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(20)
            }
            .navigationTitle("FreedomHub VPN")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
