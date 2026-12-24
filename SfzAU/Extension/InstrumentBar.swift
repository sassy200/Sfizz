import SwiftUI

/// Choose or create an instrument and set its picture.
struct InstrumentBar: View {
    @ObservedObject private var library = Library.shared
    @State private var name = ""

    var body: some View {
        VStack {
            HStack {
                Menu(library.instrument.isEmpty ? "Choose instrument" : "Instrument: \(library.instrument)") {
                    ForEach(library.instruments(), id: \.self) { item in
                        Button(item) { library.select(item) }
                    }
                }
                Spacer()
                Button("Add artwork…") { library.pickArtwork() }
                    .disabled(library.instrument.isEmpty)
            }
            HStack {
                TextField("New instrument name", text: $name).textFieldStyle(.roundedBorder)
                Button("Create") { library.create(name); name = "" }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal)
    }
}
