import SwiftUI

struct RecordingList<Rows: View>: View {
    let addedID: UUID?
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        ScrollViewReader { scroll in
            List { rows() }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .defaultScrollAnchor(.top)
                .onChange(of: addedID) { _, id in
                    // При вставке List сохраняет позицию прежних строк.
                    // У ForEach уже есть UUID новой записи, поэтому можно
                    // показать её целиком независимо от высоты соседей.
                    if let id { scroll.scrollTo(id, anchor: .top) }
                }
        }
    }
}
