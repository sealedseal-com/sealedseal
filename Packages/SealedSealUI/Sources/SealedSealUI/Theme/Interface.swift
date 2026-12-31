import SwiftUI

extension EnvironmentValues {
    /// iPhone and iPad: a tap opens an item, there is no pointer, and commands that do not exist there yet are hidden.
    /// A value and not only `#if`, so that tests on the Mac can render these screens.
    @Entry var isTouch = Platform.isTouch
    /// One column instead of the folder tree with the content next to it. Never on the Mac.
    @Entry var isNarrow = false
    /// The window is covered because the app is not active, so nothing under the cover should move.
    @Entry var isCovered = false
}

private enum Platform {
    #if os(macOS)
    static let isTouch = false
    #else
    static let isTouch = true
    #endif
}

extension View {
    /// The Return key of the software keyboard, which does not trigger the default button of a form.
    @ViewBuilder func submitsFromKeyboard(_ action: @escaping () async -> Void) -> some View {
        #if os(macOS)
        self
        #else
        submitLabel(.go).onSubmit { Task { await action() } }
        #endif
    }
}
