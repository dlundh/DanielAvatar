import SwiftUI

extension View {
    /// A clearly visible input box: a white (or dark) field with a border that turns the accent colour while typing.
    func inputBox(focused: Bool) -> some View {
        padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.accentColor : Color.secondary.opacity(0.45), lineWidth: focused ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}
