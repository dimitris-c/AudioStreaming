//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

struct AddNewAudioURLView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var playNow = true
    @FocusState private var isFocused: Bool

    /// The URL, and whether to play it right away
    var onAdd: (URL, Bool) -> Void

    private var url: URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host() != nil
        else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/stream.mp3", text: $text)
                        .focused($isFocused)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .onSubmit(add)
                    Toggle("Play now", isOn: $playNow)
                } footer: {
                    if !text.isEmpty && url == nil {
                        Text("Enter an http or https URL of an audio file or a stream.")
                            .foregroundStyle(.red)
                    } else {
                        Text("An audio file, or a Shoutcast/Icecast stream.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Audio URL")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: dismiss.callAsFunction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", action: add)
                        .disabled(url == nil)
                }
            }
            .onAppear { isFocused = true }
        }
    }

    private func add() {
        guard let url else { return }
        onAdd(url, playNow)
        dismiss()
    }
}

#Preview {
    AddNewAudioURLView(onAdd: { _, _ in })
}
