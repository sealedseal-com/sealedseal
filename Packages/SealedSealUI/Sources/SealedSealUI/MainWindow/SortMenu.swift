import SwiftUI

extension ItemOrder.Criterion {
    var title: LocalizedStringResource {
        switch self {
        case .name: .mainWindow("Name")
        case .date: .mainWindow("Date")
        case .size: .mainWindow("Size")
        case .type: .mainWindow("Type")
        }
    }

    /// Of the same column in the trash, where the date is that of the deletion.
    var titleInTrash: LocalizedStringResource { self == .date ? .mainWindow("Deleted") : title }
}

extension ItemOrder {
    var directionTitle: LocalizedStringResource {
        isAscending ? .mainWindow("Ascending") : .mainWindow("Descending")
    }

    var directionIcon: String { isAscending ? "chevron.up" : "chevron.down" }
}

extension VaultBrowser {
    /// The choice of the user in the menu or in the heading. VoiceOver says the new order, because both only redraw.
    fileprivate func sortAndAnnounce(by criterion: ItemOrder.Criterion) {
        sort(by: criterion)
        let (name, direction) = (String(localized: order.criterion.title), String(localized: order.directionTitle))
        var announcement = AttributedString(localized: .mainWindow("Sorted by \(name), \(direction)"))
        announcement.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(announcement).post()
    }
}

/// The order of the items, in the menu of the header of a wide iPad. Not in the trash, which has its own order.
struct SortMenu: View {
    let model: VaultBrowser

    var body: some View {
        if model.location != .trash {
            Menu {
                SortChoices(model: model)
            } label: {
                Label {
                    Text(.mainWindow("Sort By"))
                } icon: {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
        }
    }
}

struct SortChoices: View {
    let model: VaultBrowser

    var body: some View {
        ForEach(ItemOrder.Criterion.allCases, id: \.self) { criterion in
            let isChosen = model.order.criterion == criterion
            // Not a picker, which ignores the choice of what is already chosen.
            Toggle(isOn: Binding(get: { isChosen }, set: { _ in model.sortAndAnnounce(by: criterion) })) {
                Text(criterion.title)
                // The second line of the item; VoiceOver reads it too.
                if isChosen { Text(model.order.directionTitle) }
            }
        }
    }
}

/// The heading of a column on the Mac. A click sorts by it, except in the trash.
struct SortHeading: View {
    let model: VaultBrowser
    let criterion: ItemOrder.Criterion

    var body: some View {
        if model.location == .trash {
            Text(criterion.titleInTrash).accessibilityHidden(true)
        } else {
            let isChosen = model.order.criterion == criterion
            Button(action: sort) {
                HStack(spacing: 4) {
                    Text(criterion.title)
                    if isChosen { Image(systemName: model.order.directionIcon).accessibilityHidden(true) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The arrow keys stay with the list.
            .focusable(false)
            .accessibilityValue(isChosen ? Text(model.order.directionTitle) : Text(verbatim: ""))
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
    }

    func sort() { model.sortAndAnnounce(by: criterion) }
}
